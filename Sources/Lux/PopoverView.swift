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
        .padding(.bottom, 12)
        .frame(width: 328)
        .overlay {
            if #unavailable(macOS 26.0) {
                RoundedRectangle(cornerRadius: 22, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.14), lineWidth: 0.5)
                    .allowsHitTesting(false)
            }
        }
        .onAppear {
            keyTap.refreshPermissionAndStart()
            loginItemStatus = SMAppService.mainApp.status
            loginItemError = nil
        }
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

            HStack(spacing: 2) {
                ForEach(DisplayPlacement.allCases) { placement in
                    ArrangementButton(
                        placement: placement,
                        isSelected: displayManager.currentArrangementPlacement == placement,
                        action: { displayManager.arrangeDisplays(placement) }
                    )
                }
            }
            .padding(2)
            .frame(width: 136)
            .background(
                RoundedRectangle(cornerRadius: 7.5, style: .continuous)
                    .fill(Color.primary.opacity(0.065))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 7.5, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.06), lineWidth: 0.5)
            )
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

                HStack(spacing: 2) {
                    ForEach(ActiveMonitorMode.allCases) { mode in
                        ModeSegmentButton(
                            title: mode.rawValue,
                            isSelected: displayManager.activeMode == mode,
                            action: { displayManager.activeMode = mode }
                        )
                    }
                }
                .padding(2)
                .frame(width: 136)
                .background(
                    RoundedRectangle(cornerRadius: 7.5, style: .continuous)
                        .fill(Color.primary.opacity(0.065))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 7.5, style: .continuous)
                        .strokeBorder(Color.primary.opacity(0.06), lineWidth: 0.5)
                )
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
        HStack(spacing: 8) {
            Button {
                onQuit()
            } label: {
                Text("Quit Lux")
                    .font(.system(size: 12, weight: .regular))
                    .foregroundStyle(isQuitHovered ? .primary : .secondary)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .background(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill(Color.primary.opacity(isQuitHovered ? 0.08 : 0))
                    )
                    .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
            }
            .buttonStyle(.plain)
            .onHover { isQuitHovered = $0 }
            .padding(.leading, -8)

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
    @State private var isHovered = false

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

    private var nameTooltip: String {
        if isAutoSynced { return "\(display.name)\n\(autoSyncTooltip)" }
        guard display.isSoftwareControlled else { return display.name }
        return "\(display.name)\nThis monitor does not answer over DDC/CI, so Lux dims it in software."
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
                DisplayIcon(isBuiltin: display.isBuiltin, isActive: isActive)

                Text(display.name)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .help(nameTooltip)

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

                BrightnessSlider(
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
                    range: 0...Double(max(1, display.maxBrightness)),
                    isThumbVisible: isHovered || isDragging,
                    isDragging: $isDragging
                )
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
        .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .onHover { hovering in
            isHovered = hovering
        }
        .onDisappear {
            isHovered = false
            isDragging = false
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
                    .font(.system(size: 10.5, weight: .regular))
                    .foregroundStyle(.quaternary)
                    .padding(.horizontal, 4)
                    .fixedSize()
            }
            .help(hiDPITooltip)
        }
    }
}

/// Clean brightness slider that hides its pill thumb until the parent display card is hovered or dragged.
private struct BrightnessSlider: View {
    @Binding var value: Double
    let range: ClosedRange<Double>
    let isThumbVisible: Bool
    @Binding var isDragging: Bool

    @Environment(\.colorScheme) private var colorScheme

    private let trackHeight: CGFloat = 4.5
    private let thumbWidth: CGFloat = 20
    private let thumbHeight: CGFloat = 13

    private var fraction: Double {
        let span = range.upperBound - range.lowerBound
        guard span > 0 else { return 0 }
        return min(max((value - range.lowerBound) / span, 0), 1)
    }

