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
        guard let rawOnlineIDs = DisplaySystem.onlineDisplayIDs() else {
            fputs("Failed to query displays\n", stderr)
            exit(1)
        }
        let hiDPIController = HiDPIController()
        hiDPIController.syncWithHelperSync()
        let onlineIDs = rawOnlineIDs.filter { !hiDPIController.isOwnedVirtualDisplay($0) }
        let ddcServices = DDCService.discoverExternalServices(for: onlineIDs)

        print("Lux Diagnostic Check — \(onlineIDs.count) display(s) online")
        print("Accessibility trusted: \(AXIsProcessTrusted())")
        print("Virtual HiDPI API available: \(VirtualDisplayBridge.isAvailable)")
        if let helperPID = hiDPIController.activeHelperPID {
            print("Virtual HiDPI helper: running (pid=\(helperPID), \(hiDPIController.activeVirtualSessionCount) active session(s))")
        } else {
            print("Virtual HiDPI helper: not running")
        }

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
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var statusItem: NSStatusItem?
    private var panel: MenuBarPanel?
    private var panelRootView: MenuBarPanelRootView?
    private var hostingController: MenuBarHostingController<PopoverView>?
    private var displayManager: DisplayManager?
    private var keyTap: BrightnessKeyTap?
    private var globalClickMonitor: Any?
    private var appResignObserver: NSObjectProtocol?
    private var signalHandler: TerminationSignalHandler?
    private var appInstanceLock: ProcessFileLock?
    private var isTerminating = false
    private var isPanelShown = false
    private var isUpdatingPanelFrame = false

    private static let panelCornerRadius: CGFloat = 22
    private static let panelVerticalGap: CGFloat = 6
    private static let panelHorizontalMargin: CGFloat = 8
    private static let shadowInsets = NSEdgeInsets(top: 6, left: 24, bottom: 30, right: 24)

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Ensure only a single GUI instance of Lux runs at a time, independent of any
        // standalone `LuxHiDPIHelper` background process.
        guard let lock = ProcessFileLock(path: VirtualHiDPIPaths.appLockPath) else {
            NSApp.terminate(nil)
            return
        }
        self.appInstanceLock = lock

        let manager = DisplayManager()
        let tap = BrightnessKeyTap(route: manager.keyRoute) { [weak manager] target, direction, fine in
            manager?.handleBrightnessKey(target: target, direction: direction, fine: fine)
        }

        self.displayManager = manager
        self.keyTap = tap

        setupMenuBar(manager: manager, keyTap: tap)
        manager.start()

        // Route SIGTERM/SIGINT/SIGHUP (`kill`, `killall`, Ctrl-C from a terminal) through the
        // normal quit path so `applicationWillTerminate` cleanup (software gamma restore and
        // observer teardown) runs cleanly while leaving helper-owned Virtual HiDPI intact.
        signalHandler = TerminationSignalHandler(queue: .main) { [weak self] in
            MainActor.assumeIsolated {
                guard let self, !self.isTerminating else { return }
                NSApp.terminate(nil)
            }
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        guard !isTerminating else { return }
        isTerminating = true
        signalHandler?.cancel()
        signalHandler = nil
        closePanel()
        removeDismissObservers()
        keyTap?.shutdown()
        displayManager?.shutdown()
        appInstanceLock?.release()
        appInstanceLock = nil
    }

    private func setupMenuBar(manager: DisplayManager, keyTap: BrightnessKeyTap) {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = item.button {
            let image = NSImage(systemSymbolName: "sun.max.fill", accessibilityDescription: "Lux")
            image?.isTemplate = true
            button.image = image
            button.action = #selector(togglePanel(_:))
            button.target = self
        }

        self.statusItem = item
    }

    @objc private func togglePanel(_ sender: AnyObject?) {
        if isPanelShown {
            closePanel()
        } else {
            showPanel()
        }
    }

    private func showPanel() {
        guard let button = statusItem?.button,
              let displayManager,
              let keyTap
        else { return }

        displayManager.refreshAllBrightness()
        displayManager.refreshHiDPIStates()
        displayManager.refreshActiveDisplay()
        displayManager.refreshDisplaysIfNeeded()

        let panel = ensurePanel()
        let hosting = MenuBarHostingController(
            rootView: PopoverView(
                displayManager: displayManager,
                keyTap: keyTap,
                onQuit: { NSApp.terminate(nil) }
            )
        )
        hosting.sizingOptions = [.preferredContentSize]
        hosting.view.autoresizingMask = [.width, .height]
        hosting.onPreferredSizeChange = { [weak self] newSize in
            self?.resizeOpenPanel(to: newSize)
        }

        // Measure the SwiftUI content before showing so the panel opens at its exact final frame.
        hosting.view.layoutSubtreeIfNeeded()
        let contentSize = hosting.view.fittingSize

        attachContentView(hosting.view, size: contentSize)
        self.hostingController = hosting

        let frame = panelFrame(for: contentSize, relativeTo: button)
        isUpdatingPanelFrame = true
        panel.setFrame(frame, display: true)
        isUpdatingPanelFrame = false

        isPanelShown = true
        panel.alphaValue = 0
        panel.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)

        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.10
            ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
            panel.animator().alphaValue = 1
        }

        installDismissObservers()
    }

    private func closePanel() {
        guard isPanelShown else { return }
        isPanelShown = false
        removeDismissObservers()

        panel?.orderOut(nil)
        detachContentView()
        hostingController = nil
    }

    private func ensurePanel() -> MenuBarPanel {
        if let panel { return panel }

        let panel = MenuBarPanel(
            contentRect: NSRect(x: 0, y: 0, width: 328, height: 240),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.isOpaque = false
        panel.backgroundColor = .clear
        // Disable WindowServer's rectangular borderless window shadow/outline (which draws a
        // sharp 1px square border around rounded glass corners on macOS 26/27); MenuBarPanelRootView
        // renders a rounded drop shadow that follows the 22pt corner radius cleanly.
        panel.hasShadow = false
        panel.isMovable = false
        panel.hidesOnDeactivate = false
        panel.level = .statusBar
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        panel.onCancel = { [weak self] in
            self?.closePanel()
        }

        let backdrop: NSView
        if #available(macOS 26.0, *) {
            let glass = NSGlassEffectView(frame: .zero)
            glass.style = .regular
            glass.cornerRadius = Self.panelCornerRadius
            // Tint the glass toward dark charcoal in Dark Mode (matching macOS Control Center
            // menu-bar panels) so text stays legible even over pure-white app windows.
            glass.tintColor = NSColor(name: nil) { appearance in
                let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
                return isDark
                    ? NSColor(srgbRed: 0.13, green: 0.13, blue: 0.14, alpha: 0.62)
                    : NSColor(srgbRed: 0.96, green: 0.96, blue: 0.97, alpha: 0.58)
            }
            backdrop = glass
        } else {
            let effect = NSVisualEffectView(frame: .zero)
            effect.material = .hudWindow
            effect.state = .active
            effect.blendingMode = .behindWindow
            effect.wantsLayer = true
            effect.layer?.cornerRadius = Self.panelCornerRadius
            effect.layer?.cornerCurve = .continuous
            effect.layer?.masksToBounds = true
            backdrop = effect
        }

        let rootView = MenuBarPanelRootView(
            backdropView: backdrop,
            cornerRadius: Self.panelCornerRadius,
            shadowInsets: Self.shadowInsets
        )
        rootView.autoresizingMask = [.width, .height]
        panel.contentView = rootView
        self.panelRootView = rootView
        self.panel = panel
        return panel
    }

    private func attachContentView(_ view: NSView, size: NSSize) {
        view.frame = NSRect(origin: .zero, size: size)
        guard let backdrop = panelRootView?.backdropView else { return }
        if #available(macOS 26.0, *), let glass = backdrop as? NSGlassEffectView {
            glass.contentView = view
        } else {
            backdrop.subviews.forEach { $0.removeFromSuperview() }
            backdrop.addSubview(view)
        }
    }

    private func detachContentView() {
        guard let backdrop = panelRootView?.backdropView else { return }
        if #available(macOS 26.0, *), let glass = backdrop as? NSGlassEffectView {
            glass.contentView = nil
        } else {
            backdrop.subviews.forEach { $0.removeFromSuperview() }
        }
    }

    private func panelFrame(for size: NSSize, relativeTo button: NSStatusBarButton) -> NSRect {
        let screen = button.window?.screen ?? NSScreen.main ?? NSScreen.screens.first
        let visibleFrame = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)

        let buttonRect: NSRect
        if let buttonWindow = button.window {
            buttonRect = buttonWindow.convertToScreen(button.convert(button.bounds, to: nil))
        } else {
            buttonRect = NSRect(x: visibleFrame.maxX - 40, y: visibleFrame.maxY, width: 28, height: 22)
        }

        let cardWidth = ceil(size.width)
        let cardHeight = ceil(size.height)
        let minX = visibleFrame.minX + Self.panelHorizontalMargin
        let maxX = max(minX, visibleFrame.maxX - cardWidth - Self.panelHorizontalMargin)
        let cardX = round(min(max(buttonRect.midX - cardWidth / 2, minX), maxX))

        let cardTopY = min(buttonRect.minY, visibleFrame.maxY) - Self.panelVerticalGap
        let cardY = round(max(visibleFrame.minY + Self.panelHorizontalMargin, cardTopY - cardHeight))
        return paddedFrame(forCard: NSRect(x: cardX, y: cardY, width: cardWidth, height: cardHeight))
    }

    private func resizeOpenPanel(to newSize: NSSize) {
        guard isPanelShown, !isUpdatingPanelFrame, let panel else { return }
        let targetWidth = ceil(newSize.width)
        let targetHeight = ceil(newSize.height)
        let currentCard = cardFrame(fromPadded: panel.frame)
        guard abs(currentCard.width - targetWidth) > 0.5 || abs(currentCard.height - targetHeight) > 0.5 else { return }

        let visibleFrame = panel.screen?.visibleFrame ?? NSScreen.main?.visibleFrame
        let cardTopY = currentCard.maxY
        var cardX = currentCard.minX
        var cardY = round(cardTopY - targetHeight)
        if let visibleFrame {
            let minX = visibleFrame.minX + Self.panelHorizontalMargin
            let maxX = max(minX, visibleFrame.maxX - targetWidth - Self.panelHorizontalMargin)
            cardX = round(min(max(cardX, minX), maxX))
            cardY = round(max(visibleFrame.minY + Self.panelHorizontalMargin, cardY))
        }

        let newFrame = paddedFrame(forCard: NSRect(x: cardX, y: cardY, width: targetWidth, height: targetHeight))
        isUpdatingPanelFrame = true
        panel.setFrame(newFrame, display: true)
        isUpdatingPanelFrame = false
    }

    private func paddedFrame(forCard card: NSRect) -> NSRect {
        NSRect(
            x: card.minX - Self.shadowInsets.left,
            y: card.minY - Self.shadowInsets.bottom,
            width: card.width + Self.shadowInsets.left + Self.shadowInsets.right,
            height: card.height + Self.shadowInsets.top + Self.shadowInsets.bottom
        )
    }

    private func cardFrame(fromPadded padded: NSRect) -> NSRect {
        NSRect(
            x: padded.minX + Self.shadowInsets.left,
            y: padded.minY + Self.shadowInsets.bottom,
            width: padded.width - Self.shadowInsets.left - Self.shadowInsets.right,
            height: padded.height - Self.shadowInsets.top - Self.shadowInsets.bottom
        )
    }

    private func installDismissObservers() {
        removeDismissObservers()
        globalClickMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.closePanel()
            }
        }
        appResignObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didResignActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.closePanel()
            }
        }
    }

    private func removeDismissObservers() {
        if let monitor = globalClickMonitor {
            NSEvent.removeMonitor(monitor)
            globalClickMonitor = nil
        }
        if let observer = appResignObserver {
            NotificationCenter.default.removeObserver(observer)
            appResignObserver = nil
        }
    }
}

