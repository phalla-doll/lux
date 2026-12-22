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

@MainActor
final class DisplayManager: ObservableObject {
    @Published private(set) var displays: [ManagedDisplay] = [] {
        didSet { publishKeyRoute() }
    }
    @Published private(set) var activeDisplayID: CGDirectDisplayID?
    @Published private(set) var builtinAutoBrightnessEnabled: Bool = true
    @Published private(set) var currentArrangementPlacement: DisplayPlacement?
    @Published var activeMode: ActiveMonitorMode {
        didSet {
            UserDefaults.standard.set(activeMode.rawValue, forKey: Self.modeDefaultsKey)
            updateFocusObserver()
            publishKeyRoute()
            refreshActiveDisplay()
        }
    }
    @Published var syncExternalAutoBrightness: Bool {
        didSet {
            guard syncExternalAutoBrightness != oldValue else { return }
            UserDefaults.standard.set(syncExternalAutoBrightness, forKey: Self.autoBrightnessSyncDefaultsKey)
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
    private static let syncThrottleInterval: TimeInterval = 0.08

    /// Read by the event tap thread to select the display for each brightness key press.
    let keyRoute = BrightnessKeyRoute()

    private var ddcServices: [CGDirectDisplayID: DDCService] = [:]
    private var writeGeneration: [CGDirectDisplayID: UInt64] = [:]
    private var inFlightDDCProbes: Set<CGDirectDisplayID> = []
    private var isDisplayRefreshInFlight = false
    /// `true` = reuse DDC services, `false` = force fresh services; `nil` = no queued refresh.
    private var pendingDisplayRefresh: Bool?
    private var offsetStore = AutoBrightnessOffsetStore()
    private var offsetsPersistenceTask: Task<Void, Never>?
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
    private let softwareBrightness = SoftwareBrightnessController()
    private let hiDPIController = HiDPIController()
    private let systemWideAXElement = AXUIElementCreateSystemWide()
    private lazy var focusObserver = FocusedWindowObserver { [weak self] in
        self?.refreshFocusedWindowDisplayAsync()
    }

    init() {
        // Prevent a busy/hung focused app from stalling background AX queries.
        AXUIElementSetMessagingTimeout(systemWideAXElement, 0.25)
        let saved = UserDefaults.standard.string(forKey: Self.modeDefaultsKey)
        self.activeMode = saved.flatMap(ActiveMonitorMode.init(rawValue:)) ?? .mouse
        self.syncExternalAutoBrightness = UserDefaults.standard.bool(forKey: Self.autoBrightnessSyncDefaultsKey)
        let savedOffsets = UserDefaults.standard.dictionary(forKey: Self.autoBrightnessOffsetsDefaultsKey) as? [String: Double] ?? [:]
        self.offsetStore = AutoBrightnessOffsetStore(offsets: savedOffsets)
        hiDPIController.onSessionsChanged = { [weak self] in
            self?.publishKeyRoute()
        }
        setupObservers()
    }

    /// Starts the initial asynchronous display discovery after the menu bar item is installed.
    func start() {
        updateFocusObserver()
        refreshFocusedWindowDisplayAsync()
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
        offsetsPersistenceTask?.cancel()
        offsetsPersistenceTask = nil
        persistOffsetsNow()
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

        var count: UInt32 = 0
        var ids = [CGDirectDisplayID](repeating: 0, count: 16)
        guard CGGetOnlineDisplayList(16, &ids, &count) == .success else {
            runPendingDisplayRefreshIfNeeded()
            return
        }
        let rawOnlineIDs = Array(ids.prefix(Int(count)))

        hiDPIController.invalidateAllInspections()

        let generation = hiDPIController.currentInspectionGeneration()
        let sessionGeneration = hiDPIController.currentSessionGeneration()
        let existingServices = reuseExistingDDC ? self.ddcServices : [:]

        isDisplayRefreshInFlight = true
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let interval = LuxSignpost.signposter.beginInterval("DisplayDiscoveryAndProbe")
            defer { LuxSignpost.signposter.endInterval("DisplayDiscoveryAndProbe", interval) }

            let helperStatus = VirtualHiDPIHelperClient.queryStatusBlocking()
            let ownedVirtualIDs = helperStatus?.ownedVirtualDisplayIDs ?? []
            let virtualMirroredIDs = helperStatus?.activePhysicalDisplayIDs ?? []
            let onlineIDs = rawOnlineIDs.filter { !ownedVirtualIDs.contains($0) }

            var displayLocations: [CGDirectDisplayID: String] = [:]
            var displayNames: [CGDirectDisplayID: String] = [:]
            var probes: [CGDirectDisplayID: HiDPIProbeResult] = [:]

            for id in onlineIDs {
                let info = PrivateDisplayBridge.displayInfo(for: id)
                if let location = info.location {
                    displayLocations[id] = location
                }
                if let name = info.productName {
                    displayNames[id] = name
                }
                if !virtualMirroredIDs.contains(id) {
                    probes[id] = HiDPIController.probeInspection(
                        displayID: id,
                        isBuiltin: CGDisplayIsBuiltin(id) != 0
                    )
                }
            }

            let services = DDCService.discoverExternalServices(
                for: onlineIDs,
                reusing: existingServices,
                displayLocations: displayLocations
            )

            Task { @MainActor [weak self] in
                guard let self else { return }
                self.completeDisplayRefresh(
                    rawOnlineIDs: rawOnlineIDs,
                    onlineIDs: onlineIDs,
                    services: services,
                    probes: probes,
                    displayNames: displayNames,
                    helperStatus: helperStatus,
                    generation: generation,
                    sessionGeneration: sessionGeneration
                )
            }
        }
    }

    private func completeDisplayRefresh(
        rawOnlineIDs: [CGDirectDisplayID],
        onlineIDs: [CGDirectDisplayID],
        services: [CGDirectDisplayID: DDCService],
        probes: [CGDirectDisplayID: HiDPIProbeResult],
        displayNames: [CGDirectDisplayID: String],
        helperStatus: VirtualHiDPIHelperStatus?,
        generation: UInt64,
        sessionGeneration: UInt64
    ) {
        isDisplayRefreshInFlight = false
        hiDPIController.applyHelperStatus(helperStatus, expectedGeneration: sessionGeneration)
        hiDPIController.pruneDisconnected(onlineIDs: Set(rawOnlineIDs))
        let filteredOnlineIDs = onlineIDs.filter { !hiDPIController.isOwnedVirtualDisplay($0) }
        softwareBrightness.pruneDisconnected(onlineIDs: Set(filteredOnlineIDs))
        self.ddcServices = services

        let existingByID = Dictionary(uniqueKeysWithValues: displays.map { ($0.id, $0) })
        var nextDisplays: [ManagedDisplay] = []

        for id in filteredOnlineIDs {
            let isBuiltin = CGDisplayIsBuiltin(id) != 0
            let existing = existingByID[id]
            let persistenceKey = displayPersistenceKey(for: id)
            let isVirtualMirrored = hiDPIController.hasActiveVirtualMirror(for: id)
            let screenName = isVirtualMirrored ? nil : NSScreen.screens.first(where: { $0.displayID == id })?.localizedName
            let name = screenName ?? existing?.name ?? displayNames[id] ?? (isBuiltin ? "Built-in Display" : "External Display")

            var hiDPIState: HiDPIState
            if !isVirtualMirrored,
               let probe = probes[id],
               let seeded = hiDPIController.seedProbeIfCurrent(probe, for: id, generation: generation) {
                hiDPIState = seeded
            } else {
                hiDPIState = hiDPIController.inspect(displayID: id, isBuiltin: isBuiltin)
            }

            if isBuiltin {
                let raw = PrivateDisplayBridge.getBuiltinBrightness(for: id) ?? 0.5
                let pct = Int(round(raw * 100.0))
                nextDisplays.append(ManagedDisplay(
                    id: id,
                    name: name,
                    persistenceKey: persistenceKey,
                    controlMode: .builtin,
                    brightness: pct,
                    maxBrightness: 100,
                    hiDPI: hiDPIState
                ))
            } else {
                let initialMode: DisplayControlMode
                if let existing {
                    initialMode = existing.controlMode
                } else {
                    initialMode = services[id] != nil ? .ddc : .software
                }

                let fallbackCur = existing?.brightness ?? 100
                let fallbackMax = syncExternalAutoBrightness ? 100 : (existing?.maxBrightness ?? 100)
                nextDisplays.append(ManagedDisplay(
                    id: id,
                    name: name,
                    persistenceKey: persistenceKey,
                    controlMode: initialMode,
                    brightness: min(fallbackCur, fallbackMax),
                    maxBrightness: fallbackMax,
                    hiDPI: hiDPIState
                ))
            }
        }

        self.displays = nextDisplays
        refreshArrangementPlacement()
        for display in nextDisplays where !display.isBuiltin && (display.isSoftwareControlled || syncExternalAutoBrightness) {
            softwareBrightness.reapplyIfActive(for: display.id)
        }

        refreshBuiltinAutoBrightnessStatus()
        updateBuiltinBrightnessObserver()

        if syncExternalAutoBrightness {
            syncExternalDisplaysToBuiltin(force: true)
        }

        refreshActiveDisplay()
        if AutoBrightnessPolicy.shouldProbeHardwareDDC(autoBrightnessEnabled: syncExternalAutoBrightness) {
            refreshExternalBrightnessAsync(includeSoftwareDisplays: true)
        }

        for display in nextDisplays where !display.isBuiltin {
            if hiDPIController.shouldRestoreVirtualHiDPI(
                for: display.id,
                state: display.hiDPI,
                persistenceKey: display.persistenceKey
            ) {
                Task { @MainActor [weak self] in
                    await self?.restoreVirtualHiDPI(for: display)
                }
            }
        }

        runPendingDisplayRefreshIfNeeded()
    }

    private func restoreVirtualHiDPI(for display: ManagedDisplay) async {
        let didRestore = await hiDPIController.restoreVirtualHiDPIIfNeeded(
            for: display.id,
            state: display.hiDPI,
            displayName: display.name,
            persistenceKey: display.persistenceKey
        )
        guard didRestore else { return }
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

    /// Non-blocking async DDC probe/read for external monitors.
    /// Automatically upgrades to hardware DDC if responsive, or falls back to software gamma dimming if DDC NACKs.
    func refreshExternalBrightnessAsync(includeSoftwareDisplays: Bool = false) {
        guard AutoBrightnessPolicy.shouldProbeHardwareDDC(autoBrightnessEnabled: syncExternalAutoBrightness) else {
            return
        }

        for (id, service) in ddcServices {
            if !includeSoftwareDisplays,
               let display = displays.first(where: { $0.id == id }),
               display.isSoftwareControlled {
                continue
            }
            if inFlightDDCProbes.contains(id) {
                continue
            }
            inFlightDDCProbes.insert(id)
            let startGen = writeGeneration[id] ?? 0
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                let reading = service.readBrightness()
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.inFlightDDCProbes.remove(id)
                    guard AutoBrightnessPolicy.shouldProbeHardwareDDC(autoBrightnessEnabled: self.syncExternalAutoBrightness),
                          self.ddcServices[id] === service,
                          let idx = self.displays.firstIndex(where: { $0.id == id }) else {
                        return
                    }

                    let userModifiedInFlight = (self.writeGeneration[id] ?? 0) != startGen
                    if let reading {
                        if self.displays[idx].controlMode == .software {
                            self.softwareBrightness.restore(displayID: id)
                            self.displays[idx].controlMode = .ddc
                        }
                        if !userModifiedInFlight {
                            let clampedCur = min(reading.current, reading.max)
                            if self.displays[idx].brightness != clampedCur {
                                self.displays[idx].brightness = clampedCur
                            }
                            if self.displays[idx].maxBrightness != reading.max {
                                self.displays[idx].maxBrightness = reading.max
                            }
                        }
                    } else {
                        self.fallbackToSoftware(displayID: id, applyCurrentLevel: userModifiedInFlight)
                    }
                }
            }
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
        guard let idx = displays.firstIndex(where: { $0.id == displayID }),
              displays[idx].hiDPI.isSupported else {
            return
        }
        let display = displays[idx]
        let state = display.hiDPI
        let name = display.name
        let persistenceKey = display.persistenceKey
        suppressReconfigUntil = Date().addingTimeInterval(3.0)
        Task { @MainActor [weak self] in
            guard let self else { return }
            let didChange = await self.hiDPIController.toggleHiDPI(
                for: displayID,
                currentState: state,
                displayName: name,
                persistenceKey: persistenceKey
            )
            if didChange,
               let idx = self.displays.firstIndex(where: { $0.id == displayID }) {
                self.suppressReconfigUntil = Date().addingTimeInterval(2.0)
                self.displays[idx].hiDPI = self.hiDPIController.inspect(
                    displayID: displayID,
                    isBuiltin: self.displays[idx].isBuiltin
                )
                self.scheduleHiDPIRefresh()
            }
        }
    }

    func selectHiDPIResolution(_ option: HiDPIResolutionOption, for displayID: CGDirectDisplayID) {
        guard let idx = displays.firstIndex(where: { $0.id == displayID }),
              displays[idx].hiDPI.isSupported else {
            return
        }
        let display = displays[idx]
        if display.hiDPI.isEnabled,
           display.hiDPI.activeWidth == option.width,
           display.hiDPI.activeHeight == option.height {
            return
        }
        let state = display.hiDPI
        let name = display.name
        let persistenceKey = display.persistenceKey
        suppressReconfigUntil = Date().addingTimeInterval(3.0)
        Task { @MainActor [weak self] in
            guard let self else { return }
            let didChange = await self.hiDPIController.selectResolution(
                option,
                for: displayID,
                currentState: state,
                displayName: name,
                persistenceKey: persistenceKey
            )
            if didChange,
               let idx = self.displays.firstIndex(where: { $0.id == displayID }) {
                self.suppressReconfigUntil = Date().addingTimeInterval(2.0)
                self.displays[idx].hiDPI = self.hiDPIController.inspect(
                    displayID: displayID,
                    isBuiltin: self.displays[idx].isBuiltin
                )
                self.scheduleHiDPIRefresh()
            }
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
        if channel == .softwareGamma {
            displays[idx].maxBrightness = 100
        }
        let clamped = max(0, min(displays[idx].maxBrightness, value))
        writeGeneration[displayID, default: 0] &+= 1
        displays[idx].brightness = clamped

        switch channel {
        case .hardwareDDC:
            if let service = ddcServices[displayID] {
                service.setBrightnessCoalesced(clamped) { [weak self] in
                    Task { @MainActor [weak self] in
                        self?.fallbackToSoftware(displayID: displayID, applyCurrentLevel: true)
                    }
                }
            } else {
                fallbackToSoftware(displayID: displayID, applyCurrentLevel: true)
            }
        case .softwareGamma:
            softwareBrightness.setBrightness(
                normalized: displays[idx].normalizedBrightness,
                for: displayID,
                force: forceSoftware
            )
        }
    }

    private func fallbackToSoftware(displayID: CGDirectDisplayID, applyCurrentLevel: Bool) {
        guard let idx = displays.firstIndex(where: { $0.id == displayID }),
              !displays[idx].isBuiltin else {
            return
        }

        let wasSoftware = displays[idx].controlMode == .software
        displays[idx].controlMode = .software
        displays[idx].maxBrightness = 100
        displays[idx].brightness = max(0, min(100, displays[idx].brightness))

        if applyCurrentLevel || wasSoftware {
            softwareBrightness.setBrightness(normalized: displays[idx].normalizedBrightness, for: displayID)
        }
    }

    // MARK: - Built-in Retina Auto-Brightness Sync (Software-Only)

    func syncOffsetPercentage(for display: ManagedDisplay) -> Int? {
        offsetStore.offsetPercentage(for: display.persistenceKey)
    }

    private func handleAutoBrightnessSyncToggled(enabled: Bool) {
        if enabled {
            for idx in displays.indices where !displays[idx].isBuiltin {
                displays[idx].maxBrightness = 100
                displays[idx].brightness = 100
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
        displays[idx].maxBrightness = 100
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
        scheduleOffsetsPersistence()
    }

    /// Debounces cfprefsd writes while dragging sliders or holding brightness keys.
    private func scheduleOffsetsPersistence() {
        offsetsPersistenceTask?.cancel()
        offsetsPersistenceTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(for: .milliseconds(350))
            } catch {
                return
            }
            guard let self, !Task.isCancelled else { return }
            self.offsetsPersistenceTask = nil
            self.persistOffsetsNow()
        }
    }

    private func persistOffsetsNow() {
        UserDefaults.standard.set(offsetStore.offsets, forKey: Self.autoBrightnessOffsetsDefaultsKey)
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

    private func displayPersistenceKey(for displayID: CGDirectDisplayID) -> String {
        AutoBrightnessPolicy.displayPersistenceKey(
            vendor: CGDisplayVendorNumber(displayID),
            model: CGDisplayModelNumber(displayID),
            serial: CGDisplaySerialNumber(displayID),
            fallbackID: displayID
        )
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
        var count: UInt32 = 0
        var ids = [CGDirectDisplayID](repeating: 0, count: 16)
        guard CGGetOnlineDisplayList(16, &ids, &count) == .success else { return true }
        let currentPhysical = Set(ids.prefix(Int(count)).filter { !hiDPIController.isOwnedVirtualDisplay($0) })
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
