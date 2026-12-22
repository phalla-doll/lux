import CoreGraphics
import Foundation
import LuxCore

/// Owns active `CGVirtualDisplay` instances inside `LuxHiDPIHelper` and handles mirror setup,
/// in-place mode switching, un-mirroring, and clean teardown. Sessions of unplugged monitors are
/// parked and rebuilt when the same monitor reconnects.
@MainActor
final class VirtualHiDPISessionManager {
    nonisolated(unsafe) private static let modeCopyOptions: CFDictionary = [
        kCGDisplayShowDuplicateLowResolutionModes: kCFBooleanTrue as Any
    ] as CFDictionary

    private struct VirtualMirrorSession {
        let physicalID: CGDirectDisplayID
        let serial: UInt32
        let handle: VirtualDisplayBridge.Handle
        let presets: [HiDPIResolutionOption]
        var activeOption: HiDPIResolutionOption
        let persistenceKey: String
        let displayName: String
    }

    private var sessionsByPhysical: [CGDirectDisplayID: VirtualMirrorSession] = [:]
    private var physicalByVirtual: [CGDirectDisplayID: CGDirectDisplayID] = [:]
    private var retiredVirtualDisplayIDs: Set<CGDirectDisplayID> = []
    private var virtualOperationsInFlight: Set<CGDirectDisplayID> = []
    private var nextVirtualSerial: UInt32 = 1
    private var parkedSessions = VirtualHiDPIParkedSessions()
    /// Displays that CoreGraphics reported as added or removed since the last reconcile.
    private var recentlyAddedIDs: Set<CGDirectDisplayID> = []
    private var recentlyRemovedIDs: Set<CGDirectDisplayID> = []

    /// Invoked whenever the set of active or parked sessions changes.
    var onSessionsChanged: (() -> Void)?

    /// `true` while the helper must keep running: a session is active, or a parked session waits
    /// for its monitor to reconnect.
    var hasRetainedSessions: Bool {
        !sessionsByPhysical.isEmpty || !parkedSessions.isEmpty
    }

    func statusSnapshot() -> VirtualHiDPIHelperStatus {
        let online = Set(Self.onlineDisplayIDs())
        retiredVirtualDisplayIDs.formIntersection(online)

        let sessions = sessionsByPhysical.values
            .sorted { $0.physicalID < $1.physicalID }
            .map { session in
                VirtualHiDPISessionInfo(
                    physicalID: session.physicalID,
                    virtualID: session.handle.displayID,
                    presets: session.presets,
                    activeOption: session.activeOption,
                    persistenceKey: session.persistenceKey
                )
            }
        return VirtualHiDPIHelperStatus(
            pid: ProcessInfo.processInfo.processIdentifier,
            protocolVersion: VirtualHiDPIProtocol.version,
            sessions: sessions,
            retiredVirtualDisplayIDs: Array(retiredVirtualDisplayIDs).sorted()
        )
    }

