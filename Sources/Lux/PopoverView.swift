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
                            onChange: { newValue in
                                displayManager.setBrightness(newValue, for: display.id)
                            }
                        )
                    }
                }
            }

            Divider()

            controlsFooter
        }
        .padding(14)
        .frame(width: 286)
        .onAppear {
            displayManager.refreshAllBrightness()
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
    let onChange: (Int) -> Void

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

                if display.isSoftwareControlled {
                    Text("Software")
                        .font(.system(size: 9.5, weight: .medium))
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1.5)
                        .background(Capsule().fill(Color.secondary.opacity(0.14)))
                        .foregroundStyle(.secondary)
                        .help("Monitor didn't respond to hardware DDC/CI — using smooth ColorSync gamma dimming.")
                }

                Spacer()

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
}
