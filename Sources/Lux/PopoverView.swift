import AppKit
import LuxCore
import ServiceManagement
import SwiftUI

struct PopoverView: View {
    @ObservedObject var displayManager: DisplayManager
    @ObservedObject var keyTap: BrightnessKeyTap
    let onQuit: () -> Void

    @State private var loginItemStatus = SMAppService.mainApp.status
    @State private var loginItemError: String?
    @State private var refreshRotation: Double = 0
    @State private var isRefreshHovered: Bool = false
    @State private var isQuitHovered: Bool = false

    var body: some View {
        let isAutoSyncActive = displayManager.isAutoBrightnessSyncActive
        VStack(alignment: .leading, spacing: 12) {
            header

            if !keyTap.hasAccessibilityPermission {
                accessibilityBanner
            }

            if displayManager.displays.isEmpty {
                Text("No displays detected")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .center)
                    .padding(.vertical, 14)
            } else {
                VStack(spacing: 8) {
                    ForEach(displayManager.displays) { display in
                        DisplayRow(
                            display: display,
                            isActive: display.id == displayManager.activeDisplayID,
                            isAutoSynced: !display.isBuiltin && isAutoSyncActive,
                            syncOffsetPercent: displayManager.syncOffsetPercentage(for: display),
                            hiDPIFailureMessage: displayManager.hiDPIFailure.flatMap {
                                $0.displayID == display.id ? $0.message : nil
                            },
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

            if displayManager.canArrangeDisplays {
                arrangementRow
            }

            Divider()
                .opacity(0.7)

            settingsSection

            Divider()
                .opacity(0.7)

            footerRow
        }
        .padding(.horizontal, 14)
        .padding(.top, 14)
        .padding(.bottom, 10)
        .frame(width: 328)
        .onAppear {
            keyTap.refreshPermissionAndStart()
            loginItemStatus = SMAppService.mainApp.status
            loginItemError = nil
        }
    }

    private var header: some View {
        HStack(spacing: 7) {
            Image(systemName: "sun.max.fill")
                .font(.system(size: 13.5, weight: .semibold))
                .foregroundStyle(.primary)
                .frame(width: 16, alignment: .center)

            Text("Lux")
                .font(.system(size: 13.5, weight: .semibold))
                .foregroundStyle(.primary)

            Spacer()

            Button {
                withAnimation(.easeInOut(duration: 0.45)) {
                    refreshRotation += 360
                }
                displayManager.refreshDisplaysManually()
            } label: {
                Image(systemName: "arrow.clockwise")
                    .font(.system(size: 11.5, weight: .medium))
                    .rotationEffect(.degrees(refreshRotation))
                    .foregroundStyle(isRefreshHovered ? .primary : .secondary)
                    .frame(width: 24, height: 24)
                    .background(
                        Circle()
                            .fill(Color.primary.opacity(isRefreshHovered ? 0.10 : 0))
                    )
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .onHover { isRefreshHovered = $0 }
            .help("Refresh displays")
            .accessibilityLabel("Refresh displays")
        }
        .padding(.horizontal, 2)
    }

    private var accessibilityBanner: some View {
        HStack(spacing: 10) {
            Image(systemName: "keyboard")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.orange)
                .frame(width: 16, alignment: .center)

            VStack(alignment: .leading, spacing: 2) {
                Text("Enable brightness keys")
                    .font(.system(size: 11.5, weight: .semibold))
                Text("Grant Accessibility access for F1/F2")
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
            }

            Spacer(minLength: 6)

            Button("Grant") {
                keyTap.requestAccessibilityPermission()
            }
            .controlSize(.small)
            .buttonStyle(.borderedProminent)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 9)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(Color.orange.opacity(0.14))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(Color.orange.opacity(0.24), lineWidth: 0.5)
        )
    }

    private var arrangementRow: some View {
        HStack(spacing: 6) {
            Text("Arrange")
                .font(.system(size: 12))
                .foregroundStyle(.primary.opacity(0.9))

            Spacer()

            HStack(spacing: 4) {
                ForEach(DisplayPlacement.allCases) { placement in
                    ArrangementButton(
                        placement: placement,
                        isSelected: displayManager.currentArrangementPlacement == placement,
                        action: { displayManager.arrangeDisplays(placement) }
                    )
                }
            }
        }
        .padding(.horizontal, 2)
    }

    private var settingsSection: some View {
        VStack(spacing: 9) {
            HStack {
                Text("Active monitor")
                    .font(.system(size: 12))
                    .foregroundStyle(.primary.opacity(0.9))

                Spacer()

                Picker("Active monitor", selection: $displayManager.activeMode) {
                    ForEach(ActiveMonitorMode.allCases) { mode in
                        Text(mode.rawValue).tag(mode)
                    }
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .controlSize(.small)
                .frame(width: 136)
            }
            .frame(minHeight: 22)

            VStack(alignment: .leading, spacing: 3) {
                HStack {
                    Text("Auto-brightness")
                        .font(.system(size: 12))
                        .foregroundStyle(.primary.opacity(0.9))

                    Spacer()

                    Toggle("Auto-brightness", isOn: $displayManager.syncExternalAutoBrightness)
                        .labelsHidden()
                        .toggleStyle(.switch)
                        .controlSize(.mini)
                }
                .frame(minHeight: 22)
                .help("Dims external monitors in software using the built-in Retina sensor without changing monitor hardware settings — so unplugging or switching to another input stays normal.")

                if let hint = autoBrightnessStatusHint {
                    Text(hint)
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            VStack(alignment: .leading, spacing: 3) {
                HStack {
                    Text("Launch at login")
                        .font(.system(size: 12))
                        .foregroundStyle(.primary.opacity(0.9))

                    Spacer()

                    Toggle("Launch at login", isOn: Binding(
                        // An item that waits for approval is registered, so show it as on.
                        get: { loginItemStatus == .enabled || loginItemStatus == .requiresApproval },
                        set: { setLaunchAtLogin($0) }
                    ))
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .controlSize(.mini)
                }
                .frame(minHeight: 22)

                if loginItemStatus == .requiresApproval {
                    HStack(spacing: 6) {
                        Text("Allow Lux in Login Items to complete this.")
                            .font(.system(size: 10.5))
                            .foregroundStyle(.secondary)
                        Button("Open Settings") {
                            SMAppService.openSystemSettingsLoginItems()
                        }
                        .controlSize(.mini)
                    }
                } else if let loginItemError {
                    Text(loginItemError)
                        .font(.system(size: 10.5))
                        .foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .padding(.horizontal, 2)
    }

    private var footerRow: some View {
        Button {
            onQuit()
        } label: {
            HStack {
                Text("Quit Lux")
                    .font(.system(size: 12, weight: .regular))
                    .foregroundStyle(isQuitHovered ? .primary : .secondary)
                Spacer()
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(Color.primary.opacity(isQuitHovered ? 0.08 : 0))
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isQuitHovered = $0 }
        .padding(.horizontal, -6)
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

    private func setLaunchAtLogin(_ enabled: Bool) {
        loginItemError = nil
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
        } catch {
            // Registration also throws while the item waits for approval. The hint covers that case.
            if SMAppService.mainApp.status != .requiresApproval {
                loginItemError = "Launch at login did not change: \(error.localizedDescription)"
            }
        }
        loginItemStatus = SMAppService.mainApp.status
    }
}

private struct DisplayRow: View {
    let display: ManagedDisplay
    let isActive: Bool
    let isAutoSynced: Bool
    let syncOffsetPercent: Int?
    let hiDPIFailureMessage: String?
    let onChange: (Int) -> Void
    let onToggleHiDPI: () -> Void
    let onSelectHiDPIResolution: (HiDPIResolutionOption) -> Void

    @State private var sliderValue: Double
    @State private var lastSentBrightness: Int
    @State private var isDragging = false

    init(
        display: ManagedDisplay,
        isActive: Bool,
        isAutoSynced: Bool,
        syncOffsetPercent: Int?,
        hiDPIFailureMessage: String?,
        onChange: @escaping (Int) -> Void,
        onToggleHiDPI: @escaping () -> Void,
        onSelectHiDPIResolution: @escaping (HiDPIResolutionOption) -> Void
    ) {
        self.display = display
        self.isActive = isActive
        self.isAutoSynced = isAutoSynced
        self.syncOffsetPercent = syncOffsetPercent
        self.hiDPIFailureMessage = hiDPIFailureMessage
        self.onChange = onChange
        self.onToggleHiDPI = onToggleHiDPI
        self.onSelectHiDPIResolution = onSelectHiDPIResolution
        _sliderValue = State(initialValue: Double(display.brightness))
        _lastSentBrightness = State(initialValue: display.brightness)
    }

    private var brightnessIconName: String {
        switch display.percentage {
        case 0:
            return "sun.min"
        case 1...50:
            return "sun.max"
        default:
            return "sun.max.fill"
        }
    }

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
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: display.isBuiltin ? "laptopcomputer" : "display")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(isActive ? .primary : .secondary)
                    .frame(width: 16, alignment: .center)

                Text(display.name)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .truncationMode(.tail)

                if isActive {
                    Text("Active")
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(.secondary)
                        .fixedSize()
                }

                if isAutoSynced {
                    if isActive {
                        Text("·")
                            .font(.system(size: 10.5))
                            .foregroundStyle(.tertiary)
                    }
                    Text("Auto")
                        .font(.system(size: 10.5, weight: .regular))
                        .foregroundStyle(.tertiary)
                        .fixedSize()
                        .help(autoSyncTooltip)
                } else if display.isSoftwareControlled {
                    if isActive {
                        Text("·")
                            .font(.system(size: 10.5))
                            .foregroundStyle(.tertiary)
                    }
                    Text("Software")
                        .font(.system(size: 10.5, weight: .regular))
                        .foregroundStyle(.tertiary)
                        .fixedSize()
                        .help("Monitor didn't respond to hardware DDC/CI — using smooth ColorSync gamma dimming.")
                }

                Spacer(minLength: 4)

                hiDPIControl

                Text("\(display.percentage)%")
                    .font(.system(size: 11.5, weight: .medium, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .frame(minWidth: 32, alignment: .trailing)
                    .fixedSize()
            }

            HStack(spacing: 8) {
                Image(systemName: brightnessIconName)
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(.secondary)
                    .frame(width: 16, alignment: .center)

                Slider(
                    value: Binding(
                        get: { sliderValue },
                        set: { newValue in
                            sliderValue = newValue
                            let rounded = Int(round(newValue))
                            if rounded != lastSentBrightness {
                                lastSentBrightness = rounded
                                onChange(rounded)
                            }
                        }
                    ),
                    in: 0...Double(max(1, display.maxBrightness)),
                    onEditingChanged: { editing in
                        isDragging = editing
                    }
                )
                .tint(.primary)
                .accessibilityLabel("\(display.name) brightness")
                .accessibilityValue("\(display.percentage) percent")
            }

            if let hiDPIFailureMessage {
                Text(hiDPIFailureMessage)
                    .font(.system(size: 10.5))
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .onChange(of: display.brightness) { _, newBrightness in
            lastSentBrightness = newBrightness
            if !isDragging {
                sliderValue = Double(newBrightness)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 9)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(Color.primary.opacity(isActive ? 0.065 : 0.04))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(Color.primary.opacity(isActive ? 0.11 : 0.055), lineWidth: 0.5)
        )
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
                    .font(.system(size: 10.5, weight: .regular))
                    .foregroundStyle(.quaternary)
                    .padding(.horizontal, 4)
                    .fixedSize()
            }
            .help(hiDPITooltip)
        }
    }
}

/// Minimal inline button that presents a native AppKit `NSMenu` directly below the control.
/// Avoids SwiftUI `Menu` stripping custom typography/backgrounds and misplacing the chevron on macOS.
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
            HStack(spacing: 2.5) {
                Text("HiDPI")
                Image(systemName: "chevron.down")
                    .font(.system(size: 7.5, weight: .semibold))
                    .opacity(0.75)
            }
            .font(.system(size: 10.5, weight: state.isEnabled ? .medium : .regular))
            .foregroundStyle(foregroundColor)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(
                RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .fill(backgroundColor)
            )
            .contentShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
        }
        .buttonStyle(.plain)
        .fixedSize()
        .onHover { isHovered = $0 }
        .background(AnchorViewRepresentable(viewRef: $anchorView))
        .help(tooltip)
        .accessibilityLabel(state.isEnabled ? "HiDPI menu, on" : "HiDPI menu, off")
    }

    private var foregroundColor: Color {
        if state.isEnabled {
            return .primary.opacity(0.9)
        }
        return isHovered ? .primary : .secondary
    }

    private var backgroundColor: Color {
        if state.isEnabled {
            return Color.primary.opacity(isHovered ? 0.14 : 0.08)
        }
        return Color.primary.opacity(isHovered ? 0.08 : 0)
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

private struct ArrangementButton: View {
    let placement: DisplayPlacement
    let isSelected: Bool
    let action: () -> Void

    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            ArrangementGlyph(placement: placement)
                .foregroundStyle(isSelected ? Color.primary : Color.secondary)
                .frame(width: 30, height: 22)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(Color.primary.opacity(isSelected ? 0.14 : (isHovered ? 0.08 : 0)))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .strokeBorder(Color.primary.opacity(isSelected ? 0.16 : 0), lineWidth: 0.5)
                )
                .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .help("Place external display \(placement.displayName.lowercased()) of built-in")
        .accessibilityLabel("Arrange external display \(placement.displayName.lowercased())")
    }
}

private struct ArrangementGlyph: View {
    let placement: DisplayPlacement

    var body: some View {
        Canvas { context, size in
            let mainSize = CGSize(width: 9, height: 6.5)
            let externalSize = CGSize(width: 7.5, height: 5.5)
            let gap: CGFloat = 1
            let isHorizontal = placement == .left || placement == .right
            let totalWidth = isHorizontal ? externalSize.width + gap + mainSize.width : max(mainSize.width, externalSize.width)
            let totalHeight = isHorizontal ? mainSize.height : externalSize.height + gap + mainSize.height
            let originX = (size.width - totalWidth) / 2
            let originY = (size.height - totalHeight) / 2

            let mainRect: CGRect
            let externalRect: CGRect
            switch placement {
            case .left:
                externalRect = CGRect(x: originX, y: originY + (totalHeight - externalSize.height) / 2,
                                      width: externalSize.width, height: externalSize.height)
                mainRect = CGRect(x: originX + externalSize.width + gap, y: originY,
                                  width: mainSize.width, height: mainSize.height)
            case .right:
                mainRect = CGRect(x: originX, y: originY, width: mainSize.width, height: mainSize.height)
                externalRect = CGRect(x: originX + mainSize.width + gap, y: originY + (totalHeight - externalSize.height) / 2,
                                      width: externalSize.width, height: externalSize.height)
            case .above:
                externalRect = CGRect(x: originX + (totalWidth - externalSize.width) / 2, y: originY,
                                      width: externalSize.width, height: externalSize.height)
                mainRect = CGRect(x: originX + (totalWidth - mainSize.width) / 2, y: originY + externalSize.height + gap,
                                  width: mainSize.width, height: mainSize.height)
            }

            context.stroke(
                Path(roundedRect: mainRect, cornerRadius: 1.5),
                with: .foreground,
                lineWidth: 1.2
            )
            context.fill(
                Path(roundedRect: externalRect, cornerRadius: 1.5),
                with: .foreground
            )
        }
        .frame(width: 24, height: 18)
    }
}