/// Transparent host view that positions the rounded glass backdrop inside shadow padding and
/// renders a rounded drop shadow masked cleanly outside the card (preventing any shadow bleed
/// through translucent glass or square borderless window outlines).
private final class MenuBarPanelRootView: NSView {
    let backdropView: NSView
    private let cornerRadius: CGFloat
    private let shadowInsets: NSEdgeInsets
    private let shadowHostLayer = CALayer()
    private let shadowLayer = CALayer()
    private let shadowMaskLayer = CAShapeLayer()

    init(backdropView: NSView, cornerRadius: CGFloat, shadowInsets: NSEdgeInsets) {
        self.backdropView = backdropView
        self.cornerRadius = cornerRadius
        self.shadowInsets = shadowInsets
        super.init(frame: .zero)

        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor
        layer?.masksToBounds = false

        shadowMaskLayer.fillRule = .evenOdd
        shadowHostLayer.mask = shadowMaskLayer
        shadowHostLayer.zPosition = -1

        shadowLayer.shadowColor = NSColor.black.cgColor
        shadowLayer.shadowOpacity = 0.26
        shadowLayer.shadowRadius = 14
        shadowLayer.shadowOffset = CGSize(width: 0, height: -5)
        shadowHostLayer.addSublayer(shadowLayer)

        addSubview(backdropView)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layout() {
        super.layout()
        if shadowHostLayer.superlayer == nil, let rootLayer = layer {
            rootLayer.insertSublayer(shadowHostLayer, at: 0)
        }
        let cardRect = NSRect(
            x: shadowInsets.left,
            y: shadowInsets.bottom,
            width: max(0, bounds.width - shadowInsets.left - shadowInsets.right),
            height: max(0, bounds.height - shadowInsets.top - shadowInsets.bottom)
        )
        backdropView.frame = cardRect

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        shadowHostLayer.frame = bounds
        shadowLayer.frame = bounds
        shadowMaskLayer.frame = bounds

        let radius = min(cornerRadius, min(cardRect.width, cardRect.height) / 2)
        let roundedPath = CGPath(roundedRect: cardRect, cornerWidth: radius, cornerHeight: radius, transform: nil)
        shadowLayer.shadowPath = roundedPath

        let cutout = CGMutablePath()
        cutout.addRect(bounds)
        cutout.addPath(roundedPath)
        shadowMaskLayer.path = cutout
        CATransaction.commit()
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        let cardRect = backdropView.frame
        guard cardRect.contains(point) else { return nil }
        let radius = min(cornerRadius, min(cardRect.width, cardRect.height) / 2)
        guard NSBezierPath(roundedRect: cardRect, xRadius: radius, yRadius: radius).contains(point) else {
            return nil
        }
        return super.hitTest(point)
    }
}

private final class MenuBarPanel: NSPanel {
    var onCancel: (() -> Void)?

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    override func cancelOperation(_ sender: Any?) {
        onCancel?()
    }
}

private final class MenuBarHostingController<Content: View>: NSHostingController<Content> {
    var onPreferredSizeChange: ((NSSize) -> Void)?
    private var lastReportedSize: NSSize = .zero

    override func viewDidLayout() {
        super.viewDidLayout()
        let size = view.fittingSize
        guard size.width > 0, size.height > 0,
              abs(size.width - lastReportedSize.width) > 0.5 || abs(size.height - lastReportedSize.height) > 0.5
        else { return }
        lastReportedSize = size
        onPreferredSizeChange?(size)
    }
}
