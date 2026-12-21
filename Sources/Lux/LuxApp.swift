import AppKit
import CoreGraphics
import LuxCore
import SwiftUI

@main
struct LuxEntry {
    static func main() {
        // Optional CLI diagnostic mode: `Lux --check`
        if CommandLine.arguments.contains("--check") {
            MainActor.assumeIsolated {
                runDiagnosticCheck()
            }
            return
        }

        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let delegate = AppDelegate()
        app.delegate = delegate
        app.run()
    }

    @MainActor
    private static func runDiagnosticCheck() {
        var count: UInt32 = 0
        var ids = [CGDirectDisplayID](repeating: 0, count: 16)
        guard CGGetOnlineDisplayList(16, &ids, &count) == .success else {
            fputs("Failed to query displays\n", stderr)
            exit(1)
        }
        let onlineIDs = Array(ids.prefix(Int(count)))
        let ddcServices = DDCService.discoverExternalServices(for: onlineIDs)
        let hiDPIController = HiDPIController()

        print("Lux Diagnostic Check — \(onlineIDs.count) display(s) online")
        print("Accessibility trusted: \(AXIsProcessTrusted())")
        print("Virtual HiDPI API available: \(VirtualDisplayBridge.isAvailable)")

        for id in onlineIDs {
            let builtin = CGDisplayIsBuiltin(id) != 0
            let name = PrivateDisplayBridge.productName(for: id) ?? (builtin ? "Built-in Display" : "External Display")
            let hiDPI = hiDPIController.inspect(displayID: id, isBuiltin: builtin)
            let hiDPISummary = formatHiDPISummary(hiDPI)
            if builtin {
                let br = PrivateDisplayBridge.getBuiltinBrightness(for: id).map { "\(Int(round($0 * 100)))%" } ?? "unavailable"
                let alc = PrivateDisplayBridge.isBuiltinAutoBrightnessEnabled(for: id).map { $0 ? "on" : "off" } ?? "unavailable"
                print("  [Built-in] id=\(id) name=\"\(name)\" brightness=\(br) autoBrightness=\(alc) \(hiDPISummary)")
            } else if let ddc = ddcServices[id] {
                if let reading = ddc.readBrightness() {
                    print("  [External/DDC] id=\(id) name=\"\(name)\" brightness=\(reading.current)/\(reading.max) \(hiDPISummary)")
                } else {
                    print("  [External/Software] id=\(id) name=\"\(name)\" ddc=unresponsive (software gamma fallback) \(hiDPISummary)")
                }
            } else {
                print("  [External/Software] id=\(id) name=\"\(name)\" ddc=not_found (software gamma fallback) \(hiDPISummary)")
            }
        }
    }

