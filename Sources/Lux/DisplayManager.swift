import AppKit
import ApplicationServices
import CoreGraphics
import Foundation
import LuxCore

enum ActiveMonitorMode: String, CaseIterable, Identifiable {
    case mouse = "Mouse"
    case window = "Window"

    var id: String { rawValue }
}

enum DisplayControlMode: Equatable {
    case builtin
    case ddc
    case software
}

struct ManagedDisplay: Identifiable, Equatable {
    let id: CGDirectDisplayID
    let name: String
    let persistenceKey: String
    var controlMode: DisplayControlMode
    var brightness: Int
    var maxBrightness: Int
    var hiDPI: HiDPIState

    var isBuiltin: Bool { controlMode == .builtin }
    var supportsDDC: Bool { controlMode == .ddc }
    var isSoftwareControlled: Bool { controlMode == .software }

    var normalizedBrightness: Double {
        BrightnessMath.normalized(current: brightness, max: maxBrightness)
    }

    var percentage: Int {
        Int(round(normalizedBrightness * 100.0))
    }
}

/// A HiDPI change that did not work, shown below the display in the popover.
struct HiDPIFailure: Equatable {
    let displayID: CGDirectDisplayID
    let message: String
}

@MainActor
final class DisplayManager: ObservableObject {
    @Published private(set) var displays: [ManagedDisplay] = [] {
        didSet { publishKeyRoute() }
    }
    @Published private(set) var hiDPIFailure: HiDPIFailure?
    @Published private(set) var activeDisplayID: CGDirectDisplayID?
    @Published private(set) var builtinAutoBrightnessEnabled: Bool = true
    @Published private(set) var currentArrangementPlacement: DisplayPlacement?
    @Published var activeMode: ActiveMonitorMode {
        didSet {
            defaults.set(activeMode.rawValue, forKey: Self.modeDefaultsKey)
            updateFocusObserver()
            publishKeyRoute()
            refreshActiveDisplay()
        }
    }
    @Published var syncExternalAutoBrightness: Bool {
        didSet {
            guard syncExternalAutoBrightness != oldValue else { return }
            defaults.set(syncExternalAutoBrightness, forKey: Self.autoBrightnessSyncDefaultsKey)
            handleAutoBrightnessSyncToggled(enabled: syncExternalAutoBrightness)
        }
    }

    var hasExternalDisplays: Bool {
        displays.contains { !$0.isBuiltin }
    }

    var canArrangeDisplays: Bool {
        // Requires the built-in display to be online, active, and awake (false in clamshell).
        activeBuiltinDisplayID() != nil && hasExternalDisplays
    }

    var isBuiltinDisplayAvailableForSync: Bool {
        activeBuiltinDisplayID() != nil
    }

    var isAutoBrightnessSyncActive: Bool {
        autoBrightnessSyncState != .disabled && autoBrightnessSyncState != .pausedBuiltinOffline && hasExternalDisplays
    }

    var autoBrightnessSyncState: AutoBrightnessSyncState {
        AutoBrightnessPolicy.syncState(
            enabled: syncExternalAutoBrightness,
            builtinAvailable: isBuiltinDisplayAvailableForSync,
            builtinAutoBrightnessEnabled: builtinAutoBrightnessEnabled
        )
    }

    private static let modeDefaultsKey = "lux.activeMonitorMode"
    private static let autoBrightnessSyncDefaultsKey = "lux.syncExternalAutoBrightness"
    private static let autoBrightnessOffsetsDefaultsKey = "lux.softwareAutoBrightnessOffsets"
    private static let softwareLevelsDefaultsKey = "lux.softwareBrightnessLevels"
    private static let maxHelperRetries = 3
    private static let syncThrottleInterval: TimeInterval = 0.08

    /// Read by the event tap thread to select the display for each brightness key press.
    let keyRoute = BrightnessKeyRoute()

    private let defaults: UserDefaults
    private let discovery: any DisplayDiscovering
    private let helper: any VirtualHiDPIHelperServing
    private let softwareBrightness: any SoftwareDimming
    private let hiDPIController: HiDPIController

    private var ddcServices: [CGDirectDisplayID: any BrightnessTransport] = [:]
    private var writeGeneration: [CGDirectDisplayID: UInt64] = [:]
    private var writeHealth: [CGDirectDisplayID: DDCWriteHealth] = [:]
    /// Last backlight level (`0.0...1.0`) that each monitor confirmed over DDC.
    private var hardwareLevels: [CGDirectDisplayID: Double] = [:]
    /// Software levels that the user set, saved by `persistenceKey`.
    private var softwareLevels: [String: Double] = [:]
    private var inFlightDDCProbes: [CGDirectDisplayID: any BrightnessTransport] = [:]
    private var restoreLimiter = RestoreAttemptLimiter()
    private var helperRetries = 0
    private var isDisplayRefreshInFlight = false
    /// `true` = reuse DDC services, `false` = force fresh services; `nil` = no queued refresh.
    private var pendingDisplayRefresh: Bool?
    private var offsetStore = AutoBrightnessOffsetStore()
    private var persistenceTask: Task<Void, Never>?
    private var builtinObserverToken: PrivateDisplayBridge.BrightnessObserverToken?
    private var syncThrottleWorkItem: DispatchWorkItem?
    private var reconfigWorkItem: DispatchWorkItem?
    private var hiDPIRefreshWorkItem: DispatchWorkItem?
    private var workspaceObservers: [NSObjectProtocol] = []
    private var isSystemSleeping = false
    private var suppressReconfigUntil: Date = .distantPast
    private var focusedWindowDisplayIDCache: CGDirectDisplayID?
    private var isRefreshingFocusedWindowDisplay = false
    private var needsFocusedWindowRefresh = false
    private let hud = BrightnessHUDController()
    private let systemWideAXElement = AXUIElementCreateSystemWide()
    private lazy var focusObserver = FocusedWindowObserver { [weak self] in
        self?.refreshFocusedWindowDisplayAsync()
    }

