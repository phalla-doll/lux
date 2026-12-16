import AppKit
import ApplicationServices
import CoreGraphics
import Foundation

enum ActiveMonitorMode: String, CaseIterable, Identifiable {
    case mouse = "Mouse"
    case window = "Window"

    var id: String { rawValue }
}

struct ManagedDisplay: Identifiable, Equatable {
    let id: CGDirectDisplayID
    let name: String
    let isBuiltin: Bool
    let supportsDDC: Bool
    var brightness: Int
    var maxBrightness: Int

    var normalizedBrightness: Double {
        guard maxBrightness > 0 else { return 0 }
        return Double(brightness) / Double(maxBrightness)
    }

    var percentage: Int {
        guard maxBrightness > 0 else { return 0 }
        return Int(round(normalizedBrightness * 100.0))
    }
}

@MainActor
final class DisplayManager: ObservableObject {
    @Published private(set) var displays: [ManagedDisplay] = []
    @Published private(set) var activeDisplayID: CGDirectDisplayID?
    @Published var activeMode: ActiveMonitorMode {
        didSet {
            UserDefaults.standard.set(activeMode.rawValue, forKey: Self.modeDefaultsKey)
            refreshActiveDisplay()
        }
    }

    private static let modeDefaultsKey = "lux.activeMonitorMode"

    private var ddcServices: [CGDirectDisplayID: DDCService] = [:]
    private var reconfigWorkItem: DispatchWorkItem?
    private var workspaceObservers: [NSObjectProtocol] = []
    private let hud = BrightnessHUDController()

    init() {
        let saved = UserDefaults.standard.string(forKey: Self.modeDefaultsKey)
        self.activeMode = saved.flatMap(ActiveMonitorMode.init(rawValue:)) ?? .mouse
        setupObservers()
        refreshDisplays()
    }

    func shutdown() {
        reconfigWorkItem?.cancel()
        CGDisplayRemoveReconfigurationCallback(displayReconfigurationCallback, Unmanaged.passUnretained(self).toOpaque())
        for observer in workspaceObservers {
            NSWorkspace.shared.notificationCenter.removeObserver(observer)
        }
        workspaceObservers.removeAll()
    }

    // MARK: - Discovery & Refresh

