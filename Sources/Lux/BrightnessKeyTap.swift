import AppKit
import ApplicationServices
import CoreGraphics
import Foundation

/// Intercepts native macOS brightness keys (`F1`/`F2`, `F14`/`F15`) via a non-blocking `CGEventTap`.
/// Events are consumed ONLY when the active monitor is a DDC-capable external display;
/// otherwise they pass straight through to macOS so built-in Retina brightness stays 100% native.
@MainActor
final class BrightnessKeyTap: ObservableObject {
    @Published private(set) var hasAccessibilityPermission: Bool = false
    @Published private(set) var isTapActive: Bool = false

    private let onBrightnessKey: @MainActor (_ direction: Int, _ fine: Bool) -> Bool

    private var eventTap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    private var permissionTimer: Timer?
    private var consumedMediaKeys = Set<Int>()
    private var consumedVirtualKeys = Set<Int64>()

    // Media key codes inside NX_SYSDEFINED subtype 8 events
    private static let nxKeyBrightnessUp = 2
    private static let nxKeyBrightnessDown = 3

    // Virtual key codes sent by external Apple / USB keyboards
    // 144/145 = dedicated brightness up/down; 113/107 = F15/F14 (macOS default external brightness keys)
    private static let vkBrightnessUpCodes: Set<Int64> = [144, 113]
    private static let vkBrightnessDownCodes: Set<Int64> = [145, 107]

    init(onBrightnessKey: @escaping @MainActor (_ direction: Int, _ fine: Bool) -> Bool) {
        self.onBrightnessKey = onBrightnessKey
        refreshPermissionAndStart()
    }

    func shutdown() {
        permissionTimer?.invalidate()
        permissionTimer = nil
        stopTap()
    }

    func refreshPermissionAndStart() {
        let trusted = AXIsProcessTrusted()
        hasAccessibilityPermission = trusted

        if trusted {
            permissionTimer?.invalidate()
            permissionTimer = nil
            if eventTap == nil {
                startTap()
            }
        } else {
            stopTap()
            startPermissionPolling()
        }
    }

    func requestAccessibilityPermission() {
        let options = ["AXTrustedCheckOptionPrompt": true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(options)

        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
        startPermissionPolling()
    }

    private func startPermissionPolling() {
        guard permissionTimer == nil else { return }
        permissionTimer = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.refreshPermissionAndStart()
            }
        }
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
            isTapActive = false
            return
        }

        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)

        self.eventTap = tap
        self.runLoopSource = source
        self.isTapActive = true
    }

    private func stopTap() {
        if let source = runLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
            runLoopSource = nil
        }
        if let tap = eventTap {
            CGEvent.tapEnable(tap: tap, enable: false)
            eventTap = nil
        }
        isTapActive = false
    }

    fileprivate func shouldConsumeEvent(type: CGEventType, event: CGEvent) -> Bool {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let tap = eventTap {
                CGEvent.tapEnable(tap: tap, enable: true)
            }
            return false
        }

        let isFine = event.flags.contains([.maskAlternate, .maskShift])

        // 1. Standard MacBook & Apple keyboard media brightness keys (NX_SYSDEFINED, subtype 8)
        if type.rawValue == 14 {
            guard let nsEvent = NSEvent(cgEvent: event),
                  nsEvent.type == .systemDefined,
                  nsEvent.subtype.rawValue == 8 else {
                return false
            }

            let data1 = nsEvent.data1
            let keyCode = (data1 & 0xFFFF0000) >> 16
            let keyFlags = data1 & 0x0000FFFF
            let keyState = (keyFlags & 0xFF00) >> 8

            guard keyCode == Self.nxKeyBrightnessUp || keyCode == Self.nxKeyBrightnessDown else {
                return false
            }

            // Key down (0x0A) or repeat
            if keyState == 0x0A {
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

            return false
        }

        // 2. External keyboard brightness keys (144/145 and F14/F15 = 107/113)
        if type == .keyDown || type == .keyUp {
            let vk = event.getIntegerValueField(.keyboardEventKeycode)
            let isUp = Self.vkBrightnessUpCodes.contains(vk)
            let isDown = Self.vkBrightnessDownCodes.contains(vk)
            guard isUp || isDown else {
                return false
            }

            if type == .keyDown {
                // Avoid hijacking custom Command/Control shortcuts mapped to F14/F15
                if !event.flags.intersection([.maskCommand, .maskControl]).isEmpty {
                    return false
                }
                let direction = isUp ? 1 : -1
                if onBrightnessKey(direction, isFine) {
                    consumedVirtualKeys.insert(vk)
                    return true
                }
            } else if consumedVirtualKeys.remove(vk) != nil {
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