    var body: some View {
        GeometryReader { geo in
            let width = geo.size.width
            let fillWidth = width * fraction
            let thumbOffsetX = max(0, width - thumbWidth) * fraction

            ZStack(alignment: .leading) {
                Capsule()
                    .fill(Color.primary.opacity(colorScheme == .dark ? 0.22 : 0.14))
                    .overlay(alignment: .leading) {
                        Capsule()
                            .fill(Color.primary.opacity(colorScheme == .dark ? 0.95 : 0.85))
                            .frame(width: max(trackHeight, fillWidth), height: trackHeight)
                            .offset(x: fillWidth < trackHeight ? fillWidth - trackHeight : 0)
                            .opacity(fillWidth > 0 ? 1 : 0)
                    }
                    .clipShape(Capsule())
                    .frame(height: trackHeight)
                    .allowsHitTesting(false)

                Capsule()
                    .fill(Color.white)
                    .shadow(
                        color: Color.black.opacity(colorScheme == .dark ? 0.35 : 0.22),
                        radius: isDragging ? 2.5 : 1.5,
                        x: 0,
                        y: 1
                    )
                    .overlay(
                        Capsule()
                            .strokeBorder(
                                Color.black.opacity(colorScheme == .dark ? 0.14 : 0.16),
                                lineWidth: 0.5
                            )
                    )
                    .frame(width: thumbWidth, height: thumbHeight)
                    .scaleEffect(isThumbVisible ? (isDragging ? 1.05 : 1.0) : 0.72)
                    .opacity(isThumbVisible ? 1 : 0)
                    .animation(.easeOut(duration: 0.15), value: isThumbVisible)
                    .animation(.easeOut(duration: 0.1), value: isDragging)
                    .offset(x: thumbOffsetX)
                    .allowsHitTesting(false)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { gesture in
                        if !isDragging {
                            isDragging = true
                        }
                        updateValue(at: gesture.location.x, width: width)
                    }
                    .onEnded { gesture in
                        updateValue(at: gesture.location.x, width: width)
                        if isDragging {
                            isDragging = false
                        }
                    }
            )
        }
        .frame(height: 18)
        .onDisappear {
            if isDragging {
                isDragging = false
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityAdjustableAction { direction in
            let span = range.upperBound - range.lowerBound
            guard span > 0 else { return }
            let step = max(1, (span / 16).rounded())
            switch direction {
            case .increment:
                value = min(range.upperBound, value + step)
            case .decrement:
                value = max(range.lowerBound, value - step)
            @unknown default:
                break
            }
        }
    }

    private func updateValue(at x: CGFloat, width: CGFloat) {
        let span = range.upperBound - range.lowerBound
        guard span > 0 else { return }
        let usableWidth = max(1, width - thumbWidth)
        let newFraction = min(max((x - thumbWidth / 2) / usableWidth, 0), 1)
        let newValue = range.lowerBound + newFraction * span
        guard newValue != value else { return }
        value = newValue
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

private struct ModeSegmentButton: View {
    let title: String
    let isSelected: Bool
    let action: () -> Void

    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 11, weight: isSelected ? .medium : .regular))
                .foregroundStyle(foregroundColor)
                .frame(maxWidth: .infinity)
                .frame(height: 22)
                .background(
                    RoundedRectangle(cornerRadius: 5.5, style: .continuous)
                        .fill(Color.primary.opacity(isSelected ? 0.14 : (isHovered ? 0.07 : 0)))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 5.5, style: .continuous)
                        .strokeBorder(Color.primary.opacity(isSelected ? 0.14 : 0), lineWidth: 0.5)
                )
                .contentShape(RoundedRectangle(cornerRadius: 5.5, style: .continuous))
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .accessibilityLabel("Active monitor \(title.lowercased())")
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private var foregroundColor: Color {
        if isSelected {
            return .primary
        }
        return isHovered ? .primary.opacity(0.85) : .secondary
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
                .foregroundStyle(foregroundColor)
                .frame(maxWidth: .infinity)
                .frame(height: 22)
                .background(
                    RoundedRectangle(cornerRadius: 5.5, style: .continuous)
                        .fill(Color.primary.opacity(isSelected ? 0.14 : (isHovered ? 0.07 : 0)))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 5.5, style: .continuous)
                        .strokeBorder(Color.primary.opacity(isSelected ? 0.14 : 0), lineWidth: 0.5)
                )
                .contentShape(RoundedRectangle(cornerRadius: 5.5, style: .continuous))
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .help(helpText)
        .accessibilityLabel("Arrange external display \(placement.displayName.lowercased())")
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private var foregroundColor: Color {
        if isSelected {
            return .primary
        }
        return isHovered ? .primary.opacity(0.85) : .secondary
    }

    private var helpText: String {
        switch placement {
        case .left:
            return "Place external display to the left of built-in"
        case .right:
            return "Place external display to the right of built-in"
        case .above:
            return "Place external display above built-in"
        }
    }
}

private struct ArrangementGlyph: View {
    let placement: DisplayPlacement

