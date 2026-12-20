import AppKit
import LuxCore
import ServiceManagement
import SwiftUI

struct PopoverView: View {
    @ObservedObject var displayManager: DisplayManager
    @ObservedObject var keyTap: BrightnessKeyTap
    let onQuit: () -> Void

    @State private var launchAtLogin: Bool = SMAppService.mainApp.status == .enabled

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            header

            if !keyTap.hasAccessibilityPermission {
                accessibilityBanner
            }

            if displayManager.displays.isEmpty {
                Text("No displays detected")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .center)
                    .padding(.vertical, 8)
            } else {
                VStack(spacing: 12) {
                    ForEach(displayManager.displays) { display in
                        DisplayRow(
                            display: display,
                            isActive: display.id == displayManager.activeDisplayID,
                            isAutoSynced: !display.isBuiltin && displayManager.isAutoBrightnessSyncActive,
                            syncOffsetPercent: displayManager.syncOffsetPercentage(for: display.id),
                            onChange: { newValue in
                                displayManager.setBrightness(newValue, for: display.id)
                            },
                            onToggleHiDPI: {
                                displayManager.toggleHiDPI(for: display.id)
                            },
                            onSelectHiDPIResolution: { option in
                                displayManager.selectHiDPIResolution(option, for: display.id)
                            }
                        )
                    }
                }
            }

            Divider()

            controlsFooter
        }
        .padding(14)
        .frame(width: 296)
        .onAppear {
            displayManager.refreshAllBrightness()
            displayManager.refreshHiDPIStates()
            displayManager.refreshActiveDisplay()
            keyTap.refreshPermissionAndStart()
            launchAtLogin = SMAppService.mainApp.status == .enabled
        }
    }

    private var header: some View {
        HStack(spacing: 6) {
            Image(systemName: "sun.max.fill")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.primary)
            Text("Lux")
                .font(.system(size: 13, weight: .semibold))
            Spacer()
            Button {
                displayManager.refreshDisplays()
            } label: {
                Image(systemName: "arrow.clockwise")
                    .font(.system(size: 11, weight: .medium))
            }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
            .help("Refresh displays")
        }
    }

    private var accessibilityBanner: some View {
        HStack(spacing: 10) {
            Image(systemName: "keyboard")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.orange)
            VStack(alignment: .leading, spacing: 2) {
                Text("Enable brightness keys")
                    .font(.system(size: 11.5, weight: .semibold))
                Text("Grant Accessibility access for F1/F2")
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button("Grant") {
                keyTap.requestAccessibilityPermission()
            }
            .controlSize(.small)
            .buttonStyle(.borderedProminent)
        }
        .padding(10)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Color.orange.opacity(0.12))
        )
    }

    private var controlsFooter: some View {
        VStack(spacing: 10) {
            HStack {
                Text("Active monitor")
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                Spacer()
                Picker("", selection: $displayManager.activeMode) {
                    ForEach(ActiveMonitorMode.allCases) { mode in
                        Text(mode.rawValue).tag(mode)
                    }
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .controlSize(.small)
                .frame(width: 130)
            }

            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text("Auto-brightness")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                    Spacer()
                    Toggle("", isOn: $displayManager.syncExternalAutoBrightness)
                        .labelsHidden()
                        .toggleStyle(.switch)
                        .controlSize(.mini)
                }
                .help("Dims external monitors in software using the built-in Retina sensor without changing monitor hardware settings — so unplugging or switching to another input stays normal.")

                if let hint = autoBrightnessStatusHint {
                    Text(hint)
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            HStack {
                Toggle("Launch at login", isOn: Binding(
                    get: { launchAtLogin },
                    set: { enabled in
                        toggleLaunchAtLogin(enabled)
                    }
                ))
                .toggleStyle(.checkbox)
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)

                Spacer()

                Button("Quit") {
                    onQuit()
                }
                .buttonStyle(.plain)
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(.secondary)
            }
        }
    }

    private var autoBrightnessStatusHint: String? {
        switch displayManager.autoBrightnessSyncState {
        case .disabled:
            return nil
        case .pausedBuiltinOffline:
            return "Paused while built-in display is offline"
        case .waitingForSystemAutoBrightness:
            return "Enable Auto-Brightness on built-in display in System Settings"
        case .active:
            return "Software dimming · monitor OSD untouched"
        }
    }

    private func toggleLaunchAtLogin(_ enabled: Bool) {
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
            launchAtLogin = SMAppService.mainApp.status == .enabled
        } catch {
            launchAtLogin = SMAppService.mainApp.status == .enabled
        }
    }
}