    /// Tests supply fakes and set `observesSystem` to `false`.
    init(
        defaults: UserDefaults = .standard,
        helper: any VirtualHiDPIHelperServing = VirtualHiDPIHelperClient(),
        discovery: (any DisplayDiscovering)? = nil,
        softwareBrightness: (any SoftwareDimming)? = nil,
        hiDPIController: HiDPIController? = nil,
        observesSystem: Bool = true
    ) {
        self.defaults = defaults
        self.helper = helper
        self.discovery = discovery ?? SystemDisplayDiscovery(helper: helper)
        self.softwareBrightness = softwareBrightness ?? SoftwareBrightnessController()
        self.hiDPIController = hiDPIController ?? HiDPIController(helper: helper, defaults: defaults)
        // Prevent a busy/hung focused app from stalling background AX queries.
        AXUIElementSetMessagingTimeout(systemWideAXElement, 0.25)
        let saved = defaults.string(forKey: Self.modeDefaultsKey)
        self.activeMode = saved.flatMap(ActiveMonitorMode.init(rawValue:)) ?? .mouse
        self.syncExternalAutoBrightness = defaults.bool(forKey: Self.autoBrightnessSyncDefaultsKey)
        let savedOffsets = defaults.dictionary(forKey: Self.autoBrightnessOffsetsDefaultsKey) as? [String: Double] ?? [:]
        self.offsetStore = AutoBrightnessOffsetStore(offsets: savedOffsets)
        self.softwareLevels = defaults.dictionary(forKey: Self.softwareLevelsDefaultsKey) as? [String: Double] ?? [:]
        self.hiDPIController.onSessionsChanged = { [weak self] in
            self?.publishKeyRoute()
        }
        if observesSystem {
            setupObservers()
        }
    }

    /// Starts the initial asynchronous display discovery after the menu bar item is installed.
    func start() {
        updateFocusObserver()
        refreshFocusedWindowDisplayAsync()
        DispatchQueue.global(qos: .userInitiated).async { [weak self, helper] in
            helper.retireLegacyHelperBlocking()
            Task { @MainActor [weak self] in
                self?.refreshDisplays()
            }
        }
    }

    /// Refresh requested by the user. It also permits new Virtual HiDPI restore attempts.
    func refreshDisplaysManually() {
        restoreLimiter.resetAll()
        helperRetries = 0
        hiDPIFailure = nil
        refreshDisplays()
    }

    /// Ensures a popover opened immediately after launch has display data without queueing duplicates.
    func refreshDisplaysIfNeeded() {
        guard displays.isEmpty, !isDisplayRefreshInFlight else { return }
        refreshDisplays()
    }

    func invalidateCachedDisplayInspections() {
        hiDPIController.invalidateAllInspections()
    }

    func shutdown() {
        reconfigWorkItem?.cancel()
        syncThrottleWorkItem?.cancel()
        hiDPIRefreshWorkItem?.cancel()
        persistenceTask?.cancel()
        persistenceTask = nil
        persistLevelsNow()
        inFlightDDCProbes.removeAll()
        stopBuiltinBrightnessObserver()
        focusObserver.stop()
        CGDisplayRemoveReconfigurationCallback(displayReconfigurationCallback, Unmanaged.passUnretained(self).toOpaque())
        for observer in workspaceObservers {
            NSWorkspace.shared.notificationCenter.removeObserver(observer)
        }
        workspaceObservers.removeAll()
        // Virtual HiDPI sessions are owned by the standalone `LuxHiDPIHelper` process and
        // intentionally remain active after the Lux menu bar app quits.
        softwareBrightness.restoreAll()
    }

    // MARK: - Discovery & Refresh

    func refreshDisplays(reuseExistingDDC: Bool = true) {
        if isDisplayRefreshInFlight {
            if let pending = pendingDisplayRefresh {
                pendingDisplayRefresh = pending && reuseExistingDDC
            } else {
                pendingDisplayRefresh = reuseExistingDDC
            }
            return
        }

        guard let rawOnlineIDs = discovery.onlineDisplayIDs() else {
            LuxLog.display.error("CoreGraphics did not return the display list")
            runPendingDisplayRefreshIfNeeded()
            return
        }

        hiDPIController.invalidateAllInspections()

        let generation = hiDPIController.currentInspectionGeneration()
        let sessionGeneration = hiDPIController.currentSessionGeneration()
        let knownSessions = hiDPIController.knownSessions
        let existingServices = reuseExistingDDC ? self.ddcServices : [:]

        isDisplayRefreshInFlight = true
        DispatchQueue.global(qos: .userInitiated).async { [weak self, discovery] in
            let snapshot = discovery.discover(
                onlineIDs: rawOnlineIDs,
                reusing: existingServices,
                knownSessions: knownSessions
            )
            Task { @MainActor [weak self] in
                self?.completeDisplayRefresh(
                    snapshot,
                    rawOnlineIDs: rawOnlineIDs,
                    generation: generation,
                    sessionGeneration: sessionGeneration
                )
            }
        }
    }

