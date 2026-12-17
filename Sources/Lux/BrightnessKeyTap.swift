import AppKit
import ApplicationServices
import CoreGraphics
import Foundation

/// Intercepts native macOS brightness keys (`F1`/`F2`, `F14`/`F15`) via a non-blocking `CGEventTap`.
/// Events are consumed ONLY when the active monitor is an external display;
/// otherwise they pass straight through to macOS so built-in Retina brightness stays 100% native.
@MainActor
final class BrightnessKeyTap: ObservableObject {
    @Published private(set) var hasAccessibilityPermission: Bool = false
    @Published private(set) var isTapActive: Bool = false

    private let onBrightnessKey: @MainActor (_ direction: Int, _ fine: Bool) -> Bool

    private var eventTap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    private var permissionTimer: Timer?
    private var permissionPollDeadline: Date?
    private var accessibilityObserver: NSObjectProtocol?
    private var consumedMediaKeys = Set<Int>()
    private var consumedVirtualKeys = Set<Int64>()

    // Media key codes inside NX_SYSDEFINED subtype 8 events
    private static let nxKeyBrightnessUp = 2
    private static let nxKeyBrightnessDown = 3

    // Virtual key codes sent by external Apple / USB keyboards:
    // 144/145 = dedicated brightness up/down; 113/107 = F15/F14 (macOS default external brightness keys)
    private static let vkBrightnessUp1: Int64 = 144
    private static let vkBrightnessUp2: Int64 = 113
    private static let vkBrightnessDown1: Int64 = 145
    private static let vkBrightnessDown2: Int64 = 107

    init(onBrightnessKey: @escaping @MainActor (_ direction: Int, _ fine: Bool) -> Bool) {
        self.onBrightnessKey = onBrightnessKey
        observeAccessibilityChanges()
        refreshPermissionAndStart()
    }

    func shutdown() {
        stopPermissionPolling()
        if let observer = accessibilityObserver {
            DistributedNotificationCenter.default().removeObserver(observer)
            accessibilityObserver = nil
        }
        stopTap()
    }

    func refreshPermissionAndStart() {
        let trusted = AXIsProcessTrusted()
        if hasAccessibilityPermission != trusted {
            hasAccessibilityPermission = trusted
        }

        if trusted {
            stopPermissionPolling()
            if eventTap == nil {
                startTap()
            }
        } else {
            stopTap()
        }
    }

    func requestAccessibilityPermission() {
        let options = ["AXTrustedCheckOptionPrompt": true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(options)

        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
        startBoundedPermissionPolling(duration: 90)
    }

    /// Listens for macOS Accessibility permission changes with zero idle CPU wakeups.
    private func observeAccessibilityChanges() {
        accessibilityObserver = DistributedNotificationCenter.default().addObserver(
            forName: Notification.Name("com.apple.accessibility.api"),
            object: nil,
            queue: .main
        ) { [weak self] _ in
            // System notification can fire slightly before AXIsProcessTrusted() reflects the update.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in
                Task { @MainActor [weak self] in
                    self?.refreshPermissionAndStart()
                }
            }
        }
    }