    func enable(
        option: HiDPIResolutionOption,
        presets: [HiDPIResolutionOption],
        for physicalID: CGDirectDisplayID,
        displayName: String,
        persistenceKey: String
    ) async -> Bool {
        guard CGDisplayIsBuiltin(physicalID) == 0 else { return false }
        // After a hotplug, Lux and the helper can both restore the same monitor. The second caller
        // waits, then takes the fast path below.
        guard await waitForOperation(on: physicalID, timeout: 6.0) else { return false }
        virtualOperationsInFlight.insert(physicalID)
        defer { virtualOperationsInFlight.remove(physicalID) }

        // Fast path: if a virtual display is already mirroring this monitor, switch its HiDPI mode in-place.
        if var existing = sessionsByPhysical[physicalID] {
            let virtualID = existing.handle.displayID
            if existing.activeOption.width == option.width,
               existing.activeOption.height == option.height {
                return true
            }
            let rawModes = Self.copyAllCGModes(for: virtualID)
            if let matchingMode = Self.bestMatchingCGMode(
                in: rawModes,
                width: option.width,
                height: option.height,
                isHiDPI: true,
                preferredRefreshRate: option.refreshRate
            ), Self.configureMode(matchingMode, for: virtualID, option: .forSession) {
                existing.activeOption = option
                sessionsByPhysical[physicalID] = existing
                return true
            }
            // Otherwise rebuild cleanly with updated modes.
            let oldVirtualID = virtualID
            teardownSessionSync(for: physicalID, unmirrorFirst: true)
            await waitUntilVirtualDisplaysGone([oldVirtualID], timeout: 2.0)
        }

        let retiringIDs = Array(retiredVirtualDisplayIDs)
        await waitUntilVirtualDisplaysGone(retiringIDs, timeout: 2.0)

        let maxPxW = UInt32(max(option.pixelWidth, presets.map(\.pixelWidth).max() ?? option.pixelWidth))
        let maxPxH = UInt32(max(option.pixelHeight, presets.map(\.pixelHeight).max() ?? option.pixelHeight))
        let physicalSizeMM = CGDisplayScreenSize(physicalID)

        var orderedSpecs: [VirtualDisplayBridge.ModeSpec] = [
            VirtualDisplayBridge.ModeSpec(
                width: UInt32(option.width),
                height: UInt32(option.height),
                refreshRate: option.refreshRate
            )
        ]
        for preset in presets where preset.id != option.id {
            let spec = VirtualDisplayBridge.ModeSpec(
                width: UInt32(preset.width),
                height: UInt32(preset.height),
                refreshRate: preset.refreshRate
            )
            if !orderedSpecs.contains(spec) {
                orderedSpecs.append(spec)
            }
        }

        let serial = nextVirtualSerial
        nextVirtualSerial &+= 1
        if nextVirtualSerial == 0 { nextVirtualSerial = 1 }
        let productID = Self.virtualProductID(pixelWidth: option.pixelWidth, pixelHeight: option.pixelHeight)

        guard let handle = VirtualDisplayBridge.createDisplay(
            name: "\(displayName) HiDPI",
            maxPixelsWide: maxPxW,
            maxPixelsHigh: maxPxH,
            sizeInMillimeters: physicalSizeMM,
            serialNum: serial,
            productID: productID,
            modes: orderedSpecs,
            onTermination: { [weak self] in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    guard self.sessionsByPhysical[physicalID]?.serial == serial else { return }
                    let online = Set(Self.onlineDisplayIDs())
                    if !self.virtualOperationsInFlight.contains(physicalID),
                       !online.contains(physicalID) || self.recentlyRemovedIDs.contains(physicalID) {
                        self.parkSession(for: physicalID, onlineIDs: online)
                    } else {
                        self.teardownSessionSync(for: physicalID, unmirrorFirst: false)
                    }
                }
            }
        ) else {
            return false
        }
        let virtualID = handle.displayID

        sessionsByPhysical[physicalID] = VirtualMirrorSession(
            physicalID: physicalID,
            serial: serial,
            handle: handle,
            presets: presets,
            activeOption: option,
            persistenceKey: persistenceKey,
            displayName: displayName
        )
        physicalByVirtual[virtualID] = physicalID
        onSessionsChanged?()

        guard await waitUntilVirtualDisplayReady(virtualID, option: option, timeout: 2.0) else {
            teardownSessionSync(for: physicalID, unmirrorFirst: false)
            return false
        }

        var applied = false
        for _ in 1...3 {
            if Task.isCancelled { break }
            let virtualModes = Self.copyAllCGModes(for: virtualID)
            let targetMode = Self.bestMatchingCGMode(
                in: virtualModes,
                width: option.width,
                height: option.height,
                isHiDPI: true,
                preferredRefreshRate: option.refreshRate
            )
            var config: CGDisplayConfigRef?
            guard CGBeginDisplayConfiguration(&config) == .success, let config else {
                try? await Task.sleep(nanoseconds: 150_000_000)
                continue
            }
            if let targetMode {
                _ = CGConfigureDisplayWithDisplayMode(config, virtualID, targetMode, nil)
            }
            let mirrorResult = CGConfigureDisplayMirrorOfDisplay(config, physicalID, virtualID)
            if mirrorResult != .success {
                CGCancelDisplayConfiguration(config)
            } else {
                let completeResult = CGCompleteDisplayConfiguration(config, .forSession)
                if completeResult == .success {
                    applied = true
                    break
                }
            }
            if !Self.onlineDisplayIDs().contains(virtualID) { break }
            try? await Task.sleep(nanoseconds: 200_000_000)
        }
        guard applied else {
            teardownSessionSync(for: physicalID, unmirrorFirst: false)
            return false
        }

