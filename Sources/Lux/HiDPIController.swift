import ApplicationServices
import CoreGraphics
import Foundation
import LuxCore

struct HiDPIProbeResult: Sendable {
    let state: HiDPIState
    let nativeWidth: Int
    let nativeHeight: Int
}

/// Manages native CoreGraphics HiDPI switching and delegates `CGVirtualDisplay` mirroring
/// for supported sub-4K external monitors to the standalone `LuxHiDPIHelper` process so
/// Virtual HiDPI remains active even after the Lux menu bar app quits.
@MainActor
final class HiDPIController {
    private static let savedResolutionsDefaultsKey = "lux.hidpi.savedResolutions"
    private static let lastLoDPIDefaultsKey = "lux.hidpi.lastLoDPI"
    private static let virtualEnabledDefaultsKey = "lux.hidpi.virtualEnabled"
    nonisolated private static let nativeFlagMask: UInt32 = 0x0200_0000
    nonisolated private static let defaultFlagMask: UInt32 = 0x0000_0004

    private let helper: any VirtualHiDPIHelperServing
    private let defaults: UserDefaults
    private let isBuiltinDisplay: (CGDirectDisplayID) -> Bool

    /// Invoked after the map of physical to virtual displays changes.
    var onSessionsChanged: (() -> Void)?

    private var sessionsByPhysical: [CGDirectDisplayID: VirtualHiDPISessionInfo] = [:]
    private var physicalByVirtual: [CGDirectDisplayID: CGDirectDisplayID] = [:]
    private var retiredVirtualDisplayIDs: Set<CGDirectDisplayID> = []
    private var virtualOperationsInFlight: Set<CGDirectDisplayID> = []
    private var inspectionCache: [CGDirectDisplayID: HiDPIState] = [:]
    private var nativePanelSizes: [CGDirectDisplayID: (width: Int, height: Int)] = [:]
    private var inspectionGeneration: UInt64 = 0
    private var sessionGeneration: UInt64 = 0
    private var helperPID: Int32?

    init(
        helper: any VirtualHiDPIHelperServing = VirtualHiDPIHelperClient(),
        defaults: UserDefaults = .standard,
        isBuiltinDisplay: @escaping (CGDirectDisplayID) -> Bool = { CGDisplayIsBuiltin($0) != 0 }
    ) {
        self.helper = helper
        self.defaults = defaults
        self.isBuiltinDisplay = isBuiltinDisplay
    }

    // MARK: - Virtual Display Mapping Helpers

    /// Physical to virtual display IDs of the active sessions.
    var knownSessions: [CGDirectDisplayID: CGDirectDisplayID] {
        sessionsByPhysical.mapValues(\.virtualID)
    }

    func isOwnedVirtualDisplay(_ displayID: CGDirectDisplayID) -> Bool {
        physicalByVirtual[displayID] != nil
            || retiredVirtualDisplayIDs.contains(displayID)
            || VirtualDisplayBridge.isLuxVirtualDisplay(displayID)
    }

    /// Maps a Lux-owned virtual mirror display ID back to its underlying physical `CGDirectDisplayID`.
    func physicalDisplayID(for displayID: CGDirectDisplayID) -> CGDirectDisplayID {
        physicalByVirtual[displayID] ?? displayID
    }

    /// Returns the `CGDirectDisplayID` represented in `NSScreen.screens` for `physicalID`
    /// (the mirror master virtual display ID while Virtual HiDPI is active, else `physicalID`).
    func screenDisplayID(for physicalID: CGDirectDisplayID) -> CGDirectDisplayID {
        sessionsByPhysical[physicalID]?.virtualID ?? physicalID
    }

    func hasActiveVirtualMirror(for physicalID: CGDirectDisplayID) -> Bool {
        sessionsByPhysical[physicalID] != nil
    }

    func isChangingVirtualHiDPI(for physicalID: CGDirectDisplayID) -> Bool {
        virtualOperationsInFlight.contains(physicalID)
    }

    var activeHelperPID: Int32? { helperPID }
    var activeVirtualSessionCount: Int { sessionsByPhysical.count }

    // MARK: - Helper State Sync

    func currentSessionGeneration() -> UInt64 {
        sessionGeneration
    }

    /// Synchronously queries the running helper (without spawning one) for CLI `--check`.
    func syncWithHelperSync() {
        applyHelperQuery(helper.queryStatusBlocking())
    }

