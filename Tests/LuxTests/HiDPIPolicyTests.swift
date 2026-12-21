import Testing
@testable import LuxCore

@Suite("HiDPIPolicy")
struct HiDPIPolicyTests {
    /// Representative mode list modeled from a real 4K external monitor (DELL U3223QE).
    private static let dell4KModes: [DisplayModeDescriptor] = [
        DisplayModeDescriptor(width: 800, height: 600, pixelWidth: 1600, pixelHeight: 1200, refreshRate: 60),
        DisplayModeDescriptor(width: 1024, height: 768, pixelWidth: 1024, pixelHeight: 768, refreshRate: 60),
        DisplayModeDescriptor(width: 1280, height: 720, pixelWidth: 2560, pixelHeight: 1440, refreshRate: 60),
        DisplayModeDescriptor(width: 1504, height: 846, pixelWidth: 3008, pixelHeight: 1692, refreshRate: 60),
        DisplayModeDescriptor(width: 1680, height: 1050, pixelWidth: 1680, pixelHeight: 1050, refreshRate: 60),
        DisplayModeDescriptor(width: 1920, height: 1080, pixelWidth: 3840, pixelHeight: 2160, refreshRate: 60, isNative: true, isDefault: true),
        DisplayModeDescriptor(width: 1920, height: 1080, pixelWidth: 3840, pixelHeight: 2160, refreshRate: 30, isNative: true),
        DisplayModeDescriptor(width: 1920, height: 1080, pixelWidth: 1920, pixelHeight: 1080, refreshRate: 60),
        DisplayModeDescriptor(width: 2048, height: 1152, pixelWidth: 4096, pixelHeight: 2304, refreshRate: 60),
        DisplayModeDescriptor(width: 2048, height: 1152, pixelWidth: 4096, pixelHeight: 2304, refreshRate: 30),
        DisplayModeDescriptor(width: 2304, height: 1296, pixelWidth: 4608, pixelHeight: 2592, refreshRate: 60),
        DisplayModeDescriptor(width: 2560, height: 1440, pixelWidth: 5120, pixelHeight: 2880, refreshRate: 60),
        DisplayModeDescriptor(width: 2560, height: 1440, pixelWidth: 5120, pixelHeight: 2880, refreshRate: 30),
        DisplayModeDescriptor(width: 2560, height: 1440, pixelWidth: 2560, pixelHeight: 1440, refreshRate: 60),
        DisplayModeDescriptor(width: 3008, height: 1692, pixelWidth: 6016, pixelHeight: 3384, refreshRate: 60),
        DisplayModeDescriptor(width: 3200, height: 1800, pixelWidth: 6400, pixelHeight: 3600, refreshRate: 60),
        DisplayModeDescriptor(width: 3360, height: 1890, pixelWidth: 6720, pixelHeight: 3780, refreshRate: 60),
        DisplayModeDescriptor(width: 3840, height: 2160, pixelWidth: 3840, pixelHeight: 2160, refreshRate: 60, isNative: true),
        DisplayModeDescriptor(width: 3840, height: 2160, pixelWidth: 3840, pixelHeight: 2160, refreshRate: 30, isNative: true)
    ]

    /// Representative mode list for a 27" 1440p monitor (macOS exposes no useful >50% native HiDPI modes).
    private static let qhd1440pModes: [DisplayModeDescriptor] = [
        DisplayModeDescriptor(width: 1280, height: 720, pixelWidth: 2560, pixelHeight: 1440, refreshRate: 60),
        DisplayModeDescriptor(width: 1600, height: 900, pixelWidth: 1600, pixelHeight: 900, refreshRate: 60),
        DisplayModeDescriptor(width: 1920, height: 1080, pixelWidth: 1920, pixelHeight: 1080, refreshRate: 60),
        DisplayModeDescriptor(width: 2048, height: 1152, pixelWidth: 2048, pixelHeight: 1152, refreshRate: 60),
        DisplayModeDescriptor(width: 2560, height: 1440, pixelWidth: 2560, pixelHeight: 1440, refreshRate: 75, isNative: true, isDefault: true),
        DisplayModeDescriptor(width: 2560, height: 1440, pixelWidth: 2560, pixelHeight: 1440, refreshRate: 60, isNative: true)
    ]

    @Test("Built-in Retina display always disables HiDPI control")
    func builtinDisplayIsUnsupported() {
        let capability = HiDPIPolicy.evaluateCapability(
            isBuiltin: true,
            isExternallyMirrored: false,
            rotationDegrees: 0,
            nativeWidth: 3024,
            nativeHeight: 1964,
            preferredRefreshRate: 120,
            modes: Self.dell4KModes,
            virtualDisplayAPIAvailable: true
        )
        #expect(capability == .unsupported(.builtinDisplay))
        #expect(!capability.isSupported)
    }

