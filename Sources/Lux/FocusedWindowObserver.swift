import AppKit
import ApplicationServices
import LuxCore

/// Reports when the frontmost app changes its focused window or moves a window, so Window mode
/// knows the active display before a brightness key is pressed.
@MainActor
final class FocusedWindowObserver {
    private let onChange: @MainActor () -> Void
    private let queue = DispatchQueue(label: "com.phalla.lux.focus-observer", qos: .userInitiated)
    private var observer: AXObserver?
    private var observedPID: pid_t?
    private var generation: UInt64 = 0
    private var pendingChange: DispatchWorkItem?

    init(onChange: @escaping @MainActor () -> Void) {
        self.onChange = onChange
    }

    func observeFrontmostApplication() {
        guard AXIsProcessTrusted(),
              let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier,
              pid != ProcessInfo.processInfo.processIdentifier else {
            stop()
            return
        }
        guard pid != observedPID else { return }
        stop()
        observedPID = pid
        let expected = generation
        let context = SendableContext(pointer: Unmanaged.passUnretained(self).toOpaque())

        // Registration waits for the target app, so it must not run on the main thread.
        queue.async { [weak self] in
            var created: AXObserver?
            guard AXObserverCreate(pid, focusedWindowCallback, &created) == .success, let created else { return }
            let app = AXUIElementCreateApplication(pid)
            AXUIElementSetMessagingTimeout(app, 0.25)
            var isRegistered = false
            for name in [kAXFocusedWindowChangedNotification, kAXWindowMovedNotification] {
                if AXObserverAddNotification(created, app, name as CFString, context.pointer) == .success {
                    isRegistered = true
                }
            }
            let box = SendableObserver(observer: created)
            let didRegister = isRegistered
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, self.generation == expected else { return }
                    guard didRegister else {
                        // The app is still starting or does not support Accessibility. Try again
                        // the next time it is activated.
                        self.observedPID = nil
                        return
                    }
                    self.observer = box.observer
                    CFRunLoopAddSource(
                        CFRunLoopGetMain(),
                        AXObserverGetRunLoopSource(box.observer),
                        .commonModes
                    )
                    self.onChange()
                }
            }
        }
    }

    func stop() {
        generation &+= 1
        observedPID = nil
        pendingChange?.cancel()
        pendingChange = nil
        if let observer {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes)
        }
        observer = nil
    }

    /// Groups the notifications that a window sends while it is dragged.
    fileprivate func noteChange() {
        guard pendingChange == nil else { return }
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                self?.pendingChange = nil
                self?.onChange()
            }
        }
        pendingChange = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1, execute: work)
    }
}

private struct SendableContext: @unchecked Sendable {
    let pointer: UnsafeMutableRawPointer
}

private struct SendableObserver: @unchecked Sendable {
    let observer: AXObserver
}

private func focusedWindowCallback(
    _ observer: AXObserver,
    _ element: AXUIElement,
    _ notification: CFString,
    _ context: UnsafeMutableRawPointer?
) {
    guard let context else { return }
    let address = UInt(bitPattern: context)
    // The run loop source is on the main run loop, so this callback runs on the main thread.
    MainActor.assumeIsolated {
        guard let pointer = UnsafeMutableRawPointer(bitPattern: address) else { return }
        Unmanaged<FocusedWindowObserver>.fromOpaque(pointer).takeUnretainedValue().noteChange()
    }
}