    private static func formatHiDPISummary(_ state: HiDPIState) -> String {
        let modeInfo = "mode=\(state.activeWidth)x\(state.activeHeight)(px=\(state.activePixelWidth)x\(state.activePixelHeight))"
        switch state.capability {
        case .native(let options):
            return "\(modeInfo) hiDPI=native(\(state.isEnabled ? "on" : "off"), \(options.count) modes)"
        case .virtualFallback(let presets):
            return "\(modeInfo) hiDPI=virtual(\(state.isEnabled ? "on" : "off"), \(presets.count) presets)"
        case .unsupported(let reason):
            return "\(modeInfo) hiDPI=disabled(\(reason.shortTag))"
        }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSPopoverDelegate {
    private var statusItem: NSStatusItem?
    private var popover: NSPopover?
    private var displayManager: DisplayManager?
    private var keyTap: BrightnessKeyTap?
    private var globalClickMonitor: Any?
    private var signalHandler: TerminationSignalHandler?
    private var isTerminating = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Ensure only a single instance of Lux runs at a time
        if let bundleID = Bundle.main.bundleIdentifier {
            let running = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
            if running.count > 1 {
                NSApp.terminate(nil)
                return
            }
        }

        let manager = DisplayManager()
        let tap = BrightnessKeyTap { [weak manager] direction, fine in
            manager?.handleBrightnessKey(direction: direction, fine: fine) ?? false
        }

        self.displayManager = manager
        self.keyTap = tap

        setupMenuBar(manager: manager, keyTap: tap)
        manager.start()

        // Route SIGTERM/SIGINT/SIGHUP (`kill`, `killall`, Ctrl-C from a terminal) through the
        // normal quit path so `applicationWillTerminate` cleanup (virtual HiDPI un-mirror and
        // software gamma restore) still runs instead of the default immediate termination.
        signalHandler = TerminationSignalHandler(queue: .main) { [weak self] in
            guard let self, !self.isTerminating else { return }
            NSApp.terminate(nil)
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        guard !isTerminating else { return }
        isTerminating = true
        signalHandler?.cancel()
        signalHandler = nil
        removeGlobalClickMonitor()
        keyTap?.shutdown()
        displayManager?.shutdown()
    }

    private func setupMenuBar(manager: DisplayManager, keyTap: BrightnessKeyTap) {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = item.button {
            let image = NSImage(systemSymbolName: "sun.max.fill", accessibilityDescription: "Lux")
            image?.isTemplate = true
            button.image = image
            button.action = #selector(togglePopover(_:))
            button.target = self
        }

        let hostingController = NSHostingController(
            rootView: PopoverView(
                displayManager: manager,
                keyTap: keyTap,
                onQuit: { NSApp.terminate(nil) }
            )
        )
        // NSPopover positions its window before showing, from the content view controller's
        // preferredContentSize. NSHostingController doesn't publish one with its default sizing
        // options, so on macOS 27 the popover is laid out against a 320x320 placeholder and then
        // shrunk from its top edge — leaving it detached ~100pt below the menu bar. Publishing the
        // SwiftUI ideal size keeps it anchored to the status item (and tracking later size changes).
        hostingController.sizingOptions = [.preferredContentSize]

        let popover = NSPopover()
        popover.behavior = .transient
        popover.animates = true
        popover.delegate = self
        popover.contentViewController = hostingController

        self.statusItem = item
        self.popover = popover
    }

    @objc private func togglePopover(_ sender: AnyObject?) {
        guard let popover, let button = statusItem?.button else { return }
        if popover.isShown {
            popover.performClose(nil)
        } else {
            displayManager?.refreshAllBrightness()
            displayManager?.refreshHiDPIStates()
            displayManager?.refreshActiveDisplay()
            displayManager?.refreshDisplaysIfNeeded()
            popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
            NSApp.activate(ignoringOtherApps: true)

            removeGlobalClickMonitor()
            globalClickMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.popover?.performClose(nil)
                }
            }
        }
    }

    func popoverDidClose(_ notification: Notification) {
        removeGlobalClickMonitor()
    }

    private func removeGlobalClickMonitor() {
        if let monitor = globalClickMonitor {
            NSEvent.removeMonitor(monitor)
            globalClickMonitor = nil
        }
    }
}

/// Delivers termination signals (`SIGTERM`, `SIGINT`, `SIGHUP`) to a handler on the given queue,
/// where the default disposition would otherwise kill the process immediately and skip
/// `applicationWillTerminate`. `SIGKILL` is uncatchable by design; Lux-owned virtual displays
/// are reclaimed by the OS with the process, and session-scoped display configuration reverts
/// on logout/reboot, so that path self-heals without handling.
final class TerminationSignalHandler {
    private static let handledSignals = [SIGTERM, SIGINT, SIGHUP]
    private var sources: [DispatchSourceSignal] = []

    init(queue: DispatchQueue, onTerminate: @escaping () -> Void) {
        for sig in Self.handledSignals {
            // Dispatch signal sources only fire while the signal disposition is SIG_IGN.
            signal(sig, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: sig, queue: queue)
            source.setEventHandler(handler: onTerminate)
            source.resume()
            sources.append(source)
        }
    }

    func cancel() {
        for source in sources {
            source.cancel()
        }
        sources.removeAll()
        for sig in Self.handledSignals {
            signal(sig, SIG_DFL)
        }
    }
}