    private func completeDisplayRefresh(
        _ snapshot: DisplayDiscoverySnapshot,
        rawOnlineIDs: [CGDirectDisplayID],
        generation: UInt64,
        sessionGeneration: UInt64
    ) {
        isDisplayRefreshInFlight = false
        hiDPIController.applyHelperQuery(snapshot.helper, expectedGeneration: sessionGeneration)
        hiDPIController.pruneDisconnected(onlineIDs: Set(rawOnlineIDs))
        let discovered = snapshot.displays.filter { !hiDPIController.isOwnedVirtualDisplay($0.id) }
        let onlineIDs = Set(discovered.map(\.id))
        softwareBrightness.pruneDisconnected(onlineIDs: onlineIDs)
        restoreLimiter.retainOnline(onlineIDs)
        hardwareLevels = hardwareLevels.filter { onlineIDs.contains($0.key) }
        writeGeneration = writeGeneration.filter { onlineIDs.contains($0.key) }
        if let failure = hiDPIFailure, !onlineIDs.contains(failure.displayID) {
            hiDPIFailure = nil
        }

        let previousServices = ddcServices
        ddcServices = Dictionary(uniqueKeysWithValues: discovered.compactMap { item in
            item.transport.map { (item.id, $0) }
        })
        writeHealth = writeHealth.filter { ddcServices[$0.key] === previousServices[$0.key] }

        let existingByID = Dictionary(uniqueKeysWithValues: displays.map { ($0.id, $0) })
        var nextDisplays: [ManagedDisplay] = []

        for item in discovered {
            let id = item.id
            let existing = existingByID[id]
            let isVirtualMirrored = hiDPIController.hasActiveVirtualMirror(for: id)
            let screenName = isVirtualMirrored ? nil : NSScreen.screens.first(where: { $0.displayID == id })?.localizedName
            let name = screenName ?? existing?.name ?? item.productName
                ?? (item.isBuiltin ? "Built-in Display" : "External Display")

            let hiDPIState: HiDPIState
            if !isVirtualMirrored,
               let probe = item.probe,
               let seeded = hiDPIController.seedProbeIfCurrent(probe, for: id, generation: generation) {
                hiDPIState = seeded
            } else {
                hiDPIState = hiDPIController.inspect(displayID: id, isBuiltin: item.isBuiltin)
            }

            let controlMode: DisplayControlMode
            let brightness: Int
            let maxBrightness: Int
            if item.isBuiltin {
                controlMode = .builtin
                maxBrightness = 100
                brightness = Int(round((PrivateDisplayBridge.getBuiltinBrightness(for: id) ?? 0.5) * 100.0))
            } else if let existing {
                controlMode = existing.controlMode
                maxBrightness = syncExternalAutoBrightness ? 100 : existing.maxBrightness
                brightness = min(existing.brightness, maxBrightness)
            } else if item.transport != nil {
                controlMode = .ddc
                maxBrightness = 100
                brightness = 100
            } else {
                controlMode = .software
                maxBrightness = 100
                brightness = Int(round((softwareLevels[item.persistenceKey] ?? 1) * 100.0))
            }
            nextDisplays.append(ManagedDisplay(
                id: id,
                name: name,
                persistenceKey: item.persistenceKey,
                controlMode: controlMode,
                brightness: brightness,
                maxBrightness: maxBrightness,
                hiDPI: hiDPIState
            ))
        }

        self.displays = nextDisplays
        refreshArrangementPlacement()
        for display in nextDisplays where !display.isBuiltin {
            if display.isSoftwareControlled, existingByID[display.id] == nil, display.brightness < 100 {
                softwareBrightness.setBrightness(
                    normalized: display.normalizedBrightness,
                    for: display.id,
                    force: true
                )
            } else if display.isSoftwareControlled || syncExternalAutoBrightness {
                softwareBrightness.reapplyIfActive(for: display.id)
            }
        }

        refreshBuiltinAutoBrightnessStatus()
        updateBuiltinBrightnessObserver()

        if syncExternalAutoBrightness {
            syncExternalDisplaysToBuiltin(force: true)
        }

        refreshActiveDisplay()
        refreshExternalBrightnessAsync(includeSoftwareDisplays: true)
        retryIfHelperIsBusy(snapshot.helper)

        // A busy helper can already have a session for a display, so do not restore yet.
        if snapshot.helper != .unresponsive {
            for display in nextDisplays where !display.isBuiltin {
                if restoreLimiter.canAttempt(display.id), hiDPIController.shouldRestoreVirtualHiDPI(
                    for: display.id,
                    state: display.hiDPI,
                    persistenceKey: display.persistenceKey
                ) {
                    Task { @MainActor [weak self] in
                        await self?.restoreVirtualHiDPI(for: display)
                    }
                }
            }
        }

        runPendingDisplayRefreshIfNeeded()
    }

    private func retryIfHelperIsBusy(_ query: HelperQuery) {
        guard query == .unresponsive else {
            helperRetries = 0
            return
        }
        guard helperRetries < Self.maxHelperRetries else { return }
        helperRetries += 1
        scheduleDelayedRefresh(delay: 3.0)
    }

    private func restoreVirtualHiDPI(for display: ManagedDisplay) async {
        // A different operation can start before this task runs. That is not a failed restore.
        guard hiDPIController.shouldRestoreVirtualHiDPI(
            for: display.id,
            state: display.hiDPI,
            persistenceKey: display.persistenceKey
        ) else { return }
        let didRestore = await hiDPIController.restoreVirtualHiDPIIfNeeded(
            for: display.id,
            state: display.hiDPI,
            displayName: display.name,
            persistenceKey: display.persistenceKey
        )
        guard didRestore else {
            restoreLimiter.recordFailure(display.id)
            LuxLog.display.error("Virtual HiDPI restore failed for display \(display.id)")
            if !restoreLimiter.canAttempt(display.id) {
                hiDPIFailure = HiDPIFailure(
                    displayID: display.id,
                    message: "Lux could not restore HiDPI. Enable it from the HiDPI menu."
                )
            }
            return
        }
        restoreLimiter.reset(display.id)
        suppressReconfigUntil = Date().addingTimeInterval(2.0)
        if let idx = displays.firstIndex(where: { $0.id == display.id }) {
            displays[idx].hiDPI = hiDPIController.inspect(displayID: display.id, isBuiltin: displays[idx].isBuiltin)
        }
        scheduleHiDPIRefresh()
    }