    var body: some View {
        Canvas { context, size in
            let strokeWidth: CGFloat = 1.2
            let isAbove = placement == .above

            // External monitor: larger hollow outlined display + pedestal stand (matches `display` row icon).
            let externalWidth: CGFloat = 12.5
            let externalHeight: CGFloat = isAbove ? 6.6 : 7.8
            let standHeight: CGFloat = isAbove ? 1.7 : 1.9
            let externalTotalHeight = externalHeight + standHeight

            // Built-in MacBook: solid filled screen + flush wider base deck (matches filled `laptopcomputer` row icon).
            let laptopScreenWidth: CGFloat = 7.6
            let laptopScreenHeight: CGFloat = isAbove ? 4.8 : 5.2
            let laptopBaseWidth: CGFloat = 10.6
            let laptopBaseHeight: CGFloat = 1.25
            let laptopOverlap: CGFloat = 0.35
            let laptopTotalHeight = laptopScreenHeight + laptopBaseHeight - laptopOverlap

            let horizontalGap: CGFloat = 2.5
            let verticalGap: CGFloat = 1.7

            let totalWidth = isAbove
                ? max(externalWidth, laptopBaseWidth)
                : externalWidth + horizontalGap + laptopBaseWidth
            let totalHeight = isAbove
                ? externalTotalHeight + verticalGap + laptopTotalHeight
                : externalTotalHeight

            let originX = snap((size.width - totalWidth) / 2)
            let originY = snap((size.height - totalHeight) / 2)

            let externalRect: CGRect
            let laptopScreenRect: CGRect
            let laptopBaseRect: CGRect

            switch placement {
            case .left, .right:
                let externalX = placement == .left
                    ? originX
                    : snap(originX + laptopBaseWidth + horizontalGap)
                let laptopCenterX = placement == .left
                    ? snap(originX + externalWidth + horizontalGap + laptopBaseWidth / 2)
                    : snap(originX + laptopBaseWidth / 2)
                let baselineY = originY + externalTotalHeight

                externalRect = CGRect(x: externalX, y: originY, width: externalWidth, height: externalHeight)
                laptopBaseRect = CGRect(
                    x: snap(laptopCenterX - laptopBaseWidth / 2),
                    y: snap(baselineY - laptopBaseHeight),
                    width: laptopBaseWidth,
                    height: laptopBaseHeight
                )
                laptopScreenRect = CGRect(
                    x: snap(laptopCenterX - laptopScreenWidth / 2),
                    y: snap(laptopBaseRect.minY - laptopScreenHeight + laptopOverlap),
                    width: laptopScreenWidth,
                    height: laptopScreenHeight
                )
            case .above:
                let centerX = snap(size.width / 2)
                externalRect = CGRect(
                    x: snap(centerX - externalWidth / 2),
                    y: originY,
                    width: externalWidth,
                    height: externalHeight
                )
                laptopScreenRect = CGRect(
                    x: snap(centerX - laptopScreenWidth / 2),
                    y: snap(externalRect.maxY + standHeight + verticalGap),
                    width: laptopScreenWidth,
                    height: laptopScreenHeight
                )
                laptopBaseRect = CGRect(
                    x: snap(centerX - laptopBaseWidth / 2),
                    y: snap(laptopScreenRect.maxY - laptopOverlap),
                    width: laptopBaseWidth,
                    height: laptopBaseHeight
                )
            }

            // External monitor: hollow outlined bezel + single-fill pedestal stand (no overlapping alpha seams).
            let externalBezel = Path(
                roundedRect: externalRect.insetBy(dx: strokeWidth / 2, dy: strokeWidth / 2),
                cornerRadius: 1.5,
                style: .continuous
            )
            context.stroke(externalBezel, with: .foreground, lineWidth: strokeWidth)

            let monitorCenterX = externalRect.midX
            let footHeight: CGFloat = 1.1
            let footTopY = externalRect.maxY + standHeight - footHeight
            var neck = Path()
            neck.move(to: CGPoint(x: monitorCenterX - 1.1, y: externalRect.maxY))
            neck.addLine(to: CGPoint(x: monitorCenterX + 1.1, y: externalRect.maxY))
            neck.addLine(to: CGPoint(x: monitorCenterX + 1.5, y: footTopY + 0.2))
            neck.addLine(to: CGPoint(x: monitorCenterX - 1.5, y: footTopY + 0.2))
            neck.closeSubpath()

            let foot = Path(
                roundedRect: CGRect(
                    x: monitorCenterX - 3.1,
                    y: footTopY,
                    width: 6.2,
                    height: footHeight
                ),
                cornerRadius: footHeight / 2,
                style: .continuous
            )
            context.fill(neck.union(foot), with: .foreground)

            // Built-in MacBook: single-path solid silhouette (screen + flush base deck) so translucent states stay uniform.
            let screenPath = Path(
                roundedRect: laptopScreenRect,
                cornerRadii: RectangleCornerRadii(
                    topLeading: 1.3,
                    bottomLeading: 0.2,
                    bottomTrailing: 0.2,
                    topTrailing: 1.3
                ),
                style: .continuous
            )
            let basePath = Path(
                roundedRect: laptopBaseRect,
                cornerRadii: RectangleCornerRadii(
                    topLeading: 0.3,
                    bottomLeading: 0.7,
                    bottomTrailing: 0.7,
                    topTrailing: 0.3
                ),
                style: .continuous
            )
            context.fill(screenPath.union(basePath), with: .foreground)
        }
        .frame(width: 28, height: 19)
    }

    private func snap(_ value: CGFloat) -> CGFloat {
        (value * 2).rounded() / 2
    }
}