private struct DisplayRow: View {
    let display: ManagedDisplay
    let isActive: Bool
    let isAutoSynced: Bool
    let syncOffsetPercent: Int?
    let onChange: (Int) -> Void
    let onToggleHiDPI: () -> Void
    let onSelectHiDPIResolution: (HiDPIResolutionOption) -> Void

    private var autoSyncTooltip: String {
        if let offset = syncOffsetPercent, offset != 0 {
            let sign = offset > 0 ? "+" : ""
            return "Software auto-brightness synced with built-in Retina sensor (\(sign)\(offset)% offset). Monitor hardware OSD is left untouched."
        }
        return "Software auto-brightness synced with built-in Retina sensor. Monitor hardware OSD is left untouched."
    }

    private var hiDPITooltip: String {
        switch display.hiDPI.capability {
        case .native:
            if display.hiDPI.isEnabled {
                return "Native HiDPI active: \(display.hiDPI.activeResolutionLabel) (\(display.hiDPI.activePixelWidth) × \(display.hiDPI.activePixelHeight) px). Click to switch scaled resolutions or disable."
            }
            return "Native HiDPI supported (currently \(display.hiDPI.activeResolutionLabel) LoDPI). Click to enable."
        case .virtualFallback:
            if display.hiDPI.isEnabled {
                return "Virtual HiDPI active: \(display.hiDPI.activeResolutionLabel) (\(display.hiDPI.activePixelWidth) × \(display.hiDPI.activePixelHeight) px). Mirroring disables HDCP/DRM playback."
            }
            return "Virtual HiDPI supported via virtual display mirroring (disables HDCP/DRM while active). Click to enable."
        case .unsupported(let reason):
            return reason.explanation
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: display.isBuiltin ? "laptopcomputer" : "display")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.secondary)

                Text(display.name)
                    .font(.system(size: 12, weight: .medium))
                    .lineLimit(1)
                    .truncationMode(.tail)

                if isActive {
                    Text("Active")
                        .font(.system(size: 9.5, weight: .semibold))
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1.5)
                        .background(Capsule().fill(Color.accentColor.opacity(0.16)))
                        .foregroundStyle(Color.accentColor)
                }

                if isAutoSynced {
                    Text("Auto")
                        .font(.system(size: 9.5, weight: .medium))
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1.5)
                        .background(Capsule().fill(Color.secondary.opacity(0.14)))
                        .foregroundStyle(.secondary)
                        .help(autoSyncTooltip)
                } else if display.isSoftwareControlled {
                    Text("Software")
                        .font(.system(size: 9.5, weight: .medium))
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1.5)
                        .background(Capsule().fill(Color.secondary.opacity(0.14)))
                        .foregroundStyle(.secondary)
                        .help("Monitor didn't respond to hardware DDC/CI — using smooth ColorSync gamma dimming.")
                }

                Spacer(minLength: 4)

                hiDPIControl

                Text("\(display.percentage)%")
                    .font(.system(size: 11.5, weight: .medium, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }

            HStack(spacing: 10) {
                Image(systemName: display.percentage == 0 ? "sun.min" : "sun.max.fill")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(.secondary)
                    .frame(width: 16)

                Slider(
                    value: Binding(
                        get: { Double(display.brightness) },
                        set: { onChange(Int(round($0))) }
                    ),
                    in: 0...Double(max(1, display.maxBrightness))
                )
                .tint(.primary)
            }
        }
    }

    @ViewBuilder
    private var hiDPIControl: some View {
        switch display.hiDPI.capability {
        case .native(let options), .virtualFallback(let options):
            HiDPIMenuPill(
                state: display.hiDPI,
                options: options,
                isVirtual: display.hiDPI.capability.isVirtualFallback,
                tooltip: hiDPITooltip,
                onToggle: onToggleHiDPI,
                onSelect: onSelectHiDPIResolution
            )

        case .unsupported(.builtinDisplay):
            // Built-in Retina displays are always natively scaled by macOS; omit redundant disabled badge.
            EmptyView()

        case .unsupported:
            // Keep disabled external-display indicator wrapped in a non-disabled container so tooltips show on hover.
            Group {
                Text("HiDPI")
                    .font(.system(size: 9.5, weight: .medium))
                    .foregroundStyle(.tertiary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Capsule().fill(Color.primary.opacity(0.05)))
                    .fixedSize()
            }
            .help(hiDPITooltip)
        }
    }
}