        parkedSessions.remove(for: .init(displayID: physicalID, persistenceKey: persistenceKey))
        return true
    }

    /// Un-mirrors `physicalID` while leaving the virtual display alive briefly so the GUI app
    /// (which holds Accessibility permission) can relocate windows from the virtual display back
    /// onto `physicalID` before calling `disable(for:)`.
    @discardableResult
    func unmirror(for physicalID: CGDirectDisplayID) async -> Bool {
        guard await waitForOperation(on: physicalID, timeout: 3.0),
              sessionsByPhysical[physicalID] != nil else {
            return false
        }
        var config: CGDisplayConfigRef?
        guard CGBeginDisplayConfiguration(&config) == .success, let config else {
            return false
        }
        guard CGConfigureDisplayMirrorOfDisplay(config, physicalID, kCGNullDirectDisplay) == .success else {
            CGCancelDisplayConfiguration(config)
            return false
        }
        return CGCompleteDisplayConfiguration(config, .forSession) == .success
    }

    @discardableResult
    func disable(for physicalID: CGDirectDisplayID) async -> Bool {
        guard await waitForOperation(on: physicalID, timeout: 3.0) else { return false }
        guard sessionsByPhysical[physicalID] != nil else {
            let removed = parkedSessions.remove(
                for: .init(displayID: physicalID, persistenceKey: Self.persistenceKey(for: physicalID))
            )
            if removed { onSessionsChanged?() }
            return removed
        }
        teardownSessionSync(for: physicalID, unmirrorFirst: true)
        return true
    }

    // MARK: - Unplug and Reconnect

    /// Records hotplug events, so a monitor that reconnects before the next reconcile is detected.
    func noteDisplayChange(_ displayID: CGDirectDisplayID, added: Bool, removed: Bool) {
        if added { recentlyAddedIDs.insert(displayID) }
        if removed { recentlyRemovedIDs.insert(displayID) }
    }

    /// Parks the session of `physicalID` if CoreGraphics reported its removal and it is offline.
    func parkIfUnplugged(_ physicalID: CGDirectDisplayID) {
        guard recentlyRemovedIDs.contains(physicalID),
              sessionsByPhysical[physicalID] != nil,
              !virtualOperationsInFlight.contains(physicalID) else { return }
        let online = Set(Self.onlineDisplayIDs())
        guard !online.isEmpty, !online.contains(physicalID) else { return }
        parkSession(for: physicalID, onlineIDs: online)
    }

    /// Parks sessions of unplugged monitors, then restores sessions of reconnected monitors.
    /// Returns `true` if a restore failed and the caller must try again.
    func reconcile() async -> Bool {
        let online = Set(Self.onlineDisplayIDs())
        pruneDisconnected(onlineIDs: online)
        for physicalID in recentlyRemovedIDs {
            // Unplugged and reconnected between two reconciles: the display ID is online again,
            // but the mirror can be lost or the ID can belong to a different monitor.
            guard let session = sessionsByPhysical[physicalID],
                  !virtualOperationsInFlight.contains(physicalID),
                  CGDisplayMirrorsDisplay(physicalID) != session.handle.displayID
                    || Self.persistenceKey(for: physicalID) != session.persistenceKey else { continue }
            parkSession(for: physicalID, onlineIDs: online)
        }
        recentlyAddedIDs.removeAll()
        recentlyRemovedIDs.removeAll()

        guard !parkedSessions.isEmpty else { return false }
        parkedSessions.updateOnlineDisplays(online)
        let candidates = online.sorted().filter(isRestoreCandidate).map {
            VirtualHiDPIParkedSessions.Candidate(displayID: $0, persistenceKey: Self.persistenceKey(for: $0))
        }
        var needsRetry = false
        for match in parkedSessions.matches(for: candidates) {
            let session = match.session
            let restored = await enable(
                option: session.option,
                presets: session.presets,
                for: match.displayID,
                displayName: session.displayName,
                persistenceKey: session.persistenceKey
            )
            if !restored, parkedSessions.recordFailure(
                for: .init(displayID: match.displayID, persistenceKey: session.persistenceKey)
            ) {
                needsRetry = true
            }
        }
        return needsRetry
    }

    private func isRestoreCandidate(_ displayID: CGDirectDisplayID) -> Bool {
        CGDisplayIsBuiltin(displayID) == 0
            && sessionsByPhysical[displayID] == nil
            && physicalByVirtual[displayID] == nil
            && !retiredVirtualDisplayIDs.contains(displayID)
            && CGDisplayIsInMirrorSet(displayID) == 0
            && CGDisplayRotation(displayID) == 0
    }

    /// Must build the same key as `DisplayManager.displayPersistenceKey(for:)` in Lux.
    private static func persistenceKey(for displayID: CGDirectDisplayID) -> String {
        AutoBrightnessPolicy.displayPersistenceKey(
            vendor: CGDisplayVendorNumber(displayID),
            model: CGDisplayModelNumber(displayID),
            serial: CGDisplaySerialNumber(displayID),
            fallbackID: displayID
        )
    }

    private func parkSession(for physicalID: CGDirectDisplayID, onlineIDs: Set<CGDirectDisplayID>) {
        guard let session = sessionsByPhysical[physicalID] else { return }
        let stayedOnline = onlineIDs
            .subtracting(recentlyAddedIDs)
            .subtracting(recentlyRemovedIDs)
            .subtracting([physicalID])
        parkedSessions.park(
            VirtualHiDPIParkedSession(
                persistenceKey: session.persistenceKey,
                displayName: session.displayName,
                option: session.activeOption,
                presets: session.presets
            ),
            excluding: stayedOnline
        )
        teardownSessionSync(for: physicalID, unmirrorFirst: false)
    }

    @discardableResult
    func pruneDisconnected(onlineIDs: Set<CGDirectDisplayID>) -> Bool {
        retiredVirtualDisplayIDs.formIntersection(onlineIDs)
        // Skip monitors with an enable in progress: that call tears its session down on failure.
        let stalePhysicalIDs = sessionsByPhysical.keys.filter {
            !onlineIDs.contains($0) && !virtualOperationsInFlight.contains($0)
        }
        guard !stalePhysicalIDs.isEmpty else { return false }
        for physicalID in stalePhysicalIDs {
            parkSession(for: physicalID, onlineIDs: onlineIDs)
        }
        return true
    }

    func teardownAllSync() {
        let activePhysicalIDs = Array(sessionsByPhysical.keys)
        for physicalID in activePhysicalIDs {
            teardownSessionSync(for: physicalID, unmirrorFirst: true)
        }
    }

    private func teardownSessionSync(
        for physicalID: CGDirectDisplayID,
        unmirrorFirst: Bool
    ) {
        guard let session = sessionsByPhysical.removeValue(forKey: physicalID) else { return }
        let virtualID = session.handle.displayID
        physicalByVirtual.removeValue(forKey: virtualID)
        retiredVirtualDisplayIDs.insert(virtualID)

        if unmirrorFirst, CGDisplayMirrorsDisplay(physicalID) == virtualID {
            var config: CGDisplayConfigRef?
            if CGBeginDisplayConfiguration(&config) == .success, let config {
                _ = CGConfigureDisplayMirrorOfDisplay(config, physicalID, kCGNullDirectDisplay)
                _ = CGCompleteDisplayConfiguration(config, .forSession)
            }
        }
        session.handle.invalidate()
        onSessionsChanged?()
    }

    private func waitForOperation(on physicalID: CGDirectDisplayID, timeout: TimeInterval) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while virtualOperationsInFlight.contains(physicalID) {
            guard Date() < deadline, !Task.isCancelled else { return false }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        return true
    }

    private func waitUntilVirtualDisplayReady(
        _ virtualID: CGDirectDisplayID,
        option: HiDPIResolutionOption,
        timeout: TimeInterval
    ) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if Task.isCancelled { return false }
            if Self.onlineDisplayIDs().contains(virtualID),
               CGDisplayCopyDisplayMode(virtualID) != nil {
                let modes = Self.copyAllCGModes(for: virtualID)
                if Self.bestMatchingCGMode(
                    in: modes,
                    width: option.width,
                    height: option.height,
                    isHiDPI: true,
                    preferredRefreshRate: option.refreshRate
                ) != nil {
                    return true
                }
            }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        return false
    }

    private func waitUntilVirtualDisplaysGone(
        _ displayIDs: [CGDirectDisplayID],
        timeout: TimeInterval
    ) async {
        guard !displayIDs.isEmpty else { return }
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            let online = Set(Self.onlineDisplayIDs())
            retiredVirtualDisplayIDs.formIntersection(online)
            if displayIDs.allSatisfy({ !online.contains($0) }) {
                return
            }
            if Task.isCancelled { return }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        let online = Set(Self.onlineDisplayIDs())
        retiredVirtualDisplayIDs.formIntersection(online)
    }

    nonisolated static func onlineDisplayIDs() -> [CGDirectDisplayID] {
        var count: UInt32 = 0
        guard CGGetOnlineDisplayList(0, nil, &count) == .success, count > 0 else { return [] }
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        guard CGGetOnlineDisplayList(count, &ids, &count) == .success else { return [] }
        return Array(ids.prefix(Int(count)))
    }

    nonisolated private static func virtualProductID(pixelWidth: Int, pixelHeight: Int) -> UInt32 {
        0x4000_0000
            | ((UInt32(truncatingIfNeeded: pixelWidth) & 0xFFFF) << 16)
            | (UInt32(truncatingIfNeeded: pixelHeight) & 0xFFFF)
    }

    nonisolated private static func copyAllCGModes(for displayID: CGDirectDisplayID) -> [CGDisplayMode] {
        (CGDisplayCopyAllDisplayModes(displayID, modeCopyOptions) as? [CGDisplayMode]) ?? []
    }

    nonisolated private static func configureMode(
        _ mode: CGDisplayMode,
        for displayID: CGDirectDisplayID,
        option: CGConfigureOption
    ) -> Bool {
        var config: CGDisplayConfigRef?
        guard CGBeginDisplayConfiguration(&config) == .success, let config else {
            return false
        }
        guard CGConfigureDisplayWithDisplayMode(config, displayID, mode, nil) == .success else {
            CGCancelDisplayConfiguration(config)
            return false
        }
        return CGCompleteDisplayConfiguration(config, option) == .success
    }

    nonisolated private static func bestMatchingCGMode(
        in modes: [CGDisplayMode],
        width: Int,
        height: Int,
        isHiDPI: Bool,
        preferredRefreshRate: Double
    ) -> CGDisplayMode? {
        let candidates = modes.filter { mode in
            guard mode.isUsableForDesktopGUI() else { return false }
            let modeHiDPI = mode.pixelWidth > mode.width && mode.pixelHeight > mode.height
            return mode.width == width && mode.height == height && modeHiDPI == isHiDPI
        }
        guard !candidates.isEmpty else { return nil }
        return candidates.min { lhs, rhs in
            if preferredRefreshRate > 1.0 {
                let d1 = abs(lhs.refreshRate - preferredRefreshRate)
                let d2 = abs(rhs.refreshRate - preferredRefreshRate)
                if abs(d1 - d2) > 0.5 {
                    return d1 < d2
                }
            }
            return lhs.refreshRate > rhs.refreshRate
        }
    }
}