    /// Short-lived fallback poll only while the user is actively granting Accessibility access.
    private func startBoundedPermissionPolling(duration: TimeInterval) {
        permissionPollDeadline = Date().addingTimeInterval(duration)
        guard permissionTimer == nil else { return }

        let timer = Timer(timeInterval: 1.5, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.refreshPermissionAndStart()
                if let deadline = self.permissionPollDeadline, Date() >= deadline {
                    self.stopPermissionPolling()
                }
            }
        }
        timer.tolerance = 0.3
        RunLoop.main.add(timer, forMode: .common)
        permissionTimer = timer
    }

    private func stopPermissionPolling() {
        permissionTimer?.invalidate()
        permissionTimer = nil
        permissionPollDeadline = nil
    }

    private func startTap() {
        let sysDefinedMask = CGEventMask(1) << 14 // NX_SYSDEFINED
        let keyDownMask = CGEventMask(1) << CGEventType.keyDown.rawValue
        let keyUpMask = CGEventMask(1) << CGEventType.keyUp.rawValue
        let mask = sysDefinedMask | keyDownMask | keyUpMask

        let userInfo = Unmanaged.passUnretained(self).toOpaque()
        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: mask,
            callback: brightnessTapCallback,
            userInfo: userInfo
        ) else {
            if isTapActive { isTapActive = false }
            return
        }

        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)

        self.eventTap = tap
        self.runLoopSource = source
        if !isTapActive { isTapActive = true }
    }

    private func stopTap() {
        if let source = runLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
            runLoopSource = nil
        }
        if let tap = eventTap {
            CGEvent.tapEnable(tap: tap, enable: false)
            CFMachPortInvalidate(tap)
            eventTap = nil
        }
        if isTapActive { isTapActive = false }
    }

    fileprivate func shouldConsumeEvent(type: CGEventType, event: CGEvent) -> Bool {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let tap = eventTap {
                CGEvent.tapEnable(tap: tap, enable: true)
            }
            return false
        }

        // Fast path for normal typing: check virtual key code with zero allocations or hashing.
        if type == .keyDown || type == .keyUp {
            let vk = event.getIntegerValueField(.keyboardEventKeycode)
            let isUp = (vk == Self.vkBrightnessUp1 || vk == Self.vkBrightnessUp2)
            let isDown = (vk == Self.vkBrightnessDown1 || vk == Self.vkBrightnessDown2)
            guard isUp || isDown else {
                return false
            }

            if type == .keyDown {
                let flags = event.flags
                // Avoid hijacking custom Command/Control shortcuts mapped to F14/F15
                if !flags.intersection([.maskCommand, .maskControl]).isEmpty {
                    return false
                }
                let isFine = flags.contains([.maskAlternate, .maskShift])
                let direction = isUp ? 1 : -1
                if onBrightnessKey(direction, isFine) {
                    consumedVirtualKeys.insert(vk)
                    return true
                }
            } else if consumedVirtualKeys.remove(vk) != nil {
                return true
            }
            return false
        }

        // Standard MacBook & Apple keyboard media brightness keys (NX_SYSDEFINED, subtype 8)
        if type.rawValue == 14 {
            guard let nsEvent = NSEvent(cgEvent: event),
                  nsEvent.type == .systemDefined,
                  nsEvent.subtype.rawValue == 8 else {
                return false
            }

            let data1 = nsEvent.data1
            let keyCode = (data1 & 0xFFFF0000) >> 16
            guard keyCode == Self.nxKeyBrightnessUp || keyCode == Self.nxKeyBrightnessDown else {
                return false
            }

            let keyFlags = data1 & 0x0000FFFF
            let keyState = (keyFlags & 0xFF00) >> 8

            // Key down (0x0A) or repeat
            if keyState == 0x0A {
                let isFine = event.flags.contains([.maskAlternate, .maskShift])
                let direction = keyCode == Self.nxKeyBrightnessUp ? 1 : -1
                if onBrightnessKey(direction, isFine) {
                    consumedMediaKeys.insert(keyCode)
                    return true
                }
                return false
            }

            // Key up (0x0B): consume matching key-up if we consumed key-down
            if keyState == 0x0B, consumedMediaKeys.remove(keyCode) != nil {
                return true
            }
        }

        return false
    }
}

private struct SendableEventBox: @unchecked Sendable {
    let event: CGEvent
}

private func brightnessTapCallback(
    _ proxy: CGEventTapProxy,
    _ type: CGEventType,
    _ event: CGEvent,
    _ userInfo: UnsafeMutableRawPointer?
) -> Unmanaged<CGEvent>? {
    guard let userInfo else { return Unmanaged.passUnretained(event) }
    let tap = Unmanaged<BrightnessKeyTap>.fromOpaque(userInfo).takeUnretainedValue()
    let box = SendableEventBox(event: event)
    // Safe: the run loop source is registered on CFRunLoopGetMain(), so callbacks execute on the main thread.
    let consumed = MainActor.assumeIsolated {
        tap.shouldConsumeEvent(type: type, event: box.event)
    }
    return consumed ? nil : Unmanaged.passUnretained(event)
}