/// Custom pill button that presents a native AppKit `NSMenu` directly below the capsule.
/// Avoids SwiftUI `Menu` stripping custom pill typography/backgrounds and misplacing the chevron on macOS.
private struct HiDPIMenuPill: View {
    let state: HiDPIState
    let options: [HiDPIResolutionOption]
    let isVirtual: Bool
    let tooltip: String
    let onToggle: () -> Void
    let onSelect: (HiDPIResolutionOption) -> Void

    @State private var isHovered = false
    @State private var anchorView: NSView?
    @State private var menuCoordinator = HiDPIMenuCoordinator()

    var body: some View {
        Button {
            presentMenu()
        } label: {
            HStack(spacing: 3) {
                Text("HiDPI")
                Image(systemName: "chevron.down")
                    .font(.system(size: 7, weight: .bold))
                    .opacity(0.8)
            }
            .font(.system(size: 9.5, weight: .semibold))
            .foregroundStyle(foregroundColor)
            .padding(.horizontal, 6.5)
            .padding(.vertical, 2)
            .background(Capsule().fill(backgroundColor))
            .overlay(Capsule().strokeBorder(borderColor, lineWidth: 0.5))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .fixedSize()
        .onHover { isHovered = $0 }
        .background(AnchorViewRepresentable(viewRef: $anchorView))
        .help(tooltip)
    }

    private var foregroundColor: Color {
        if state.isEnabled {
            return .primary.opacity(0.95)
        }
        return isHovered ? .primary : .secondary
    }

    private var backgroundColor: Color {
        if state.isEnabled {
            return Color.accentColor.opacity(isHovered ? 0.28 : 0.20)
        }
        return Color.primary.opacity(isHovered ? 0.14 : 0.08)
    }

    private var borderColor: Color {
        if state.isEnabled {
            return Color.accentColor.opacity(0.35)
        }
        return Color.primary.opacity(isHovered ? 0.16 : 0.08)
    }

    private func presentMenu() {
        guard let anchorView else { return }
        menuCoordinator.present(
            from: anchorView,
            state: state,
            options: options,
            isVirtual: isVirtual,
            onToggle: onToggle,
            onSelect: onSelect
        )
    }
}

private struct AnchorViewRepresentable: NSViewRepresentable {
    @Binding var viewRef: NSView?

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        DispatchQueue.main.async {
            viewRef = view
        }
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        if viewRef !== nsView {
            DispatchQueue.main.async {
                viewRef = nsView
            }
        }
    }
}

@MainActor
private final class HiDPIMenuCoordinator: NSObject {
    private var actions: [Int: () -> Void] = [:]

    func present(
        from view: NSView,
        state: HiDPIState,
        options: [HiDPIResolutionOption],
        isVirtual: Bool,
        onToggle: @escaping () -> Void,
        onSelect: @escaping (HiDPIResolutionOption) -> Void
    ) {
        actions.removeAll()
        let menu = NSMenu()
        menu.autoenablesItems = false

        var nextTag = 1

        let toggleItem = NSMenuItem(
            title: state.isEnabled ? "Disable HiDPI" : "Enable HiDPI",
            action: #selector(handleMenuItem(_:)),
            keyEquivalent: ""
        )
        toggleItem.target = self
        toggleItem.tag = nextTag
        actions[nextTag] = onToggle
        nextTag += 1
        menu.addItem(toggleItem)

        let infoItem = NSMenuItem(
            title: isVirtual
                ? "Virtual Mirror · disables HDCP/DRM"
                : "Native HiDPI · \(state.activeResolutionLabel)",
            action: nil,
            keyEquivalent: ""
        )
        infoItem.isEnabled = false
        menu.addItem(infoItem)

        menu.addItem(.separator())
        menu.addItem(.sectionHeader(title: "Scaled HiDPI Resolutions"))

        for option in options {
            let isSelected = state.isEnabled
                && state.activeWidth == option.width
                && state.activeHeight == option.height
            let item = NSMenuItem(
                title: option.label,
                action: #selector(handleMenuItem(_:)),
                keyEquivalent: ""
            )
            item.target = self
            item.state = isSelected ? .on : .off
            item.tag = nextTag
            actions[nextTag] = { onSelect(option) }
            nextTag += 1
            menu.addItem(item)
        }

        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: -4), in: view)
    }

    @objc private func handleMenuItem(_ sender: NSMenuItem) {
        actions[sender.tag]?()
    }
}