    private func runPendingDisplayRefreshIfNeeded() {
        guard let pending = pendingDisplayRefresh else { return }
        pendingDisplayRefresh = nil
        refreshDisplays(reuseExistingDDC: pending)
    }

    func refreshBuiltinBrightness() {
        var updated = displays
        var changed = false
        for idx in updated.indices where updated[idx].isBuiltin {
            if let raw = PrivateDisplayBridge.getBuiltinBrightness(for: updated[idx].id) {
                let pct = Int(round(raw * 100.0))
                if updated[idx].brightness != pct {
                    updated[idx].brightness = pct
                    changed = true
                }
            }
        }
        if changed {
            displays = updated
        }
        refreshBuiltinAutoBrightnessStatus()
    }

    /// Reads the external monitors without blocking. A monitor that answers uses hardware DDC.
    /// A monitor that does not answer uses software dimming.
    func refreshExternalBrightnessAsync(includeSoftwareDisplays: Bool = false) {
        guard AutoBrightnessPolicy.shouldProbeHardwareDDC(autoBrightnessEnabled: syncExternalAutoBrightness) else {
            return
        }

        for (id, service) in ddcServices {
            // Always read a monitor that answered before, so it returns to hardware control.
            if !includeSoftwareDisplays,
               hardwareLevels[id] == nil,
               displays.first(where: { $0.id == id })?.isSoftwareControlled == true {
                continue
            }
            probeHardware(displayID: id, service: service, rewriteLevel: false)
        }
    }

