import Foundation

/// How Lux applies brightness changes to an external monitor.
public enum ExternalControlChannel: Equatable, Sendable {
    /// Hardware backlight adjustment via DDC/CI (`VCP 0x10`).
    case hardwareDDC
    /// Non-destructive macOS ColorSync gamma LUT dimming (never modifies monitor OSD).
    case softwareGamma
}

/// User-facing status of external Retina-synced auto-brightness.
public enum AutoBrightnessSyncState: Equatable, Sendable {
    case disabled
    case active
    case pausedBuiltinOffline
    case waitingForSystemAutoBrightness
}

/// Pure policy and offset-store logic for non-destructive software auto-brightness.
public enum AutoBrightnessPolicy: Sendable {
    /// Determines whether an external monitor uses hardware DDC or software gamma dimming.
    /// When auto-brightness is enabled, external monitors ALWAYS use `.softwareGamma` so the
    /// monitor's hardware OSD settings are never mutated (safe on cable unplug or console input switch).
    public static func controlChannel(
        autoBrightnessEnabled: Bool,
        supportsHardwareDDC: Bool
    ) -> ExternalControlChannel {
        if autoBrightnessEnabled {
            return .softwareGamma
        }
        return supportsHardwareDDC ? .hardwareDDC : .softwareGamma
    }

    /// DDC probes are suppressed while software auto-brightness is active so hardware readings
    /// never overwrite the active software dim level or prematurely restore gamma tables.
    public static func shouldProbeHardwareDDC(autoBrightnessEnabled: Bool) -> Bool {
        !autoBrightnessEnabled
    }

    /// When disabling auto-brightness, DDC-capable monitors restore their unmodified gamma table
    /// and resume hardware DDC control, while genuinely non-DDC monitors stay software-dimmed.
    public static func shouldRestoreSoftwareGammaOnDisable(hasHardwareDDCService: Bool) -> Bool {
        hasHardwareDDCService
    }

    /// Computes the current sync status for UI hints and clamshell/sleep handling.
    public static func syncState(
        enabled: Bool,
        builtinAvailable: Bool,
        builtinAutoBrightnessEnabled: Bool
    ) -> AutoBrightnessSyncState {
        guard enabled else { return .disabled }
        guard builtinAvailable else { return .pausedBuiltinOffline }
        guard builtinAutoBrightnessEnabled else { return .waitingForSystemAutoBrightness }
        return .active
    }

    /// Builds a stable per-monitor persistence key across reboots and hotplugs.
    public static func displayPersistenceKey(
        vendor: UInt32,
        model: UInt32,
        serial: UInt32,
        fallbackID: UInt32
    ) -> String {
        if vendor != 0 || model != 0 || serial != 0 {
            return "\(vendor)-\(model)-\(serial)"
        }
        return "display-\(fallbackID)"
    }

    /// Computes the target `0...100` software brightness for an external monitor synced to the
    /// built-in Retina display.
    public static func softwareTarget(
        builtinNormalized: Double,
        offset: Double,
        current: Int,
        force: Bool
    ) -> Int? {
        let builtin = max(0.0, min(1.0, builtinNormalized))
        let clampedOffset = max(-1.0, min(1.0, offset))
        if force {
            return Int(round(max(0.0, min(1.0, builtin + clampedOffset)) * 100.0))
        }
        let deadband = BrightnessMath.syncDeadband(max: 100, isHardwareDDC: false)
        return BrightnessMath.syncedTargetBrightness(
            builtinNormalized: builtin,
            offset: clampedOffset,
            current: current,
            max: 100,
            minStep: deadband
        )
    }
}

/// Pure value-type store for per-monitor relative software auto-brightness offsets.
public struct AutoBrightnessOffsetStore: Equatable, Sendable {
    public private(set) var offsets: [String: Double]

    public init(offsets: [String: Double] = [:]) {
        self.offsets = offsets
    }

    public func offset(for key: String) -> Double {
        offsets[key] ?? 0.0
    }

    public func offsetPercentage(for key: String) -> Int? {
        guard let value = offsets[key] else { return nil }
        return Int(round(value * 100.0))
    }

    public mutating func recordManualAdjustment(
        externalNormalized: Double,
        builtinNormalized: Double,
        for key: String
    ) {
        offsets[key] = BrightnessMath.syncedOffset(
            externalNormalized: externalNormalized,
            builtinNormalized: builtinNormalized
        )
    }

    public func targetBrightness(
        for key: String,
        builtinNormalized: Double,
        current: Int,
        force: Bool
    ) -> Int? {
        AutoBrightnessPolicy.softwareTarget(
            builtinNormalized: builtinNormalized,
            offset: offset(for: key),
            current: current,
            force: force
        )
    }
}
