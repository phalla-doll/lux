import ApplicationServices
import CoreGraphics
import Foundation

/// Best-effort relocation of normal on-screen windows between displays when Lux's Virtual HiDPI
/// mirror display is enabled, rebuilt, disabled, or torn down on quit.
///
/// macOS always migrates windows from a display that is mirrored/disconnected to the main display
/// (typically the built-in panel). Lux's virtual master and physical mirror roles change during
/// those transitions while the external monitor stays attached, so windows are captured before the
/// transition and moved to the surviving external panel with the Accessibility API. Without
/// Accessibility trust these calls are no-ops and macOS's default behavior applies.
///
/// Accessibility calls wait for other apps, so all work runs on a serial background queue.
enum WindowRelocationController {
    private struct WindowCandidate {
        let pid: pid_t
        let bounds: CGRect
    }

    private static let queue = DispatchQueue(label: "com.phalla.lux.window-relocation", qos: .userInitiated)

    /// `AXUIElement` is an immutable, thread-safe reference.
    struct WindowSnapshot: @unchecked Sendable {
        let element: AXUIElement
        let frame: CGRect
    }

    struct RelocationBatch: Sendable {
        let sourceBounds: CGRect
        let windows: [WindowSnapshot]
    }

    /// Captures the Accessibility window elements currently sitting on `displayID` together with
    /// their frames, so they can be moved after a display configuration change.
    static func captureWindows(on displayID: CGDirectDisplayID) async -> RelocationBatch? {
        await withCheckedContinuation { continuation in
            queue.async { continuation.resume(returning: captureWindowsBlocking(on: displayID)) }
        }
    }

    private static func captureWindowsBlocking(on displayID: CGDirectDisplayID) -> RelocationBatch? {
        guard displayID != 0, AXIsProcessTrusted() else { return nil }

        let sourceBounds = CGDisplayBounds(displayID)
        guard sourceBounds.width > 1, sourceBounds.height > 1 else { return nil }

        let ownPID = ProcessInfo.processInfo.processIdentifier
        let candidates = windowCandidates(on: sourceBounds).filter { $0.pid != ownPID }
        guard !candidates.isEmpty else { return nil }

        var boundsByPID: [pid_t: [CGRect]] = [:]
        for candidate in candidates {
            boundsByPID[candidate.pid, default: []].append(candidate.bounds)
        }

        var snapshots: [WindowSnapshot] = []
        for (pid, windowBounds) in boundsByPID {
            guard let axWindows = axWindows(for: pid) else { continue }
            // Read each frame once. Each read is a round trip to the app.
            var available = axWindows.compactMap { window in
                axFrame(of: window).map { WindowSnapshot(element: window, frame: $0) }
            }
            for targetBounds in windowBounds {
                guard let index = bestMatch(in: available, targetBounds: targetBounds) else { continue }
                let match = available.remove(at: index)
                guard !isFullScreen(match.element) else { continue }
                snapshots.append(WindowSnapshot(element: match.element, frame: targetBounds))
            }
        }
        guard !snapshots.isEmpty else { return nil }
        return RelocationBatch(sourceBounds: sourceBounds, windows: snapshots)
    }

    /// Moves a previously captured batch of windows onto `displayID`, preserving each window's
    /// relative position within the source and destination displays.
    static func relocate(_ batch: RelocationBatch, to displayID: CGDirectDisplayID) async {
        await withCheckedContinuation { continuation in
            queue.async {
                relocateBlocking(batch, to: displayID)
                continuation.resume()
            }
        }
    }

    private static func relocateBlocking(_ batch: RelocationBatch, to displayID: CGDirectDisplayID) {
        guard displayID != 0,
              AXIsProcessTrusted(),
              !batch.windows.isEmpty else {
            return
        }
        let destinationBounds = CGDisplayBounds(displayID)
        guard destinationBounds.width > 1, destinationBounds.height > 1,
              CGDisplayIsActive(displayID) != 0 else {
            return
        }

        for snapshot in batch.windows {
            var destinationOrigin = mappedOrigin(
                for: snapshot.frame,
                source: batch.sourceBounds,
                destination: destinationBounds
            )
            guard let positionValue = AXValueCreate(.cgPoint, &destinationOrigin) else { continue }
            _ = AXUIElementSetAttributeValue(
                snapshot.element,
                kAXPositionAttribute as CFString,
                positionValue
            )
        }
    }

    /// Convenience helper for moving windows currently on `sourceDisplayID` to `destinationDisplayID`.
    static func relocateWindows(
        from sourceDisplayID: CGDirectDisplayID,
        to destinationDisplayID: CGDirectDisplayID
    ) async {
        guard sourceDisplayID != destinationDisplayID,
              let batch = await captureWindows(on: sourceDisplayID) else {
            return
        }
        await relocate(batch, to: destinationDisplayID)
    }