    func refreshDisplays() {
        var count: UInt32 = 0
        var ids = [CGDirectDisplayID](repeating: 0, count: 16)
        guard CGGetOnlineDisplayList(16, &ids, &count) == .success else { return }
        let onlineIDs = Array(ids.prefix(Int(count)))

        let services = DDCService.discoverExternalServices(for: onlineIDs)
        self.ddcServices = services

        let existingByID = Dictionary(uniqueKeysWithValues: displays.map { ($0.id, $0) })
        var nextDisplays: [ManagedDisplay] = []

        for id in onlineIDs {
            let isBuiltin = CGDisplayIsBuiltin(id) != 0
            let screenName = NSScreen.screens.first(where: { $0.displayID == id })?.localizedName
            let name = screenName ?? PrivateDisplayBridge.productName(for: id) ?? (isBuiltin ? "Built-in Display" : "External Display")

            if isBuiltin {
                let raw = PrivateDisplayBridge.getBuiltinBrightness(for: id) ?? 0.5
                let pct = Int(round(raw * 100.0))
                nextDisplays.append(ManagedDisplay(
                    id: id,
                    name: name,
                    isBuiltin: true,
                    supportsDDC: false,
                    brightness: pct,
                    maxBrightness: 100
                ))
            } else {
                let hasDDC = services[id] != nil
                let fallbackCur = existingByID[id]?.brightness ?? 50
                let fallbackMax = existingByID[id]?.maxBrightness ?? 100
                nextDisplays.append(ManagedDisplay(
                    id: id,
                    name: name,
                    isBuiltin: false,
                    supportsDDC: hasDDC,
                    brightness: fallbackCur,
                    maxBrightness: fallbackMax
                ))
            }
        }

        self.displays = nextDisplays
        refreshActiveDisplay()

        // Read hardware DDC brightness asynchronously so we never stall the main thread.
        for (id, service) in services {
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                guard let reading = service.readBrightness() else { return }
                Task { @MainActor [weak self] in
                    guard let self, let idx = self.displays.firstIndex(where: { $0.id == id }) else { return }
                    self.displays[idx].brightness = min(reading.current, reading.max)
                    self.displays[idx].maxBrightness = reading.max
                }
            }
        }
    }

    func refreshBuiltinBrightness() {
        for idx in displays.indices where displays[idx].isBuiltin {
            if let raw = PrivateDisplayBridge.getBuiltinBrightness(for: displays[idx].id) {
                displays[idx].brightness = Int(round(raw * 100.0))
            }
        }
    }

    @discardableResult
    func refreshActiveDisplay() -> CGDirectDisplayID? {
        let resolved = resolveActiveDisplayID()
        if activeDisplayID != resolved {
            activeDisplayID = resolved
        }
        return resolved
    }

    // MARK: - Active Monitor Resolution

    func resolveActiveDisplayID() -> CGDirectDisplayID? {
        if displays.count == 1 {
            return displays[0].id
        }
        if activeMode == .window, let winDisplay = focusedWindowDisplayID() {
            return winDisplay
        }
        return mouseDisplayID() ?? CGMainDisplayID()
    }

    private func mouseDisplayID() -> CGDirectDisplayID? {
        let mouse = NSEvent.mouseLocation
        if let screen = NSScreen.screens.first(where: { $0.frame.contains(mouse) }) {
            return screen.displayID
        }
        // Edge fallback: pick screen with smallest distance to mouse
        let closest = NSScreen.screens.min { a, b in
            a.frame.distanceSquared(to: mouse) < b.frame.distanceSquared(to: mouse)
        }
        return closest?.displayID
    }

    private func focusedWindowDisplayID() -> CGDirectDisplayID? {
        let systemWide = AXUIElementCreateSystemWide()
        var appRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(systemWide, kAXFocusedApplicationAttribute as CFString, &appRef) == .success,
              let appElement = appRef else {
            return nil
        }

        var winRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(appElement as! AXUIElement, kAXFocusedWindowAttribute as CFString, &winRef) == .success,
              let winElement = winRef else {
            return nil
        }

        var posRef: CFTypeRef?
        var sizeRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(winElement as! AXUIElement, kAXPositionAttribute as CFString, &posRef) == .success,
              AXUIElementCopyAttributeValue(winElement as! AXUIElement, kAXSizeAttribute as CFString, &sizeRef) == .success,
              let posVal = posRef,
              let sizeVal = sizeRef else {
            return nil
        }

        var origin = CGPoint.zero
        var size = CGSize.zero
        guard AXValueGetValue(posVal as! AXValue, .cgPoint, &origin),
              AXValueGetValue(sizeVal as! AXValue, .cgSize, &size),
              size.width > 0, size.height > 0 else {
            return nil
        }

        // Convert Quartz top-left coordinates to Cocoa bottom-left screen coordinates.
        let primaryHeight = CGDisplayBounds(CGMainDisplayID()).height
        let centerX = origin.x + size.width * 0.5
        let centerY = primaryHeight - (origin.y + size.height * 0.5)
        let center = NSPoint(x: centerX, y: centerY)

        if let screen = NSScreen.screens.first(where: { $0.frame.contains(center) }) {
            return screen.displayID
        }
        return nil
    }

    // MARK: - Brightness Control

    /// Handles a native brightness key press. Returns `true` if Lux handled and consumed the event
    /// (active monitor is a DDC-capable external monitor), or `false` to pass through to macOS (built-in display).
    func handleBrightnessKey(direction: Int, fine: Bool) -> Bool {
        guard let targetID = refreshActiveDisplay(),
              let idx = displays.firstIndex(where: { $0.id == targetID }) else {
            return false
        }

        let target = displays[idx]

        // Let macOS handle the built-in Retina display natively (native OSD, XDR curve, auto-brightness).
        if target.isBuiltin {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
                self?.refreshBuiltinBrightness()
            }
            return false
        }

        guard target.supportsDDC, let service = ddcServices[target.id] else {
            return false
        }

        let normalStep = max(1, Int(round(Double(target.maxBrightness) / 16.0)))
        let fineStep = max(1, Int(round(Double(target.maxBrightness) / 50.0)))
        let delta = (fine ? fineStep : normalStep) * direction
        let nextValue = max(0, min(target.maxBrightness, target.brightness + delta))

        displays[idx].brightness = nextValue
        service.setBrightnessCoalesced(nextValue)

        let screen = NSScreen.screens.first(where: { $0.displayID == target.id })
        hud.show(
            displayName: target.name,
            normalizedValue: displays[idx].normalizedBrightness,
            percentage: displays[idx].percentage,
            on: screen
        )
        return true
    }

    /// Sets brightness from the menu bar slider (supports both built-in and external DDC monitors).
    func setBrightness(_ value: Int, for displayID: CGDirectDisplayID) {
        guard let idx = displays.firstIndex(where: { $0.id == displayID }) else { return }
        let clamped = max(0, min(displays[idx].maxBrightness, value))
        displays[idx].brightness = clamped

        if displays[idx].isBuiltin {
            let normalized = Float(clamped) / Float(max(1, displays[idx].maxBrightness))
            PrivateDisplayBridge.setBuiltinBrightness(for: displayID, value: normalized)
        } else if let service = ddcServices[displayID] {
            service.setBrightnessCoalesced(clamped)
        }
    }

    // MARK: - System Observers

    private func setupObservers() {
        CGDisplayRegisterReconfigurationCallback(
            displayReconfigurationCallback,
            Unmanaged.passUnretained(self).toOpaque()
        )

        let nc = NSWorkspace.shared.notificationCenter
        let wakeNames: [NSNotification.Name] = [
            NSWorkspace.didWakeNotification,
            NSWorkspace.screensDidWakeNotification
        ]
        for name in wakeNames {
            let token = nc.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.scheduleDelayedRefresh(delay: 1.5)
                }
            }
            workspaceObservers.append(token)
        }
    }

    fileprivate func scheduleDelayedRefresh(delay: TimeInterval = 1.2) {
        reconfigWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            Task { @MainActor [weak self] in
                self?.refreshDisplays()
            }
        }
        reconfigWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }
}

private func displayReconfigurationCallback(
    _ display: CGDirectDisplayID,
    _ flags: CGDisplayChangeSummaryFlags,
    _ userInfo: UnsafeMutableRawPointer?
) {
    guard !flags.contains(.beginConfigurationFlag), let userInfo else { return }
    let manager = Unmanaged<DisplayManager>.fromOpaque(userInfo).takeUnretainedValue()
    Task { @MainActor in
        manager.scheduleDelayedRefresh(delay: 1.2)
    }
}

extension NSScreen {
    var displayID: CGDirectDisplayID {
        (deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value ?? 0
    }
}

private extension NSRect {
    func distanceSquared(to point: NSPoint) -> CGFloat {
        let dx = max(minX - point.x, 0, point.x - maxX)
        let dy = max(minY - point.y, 0, point.y - maxY)
        return dx * dx + dy * dy
    }
}