    /// With `rewriteLevel`, a monitor that answers gets the current level again. Use this after a
    /// failed write.
    private func probeHardware(
        displayID id: CGDirectDisplayID,
        service: any BrightnessTransport,
        rewriteLevel: Bool
    ) {
        // A probe of a replaced service must not block the probe of the new one.
        guard rewriteLevel || inFlightDDCProbes[id] !== service else { return }
        inFlightDDCProbes[id] = service
        let startGen = writeGeneration[id] ?? 0
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let reading = service.readBrightness()
            Task { @MainActor [weak self] in
                guard let self else { return }
                if self.inFlightDDCProbes[id] === service {
                    self.inFlightDDCProbes.removeValue(forKey: id)
                }
                guard !self.syncExternalAutoBrightness,
                      self.ddcServices[id] === service,
                      let idx = self.displays.firstIndex(where: { $0.id == id }) else {
                    return
                }
                let userModifiedInFlight = (self.writeGeneration[id] ?? 0) != startGen
                guard let reading else {
                    self.fallbackToSoftware(displayID: id, userModified: userModifiedInFlight || rewriteLevel)
                    return
                }
                self.applyHardwareReading(
                    reading,
                    at: idx,
                    keepsCurrentLevel: userModifiedInFlight || rewriteLevel
                )
            }
        }
    }

    private func applyHardwareReading(_ reading: DDCPacket.VCPReading, at idx: Int, keepsCurrentLevel: Bool) {
        let display = displays[idx]
        let current = min(reading.current, reading.max)
        hardwareLevels[display.id] = BrightnessMath.normalized(current: current, max: reading.max)

        if display.isSoftwareControlled {
            softwareBrightness.restore(displayID: display.id)
            if softwareLevels.removeValue(forKey: display.persistenceKey) != nil {
                schedulePersistence()
            }
        }
        // A software level is relative to the backlight, so it is not a valid hardware level.
        let keepsLevel = keepsCurrentLevel && !display.isSoftwareControlled
        let level = keepsLevel
            ? BrightnessMath.rescaled(display.brightness, fromMax: display.maxBrightness, toMax: reading.max)
            : current
        updateDisplay(at: idx) {
            $0.controlMode = .ddc
            $0.maxBrightness = reading.max
            $0.brightness = level
        }
        if keepsLevel, level != current {
            applyExternalBrightness(level, at: idx)
        }
    }

    /// Changes one display and publishes only if a value changed.
    private func updateDisplay(at idx: Int, _ change: (inout ManagedDisplay) -> Void) {
        var display = displays[idx]
        change(&display)
        if displays[idx] != display {
            displays[idx] = display
        }
    }

    func refreshAllBrightness() {
        refreshBuiltinBrightness()
        refreshExternalBrightnessAsync(includeSoftwareDisplays: false)
    }

    func refreshHiDPIStates(force: Bool = false) {
        if force {
            hiDPIController.invalidateAllInspections()
        }
        var updatedDisplays = displays
        var changed = false
        for idx in updatedDisplays.indices {
            let display = updatedDisplays[idx]
            let updated = hiDPIController.inspect(displayID: display.id, isBuiltin: display.isBuiltin)
            if updatedDisplays[idx].hiDPI != updated {
                updatedDisplays[idx].hiDPI = updated
                changed = true
            }
        }
        if changed {
            displays = updatedDisplays
        }
    }

    // MARK: - Display Arrangement Presets

    /// Places the external displays on `placement` side of the built-in display in one click.
    func arrangeDisplays(_ placement: DisplayPlacement) {
        let targets = arrangementTargets()
        guard activeBuiltinDisplayID() != nil, targets.contains(where: { !$0.isBuiltin }) else {
            return
        }
        let previousSuppress = suppressReconfigUntil
        suppressReconfigUntil = Date().addingTimeInterval(3.0)
        let didChange = DisplayArrangementController.apply(placement: placement, displays: targets)
        guard didChange else {
            suppressReconfigUntil = previousSuppress
            refreshArrangementPlacement()
            return
        }
        suppressReconfigUntil = Date().addingTimeInterval(2.0)
        refreshArrangementPlacement()
        scheduleDelayedRefresh(delay: 0.25)
    }

    private func arrangementTargets() -> [DisplayArrangementController.Display] {
        displays.map { display in
            // Route through the virtual mirror master while Virtual HiDPI is active: moving the
            // mirrored physical panel directly would tear it out of its mirror set.
            let effectiveID = hiDPIController.screenDisplayID(for: display.id)
            return DisplayArrangementController.Display(
                key: String(effectiveID),
                displayID: effectiveID,
                isBuiltin: display.isBuiltin
            )
        }
    }

    private func refreshArrangementPlacement() {
        let placement = DisplayArrangementController.currentPlacement(displays: arrangementTargets())
        if currentArrangementPlacement != placement {
            currentArrangementPlacement = placement
        }
    }

    // MARK: - HiDPI Scaling Control

    func toggleHiDPI(for displayID: CGDirectDisplayID) {
        changeHiDPI(for: displayID) { controller, display in
            await controller.toggleHiDPI(
                for: display.id,
                currentState: display.hiDPI,
                displayName: display.name,
                persistenceKey: display.persistenceKey
            )
        }
    }

    func selectHiDPIResolution(_ option: HiDPIResolutionOption, for displayID: CGDirectDisplayID) {
        if let state = displays.first(where: { $0.id == displayID })?.hiDPI,
           state.isEnabled,
           state.activeWidth == option.width,
           state.activeHeight == option.height {
            return
        }
        changeHiDPI(for: displayID) { controller, display in
            await controller.selectResolution(
                option,
                for: display.id,
                currentState: display.hiDPI,
                displayName: display.name,
                persistenceKey: display.persistenceKey
            )
        }
    }

    private func changeHiDPI(
        for displayID: CGDirectDisplayID,
        _ operation: @escaping @MainActor (HiDPIController, ManagedDisplay) async -> Bool
    ) {
        guard let display = displays.first(where: { $0.id == displayID }),
              display.hiDPI.isSupported,
              !hiDPIController.isChangingVirtualHiDPI(for: displayID) else {
            return
        }
        hiDPIFailure = nil
        suppressReconfigUntil = Date().addingTimeInterval(3.0)
        Task { @MainActor [weak self] in
            guard let self else { return }
            guard await operation(self.hiDPIController, display) else {
                LuxLog.display.error("HiDPI change failed for display \(displayID)")
                self.hiDPIFailure = HiDPIFailure(
                    displayID: displayID,
                    message: "The HiDPI change did not work. Try again."
                )
                return
            }
            self.restoreLimiter.reset(displayID)
            self.suppressReconfigUntil = Date().addingTimeInterval(2.0)
            if let idx = self.displays.firstIndex(where: { $0.id == displayID }) {
                self.displays[idx].hiDPI = self.hiDPIController.inspect(
                    displayID: displayID,
                    isBuiltin: self.displays[idx].isBuiltin
                )
            }
            self.scheduleHiDPIRefresh()
        }
    }

    private func scheduleHiDPIRefresh() {
        hiDPIRefreshWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.hiDPIRefreshWorkItem = nil
                self.refreshHiDPIStates(force: true)
                self.refreshActiveDisplay()
            }
        }
        hiDPIRefreshWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35, execute: work)
    }

    @discardableResult
    func refreshActiveDisplay() -> CGDirectDisplayID? {
        if activeMode == .window {
            refreshFocusedWindowDisplayAsync()
        }
        let resolved = resolveActiveDisplayID()
        if activeDisplayID != resolved {
            activeDisplayID = resolved
        }
        return resolved
    }

    // MARK: - Active Monitor Resolution

    func resolveActiveDisplayID() -> CGDirectDisplayID? {
        keyRoute.resolve()?.displayID
    }

    private func publishKeyRoute() {
        keyRoute.publish(
            targets: displays.map {
                BrightnessKeyRoute.Target(
                    displayID: $0.id,
                    screenID: hiDPIController.screenDisplayID(for: $0.id),
                    isBuiltin: $0.isBuiltin
                )
            },
            focusedDisplayID: activeMode == .window ? focusedWindowDisplayIDCache : nil
        )
    }

    private func updateFocusObserver() {
        if activeMode == .window {
            focusObserver.observeFrontmostApplication()
        } else {
            focusObserver.stop()
        }
    }

    /// Resolves the focused window's display asynchronously so AX IPC never blocks the key event tap.
    private func refreshFocusedWindowDisplayAsync() {
        guard activeMode == .window else { return }
        guard !isRefreshingFocusedWindowDisplay else {
            // Focus changed during the query, so its result can be old.
            needsFocusedWindowRefresh = true
            return
        }
        isRefreshingFocusedWindowDisplay = true
        let ax = SendableAXElement(element: systemWideAXElement)
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let rawDisplayID = Self.queryFocusedWindowDisplayID(using: ax.element)
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.isRefreshingFocusedWindowDisplay = false
                self.focusedWindowDisplayIDCache = rawDisplayID.map {
                    self.hiDPIController.physicalDisplayID(for: $0)
                }
                self.publishKeyRoute()
                let resolved = self.resolveActiveDisplayID()
                if self.activeDisplayID != resolved {
                    self.activeDisplayID = resolved
                }
                if self.needsFocusedWindowRefresh {
                    self.needsFocusedWindowRefresh = false
                    self.refreshFocusedWindowDisplayAsync()
                }
            }
        }
    }

    nonisolated private static func queryFocusedWindowDisplayID(
        using systemWide: AXUIElement
    ) -> CGDirectDisplayID? {
        var appRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(systemWide, kAXFocusedApplicationAttribute as CFString, &appRef) == .success,
              let appObj = appRef,
              CFGetTypeID(appObj) == AXUIElementGetTypeID() else {
            return nil
        }
        let appElement = unsafeDowncast(appObj as AnyObject, to: AXUIElement.self)

        var winRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(appElement, kAXFocusedWindowAttribute as CFString, &winRef) == .success,
              let winObj = winRef,
              CFGetTypeID(winObj) == AXUIElementGetTypeID() else {
            return nil
        }
        let winElement = unsafeDowncast(winObj as AnyObject, to: AXUIElement.self)

        var posRef: CFTypeRef?
        var sizeRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(winElement, kAXPositionAttribute as CFString, &posRef) == .success,
              AXUIElementCopyAttributeValue(winElement, kAXSizeAttribute as CFString, &sizeRef) == .success,
              let posObj = posRef,
              let sizeObj = sizeRef,
              CFGetTypeID(posObj) == AXValueGetTypeID(),
              CFGetTypeID(sizeObj) == AXValueGetTypeID() else {
            return nil
        }

        let posVal = unsafeDowncast(posObj as AnyObject, to: AXValue.self)
        let sizeVal = unsafeDowncast(sizeObj as AnyObject, to: AXValue.self)

        var origin = CGPoint.zero
        var size = CGSize.zero
        guard AXValueGetValue(posVal, .cgPoint, &origin),
              AXValueGetValue(sizeVal, .cgSize, &size),
              size.width > 0, size.height > 0 else {
            return nil
        }

        let center = CGPoint(
            x: origin.x + size.width * 0.5,
            y: origin.y + size.height * 0.5
        )
        var displayID: CGDirectDisplayID = 0
        var count: UInt32 = 0
        guard CGGetDisplaysWithPoint(center, 1, &displayID, &count) == .success, count > 0 else {
            return nil
        }
        return displayID
    }

    // MARK: - Brightness Control

    /// Handles a brightness key press for the display that the event tap selected. macOS handles
    /// the built-in display, so Lux only reads the new level.
    func handleBrightnessKey(target: BrightnessKeyRoute.Target, direction: Int, fine: Bool) {
        refreshActiveDisplay()
        if target.isBuiltin {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
                self?.refreshBuiltinBrightness()
            }
            return
        }
        guard let idx = displays.firstIndex(where: { $0.id == target.displayID }) else { return }
        let display = displays[idx]

        let nextValue = BrightnessMath.steppedBrightness(
            current: display.brightness,
            max: display.maxBrightness,
            direction: direction,
            fine: fine
        )

        applyExternalBrightness(nextValue, at: idx)
        recordManualExternalOffset(at: idx)

        let screenID = hiDPIController.screenDisplayID(for: display.id)
        let screen = NSScreen.screens.first(where: { $0.displayID == screenID || $0.displayID == display.id })
        hud.show(
            displayName: display.name,
            normalizedValue: displays[idx].normalizedBrightness,
            percentage: displays[idx].percentage,
            on: screen
        )
    }

    /// Sets brightness from the menu bar slider (supports built-in, hardware DDC, and software gamma fallback).
    func setBrightness(_ value: Int, for displayID: CGDirectDisplayID) {
        guard let idx = displays.firstIndex(where: { $0.id == displayID }) else { return }
        let clamped = max(0, min(displays[idx].maxBrightness, value))
        guard clamped != displays[idx].brightness else { return }

        if displays[idx].isBuiltin {
            writeGeneration[displayID, default: 0] &+= 1
            displays[idx].brightness = clamped
            let normalized = Float(clamped) / Float(max(1, displays[idx].maxBrightness))
            PrivateDisplayBridge.setBuiltinBrightness(for: displayID, value: normalized)
        } else {
            applyExternalBrightness(clamped, at: idx)
            recordManualExternalOffset(at: idx)
        }
    }

    private func applyExternalBrightness(_ value: Int, at idx: Int, forceSoftware: Bool = false) {
        guard !displays[idx].isBuiltin else { return }
        let displayID = displays[idx].id
        let channel = AutoBrightnessPolicy.controlChannel(
            autoBrightnessEnabled: syncExternalAutoBrightness,
            supportsHardwareDDC: displays[idx].supportsDDC
        )
        writeGeneration[displayID, default: 0] &+= 1
        updateDisplay(at: idx) {
            if channel == .softwareGamma {
                $0.maxBrightness = 100
            }
            $0.brightness = max(0, min($0.maxBrightness, value))
        }
        let display = displays[idx]

        switch channel {
        case .hardwareDDC:
            guard let service = ddcServices[displayID] else {
                fallbackToSoftware(displayID: displayID, userModified: true)
                return
            }
            let level = display.normalizedBrightness
            service.setBrightnessCoalesced(display.brightness) { [weak self, weak service] success in
                Task { @MainActor [weak self] in
                    guard let self, let service else { return }
                    self.handleWriteResult(success, level: level, displayID: displayID, service: service)
                }
            }
        case .softwareGamma:
            softwareBrightness.setBrightness(
                normalized: display.normalizedBrightness,
                for: displayID,
                force: forceSoftware
            )
            if !syncExternalAutoBrightness {
                softwareLevels[display.persistenceKey] = display.normalizedBrightness
                schedulePersistence()
            }
        }
    }

    private func handleWriteResult(
        _ success: Bool,
        level: Double,
        displayID: CGDirectDisplayID,
        service: any BrightnessTransport
    ) {
        // Ignore results of a service that a display refresh replaced.
        guard ddcServices[displayID] === service else { return }
        if success {
            hardwareLevels[displayID] = level
        }
        let action = writeHealth[displayID, default: DDCWriteHealth()].record(success: success)
        // Auto-brightness does not use DDC, so a late failure has no effect on it.
        guard !syncExternalAutoBrightness,
              displays.first(where: { $0.id == displayID })?.supportsDDC == true else {
            return
        }
        switch action {
        case .none:
            break
        case .verify:
            probeHardware(displayID: displayID, service: service, rewriteLevel: true)
        case .fallBack:
            fallbackToSoftware(displayID: displayID, userModified: true)
        }
    }

    /// Changes a monitor to software dimming. `userModified` is `true` if the current level is one
    /// that the user set and the monitor did not accept.
    private func fallbackToSoftware(displayID: CGDirectDisplayID, userModified: Bool) {
        guard !syncExternalAutoBrightness,
              let idx = displays.firstIndex(where: { $0.id == displayID }),
              !displays[idx].isBuiltin else {
            return
        }
        let display = displays[idx]
        let level: Double
        if display.isSoftwareControlled {
            level = display.normalizedBrightness
        } else if let hardware = hardwareLevels[displayID] {
            level = BrightnessMath.softwareLevel(desired: display.normalizedBrightness, hardware: hardware)
        } else if !userModified, let saved = softwareLevels[display.persistenceKey] {
            level = saved
        } else {
            level = display.normalizedBrightness
        }

        if !display.isSoftwareControlled {
            LuxLog.ddc.notice("Display \(displayID) does not answer over DDC. Using software dimming.")
        }
        updateDisplay(at: idx) {
            $0.controlMode = .software
            $0.maxBrightness = 100
            $0.brightness = Int(round(level * 100.0))
        }
        softwareBrightness.setBrightness(
            normalized: displays[idx].normalizedBrightness,
            for: displayID,
            force: false
        )
    }

    // MARK: - Built-in Retina Auto-Brightness Sync (Software-Only)

    func syncOffsetPercentage(for display: ManagedDisplay) -> Int? {
        offsetStore.offsetPercentage(for: display.persistenceKey)
    }

    private func handleAutoBrightnessSyncToggled(enabled: Bool) {
        if enabled {
            // Hardware-controlled monitors have no software dimming yet, so they start at 100%.
            // Software-controlled monitors keep the level that is on the screen.
            for idx in displays.indices where displays[idx].supportsDDC {
                updateDisplay(at: idx) {
                    $0.maxBrightness = 100
                    $0.brightness = 100
                }
            }
            refreshBuiltinAutoBrightnessStatus()
            updateBuiltinBrightnessObserver()
            syncExternalDisplaysToBuiltin(force: true)
        } else {
            syncThrottleWorkItem?.cancel()
            syncThrottleWorkItem = nil
            stopBuiltinBrightnessObserver()

            // Restore unmodified ColorSync gamma tables on hardware-DDC external monitors
            // and re-read their untouched hardware brightness.
            for display in displays where !display.isBuiltin {
                let hasDDC = ddcServices[display.id] != nil
                if AutoBrightnessPolicy.shouldRestoreSoftwareGammaOnDisable(hasHardwareDDCService: hasDDC) {
                    softwareBrightness.restore(displayID: display.id)
                }
            }
            refreshExternalBrightnessAsync(includeSoftwareDisplays: true)
        }
    }

    private func refreshBuiltinAutoBrightnessStatus() {
        guard let builtinID = activeBuiltinDisplayID() else { return }
        if let enabled = PrivateDisplayBridge.isBuiltinAutoBrightnessEnabled(for: builtinID) {
            if builtinAutoBrightnessEnabled != enabled {
                builtinAutoBrightnessEnabled = enabled
            }
        }
    }

    private func updateBuiltinBrightnessObserver() {
        guard syncExternalAutoBrightness,
              let builtinID = activeBuiltinDisplayID() else {
            stopBuiltinBrightnessObserver()
            return
        }

        if let existing = builtinObserverToken, existing.displayID == builtinID {
            return
        }

        stopBuiltinBrightnessObserver()
        builtinObserverToken = PrivateDisplayBridge.registerBuiltinBrightnessObserver(for: builtinID) { [weak self] in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    self?.handleBuiltinBrightnessNotification(displayID: builtinID)
                }
            }
        }
    }

    private func stopBuiltinBrightnessObserver() {
        if let token = builtinObserverToken {
            PrivateDisplayBridge.unregisterBuiltinBrightnessObserver(token)
            builtinObserverToken = nil
        }
    }

    private func handleBuiltinBrightnessNotification(displayID: CGDirectDisplayID) {
        guard syncExternalAutoBrightness, !isSystemSleeping else { return }
        guard activeBuiltinDisplayID() == displayID else {
            stopBuiltinBrightnessObserver()
            return
        }
        guard let raw = PrivateDisplayBridge.getBuiltinBrightness(for: displayID) else { return }

        let pct = Int(round(Double(raw) * 100.0))
        if let idx = displays.firstIndex(where: { $0.id == displayID }),
           displays[idx].brightness != pct {
            displays[idx].brightness = pct
        }

        scheduleCoalescedExternalSync()
    }

    private func scheduleCoalescedExternalSync() {
        guard syncThrottleWorkItem == nil else { return }
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.syncThrottleWorkItem = nil
                self.syncExternalDisplaysToBuiltin()
            }
        }
        syncThrottleWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.syncThrottleInterval, execute: work)
    }

    private func syncExternalDisplaysToBuiltin(force: Bool = false) {
        guard syncExternalAutoBrightness, !isSystemSleeping,
              let builtinID = activeBuiltinDisplayID(),
              let raw = PrivateDisplayBridge.getBuiltinBrightness(for: builtinID) else {
            return
        }

        let builtinNormalized = Double(raw)
        let pct = Int(round(builtinNormalized * 100.0))
        if let builtinIdx = displays.firstIndex(where: { $0.id == builtinID }),
           displays[builtinIdx].brightness != pct {
            displays[builtinIdx].brightness = pct
        }

        for idx in displays.indices where !displays[idx].isBuiltin {
            syncExternalDisplay(at: idx, builtinNormalized: builtinNormalized, force: force)
        }
    }

    private func syncExternalDisplay(at idx: Int, builtinNormalized: Double, force: Bool = false) {
        guard displays.indices.contains(idx), !displays[idx].isBuiltin else { return }
        updateDisplay(at: idx) { $0.maxBrightness = 100 }
        let display = displays[idx]

        guard let target = offsetStore.targetBrightness(
            for: display.persistenceKey,
            builtinNormalized: builtinNormalized,
            current: display.brightness,
            force: force
        ) else {
            return
        }

        applyExternalBrightness(target, at: idx, forceSoftware: force)
    }

    private func recordManualExternalOffset(at idx: Int) {
        guard syncExternalAutoBrightness,
              displays.indices.contains(idx), !displays[idx].isBuiltin,
              let builtinNormalized = currentBuiltinNormalizedBrightness() else {
            return
        }

        offsetStore.recordManualAdjustment(
            externalNormalized: displays[idx].normalizedBrightness,
            builtinNormalized: builtinNormalized,
            for: displays[idx].persistenceKey
        )
        schedulePersistence()
    }

    /// Debounces cfprefsd writes while dragging sliders or holding brightness keys.
    private func schedulePersistence() {
        persistenceTask?.cancel()
        persistenceTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(for: .milliseconds(350))
            } catch {
                return
            }
            guard let self, !Task.isCancelled else { return }
            self.persistenceTask = nil
            self.persistLevelsNow()
        }
    }

    private func persistLevelsNow() {
        defaults.set(offsetStore.offsets, forKey: Self.autoBrightnessOffsetsDefaultsKey)
        defaults.set(softwareLevels, forKey: Self.softwareLevelsDefaultsKey)
    }

    private func currentBuiltinNormalizedBrightness() -> Double? {
        guard let builtinID = activeBuiltinDisplayID() else { return nil }
        if let raw = PrivateDisplayBridge.getBuiltinBrightness(for: builtinID) {
            return Double(raw)
        }
        return displays.first(where: { $0.id == builtinID })?.normalizedBrightness
    }

    /// Returns the built-in display ID only when online, active, and awake (returns `nil` in clamshell mode).
    private func activeBuiltinDisplayID() -> CGDirectDisplayID? {
        guard let builtin = displays.first(where: { $0.isBuiltin }) else { return nil }
        let id = builtin.id
        guard CGDisplayIsOnline(id) != 0,
              CGDisplayIsActive(id) != 0,
              CGDisplayIsAsleep(id) == 0 else {
            return nil
        }
        return id
    }

    // MARK: - System Observers

    private func setupObservers() {
        CGDisplayRegisterReconfigurationCallback(
            displayReconfigurationCallback,
            Unmanaged.passUnretained(self).toOpaque()
        )

        let nc = NSWorkspace.shared.notificationCenter
        let sleepNames: [NSNotification.Name] = [
            NSWorkspace.willSleepNotification,
            NSWorkspace.screensDidSleepNotification
        ]
        for name in sleepNames {
            let token = nc.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.isSystemSleeping = true
                    self?.syncThrottleWorkItem?.cancel()
                    self?.syncThrottleWorkItem = nil
                }
            }
            workspaceObservers.append(token)
        }

        let wakeNames: [NSNotification.Name] = [
            NSWorkspace.didWakeNotification,
            NSWorkspace.screensDidWakeNotification
        ]
        for name in wakeNames {
            let token = nc.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.isSystemSleeping = false
                    self?.restoreLimiter.resetAll()
                    self?.scheduleDelayedRefresh(delay: 1.5)
                }
            }
            workspaceObservers.append(token)
        }

        let focusChangeNames: [NSNotification.Name] = [
            NSWorkspace.didActivateApplicationNotification,
            NSWorkspace.activeSpaceDidChangeNotification
        ]
        for name in focusChangeNames {
            let token = nc.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.updateFocusObserver()
                    self?.refreshFocusedWindowDisplayAsync()
                }
            }
            workspaceObservers.append(token)
        }
    }

    fileprivate func scheduleDelayedRefresh(delay: TimeInterval = 1.2) {
        reconfigWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                if Date() < self.suppressReconfigUntil && !self.physicalDisplaySetChanged() {
                    self.refreshHiDPIStates(force: true)
                    self.refreshActiveDisplay()
                    self.refreshArrangementPlacement()
                } else {
                    self.refreshDisplays(reuseExistingDDC: false)
                }
            }
        }
        reconfigWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func physicalDisplaySetChanged() -> Bool {
        guard let onlineIDs = discovery.onlineDisplayIDs() else { return true }
        let currentPhysical = Set(onlineIDs.filter { !hiDPIController.isOwnedVirtualDisplay($0) })
        let knownPhysical = Set(displays.map(\.id))
        return currentPhysical != knownPhysical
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
        manager.invalidateCachedDisplayInspections()
        manager.scheduleDelayedRefresh(delay: 1.2)
    }
}

private struct SendableAXElement: @unchecked Sendable {
    let element: AXUIElement
}

extension NSScreen {
    var displayID: CGDirectDisplayID {
        (deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value ?? 0
    }
}
