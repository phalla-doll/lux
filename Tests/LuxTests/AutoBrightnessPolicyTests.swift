import Testing
@testable import LuxCore

@Suite("AutoBrightnessPolicy")
struct AutoBrightnessPolicyTests {
    @Test("Auto-brightness always routes external monitors to software gamma so monitor OSD stays untouched")
    func neverTouchesHardwareDDCWhenAutoBrightnessEnabled() {
        // Even on a hardware DDC-capable monitor (e.g., DELL U3223QE), enabling auto-brightness
        // must force software gamma so unplugging or switching to PS5 leaves hardware OSD untouched.
        #expect(AutoBrightnessPolicy.controlChannel(
            autoBrightnessEnabled: true,
            supportsHardwareDDC: true
        ) == .softwareGamma)

        #expect(AutoBrightnessPolicy.controlChannel(
            autoBrightnessEnabled: true,
            supportsHardwareDDC: false
        ) == .softwareGamma)

        // DDC probes are also suppressed while software auto-brightness is active
        #expect(AutoBrightnessPolicy.shouldProbeHardwareDDC(autoBrightnessEnabled: true) == false)
    }

    @Test("Disabling auto-brightness restores hardware DDC routing and gamma restoration policy")
    func restoresHardwareControlWhenDisabled() {
        #expect(AutoBrightnessPolicy.controlChannel(
            autoBrightnessEnabled: false,
            supportsHardwareDDC: true
        ) == .hardwareDDC)

        #expect(AutoBrightnessPolicy.controlChannel(
            autoBrightnessEnabled: false,
            supportsHardwareDDC: false
        ) == .softwareGamma)

        #expect(AutoBrightnessPolicy.shouldProbeHardwareDDC(autoBrightnessEnabled: false) == true)
        #expect(AutoBrightnessPolicy.shouldRestoreSoftwareGammaOnDisable(hasHardwareDDCService: true) == true)
        #expect(AutoBrightnessPolicy.shouldRestoreSoftwareGammaOnDisable(hasHardwareDDCService: false) == false)
    }

    @Test("Sync state handles disabled, clamshell offline, system ALC off, and active states")
    func syncStateTransitions() {
        #expect(AutoBrightnessPolicy.syncState(
            enabled: false,
            builtinAvailable: true,
            builtinAutoBrightnessEnabled: true
        ) == .disabled)

        // Clamshell mode / lid closed
        #expect(AutoBrightnessPolicy.syncState(
            enabled: true,
            builtinAvailable: false,
            builtinAutoBrightnessEnabled: true
        ) == .pausedBuiltinOffline)

        // Built-in display open, but macOS Auto-Brightness is turned off in System Settings
        #expect(AutoBrightnessPolicy.syncState(
            enabled: true,
            builtinAvailable: true,
            builtinAutoBrightnessEnabled: false
        ) == .waitingForSystemAutoBrightness)

        // Fully active
        #expect(AutoBrightnessPolicy.syncState(
            enabled: true,
            builtinAvailable: true,
            builtinAutoBrightnessEnabled: true
        ) == .active)
    }

    @Test("Persistence key uses stable EDID vendor-model-serial and falls back to display ID")
    func persistenceKeyGeneration() {
        let dellKey = AutoBrightnessPolicy.displayPersistenceKey(
            vendor: 0x10AC,
            model: 0xD161,
            serial: 123456,
            fallbackID: 2
        )
        #expect(dellKey == "4268-53601-123456")

        let zeroSerialKey = AutoBrightnessPolicy.displayPersistenceKey(
            vendor: 0x10AC,
            model: 0xD161,
            serial: 0,
            fallbackID: 2
        )
        #expect(zeroSerialKey == "4268-53601-0")

        let fallbackKey = AutoBrightnessPolicy.displayPersistenceKey(
            vendor: 0,
            model: 0,
            serial: 0,
            fallbackID: 7
        )
        #expect(fallbackKey == "display-7")
    }

    @Test("Initial enable matches Retina brightness immediately and force applies even if value matches")
    func initialEnableAndForceSync() {
        let store = AutoBrightnessOffsetStore()
        let key = "4268-53601-123456"

        // No saved offset yet -> defaults to 0.0
        #expect(store.offset(for: key) == 0.0)
        #expect(store.offsetPercentage(for: key) == nil)

        // Enabling auto-brightness with force=true applies software LUT even if current already equals 61
        #expect(store.targetBrightness(for: key, builtinNormalized: 0.61, current: 61, force: true) == 61)
        // Without force, unchanged brightness returns nil (no redundant LUT write)
        #expect(store.targetBrightness(for: key, builtinNormalized: 0.61, current: 61, force: false) == nil)

        // Built-in dims smoothly by 1% -> software auto-brightness follows 1% steps smoothly
        #expect(store.targetBrightness(for: key, builtinNormalized: 0.60, current: 61, force: false) == 60)
    }

    @Test("Manual external adjustments save per-monitor offsets and track future ambient changes")
    func manualOffsetTrackingAndMultiMonitorIsolation() {
        var store = AutoBrightnessOffsetStore()
        let dellKey = "4268-53601-111"
        let lgKey = "7789-22222-222"

        // User brightens Dell to 80% while Retina is at 60% (+20% offset)
        store.recordManualAdjustment(externalNormalized: 0.80, builtinNormalized: 0.60, for: dellKey)
        // User dims LG to 45% while Retina is at 60% (-15% offset)
        store.recordManualAdjustment(externalNormalized: 0.45, builtinNormalized: 0.60, for: lgKey)

        #expect(store.offsetPercentage(for: dellKey) == 20)
        #expect(store.offsetPercentage(for: lgKey) == -15)

        // Room gets darker: Retina drops to 30%
        #expect(store.targetBrightness(for: dellKey, builtinNormalized: 0.30, current: 80, force: false) == 50)
        #expect(store.targetBrightness(for: lgKey, builtinNormalized: 0.30, current: 45, force: false) == 15)

        // Room gets very bright: Retina rises to 90% -> Dell clamps at 100% (unmodified hardware OSD output!)
        let dellBright = store.targetBrightness(for: dellKey, builtinNormalized: 0.90, current: 50, force: false)
        #expect(dellBright == 100)
        #expect(BrightnessMath.gammaScale(forNormalized: Double(dellBright ?? 0) / 100.0) == 1.0)

        // Room gets pitch dark: Retina drops to 5% -> LG clamps at 0% (safe 10% software gamma floor)
        let lgDark = store.targetBrightness(for: lgKey, builtinNormalized: 0.05, current: 15, force: false)
        #expect(lgDark == 0)
        #expect(BrightnessMath.gammaScale(forNormalized: Double(lgDark ?? 0) / 100.0) == 0.10)
    }
}
