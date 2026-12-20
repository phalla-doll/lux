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
            let isVirtual = display.hiDPI.capability.isVirtualFallback
            Menu {
                Button(display.hiDPI.isEnabled ? "Disable HiDPI" : "Enable HiDPI") {
                    onToggleHiDPI()
                }

                Text(isVirtual ? "Virtual Mirror · disables HDCP/DRM" : "Native HiDPI · \(display.hiDPI.activeResolutionLabel)")
                    .font(.caption)

                Divider()

                Section("Scaled HiDPI Resolutions") {
                    ForEach(options) { option in
                        let isSelected = display.hiDPI.isEnabled
                            && display.hiDPI.activeWidth == option.width
                            && display.hiDPI.activeHeight == option.height
                        Button {
                            onSelectHiDPIResolution(option)
                        } label: {
                            if isSelected {
                                Label(option.label, systemImage: "checkmark")
                            } else {
                                Text(option.label)
                            }
                        }
                    }
                }
            } label: {
                HStack(spacing: 2) {
                    Text("HiDPI")
                    Image(systemName: "chevron.down")
                        .font(.system(size: 7, weight: .semibold))
                }
                .font(.system(size: 9.5, weight: display.hiDPI.isEnabled ? .semibold : .medium))
                .padding(.horizontal, 5.5)
                .padding(.vertical, 1.5)
                .background(
                    Capsule().fill(
                        display.hiDPI.isEnabled
                            ? Color.accentColor.opacity(0.16)
                            : Color.secondary.opacity(0.14)
                    )
                )
                .foregroundStyle(display.hiDPI.isEnabled ? Color.accentColor : .secondary)
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .help(hiDPITooltip)

        case .unsupported:
            // Keep disabled indicator wrapped in a non-disabled container so tooltips always show on hover.
            Group {
                Button {} label: {
                    Text("HiDPI")
                        .font(.system(size: 9.5, weight: .medium))
                        .padding(.horizontal, 5.5)
                        .padding(.vertical, 1.5)
                        .background(Capsule().fill(Color.secondary.opacity(0.08)))
                        .foregroundStyle(.tertiary)
                }
                .buttonStyle(.plain)
                .disabled(true)
            }
            .help(hiDPITooltip)
        }
    }
}