    /// Applies the state reported by `LuxHiDPIHelper`. Ignores it if a local enable or disable
    /// operation ran after the query started. Keeps the known sessions if the helper is busy.
    func applyHelperQuery(_ query: HelperQuery, expectedGeneration: UInt64? = nil) {
        if let expectedGeneration, expectedGeneration != sessionGeneration {
            return
        }
        let status: VirtualHiDPIHelperStatus?
        switch query {
        case .unresponsive: return
        case .notRunning: status = nil
        case .running(let current): status = current
        }
        helperPID = status?.pid
        var nextByPhysical: [CGDirectDisplayID: VirtualHiDPISessionInfo] = [:]
        var nextByVirtual: [CGDirectDisplayID: CGDirectDisplayID] = [:]
        if let status {
            for session in status.sessions {
                nextByPhysical[session.physicalID] = session
                nextByVirtual[session.virtualID] = session.physicalID
            }
            retiredVirtualDisplayIDs = Set(status.retiredVirtualDisplayIDs)
        } else {
            retiredVirtualDisplayIDs.removeAll()
        }
        let didChange = nextByPhysical != sessionsByPhysical
        if didChange {
            for id in Set(sessionsByPhysical.keys).union(nextByPhysical.keys) {
                inspectionCache.removeValue(forKey: id)
            }
        }
        sessionsByPhysical = nextByPhysical
        physicalByVirtual = nextByVirtual
        if didChange { onSessionsChanged?() }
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
            let activeMode = CGDisplayCopyDisplayMode(session.virtualID)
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
        let rawModes = DisplaySystem.copyAllModes(for: displayID)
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
        let rawModes = DisplaySystem.copyAllModes(for: displayID)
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
        guard !isBuiltinDisplay(displayID) else { return false }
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
                return await disableVirtualHiDPI(for: displayID)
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
        guard !isBuiltinDisplay(displayID) else { return false }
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
              !isBuiltinDisplay(displayID),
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
              !isBuiltinDisplay(displayID),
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

    /// Notifies the background helper to tear down virtual mirrors for any physical displays
    /// that were unplugged.
    func pruneDisconnected(onlineIDs: Set<CGDirectDisplayID>) {
        retiredVirtualDisplayIDs.formIntersection(onlineIDs)
        let stalePhysicalIDs = sessionsByPhysical.keys.filter { !onlineIDs.contains($0) }
        guard !stalePhysicalIDs.isEmpty else { return }
        for physicalID in stalePhysicalIDs {
            if let removed = sessionsByPhysical.removeValue(forKey: physicalID) {
                physicalByVirtual.removeValue(forKey: removed.virtualID)
            }
            invalidateInspectionCache(for: physicalID)
        }
        onSessionsChanged?()
        sessionGeneration &+= 1
        let expectedGen = sessionGeneration
        let onlineArray = Array(onlineIDs)
        Task { @MainActor [weak self, helper] in
            let query = await helper.pruneDisconnected(onlineIDs: onlineArray)
            self?.applyHelperQuery(query, expectedGeneration: expectedGen)
        }
    }

    // MARK: - Native CoreGraphics Switching

    private func applyNativeOption(
        _ option: HiDPIResolutionOption,
        for displayID: CGDirectDisplayID,
        persistenceKey: String
    ) -> Bool {
        let rawModes = DisplaySystem.copyAllModes(for: displayID)
        guard let mode = DisplaySystem.bestMatchingMode(
            in: rawModes,
            width: option.width,
            height: option.height,
            isHiDPI: option.isHiDPI,
            preferredRefreshRate: option.refreshRate
        ) else {
            return false
        }
        guard applyMode(mode, for: displayID) else {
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
        let rawModes = DisplaySystem.copyAllModes(for: displayID)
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
        guard let mode = DisplaySystem.bestMatchingMode(
            in: rawModes,
            width: target.width,
            height: target.height,
            isHiDPI: false,
            preferredRefreshRate: target.refreshRate
        ) else {
            return false
        }
        return applyMode(mode, for: displayID)
    }

    private func applyMode(_ mode: CGDisplayMode, for displayID: CGDirectDisplayID) -> Bool {
        guard DisplaySystem.configureMode(mode, for: displayID, option: .permanently) else { return false }
        invalidateAllInspections()
        return true
    }

    // MARK: - Virtual Display Mirroring (via `LuxHiDPIHelper`)

    private func enableVirtualHiDPI(
        _ option: HiDPIResolutionOption,
        presets: [HiDPIResolutionOption],
        for physicalID: CGDirectDisplayID,
        displayName: String,
        persistenceKey: String
    ) async -> Bool {
        guard !virtualOperationsInFlight.contains(physicalID) else { return false }
        virtualOperationsInFlight.insert(physicalID)
        sessionGeneration &+= 1
        defer { virtualOperationsInFlight.remove(physicalID) }

        let previousVirtualID = sessionsByPhysical[physicalID]?.virtualID
        let captureSourceID = previousVirtualID ?? physicalID
        let windowsToRestore = await WindowRelocationController.captureWindows(on: captureSourceID)

        let result = await helper.enable(
            physicalID: physicalID,
            displayName: displayName,
            option: option,
            presets: presets,
            persistenceKey: persistenceKey
        )
        sessionGeneration &+= 1
        applyHelperQuery(result.helper)
        invalidateInspectionCache(for: physicalID)

        guard result.success else { return false }

        if let windowsToRestore,
           let newVirtualID = sessionsByPhysical[physicalID]?.virtualID,
           newVirtualID != previousVirtualID {
            // Let WindowServer commit the mirror switch before moving captured windows onto the
            // new virtual master (skipped on in-place mode switches where virtualID is unchanged).
            try? await Task.sleep(nanoseconds: 200_000_000)
            await WindowRelocationController.relocate(windowsToRestore, to: newVirtualID)
            try? await Task.sleep(nanoseconds: 300_000_000)
        }

        saveResolution(HiDPISavedResolution(width: option.width, height: option.height), for: persistenceKey)
        setVirtualEnabledPreference(true, for: persistenceKey)
        return true
    }

    @discardableResult
    private func disableVirtualHiDPI(for physicalID: CGDirectDisplayID) async -> Bool {
        guard let session = sessionsByPhysical[physicalID],
              !virtualOperationsInFlight.contains(physicalID) else {
            return false
        }
        virtualOperationsInFlight.insert(physicalID)
        sessionGeneration &+= 1
        defer { virtualOperationsInFlight.remove(physicalID) }

        let virtualID = session.virtualID
        if AXIsProcessTrusted() {
            // Un-mirror first while the virtual master stays alive so Accessibility window relocation
            // (running inside Lux.app, which holds TCC Accessibility trust) can move windows back onto
            // the physical panel before the helper tears down the virtual display.
            let unmirrored = await helper.unmirror(physicalID: physicalID)
            if unmirrored.success {
                try? await Task.sleep(nanoseconds: 200_000_000)
                await WindowRelocationController.relocateWindows(from: virtualID, to: physicalID)
                try? await Task.sleep(nanoseconds: 300_000_000)
            }
        }

        let result = await helper.disable(physicalID: physicalID)
        sessionGeneration &+= 1
        applyHelperQuery(result.helper)
        invalidateInspectionCache(for: physicalID)
        return result.success || sessionsByPhysical[physicalID] == nil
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
        guard let dict = defaults.dictionary(forKey: Self.savedResolutionsDefaultsKey) as? [String: [String: Int]],
              let entry = dict[key],
              let w = entry["w"],
              let h = entry["h"],
              w > 0, h > 0 else {
            return nil
        }
        return HiDPISavedResolution(width: w, height: h)
    }

    private func saveResolution(_ resolution: HiDPISavedResolution, for key: String) {
        var dict = defaults.dictionary(forKey: Self.savedResolutionsDefaultsKey) as? [String: [String: Int]] ?? [:]
        dict[key] = ["w": resolution.width, "h": resolution.height]
        defaults.set(dict, forKey: Self.savedResolutionsDefaultsKey)
    }

    /// Remembers the logical resolution a display was at before HiDPI was enabled, so toggling
    /// HiDPI back off restores that resolution instead of matching the HiDPI size.
    private func recordLastLoDPI(from state: HiDPIState, for key: String) {
        guard !state.isEnabled, state.activeWidth > 0, state.activeHeight > 0 else { return }
        var dict = defaults.dictionary(forKey: Self.lastLoDPIDefaultsKey) as? [String: [String: Int]] ?? [:]
        dict[key] = ["w": state.activeWidth, "h": state.activeHeight]
        defaults.set(dict, forKey: Self.lastLoDPIDefaultsKey)
    }

    private func lastLoDPI(for key: String) -> HiDPISavedResolution? {
        guard let dict = defaults.dictionary(forKey: Self.lastLoDPIDefaultsKey) as? [String: [String: Int]],
              let entry = dict[key],
              let w = entry["w"],
              let h = entry["h"],
              w > 0, h > 0 else {
            return nil
        }
        return HiDPISavedResolution(width: w, height: h)
    }

    private func virtualEnabledPreference(for key: String) -> Bool {
        let dict = defaults.dictionary(forKey: Self.virtualEnabledDefaultsKey) as? [String: Bool] ?? [:]
        return dict[key] ?? false
    }

    private func setVirtualEnabledPreference(_ enabled: Bool, for key: String) {
        var dict = defaults.dictionary(forKey: Self.virtualEnabledDefaultsKey) as? [String: Bool] ?? [:]
        dict[key] = enabled
        defaults.set(dict, forKey: Self.virtualEnabledDefaultsKey)
    }
}
