import AppKit
import ApplicationServices
import CoreGraphics
import Foundation
import LuxCore

/// Intercepts native macOS brightness keys (`F1`/`F2`, `F14`/`F15`) via a `CGEventTap`.
/// Events are consumed only when the active monitor is an external display; otherwise they pass
/// through to macOS, which controls the built-in display.
@MainActor
final class BrightnessKeyTap: ObservableObject {
    typealias KeyHandler = @MainActor (
        _ target: BrightnessKeyRoute.Target,
        _ direction: Int,
        _ fine: Bool
    ) -> Void

    @Published private(set) var hasAccessibilityPermission: Bool = false
    @Published private(set) var isTapActive: Bool = false

    private let route: BrightnessKeyRoute
    private let onBrightnessKey: KeyHandler

    private var worker: KeyTapWorker?
    private var permissionTimer: Timer?
    private var permissionPollDeadline: Date?
    private var accessibilityObserver: NSObjectProtocol?

    init(route: BrightnessKeyRoute, onBrightnessKey: @escaping KeyHandler) {
        self.route = route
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
            if worker == nil {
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
                MainActor.assumeIsolated {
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
            MainActor.assumeIsolated {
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
        let handler = onBrightnessKey
        worker = KeyTapWorker(route: route) { target, direction, fine in
            // The main queue keeps the order of the key presses.
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    handler(target, direction, fine)
                }
            }
        }
        if worker == nil {
            LuxLog.input.error("Cannot create the brightness key event tap")
        }
        let isActive = worker != nil
        if isTapActive != isActive { isTapActive = isActive }
    }

    private func stopTap() {
        worker?.stop()
        worker = nil
        if isTapActive { isTapActive = false }
    }
}

/// Runs the event tap on its own thread. Every key press on the Mac waits for this tap, so it must
/// never wait for the main thread.
private final class KeyTapWorker: @unchecked Sendable {
    typealias PressHandler = @Sendable (BrightnessKeyRoute.Target, _ direction: Int, _ fine: Bool) -> Void

    private let route: BrightnessKeyRoute
    private let onPress: PressHandler
    /// Set once in `init`, before the thread starts.
    private var tap: CFMachPort?
    /// Used only on the tap thread.
    private var consumedKeys: Set<Int64> = []

    init?(route: BrightnessKeyRoute, onPress: @escaping PressHandler) {
        self.route = route
        self.onPress = onPress

        let mask = CGEventMask(1) << BrightnessKeyDecoder.systemDefinedEventType
            | CGEventMask(1) << CGEventType.keyDown.rawValue
            | CGEventMask(1) << CGEventType.keyUp.rawValue
        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: mask,
            callback: brightnessTapCallback,
            userInfo: Unmanaged.passUnretained(self).toOpaque()
        ) else {
            return nil
        }
        self.tap = tap

        // The thread retains `self` until its run loop ends, so the callback pointer stays valid.
        let thread = Thread { [self] in run() }
        thread.name = "com.phalla.lux.key-tap"
        thread.qualityOfService = .userInteractive
        thread.start()
    }

    /// Invalidating the port removes the only run loop source, which ends the run loop.
    func stop() {
        guard let tap else { return }
        CGEvent.tapEnable(tap: tap, enable: false)
        CFMachPortInvalidate(tap)
    }

    private func run() {
        guard let tap, let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0) else { return }
        CFRunLoopAddSource(CFRunLoopGetCurrent(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        CFRunLoopRun()
    }

    fileprivate func shouldConsume(type: CGEventType, event: CGEvent) -> Bool {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let tap, CFMachPortIsValid(tap) {
                CGEvent.tapEnable(tap: tap, enable: true)
            }
            return false
        }

        switch BrightnessKeyDecoder.decode(type: type, event: event) {
        case .press(let key, let direction, let fine):
            guard let target = route.resolve() else { return false }
            onPress(target, direction, fine)
            guard !target.isBuiltin else { return false }
            consumedKeys.insert(key)
            return true
        case .release(let key):
            // Consume the release only if the press was consumed.
            return consumedKeys.remove(key) != nil
        case nil:
            return false
        }
    }
}

private func brightnessTapCallback(
    _ proxy: CGEventTapProxy,
    _ type: CGEventType,
    _ event: CGEvent,
    _ userInfo: UnsafeMutableRawPointer?
) -> Unmanaged<CGEvent>? {
    guard let userInfo else { return Unmanaged.passUnretained(event) }
    let worker = Unmanaged<KeyTapWorker>.fromOpaque(userInfo).takeUnretainedValue()
    return worker.shouldConsume(type: type, event: event) ? nil : Unmanaged.passUnretained(event)
}