    @Test("Externally mirrored display keeps HiDPI disabled")
    func externallyMirroredIsUnsupported() {
        let capability = HiDPIPolicy.evaluateCapability(
            isBuiltin: false,
            isExternallyMirrored: true,
            rotationDegrees: 0,
            nativeWidth: 3840,
            nativeHeight: 2160,
            preferredRefreshRate: 60,
            modes: Self.dell4KModes,
            virtualDisplayAPIAvailable: true
        )
        #expect(capability == .unsupported(.externallyMirrored))
    }

    @Test("4K external monitor qualifies for Native HiDPI, deduplicates refresh rates, and filters non-16:9 modes")
    func fourKMonitorUsesNativeHiDPI() {
        let native = HiDPIPolicy.nativePanelSize(from: Self.dell4KModes, fallbackWidth: 0, fallbackHeight: 0)
        #expect(native.width == 3840)
        #expect(native.height == 2160)

        let capability = HiDPIPolicy.evaluateCapability(
            isBuiltin: false,
            isExternallyMirrored: false,
            rotationDegrees: 0,
            nativeWidth: native.width,
            nativeHeight: native.height,
            preferredRefreshRate: 60,
            modes: Self.dell4KModes,
            virtualDisplayAPIAvailable: true
        )

        guard case .native(let options) = capability else {
            Issue.record("Expected .native capability for 4K monitor, got \(capability)")
            return
        }

        let widths = options.map(\.width)
        // Includes macOS's hidden intermediate HiDPI steps (2048, 2304, 3200) and excludes 4:3 (800x600) & 16:10 (1680x1050)
        #expect(widths.contains(1920))
        #expect(widths.contains(2048))
        #expect(widths.contains(2304))
        #expect(widths.contains(2560))
        #expect(widths.contains(3008))
        #expect(widths.contains(3200))
        #expect(widths.contains(3360))
        #expect(!widths.contains(800))
        #expect(!widths.contains(1680))
        #expect(!widths.contains(3840)) // 3840x2160 is LoDPI only

        // Deduplicated to 60Hz (not duplicate 30Hz entries)
        let mode2560 = options.filter { $0.width == 2560 }
        #expect(mode2560.count == 1)
        #expect(mode2560.first?.refreshRate == 60)
        #expect(mode2560.first?.isVirtual == false)
    }

    @Test("1440p external monitor uses Virtual HiDPI fallback when API is available, and disables when unavailable")
    func qhd1440pUsesVirtualFallback() {
        let native = HiDPIPolicy.nativePanelSize(from: Self.qhd1440pModes, fallbackWidth: 0, fallbackHeight: 0)
        #expect(native.width == 2560)
        #expect(native.height == 1440)

        let supported = HiDPIPolicy.evaluateCapability(
            isBuiltin: false,
            isExternallyMirrored: false,
            rotationDegrees: 0,
            nativeWidth: native.width,
            nativeHeight: native.height,
            preferredRefreshRate: 75,
            modes: Self.qhd1440pModes,
            virtualDisplayAPIAvailable: true
        )

        guard case .virtualFallback(let presets) = supported else {
            Issue.record("Expected .virtualFallback for 1440p monitor, got \(supported)")
            return
        }

        #expect(presets.allSatisfy { $0.isVirtual && $0.isHiDPI })
        #expect(presets.allSatisfy { $0.pixelWidth <= HiDPIPolicy.maxVirtualBackingWidth && $0.pixelHeight <= HiDPIPolicy.maxVirtualBackingHeight })
        #expect(presets.contains { $0.width == 1920 && $0.height == 1080 })
        #expect(presets.contains { $0.width == 2048 && $0.height == 1152 })
        #expect(presets.contains { $0.width == 2560 && $0.height == 1440 })

        let defaultPreset = HiDPIPolicy.defaultVirtualPreset(nativeWidth: 2560, saved: nil, presets: presets)
        #expect(defaultPreset?.width == 2048)
        #expect(defaultPreset?.height == 1152)

        // When CGVirtualDisplay runtime API is unavailable, monitor must stay disabled
        let unavailable = HiDPIPolicy.evaluateCapability(
            isBuiltin: false,
            isExternallyMirrored: false,
            rotationDegrees: 0,
            nativeWidth: native.width,
            nativeHeight: native.height,
            preferredRefreshRate: 75,
            modes: Self.qhd1440pModes,
            virtualDisplayAPIAvailable: false
        )
        #expect(unavailable == .unsupported(.virtualDisplayAPIUnavailable))
    }

