import CoreGraphics
import Foundation
import LuxCore

struct HiDPIProbeResult: Sendable {
    let state: HiDPIState
    let nativeWidth: Int
    let nativeHeight: Int
}

/// Manages native CoreGraphics HiDPI switching and safe `CGVirtualDisplay` mirroring fallback
/// for supported external monitors, keeping unsupported monitors explicitly disabled.
@MainActor
final class HiDPIController {
    private static let savedResolutionsDefaultsKey = "lux.hidpi.savedResolutions"
    private static let lastLoDPIDefaultsKey = "lux.hidpi.lastLoDPI"
    private static let virtualEnabledDefaultsKey = "lux.hidpi.virtualEnabled"
    nonisolated private static let nativeFlagMask: UInt32 = 0x0200_0000
    nonisolated private static let defaultFlagMask: UInt32 = 0x0000_0004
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
    }

    private var sessionsByPhysical: [CGDirectDisplayID: VirtualMirrorSession] = [:]
    private var physicalByVirtual: [CGDirectDisplayID: CGDirectDisplayID] = [:]
    private var retiredVirtualDisplayIDs: Set<CGDirectDisplayID> = []
    private var virtualOperationsInFlight: Set<CGDirectDisplayID> = []
    private var inspectionCache: [CGDirectDisplayID: HiDPIState] = [:]
    private var nativePanelSizes: [CGDirectDisplayID: (width: Int, height: Int)] = [:]
    private var inspectionGeneration: UInt64 = 0
    private var nextVirtualSerial: UInt32 = 1

    /// Invoked if macOS unexpectedly terminates an active Lux virtual display.
    var onVirtualDisplayTerminated: (() -> Void)?

    // MARK: - Virtual Display Mapping Helpers

    func isOwnedVirtualDisplay(_ displayID: CGDirectDisplayID) -> Bool {
        physicalByVirtual[displayID] != nil || retiredVirtualDisplayIDs.contains(displayID)
    }

    /// Maps a Lux-owned virtual mirror display ID back to its underlying physical `CGDirectDisplayID`.
    func physicalDisplayID(for displayID: CGDirectDisplayID) -> CGDirectDisplayID {
        physicalByVirtual[displayID] ?? displayID
    }

    /// Returns the `CGDirectDisplayID` represented in `NSScreen.screens` for `physicalID`
    /// (the mirror master virtual display ID while Virtual HiDPI is active, else `physicalID`).
    func screenDisplayID(for physicalID: CGDirectDisplayID) -> CGDirectDisplayID {
        sessionsByPhysical[physicalID]?.handle.displayID ?? physicalID
    }

    func hasActiveVirtualMirror(for physicalID: CGDirectDisplayID) -> Bool {
        sessionsByPhysical[physicalID] != nil
    }

    // MARK: - Inspection

    func invalidateAllInspections() {
        inspectionCache.removeAll(keepingCapacity: true)
        nativePanelSizes.removeAll(keepingCapacity: true)
        inspectionGeneration &+= 1
    }

    func invalidateInspectionCache(for displayID: CGDirectDisplayID) {
        inspectionCache.removeValue(forKey: displayID)
        nativePanelSizes.removeValue(forKey: displayID)
        inspectionGeneration &+= 1
    }

    func currentInspectionGeneration() -> UInt64 {
        inspectionGeneration
    }

    /// Seeds a background-probed result only if no configuration change invalidated it in flight.
    func seedProbeIfCurrent(
        _ probe: HiDPIProbeResult,
        for displayID: CGDirectDisplayID,
        generation: UInt64
    ) -> HiDPIState? {
        guard generation == inspectionGeneration else { return nil }
        inspectionCache[displayID] = probe.state
        if probe.nativeWidth > 0, probe.nativeHeight > 0 {
            nativePanelSizes[displayID] = (probe.nativeWidth, probe.nativeHeight)
        }
        return probe.state
    }

    /// Inspects a physical display's CoreGraphics modes and returns its current `HiDPIState`.
    /// Results are cached until a mode/configuration change or display reconfiguration invalidates them.
    func inspect(displayID: CGDirectDisplayID, isBuiltin: Bool) -> HiDPIState {
        if let cached = inspectionCache[displayID] {
            return cached
        }
        let probe = computeInspection(displayID: displayID, isBuiltin: isBuiltin)
        inspectionCache[displayID] = probe.state
        if probe.nativeWidth > 0, probe.nativeHeight > 0 {
            nativePanelSizes[displayID] = (probe.nativeWidth, probe.nativeHeight)
        }
        return probe.state
    }

    private func computeInspection(displayID: CGDirectDisplayID, isBuiltin: Bool) -> HiDPIProbeResult {
        if let session = sessionsByPhysical[displayID] {
            let activeMode = CGDisplayCopyDisplayMode(session.handle.displayID)
            let w = activeMode?.width ?? session.activeOption.width
            let h = activeMode?.height ?? session.activeOption.height
            let pxW = activeMode?.pixelWidth ?? session.activeOption.pixelWidth
            let pxH = activeMode?.pixelHeight ?? session.activeOption.pixelHeight
            let hz = activeMode.map(\.refreshRate) ?? session.activeOption.refreshRate
            let state = HiDPIState(
                capability: .virtualFallback(session.presets),
                isEnabled: true,
                activeWidth: w,
                activeHeight: h,
                activePixelWidth: pxW,
                activePixelHeight: pxH,
                activeRefreshRate: hz
            )
            return HiDPIProbeResult(state: state, nativeWidth: 0, nativeHeight: 0)
        }

        return Self.probeInspection(displayID: displayID, isBuiltin: isBuiltin)
    }

    /// Pure CoreGraphics mode probe; safe to run off the main actor during display refresh.
    nonisolated static func probeInspection(
        displayID: CGDirectDisplayID,
        isBuiltin: Bool
    ) -> HiDPIProbeResult {
        // Treat the CoreGraphics flag as authoritative so a mispassed hint can never classify
        // a built-in Retina display as an external one.
        let effectiveIsBuiltin = isBuiltin || CGDisplayIsBuiltin(displayID) != 0
        let interval = LuxSignpost.signposter.beginInterval("HiDPIProbe")
        defer { LuxSignpost.signposter.endInterval("HiDPIProbe", interval) }

        let currentMode = CGDisplayCopyDisplayMode(displayID)
        let activeW = currentMode?.width ?? Int(CGDisplayPixelsWide(displayID))
        let activeH = currentMode?.height ?? Int(CGDisplayPixelsHigh(displayID))
        let activePxW = currentMode?.pixelWidth ?? activeW
        let activePxH = currentMode?.pixelHeight ?? activeH
        let rawHz = currentMode?.refreshRate ?? 60.0
        let activeHz = rawHz > 1.0 ? rawHz : 60.0

        if effectiveIsBuiltin {
            let state = HiDPIState(
                capability: .unsupported(.builtinDisplay),
                isEnabled: activePxW > activeW,
                activeWidth: activeW,
                activeHeight: activeH,
                activePixelWidth: activePxW,
                activePixelHeight: activePxH,
                activeRefreshRate: activeHz
            )
            return HiDPIProbeResult(state: state, nativeWidth: activePxW, nativeHeight: activePxH)
        }

        if CGDisplayIsInMirrorSet(displayID) != 0 {
            let state = HiDPIState(
                capability: .unsupported(.externallyMirrored),
                isEnabled: false,
                activeWidth: activeW,
                activeHeight: activeH,
                activePixelWidth: activePxW,
                activePixelHeight: activePxH,
                activeRefreshRate: activeHz
            )
            return HiDPIProbeResult(state: state, nativeWidth: activePxW, nativeHeight: activePxH)
        }

        let rotation = CGDisplayRotation(displayID)
        let rawModes = Self.copyAllCGModes(for: displayID)
        let descriptors = rawModes.map(Self.descriptor(from:))
        let nativeSize = HiDPIPolicy.nativePanelSize(
            from: descriptors,
            fallbackWidth: activePxW,
            fallbackHeight: activePxH
        )

        let capability = HiDPIPolicy.evaluateCapability(
            isBuiltin: false,
            isExternallyMirrored: false,
            rotationDegrees: rotation,
            nativeWidth: nativeSize.width,
            nativeHeight: nativeSize.height,
            preferredRefreshRate: activeHz,
            modes: descriptors,
            virtualDisplayAPIAvailable: VirtualDisplayBridge.isAvailable
        )

        let isEnabled: Bool
        switch capability {
        case .native:
            isEnabled = activePxW > activeW && activePxH > activeH
        case .virtualFallback, .unsupported:
            isEnabled = false
        }

        let state = HiDPIState(
            capability: capability,
            isEnabled: isEnabled,
            activeWidth: activeW,
            activeHeight: activeH,
            activePixelWidth: activePxW,
            activePixelHeight: activePxH,
            activeRefreshRate: activeHz
        )
        return HiDPIProbeResult(state: state, nativeWidth: nativeSize.width, nativeHeight: nativeSize.height)
    }

    private func nativePanelSize(
        for displayID: CGDirectDisplayID,
        fallbackWidth: Int,
        fallbackHeight: Int
    ) -> (width: Int, height: Int) {
        if let cached = nativePanelSizes[displayID] {
            return cached
        }
        let rawModes = Self.copyAllCGModes(for: displayID)
        let descriptors = rawModes.map(Self.descriptor(from:))
        let size = HiDPIPolicy.nativePanelSize(
            from: descriptors,
            fallbackWidth: fallbackWidth,
            fallbackHeight: fallbackHeight
        )
        nativePanelSizes[displayID] = size
        return size
    }

    // MARK: - Actions

    /// Toggles HiDPI on or off for a supported display. Returns `true` if a display configuration change was applied.
    @discardableResult
    func toggleHiDPI(
        for displayID: CGDirectDisplayID,
        currentState: HiDPIState,
        displayName: String,
        persistenceKey: String
    ) async -> Bool {
        guard !Self.isBuiltinDisplay(displayID) else { return false }
        switch currentState.capability {
        case .unsupported:
            return false
        case .native(let options):
            if currentState.isEnabled {
                saveResolution(
                    HiDPISavedResolution(width: currentState.activeWidth, height: currentState.activeHeight),
                    for: persistenceKey
                )
                return disableNativeHiDPI(
                    for: displayID,
                    currentState: currentState,
                    preferredLoDPI: lastLoDPI(for: persistenceKey)
                )
            } else {
                let target = HiDPIPolicy.preferredNativeHiDPITarget(
                    currentWidth: currentState.activeWidth,
                    currentHeight: currentState.activeHeight,
                    savedHiDPI: savedResolution(for: persistenceKey),
                    availableHiDPIOptions: options
                )
                guard let target else { return false }
                recordLastLoDPI(from: currentState, for: persistenceKey)
                return applyNativeOption(target, for: displayID, persistenceKey: persistenceKey)
            }
        case .virtualFallback(let presets):
            if currentState.isEnabled {
                setVirtualEnabledPreference(false, for: persistenceKey)
                return disableVirtualHiDPI(for: displayID)
            } else {
                let nativeSize = nativePanelSize(
                    for: displayID,
                    fallbackWidth: currentState.activePixelWidth,
                    fallbackHeight: currentState.activePixelHeight
                )
                let target = HiDPIPolicy.defaultVirtualPreset(
                    nativeWidth: nativeSize.width,
                    saved: savedResolution(for: persistenceKey),
                    presets: presets,
                    currentWidth: currentState.activeWidth,
                    currentHeight: currentState.activeHeight
                )
                guard let target else { return false }
                recordLastLoDPI(from: currentState, for: persistenceKey)
                return await enableVirtualHiDPI(
                    target,
                    presets: presets,
                    for: displayID,
                    displayName: displayName,
                    persistenceKey: persistenceKey
                )
            }
        }
    }

    /// Applies a specific HiDPI resolution option (native or virtual) for a supported display.
    @discardableResult
    func selectResolution(
        _ option: HiDPIResolutionOption,
        for displayID: CGDirectDisplayID,
        currentState: HiDPIState,
        displayName: String,
        persistenceKey: String
    ) async -> Bool {
        guard !Self.isBuiltinDisplay(displayID) else { return false }
        switch currentState.capability {
        case .unsupported:
            return false
        case .native:
            guard !option.isVirtual else { return false }
            if !currentState.isEnabled {
                recordLastLoDPI(from: currentState, for: persistenceKey)
            }
            return applyNativeOption(option, for: displayID, persistenceKey: persistenceKey)
        case .virtualFallback(let presets):
            guard option.isVirtual else { return false }
            if !currentState.isEnabled {
                recordLastLoDPI(from: currentState, for: persistenceKey)
            }
            return await enableVirtualHiDPI(
                option,
                presets: presets,
                for: displayID,
                displayName: displayName,
                persistenceKey: persistenceKey
            )
        }
    }

    /// Whether a display should have Virtual HiDPI restored on launch/hotplug.
    func shouldRestoreVirtualHiDPI(
        for displayID: CGDirectDisplayID,
        state: HiDPIState,
        persistenceKey: String
    ) -> Bool {
        guard case .virtualFallback = state.capability,
              !Self.isBuiltinDisplay(displayID),
              !state.isEnabled,
              sessionsByPhysical[displayID] == nil,
              !virtualOperationsInFlight.contains(displayID),
              virtualEnabledPreference(for: persistenceKey) else {
            return false
        }
        return true
    }

    /// Restores Virtual HiDPI on launch/hotplug only for sub-4K monitors where the user previously enabled it.
    @discardableResult
    func restoreVirtualHiDPIIfNeeded(
        for displayID: CGDirectDisplayID,
        state: HiDPIState,
        displayName: String,
        persistenceKey: String
    ) async -> Bool {
        guard case .virtualFallback(let presets) = state.capability,
              !Self.isBuiltinDisplay(displayID),
              !state.isEnabled,
              virtualEnabledPreference(for: persistenceKey) else {
            return false
        }
        let nativeSize = nativePanelSize(
            for: displayID,
            fallbackWidth: max(state.activePixelWidth, state.activeWidth),
            fallbackHeight: max(state.activePixelHeight, state.activeHeight)
        )
        let target = HiDPIPolicy.defaultVirtualPreset(
            nativeWidth: nativeSize.width,
            saved: savedResolution(for: persistenceKey),
            presets: presets,
            currentWidth: state.activeWidth,
            currentHeight: state.activeHeight
        )
        guard let target else { return false }
        return await enableVirtualHiDPI(
            target,
            presets: presets,
            for: displayID,
            displayName: displayName,
            persistenceKey: persistenceKey
        )
    }

    // MARK: - Cleanup

    /// Tears down virtual mirrors for any physical displays that were unplugged.
    func pruneDisconnected(onlineIDs: Set<CGDirectDisplayID>) {
        retiredVirtualDisplayIDs.formIntersection(onlineIDs)
        let stalePhysicalIDs = sessionsByPhysical.keys.filter { !onlineIDs.contains($0) }
        for physicalID in stalePhysicalIDs {
            teardownSession(for: physicalID, unmirrorFirst: false)
        }
    }

    /// Un-mirrors and tears down all Lux-owned virtual displays cleanly on app exit.
    func teardownAll() {
        let activePhysicalIDs = Array(sessionsByPhysical.keys)
        for physicalID in activePhysicalIDs {
            teardownSession(for: physicalID, unmirrorFirst: true)
        }
    }

    // MARK: - Native CoreGraphics Switching

    private func applyNativeOption(
        _ option: HiDPIResolutionOption,
        for displayID: CGDirectDisplayID,
        persistenceKey: String
    ) -> Bool {
        let rawModes = Self.copyAllCGModes(for: displayID)
        guard let mode = bestMatchingCGMode(
            in: rawModes,
            width: option.width,
            height: option.height,
            isHiDPI: option.isHiDPI,
            preferredRefreshRate: option.refreshRate
        ) else {
            return false
        }
        guard configureMode(mode, for: displayID, option: .permanently) else {
            return false
        }
        if option.isHiDPI {
            saveResolution(HiDPISavedResolution(width: option.width, height: option.height), for: persistenceKey)
        }
        return true
    }

    private func disableNativeHiDPI(
        for displayID: CGDirectDisplayID,
        currentState: HiDPIState,
        preferredLoDPI: HiDPISavedResolution?
    ) -> Bool {
        let rawModes = Self.copyAllCGModes(for: displayID)
        let descriptors = rawModes.map(Self.descriptor(from:))
        let nativeSize = nativePanelSize(
            for: displayID,
            fallbackWidth: currentState.activePixelWidth,
            fallbackHeight: currentState.activePixelHeight
        )
        guard let target = HiDPIPolicy.preferredNativeLoDPITarget(
            currentWidth: currentState.activeWidth,
            currentHeight: currentState.activeHeight,
            nativeWidth: nativeSize.width,
            nativeHeight: nativeSize.height,
            preferredRefreshRate: currentState.activeRefreshRate,
            modes: descriptors,
            preferredLoDPI: preferredLoDPI
        ) else {
            return false
        }
        guard let mode = bestMatchingCGMode(
            in: rawModes,
            width: target.width,
            height: target.height,
            isHiDPI: false,
            preferredRefreshRate: target.refreshRate
        ) else {
            return false
        }
        return configureMode(mode, for: displayID, option: .permanently)
    }

    private func configureMode(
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
        let success = CGCompleteDisplayConfiguration(config, option) == .success
        if success {
            invalidateAllInspections()
        }
        return success
    }

    // MARK: - Virtual Display Mirroring

    private func enableVirtualHiDPI(
        _ option: HiDPIResolutionOption,
        presets: [HiDPIResolutionOption],
        for physicalID: CGDirectDisplayID,
        displayName: String,
        persistenceKey: String
    ) async -> Bool {
        guard !virtualOperationsInFlight.contains(physicalID) else { return false }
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
            if let matchingMode = bestMatchingCGMode(
                in: rawModes,
                width: option.width,
                height: option.height,
                isHiDPI: true,
                preferredRefreshRate: option.refreshRate
            ), configureMode(matchingMode, for: virtualID, option: .forSession) {
                existing.activeOption = option
                sessionsByPhysical[physicalID] = existing
                saveResolution(HiDPISavedResolution(width: option.width, height: option.height), for: persistenceKey)
                setVirtualEnabledPreference(true, for: persistenceKey)
                return true
            }
            // Otherwise rebuild cleanly with updated modes.
            let oldVirtualID = virtualID
            teardownSession(for: physicalID, unmirrorFirst: true)
            await waitUntilVirtualDisplaysGone([oldVirtualID], timeout: 2.0)
        }

        let retiringIDs = Array(retiredVirtualDisplayIDs)
        await waitUntilVirtualDisplaysGone(retiringIDs, timeout: 2.0)

        let maxPxW = UInt32(max(option.pixelWidth, presets.map(\.pixelWidth).max() ?? option.pixelWidth))
        let maxPxH = UInt32(max(option.pixelHeight, presets.map(\.pixelHeight).max() ?? option.pixelHeight))
        let physicalSizeMM = CGDisplayScreenSize(physicalID)

        // Pass logical point dimensions to CGVirtualDisplayMode so macOS synthesizes usable
        // 2x HiDPI variants up to the descriptor's backing-pixel limit. Put the requested
        // option first, followed by the rest of the presets.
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
                    if self.sessionsByPhysical[physicalID]?.serial == serial {
                        self.teardownSession(for: physicalID, unmirrorFirst: false)
                        self.onVirtualDisplayTerminated?()
                    }
                }
            }
        ) else {
            return false
        }
        let virtualID = handle.displayID

        // Register ownership before committing mirror so reconfiguration callbacks ignore the virtual ID.
        sessionsByPhysical[physicalID] = VirtualMirrorSession(
            physicalID: physicalID,
            serial: serial,
            handle: handle,
            presets: presets,
            activeOption: option,
            persistenceKey: persistenceKey
        )
        physicalByVirtual[virtualID] = physicalID

        // The WindowServer registers the virtual display asynchronously and delivers modes
        // through the app event loop; configuring it before it is ready fails with 1001.
        guard await waitUntilVirtualDisplayReady(virtualID, option: option, timeout: 2.0) else {
            teardownSession(for: physicalID, unmirrorFirst: false)
            return false
        }

        var applied = false
        for attempt in 1...3 {
            if Task.isCancelled { break }
            let virtualModes = Self.copyAllCGModes(for: virtualID)
            let targetMode = bestMatchingCGMode(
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
            teardownSession(for: physicalID, unmirrorFirst: false)
            return false
        }

        invalidateInspectionCache(for: physicalID)
        saveResolution(HiDPISavedResolution(width: option.width, height: option.height), for: persistenceKey)
        setVirtualEnabledPreference(true, for: persistenceKey)
        return true
    }

    @discardableResult
    private func disableVirtualHiDPI(for physicalID: CGDirectDisplayID) -> Bool {
        guard sessionsByPhysical[physicalID] != nil else { return false }
        teardownSession(for: physicalID, unmirrorFirst: true)
        return true
    }

    private func teardownSession(for physicalID: CGDirectDisplayID, unmirrorFirst: Bool) {
        guard let session = sessionsByPhysical.removeValue(forKey: physicalID) else { return }
        let virtualID = session.handle.displayID
        physicalByVirtual.removeValue(forKey: virtualID)
        retiredVirtualDisplayIDs.insert(virtualID)
        invalidateInspectionCache(for: physicalID)

        if unmirrorFirst {
            var config: CGDisplayConfigRef?
            if CGBeginDisplayConfiguration(&config) == .success, let config {
                _ = CGConfigureDisplayMirrorOfDisplay(config, physicalID, kCGNullDirectDisplay)
                _ = CGCompleteDisplayConfiguration(config, .forSession)
            }
        }
        session.handle.invalidate()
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
                if bestMatchingCGMode(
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

    nonisolated private static func onlineDisplayIDs() -> [CGDirectDisplayID] {
        var count: UInt32 = 0
        guard CGGetOnlineDisplayList(0, nil, &count) == .success, count > 0 else { return [] }
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        guard CGGetOnlineDisplayList(count, &ids, &count) == .success else { return [] }
        return Array(ids.prefix(Int(count)))
    }

    /// Built-in Retina displays are always managed natively by macOS; HiDPI control and
    /// configuration changes are never permitted on them.
    nonisolated static func isBuiltinDisplay(_ displayID: CGDirectDisplayID) -> Bool {
        CGDisplayIsBuiltin(displayID) != 0
    }

    /// Varies the synthetic product ID per resolution because macOS remembers mode
    /// preferences per vendor+product (ignoring serial numbers).
    nonisolated private static func virtualProductID(pixelWidth: Int, pixelHeight: Int) -> UInt32 {
        0x4000_0000
            | ((UInt32(truncatingIfNeeded: pixelWidth) & 0xFFFF) << 16)
            | (UInt32(truncatingIfNeeded: pixelHeight) & 0xFFFF)
    }

    // MARK: - CoreGraphics Mode Utilities

    nonisolated private static func copyAllCGModes(for displayID: CGDirectDisplayID) -> [CGDisplayMode] {
        (CGDisplayCopyAllDisplayModes(displayID, modeCopyOptions) as? [CGDisplayMode]) ?? []
    }

    private func bestMatchingCGMode(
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

    nonisolated private static func descriptor(from mode: CGDisplayMode) -> DisplayModeDescriptor {
        DisplayModeDescriptor(
            width: mode.width,
            height: mode.height,
            pixelWidth: mode.pixelWidth,
            pixelHeight: mode.pixelHeight,
            refreshRate: mode.refreshRate,
            isUsableForDesktopGUI: mode.isUsableForDesktopGUI(),
            isNative: (mode.ioFlags & nativeFlagMask) != 0,
            isDefault: (mode.ioFlags & defaultFlagMask) != 0
        )
    }

    // MARK: - Persistence

    private func savedResolution(for key: String) -> HiDPISavedResolution? {
        guard let dict = UserDefaults.standard.dictionary(forKey: Self.savedResolutionsDefaultsKey) as? [String: [String: Int]],
              let entry = dict[key],
              let w = entry["w"],
              let h = entry["h"],
              w > 0, h > 0 else {
            return nil
        }
        return HiDPISavedResolution(width: w, height: h)
    }

    private func saveResolution(_ resolution: HiDPISavedResolution, for key: String) {
        var dict = UserDefaults.standard.dictionary(forKey: Self.savedResolutionsDefaultsKey) as? [String: [String: Int]] ?? [:]
        dict[key] = ["w": resolution.width, "h": resolution.height]
        UserDefaults.standard.set(dict, forKey: Self.savedResolutionsDefaultsKey)
    }

    /// Remembers the logical resolution a display was at before HiDPI was enabled, so toggling
    /// HiDPI back off restores that resolution instead of matching the HiDPI size.
    private func recordLastLoDPI(from state: HiDPIState, for key: String) {
        guard !state.isEnabled, state.activeWidth > 0, state.activeHeight > 0 else { return }
        var dict = UserDefaults.standard.dictionary(forKey: Self.lastLoDPIDefaultsKey) as? [String: [String: Int]] ?? [:]
        dict[key] = ["w": state.activeWidth, "h": state.activeHeight]
        UserDefaults.standard.set(dict, forKey: Self.lastLoDPIDefaultsKey)
    }

    private func lastLoDPI(for key: String) -> HiDPISavedResolution? {
        guard let dict = UserDefaults.standard.dictionary(forKey: Self.lastLoDPIDefaultsKey) as? [String: [String: Int]],
              let entry = dict[key],
              let w = entry["w"],
              let h = entry["h"],
              w > 0, h > 0 else {
            return nil
        }
        return HiDPISavedResolution(width: w, height: h)
    }

    private func virtualEnabledPreference(for key: String) -> Bool {
        let dict = UserDefaults.standard.dictionary(forKey: Self.virtualEnabledDefaultsKey) as? [String: Bool] ?? [:]
        return dict[key] ?? false
    }

    private func setVirtualEnabledPreference(_ enabled: Bool, for key: String) {
        var dict = UserDefaults.standard.dictionary(forKey: Self.virtualEnabledDefaultsKey) as? [String: Bool] ?? [:]
        dict[key] = enabled
        UserDefaults.standard.set(dict, forKey: Self.virtualEnabledDefaultsKey)
    }
}