    private static func axWindows(for pid: pid_t) -> [AXUIElement]? {
        let appElement = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(appElement, 0.25)
        for attempt in 0..<2 {
            var windowsValue: CFTypeRef?
            if AXUIElementCopyAttributeValue(
                appElement,
                kAXWindowsAttribute as CFString,
                &windowsValue
            ) == .success,
                let windowsValue,
                let axWindows = windowsValue as? [AXUIElement] {
                return axWindows
            }
            if attempt == 0 {
                Thread.sleep(forTimeInterval: 0.1)
            }
        }
        return nil
    }

    private static func windowCandidates(on sourceBounds: CGRect) -> [WindowCandidate] {
        let options: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
        guard let rawWindows = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] else {
            return []
        }

        var candidates: [WindowCandidate] = []
        candidates.reserveCapacity(rawWindows.count)

        for info in rawWindows {
            // Normal application windows are layer 0; skip menu bar extras, Dock, panels, etc.
            guard let layer = info[kCGWindowLayer as String] as? Int, layer == 0,
                  let pid = info[kCGWindowOwnerPID as String] as? pid_t,
                  let boundsDict = info[kCGWindowBounds as String] as? NSDictionary,
                  let x = (boundsDict["X"] as? NSNumber)?.doubleValue,
                  let y = (boundsDict["Y"] as? NSNumber)?.doubleValue,
                  let width = (boundsDict["Width"] as? NSNumber)?.doubleValue,
                  let height = (boundsDict["Height"] as? NSNumber)?.doubleValue else {
                continue
            }

            let bounds = CGRect(x: x, y: y, width: width, height: height)
            guard bounds.width > 1, bounds.height > 1 else {
                continue
            }

            let center = CGPoint(x: bounds.midX, y: bounds.midY)
            let intersection = bounds.intersection(sourceBounds)
            let mostlyOnSource = !intersection.isNull
                && intersection.width * intersection.height >= bounds.width * bounds.height * 0.5
            guard sourceBounds.contains(center) || mostlyOnSource else { continue }

            candidates.append(WindowCandidate(pid: pid, bounds: bounds))
        }
        return candidates
    }

    private static func bestMatch(in windows: [WindowSnapshot], targetBounds: CGRect) -> Int? {
        func score(_ frame: CGRect) -> CGFloat {
            abs(frame.minX - targetBounds.minX)
                + abs(frame.minY - targetBounds.minY)
                + abs(frame.width - targetBounds.width)
                + abs(frame.height - targetBounds.height)
        }
        guard let best = windows.indices.min(by: { score(windows[$0].frame) < score(windows[$1].frame) }) else {
            return nil
        }
        // Accessibility and WindowServer frames may differ slightly (e.g. shadows/title bars).
        return score(windows[best].frame) <= 32 ? best : nil
    }

    private static func axFrame(of window: AXUIElement) -> CGRect? {
        var positionRef: CFTypeRef?
        var sizeRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(window, kAXPositionAttribute as CFString, &positionRef) == .success,
              AXUIElementCopyAttributeValue(window, kAXSizeAttribute as CFString, &sizeRef) == .success,
              let positionRef,
              let sizeRef,
              CFGetTypeID(positionRef) == AXValueGetTypeID(),
              CFGetTypeID(sizeRef) == AXValueGetTypeID() else {
            return nil
        }

        let positionValue = unsafeDowncast(positionRef as AnyObject, to: AXValue.self)
        let sizeValue = unsafeDowncast(sizeRef as AnyObject, to: AXValue.self)
        var origin = CGPoint.zero
        var size = CGSize.zero
        guard AXValueGetValue(positionValue, .cgPoint, &origin),
              AXValueGetValue(sizeValue, .cgSize, &size) else {
            return nil
        }
        return CGRect(origin: origin, size: size)
    }

    private static func isFullScreen(_ window: AXUIElement) -> Bool {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(window, "AXFullScreen" as CFString, &value) == .success,
              let value else {
            return false
        }
        return (value as? Bool) ?? false
    }

    private static func mappedOrigin(
        for windowBounds: CGRect,
        source: CGRect,
        destination: CGRect
    ) -> CGPoint {
        let relativeCenterX = (windowBounds.midX - source.minX) / source.width
        let relativeCenterY = (windowBounds.midY - source.minY) / source.height

        let desiredX = destination.minX + relativeCenterX * destination.width - windowBounds.width * 0.5
        let desiredY = destination.minY + relativeCenterY * destination.height - windowBounds.height * 0.5

        let maxX = max(destination.minX, destination.maxX - windowBounds.width)
        let maxY = max(destination.minY, destination.maxY - windowBounds.height)
        let clampedX = min(max(desiredX, destination.minX), maxX)
        let clampedY = min(max(desiredY, destination.minY), maxY)
        return CGPoint(x: clampedX.rounded(), y: clampedY.rounded())
    }
}
