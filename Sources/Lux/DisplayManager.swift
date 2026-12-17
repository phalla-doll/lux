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
    var controlMode: DisplayControlMode
    var brightness: Int
    var maxBrightness: Int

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
    private var writeGeneration: [CGDirectDisplayID: UInt64] = [:]
    private var reconfigWorkItem: DispatchWorkItem?
    private var workspaceObservers: [NSObjectProtocol] = []
    private let hud = BrightnessHUDController()
    private let softwareBrightness = SoftwareBrightnessController()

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
        softwareBrightness.restoreAll()
    }

    // MARK: - Discovery & Refresh

    func refreshDisplays() {
        var count: UInt32 = 0
        var ids = [CGDirectDisplayID](repeating: 0, count: 16)
        guard CGGetOnlineDisplayList(16, &ids, &count) == .success else { return }
        let onlineIDs = Array(ids.prefix(Int(count)))

        softwareBrightness.pruneDisconnected(onlineIDs: Set(onlineIDs))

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
                    controlMode: .builtin,
                    brightness: pct,
                    maxBrightness: 100
                ))
            } else {
                let existing = existingByID[id]
                let initialMode: DisplayControlMode
                if let existing {
                    initialMode = existing.controlMode
                } else {
                    initialMode = services[id] != nil ? .ddc : .software
                }

                let fallbackCur = existing?.brightness ?? 100
                let fallbackMax = existing?.maxBrightness ?? 100
                nextDisplays.append(ManagedDisplay(
                    id: id,
                    name: name,
                    controlMode: initialMode,
                    brightness: fallbackCur,
                    maxBrightness: fallbackMax
                ))
            }
        }

        self.displays = nextDisplays
        for display in nextDisplays where display.isSoftwareControlled {
            softwareBrightness.reapplyIfActive(for: display.id)
        }

        refreshActiveDisplay()
        refreshExternalBrightnessAsync(includeSoftwareDisplays: true)
    }

    func refreshBuiltinBrightness() {
        for idx in displays.indices where displays[idx].isBuiltin {
            if let raw = PrivateDisplayBridge.getBuiltinBrightness(for: displays[idx].id) {
                let pct = Int(round(raw * 100.0))
                if displays[idx].brightness != pct {
                    displays[idx].brightness = pct
                }
            }
        }
    }

    /// Non-blocking async DDC probe/read for external monitors.
    /// Automatically upgrades to hardware DDC if responsive, or falls back to software gamma dimming if DDC NACKs.
    func refreshExternalBrightnessAsync(includeSoftwareDisplays: Bool = false) {
        for (id, service) in ddcServices {
            if !includeSoftwareDisplays,
               let display = displays.first(where: { $0.id == id }),
               display.isSoftwareControlled {
                continue
            }
            let startGen = writeGeneration[id] ?? 0
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                let reading = service.readBrightness()
                Task { @MainActor [weak self] in
                    guard let self,
                          let idx = self.displays.firstIndex(where: { $0.id == id }) else {
                        return
                    }

                    if let reading {
                        if self.displays[idx].controlMode == .software {
                            self.softwareBrightness.restore(displayID: id)
                            self.displays[idx].controlMode = .ddc
                        }
                        if (self.writeGeneration[id] ?? 0) == startGen {
                            let clampedCur = min(reading.current, reading.max)
                            if self.displays[idx].brightness != clampedCur {
                                self.displays[idx].brightness = clampedCur
                            }
                            if self.displays[idx].maxBrightness != reading.max {
                                self.displays[idx].maxBrightness = reading.max
                            }
                        }
                    } else {
                        let userModifiedInFlight = (self.writeGeneration[id] ?? 0) != startGen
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
        let closest = NSScreen.screens.min { a, b in
            BrightnessMath.distanceSquared(from: mouse, to: a.frame)
                < BrightnessMath.distanceSquared(from: mouse, to: b.frame)
        }
        return closest?.displayID
    }

    private func focusedWindowDisplayID() -> CGDirectDisplayID? {
        let systemWide = AXUIElementCreateSystemWide()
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
              AXValueGetValue(sizeVal, .cgSize, &size) else {
            return nil
        }

        let primaryHeight = CGDisplayBounds(CGMainDisplayID()).height
        guard let center = BrightnessMath.cocoaWindowCenter(
            quartzOrigin: origin,
            size: size,
            primaryScreenHeight: primaryHeight
        ) else {
            return nil
        }

        if let screen = NSScreen.screens.first(where: { $0.frame.contains(center) }) {
            return screen.displayID
        }
        return nil
    }

    // MARK: - Brightness Control

    /// Handles a native brightness key press. Returns `true` if Lux handled and consumed the event
    /// (active monitor is an external monitor), or `false` to pass through to macOS (built-in display).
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

        let nextValue = BrightnessMath.steppedBrightness(
            current: target.brightness,
            max: target.maxBrightness,
            direction: direction,
            fine: fine
        )

        applyExternalBrightness(nextValue, at: idx)

        let screen = NSScreen.screens.first(where: { $0.displayID == target.id })
        hud.show(
            displayName: target.name,
            normalizedValue: displays[idx].normalizedBrightness,
            percentage: displays[idx].percentage,
            on: screen
        )
        return true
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
        }
    }

    private func applyExternalBrightness(_ value: Int, at idx: Int) {
        let displayID = displays[idx].id
        let clamped = max(0, min(displays[idx].maxBrightness, value))
        writeGeneration[displayID, default: 0] &+= 1
        displays[idx].brightness = clamped

        switch displays[idx].controlMode {
        case .ddc:
            if let service = ddcServices[displayID] {
                service.setBrightnessCoalesced(clamped) { [weak self] in
                    Task { @MainActor [weak self] in
                        self?.fallbackToSoftware(displayID: displayID, applyCurrentLevel: true)
                    }
                }
            } else {
                fallbackToSoftware(displayID: displayID, applyCurrentLevel: true)
            }
        case .software:
            softwareBrightness.setBrightness(normalized: displays[idx].normalizedBrightness, for: displayID)
        case .builtin:
            break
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
