import AppKit
import SwiftUI

/// Minimal, native-feeling translucent brightness HUD anchored to the active external monitor.
@MainActor
final class BrightnessHUDController {
    private var panel: NSPanel?
    private var hostingView: NSHostingView<BrightnessHUDView>?
    private var hideTimer: Timer?
    private let state = HUDState()

    func show(displayName: String, normalizedValue: Double, percentage: Int, on screen: NSScreen?) {
        state.content = HUDState.Content(
            displayName: displayName,
            normalizedValue: max(0, min(1, normalizedValue)),
            percentage: percentage
        )

        let targetScreen = screen ?? NSScreen.main ?? NSScreen.screens.first
        let panel = ensurePanel()

        if let targetScreen {
            let hudSize = NSSize(width: 244, height: 74)
            let frame = targetScreen.visibleFrame
            let x = frame.midX - hudSize.width / 2
            let y = frame.minY + 96
            panel.setFrame(NSRect(x: x, y: y, width: hudSize.width, height: hudSize.height), display: true)
        }

        if panel.alphaValue < 0.99 {
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.08
                panel.animator().alphaValue = 1
            }
        }
        panel.orderFrontRegardless()
        scheduleHide()
    }

    private func scheduleHide() {
        if let hideTimer {
            hideTimer.fireDate = Date(timeIntervalSinceNow: 1.15)
            return
        }
        let timer = Timer(timeInterval: 1.15, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.hideTimer = nil
                self?.beginHide()
            }
        }
        timer.tolerance = 0.05
        RunLoop.main.add(timer, forMode: .common)
        hideTimer = timer
    }

    private func beginHide() {
        guard let panel else { return }
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.32
            panel.animator().alphaValue = 0
        }, completionHandler: { [weak self] in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    if let p = self?.panel, p.alphaValue <= 0.01 {
                        p.orderOut(nil)
                    }
                }
            }
        })
    }

    private func ensurePanel() -> NSPanel {
        if let panel { return panel }

        let size = NSRect(x: 0, y: 0, width: 244, height: 74)
        let panel = NSPanel(
            contentRect: size,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.ignoresMouseEvents = true
        panel.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.screenSaverWindow)))
        panel.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle, .fullScreenAuxiliary]
        panel.alphaValue = 0

        let hosting = NSHostingView(rootView: BrightnessHUDView(state: state))
        hosting.frame = size
        hosting.autoresizingMask = [.width, .height]

        if #available(macOS 26.0, *) {
            let glass = NSGlassEffectView(frame: size)
            glass.autoresizingMask = [.width, .height]
            glass.cornerRadius = 20
            glass.contentView = hosting
            panel.contentView = glass
        } else {
            let effect = NSVisualEffectView(frame: size)
            effect.autoresizingMask = [.width, .height]
            effect.material = .hudWindow
            effect.state = .active
            effect.blendingMode = .behindWindow
            effect.wantsLayer = true
            effect.layer?.cornerRadius = 18
            effect.layer?.masksToBounds = true
            effect.layer?.borderWidth = 0.5
            effect.layer?.borderColor = NSColor.white.withAlphaComponent(0.18).cgColor
            effect.addSubview(hosting)
            panel.contentView = effect
        }
        self.panel = panel
        self.hostingView = hosting
        return panel
    }
}

@MainActor
private final class HUDState: ObservableObject {
    struct Content: Equatable {
        var displayName: String = ""
        var normalizedValue: Double = 0.5
        var percentage: Int = 50
    }

    @Published var content = Content()
}

private struct BrightnessHUDView: View {
    @ObservedObject var state: HUDState
    private let segments = 16

    var body: some View {
        VStack(alignment: .leading, spacing: 11) {
            HStack(spacing: 8) {
                Image(systemName: state.content.percentage == 0 ? "sun.min" : "sun.max.fill")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(.primary)

                Text(state.content.displayName)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)

                Spacer(minLength: 4)

                Text("\(state.content.percentage)%")
                    .font(.system(size: 12, weight: .semibold, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(.primary)
            }

            HStack(spacing: 3) {
                ForEach(0..<segments, id: \.self) { index in
                    let fill = segmentFill(for: index)
                    GeometryReader { geo in
                        ZStack(alignment: .leading) {
                            RoundedRectangle(cornerRadius: 2, style: .continuous)
                                .fill(Color.primary.opacity(0.16))
                            if fill > 0 {
                                RoundedRectangle(cornerRadius: 2, style: .continuous)
                                    .fill(Color.primary.opacity(0.92))
                                    .frame(width: geo.size.width * fill)
                            }
                        }
                    }
                    .frame(height: 6)
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 14)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func segmentFill(for index: Int) -> Double {
        let scaled = state.content.normalizedValue * Double(segments)
        return max(0, min(1, scaled - Double(index)))
    }
}