    @Test("3440x1440 ultrawide virtual presets preserve aspect ratio and respect Apple Silicon backing limits")
    func ultrawideVirtualPresetsRespectLimits() {
        let presets = HiDPIPolicy.generateVirtualHiDPIPresets(
            nativeWidth: 3440,
            nativeHeight: 1440,
            refreshRate: 100
        )
        #expect(!presets.isEmpty)
        for preset in presets {
            #expect(preset.pixelWidth <= HiDPIPolicy.maxVirtualBackingWidth)
            #expect(preset.pixelHeight <= HiDPIPolicy.maxVirtualBackingHeight)
            #expect(preset.width % 2 == 0)
            #expect(preset.height % 2 == 0)
            #expect(HiDPIPolicy.matchesAspectRatio(
                width: preset.width,
                height: preset.height,
                targetWidth: 3440,
                targetHeight: 1440,
                tolerance: HiDPIPolicy.virtualAspectRatioTolerance
            ))
        }
        // Native 3440x1440 at 2x would require 6880px width (> 6144px cap), so it must be excluded
        #expect(!presets.contains { $0.width == 3440 })
    }

    @Test("1080p external monitor generates clean virtual HiDPI presets")
    func fullHD1080pVirtualPresets() {
        let presets = HiDPIPolicy.generateVirtualHiDPIPresets(
            nativeWidth: 1920,
            nativeHeight: 1080,
            refreshRate: 60
        )
        #expect(presets.contains { $0.width == 1440 && $0.height == 810 })
        #expect(presets.contains { $0.width == 1600 && $0.height == 900 })
        #expect(presets.contains { $0.width == 1920 && $0.height == 1080 && $0.pixelWidth == 3840 && $0.pixelHeight == 2160 })
    }

    @Test("Rotated sub-4K display and tiny displays stay disabled")
    func rotatedAndSmallDisplaysDisabled() {
        let rotatedSub4K = HiDPIPolicy.evaluateCapability(
            isBuiltin: false,
            isExternallyMirrored: false,
            rotationDegrees: 90,
            nativeWidth: 1440,
            nativeHeight: 2560,
            preferredRefreshRate: 60,
            modes: [],
            virtualDisplayAPIAvailable: true
        )
        #expect(rotatedSub4K == .unsupported(.rotatedVirtualUnsupported))

        let tinyDisplay = HiDPIPolicy.evaluateCapability(
            isBuiltin: false,
            isExternallyMirrored: false,
            rotationDegrees: 0,
            nativeWidth: 800,
            nativeHeight: 600,
            preferredRefreshRate: 60,
            modes: [],
            virtualDisplayAPIAvailable: true
        )
        #expect(tinyDisplay == .unsupported(.invalidDisplayGeometry))
    }

    /// Real DELL P2414H (1920x1080 panel) mode list: macOS exposes only tiny downscaled HiDPI modes
    /// (960x540 and 1024x576) and no 1920x1080 HiDPI mode.
    private static let dell1080pWithTinyHiDPIModes: [DisplayModeDescriptor] = [
        DisplayModeDescriptor(width: 800, height: 600, pixelWidth: 1600, pixelHeight: 1200, refreshRate: 60),
        DisplayModeDescriptor(width: 960, height: 540, pixelWidth: 1920, pixelHeight: 1080, refreshRate: 60, isNative: true),
        DisplayModeDescriptor(width: 1024, height: 576, pixelWidth: 2048, pixelHeight: 1152, refreshRate: 60),
        DisplayModeDescriptor(width: 1920, height: 1080, pixelWidth: 1920, pixelHeight: 1080, refreshRate: 60, isNative: true, isDefault: true)
    ]

    @Test("1080p panel with only tiny native HiDPI modes routes to Virtual HiDPI instead of native")
    func fullHD1080pWithTinyHiDPIModesUsesVirtualFallback() {
        let native = HiDPIPolicy.nativePanelSize(from: Self.dell1080pWithTinyHiDPIModes, fallbackWidth: 0, fallbackHeight: 0)
        #expect(native.width == 1920)
        #expect(native.height == 1080)

        let capability = HiDPIPolicy.evaluateCapability(
            isBuiltin: false,
            isExternallyMirrored: false,
            rotationDegrees: 0,
            nativeWidth: native.width,
            nativeHeight: native.height,
            preferredRefreshRate: 60,
            modes: Self.dell1080pWithTinyHiDPIModes,
            virtualDisplayAPIAvailable: true
        )

        guard case .virtualFallback(let presets) = capability else {
            Issue.record("Expected .virtualFallback for 1080p panel with only tiny HiDPI modes, got \(capability)")
            return
        }
        // Full-size preset preserves the 1920x1080 logical resolution
        #expect(presets.contains { $0.width == 1920 && $0.height == 1080 && $0.pixelWidth == 3840 && $0.pixelHeight == 2160 })

        // Enabling HiDPI from 1920x1080 keeps 1920x1080
        let target = HiDPIPolicy.defaultVirtualPreset(
            nativeWidth: native.width,
            saved: nil,
            presets: presets,
            currentWidth: 1920,
            currentHeight: 1080
        )
        #expect(target?.width == 1920)
        #expect(target?.height == 1080)
    }

    @Test("Native HiDPI toggle picks exact logical match, saved mode, or closest mode")
    func nativeToggleTargetSelection() {
        guard case .native(let options) = HiDPIPolicy.evaluateCapability(
            isBuiltin: false,
            isExternallyMirrored: false,
            rotationDegrees: 0,
            nativeWidth: 3840,
            nativeHeight: 2160,
            preferredRefreshRate: 60,
            modes: Self.dell4KModes,
            virtualDisplayAPIAvailable: true
        ) else {
            Issue.record("Expected native capability")
            return
        }

        // Toggling ON from 2560x1440 LoDPI -> exact 2560x1440 HiDPI
        let exact = HiDPIPolicy.preferredNativeHiDPITarget(
            currentWidth: 2560,
            currentHeight: 1440,
            savedHiDPI: HiDPISavedResolution(width: 2048, height: 1152),
            availableHiDPIOptions: options
        )
        #expect(exact?.width == 2560)

        // Toggling ON from 3840x2160 LoDPI -> restores saved 2560x1440 HiDPI
        let restored = HiDPIPolicy.preferredNativeHiDPITarget(
            currentWidth: 3840,
            currentHeight: 2160,
            savedHiDPI: HiDPISavedResolution(width: 2560, height: 1440),
            availableHiDPIOptions: options
        )
        #expect(restored?.width == 2560)

        // Toggling ON from 3840x2160 LoDPI with no saved mode -> closest (3360x1890)
        let closest = HiDPIPolicy.preferredNativeHiDPITarget(
            currentWidth: 3840,
            currentHeight: 2160,
            savedHiDPI: nil,
            availableHiDPIOptions: options
        )
        #expect(closest?.width == 3360)

        // Toggling OFF from 2560x1440 HiDPI -> exact 2560x1440 LoDPI
        let exactLoDPI = HiDPIPolicy.preferredNativeLoDPITarget(
            currentWidth: 2560,
            currentHeight: 1440,
            nativeWidth: 3840,
            nativeHeight: 2160,
            preferredRefreshRate: 60,
            modes: Self.dell4KModes
        )
        #expect(exactLoDPI?.width == 2560)
        #expect(exactLoDPI?.isHiDPI == false)

        // Toggling OFF from 2304x1296 HiDPI (no 2304x1296 LoDPI in list) -> native 3840x2160 LoDPI
        let nativeLoDPI = HiDPIPolicy.preferredNativeLoDPITarget(
            currentWidth: 2304,
            currentHeight: 1296,
            nativeWidth: 3840,
            nativeHeight: 2160,
            preferredRefreshRate: 60,
            modes: Self.dell4KModes
        )
        #expect(nativeLoDPI?.width == 3840)
        #expect(nativeLoDPI?.isHiDPI == false)

        // Toggling OFF restores the pre-enable LoDPI resolution even when the current HiDPI size exists in LoDPI
        let restoredLoDPI = HiDPIPolicy.preferredNativeLoDPITarget(
            currentWidth: 2560,
            currentHeight: 1440,
            nativeWidth: 3840,
            nativeHeight: 2160,
            preferredRefreshRate: 60,
            modes: Self.dell4KModes,
            preferredLoDPI: HiDPISavedResolution(width: 3840, height: 2160)
        )
        #expect(restoredLoDPI?.width == 3840)
        #expect(restoredLoDPI?.height == 2160)
        #expect(restoredLoDPI?.isHiDPI == false)
    }

    @Test("Default virtual preset keeps current logical size before saved or heuristic")
    func virtualPresetPrefersCurrentLogicalSize() {
        let presets = HiDPIPolicy.generateVirtualHiDPIPresets(
            nativeWidth: 2560,
            nativeHeight: 1440,
            refreshRate: 75
        )

        // Current logical size wins over a saved different preset
        let keepCurrent = HiDPIPolicy.defaultVirtualPreset(
            nativeWidth: 2560,
            saved: HiDPISavedResolution(width: 2048, height: 1152),
            presets: presets,
            currentWidth: 1920,
            currentHeight: 1080
        )
        #expect(keepCurrent?.width == 1920)
        #expect(keepCurrent?.height == 1080)

        // Without a current size, saved wins
        let savedWins = HiDPIPolicy.defaultVirtualPreset(
            nativeWidth: 2560,
            saved: HiDPISavedResolution(width: 2048, height: 1152),
            presets: presets
        )
        #expect(savedWins?.width == 2048)
    }
}
