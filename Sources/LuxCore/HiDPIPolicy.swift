import Foundation

/// Pure value representation of a CoreGraphics display mode for unit-testable HiDPI policy decisions.
public struct DisplayModeDescriptor: Equatable, Hashable, Sendable {
    public let width: Int
    public let height: Int
    public let pixelWidth: Int
    public let pixelHeight: Int
    public let refreshRate: Double
    public let isUsableForDesktopGUI: Bool
    public let isNative: Bool
    public let isDefault: Bool

    public var isHiDPI: Bool {
        pixelWidth > width && pixelHeight > height
    }

    public init(
        width: Int,
        height: Int,
        pixelWidth: Int,
        pixelHeight: Int,
        refreshRate: Double,
        isUsableForDesktopGUI: Bool = true,
        isNative: Bool = false,
        isDefault: Bool = false
    ) {
        self.width = width
        self.height = height
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
        self.refreshRate = refreshRate
        self.isUsableForDesktopGUI = isUsableForDesktopGUI
        self.isNative = isNative
        self.isDefault = isDefault
    }
}

/// A deduplicated, user-selectable scaled resolution option for HiDPI display control.
public struct HiDPIResolutionOption: Identifiable, Equatable, Hashable, Codable, Sendable {
    public let width: Int
    public let height: Int
    public let pixelWidth: Int
    public let pixelHeight: Int
    public let refreshRate: Double
    public let isHiDPI: Bool
    public let isVirtual: Bool

    public var id: String {
        "\(width)x\(height)-\(isHiDPI ? "hidpi" : "lodpi")-\(isVirtual ? "virtual" : "native")"
    }

    public var label: String {
        "\(width) × \(height)"
    }

    public init(
        width: Int,
        height: Int,
        pixelWidth: Int,
        pixelHeight: Int,
        refreshRate: Double,
        isHiDPI: Bool,
        isVirtual: Bool
    ) {
        self.width = width
        self.height = height
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
        self.refreshRate = refreshRate
        self.isHiDPI = isHiDPI
        self.isVirtual = isVirtual
    }
}

/// Explicit reason why HiDPI control is kept disabled for a monitor.
public enum HiDPIUnsupportedReason: Equatable, Hashable, Sendable {
    case builtinDisplay
    case externallyMirrored
    case rotatedVirtualUnsupported
    case invalidDisplayGeometry
    case virtualDisplayAPIUnavailable
    case noSupportedModes

    public var explanation: String {
        switch self {
        case .builtinDisplay:
            return "Built-in Retina display scaling is managed natively by macOS."
        case .externallyMirrored:
            return "HiDPI is disabled while external display mirroring is active."
        case .rotatedVirtualUnsupported:
            return "Virtual HiDPI is unavailable while this display is rotated."
        case .invalidDisplayGeometry:
            return "This display's native resolution is not supported for HiDPI scaling."
        case .virtualDisplayAPIUnavailable:
            return "This monitor has no native HiDPI modes and Virtual HiDPI is unavailable on this macOS version."
        case .noSupportedModes:
            return "No supported HiDPI resolutions are available for this monitor."
        }
    }

    public var shortTag: String {
        switch self {
        case .builtinDisplay: return "built-in Retina"
        case .externallyMirrored: return "externally mirrored"
        case .rotatedVirtualUnsupported: return "rotated"
        case .invalidDisplayGeometry: return "unsupported geometry"
        case .virtualDisplayAPIUnavailable: return "virtual API unavailable"
        case .noSupportedModes: return "no supported modes"
        }
    }
}

/// Whether and how a display supports HiDPI scaling in Lux.
public enum HiDPICapability: Equatable, Sendable {
    case native([HiDPIResolutionOption])
    case virtualFallback([HiDPIResolutionOption])
    case unsupported(HiDPIUnsupportedReason)

    public var isSupported: Bool {
        switch self {
        case .native, .virtualFallback: return true
        case .unsupported: return false
        }
    }

    public var isNative: Bool {
        if case .native = self { return true }
        return false
    }

    public var isVirtualFallback: Bool {
        if case .virtualFallback = self { return true }
        return false
    }

    public var options: [HiDPIResolutionOption] {
        switch self {
        case .native(let opts), .virtualFallback(let opts): return opts
        case .unsupported: return []
        }
    }

    public var unsupportedReason: HiDPIUnsupportedReason? {
        if case .unsupported(let reason) = self { return reason }
        return nil
    }
}

/// Current HiDPI snapshot for a managed display.
public struct HiDPIState: Equatable, Sendable {
    public let capability: HiDPICapability
    public let isEnabled: Bool
    public let activeWidth: Int
    public let activeHeight: Int
    public let activePixelWidth: Int
    public let activePixelHeight: Int
    public let activeRefreshRate: Double

    public var isSupported: Bool { capability.isSupported }
    public var activeResolutionLabel: String { "\(activeWidth) × \(activeHeight)" }

    public init(
        capability: HiDPICapability,
        isEnabled: Bool,
        activeWidth: Int,
        activeHeight: Int,
        activePixelWidth: Int,
        activePixelHeight: Int,
        activeRefreshRate: Double
    ) {
        self.capability = capability
        self.isEnabled = isEnabled
        self.activeWidth = activeWidth
        self.activeHeight = activeHeight
        self.activePixelWidth = activePixelWidth
        self.activePixelHeight = activePixelHeight
        self.activeRefreshRate = activeRefreshRate
    }

    public static func disabled(_ reason: HiDPIUnsupportedReason) -> HiDPIState {
        HiDPIState(
            capability: .unsupported(reason),
            isEnabled: false,
            activeWidth: 0,
            activeHeight: 0,
            activePixelWidth: 0,
            activePixelHeight: 0,
            activeRefreshRate: 60
        )
    }
}

/// Saved logical resolution dimensions (width x height) for persistence across toggles/restarts.
public struct HiDPISavedResolution: Equatable, Hashable, Sendable {
    public let width: Int
    public let height: Int

    public init(width: Int, height: Int) {
        self.width = width
        self.height = height
    }
}

/// Pure policy engine for classifying monitor HiDPI support, filtering native display modes,
/// generating safe Apple Silicon virtual HiDPI presets, and choosing toggle targets.
public enum HiDPIPolicy: Sendable {
    public static let minSupportedMajorAxis = 1280
    public static let minSupportedMinorAxis = 720
    public static let minLogicalWidth = 1280
    /// Conservative backing-store limits compatible across M1/M2/M3/M4 Apple Silicon pipelines.
    public static let maxVirtualBackingWidth = 6144
    public static let maxVirtualBackingHeight = 3456
    public static let nativeAspectRatioTolerance = 0.03
    public static let virtualAspectRatioTolerance = 0.015

    /// Infers the physical panel's native pixel dimensions from the display's mode list.
    public static func nativePanelSize(
        from modes: [DisplayModeDescriptor],
        fallbackWidth: Int,
        fallbackHeight: Int
    ) -> (width: Int, height: Int) {
        let usable = modes.filter { $0.isUsableForDesktopGUI && $0.pixelWidth > 0 && $0.pixelHeight > 0 }
        if let native = usable.filter(\.isNative).max(by: { ($0.pixelWidth * $0.pixelHeight) < ($1.pixelWidth * $1.pixelHeight) }) {
            return (native.pixelWidth, native.pixelHeight)
        }
        if let largestLoDPI = usable.filter({ !$0.isHiDPI }).max(by: { ($0.width * $0.height) < ($1.width * $1.height) }) {
            return (largestLoDPI.width, largestLoDPI.height)
        }
        return (max(0, fallbackWidth), max(0, fallbackHeight))
    }

    /// Checks whether two resolutions share the same aspect ratio within `tolerance`.
    public static func matchesAspectRatio(
        width: Int,
        height: Int,
        targetWidth: Int,
        targetHeight: Int,
        tolerance: Double = nativeAspectRatioTolerance
    ) -> Bool {
        guard width > 0, height > 0, targetWidth > 0, targetHeight > 0 else { return false }
        let ratio = Double(width) / Double(height)
        let target = Double(targetWidth) / Double(targetHeight)
        return abs(ratio - target) / target <= tolerance
    }

    /// Evaluates whether a display supports Native HiDPI, Virtual HiDPI fallback, or must stay disabled.
    public static func evaluateCapability(
        isBuiltin: Bool,
        isExternallyMirrored: Bool,
        rotationDegrees: Double,
        nativeWidth: Int,
        nativeHeight: Int,
        preferredRefreshRate: Double,
        modes: [DisplayModeDescriptor],
        virtualDisplayAPIAvailable: Bool
    ) -> HiDPICapability {
        guard !isBuiltin else {
            return .unsupported(.builtinDisplay)
        }
        guard !isExternallyMirrored else {
            return .unsupported(.externallyMirrored)
        }

        let major = max(nativeWidth, nativeHeight)
        let minor = min(nativeWidth, nativeHeight)
        guard major >= minSupportedMajorAxis, minor >= minSupportedMinorAxis else {
            return .unsupported(.invalidDisplayGeometry)
        }

        let nativeHiDPIModes = deduplicatedModes(
            from: modes,
            hiDPIOnly: true,
            targetWidth: nativeWidth,
            targetHeight: nativeHeight,
            preferredRefreshRate: preferredRefreshRate
        )

        // A monitor qualifies for Native HiDPI when macOS natively exposes usable aspect-matched
        // HiDPI modes larger than half the native major axis (e.g. 2048x1152..3360x1890 on 4K),
        // or exact 2x native at >= 1920pt major axis (e.g. 4K/5K/6K displays).
        let hasUsableNativeHiDPI = nativeHiDPIModes.contains { mode in
            let modeMajor = max(mode.width, mode.height)
            let modePixelMajor = max(mode.pixelWidth, mode.pixelHeight)
            return modeMajor > (major / 2) || (modePixelMajor == major && modeMajor >= 1920)
        }

        // Only keep native HiDPI modes large enough for desktop use (>= 1280pt major axis and
        // >= 38% of the panel's native major axis). If none clear that bar, the panel is treated
        // as having no usable native HiDPI (e.g. a 1080p panel whose only HiDPI modes are tiny
        // 960x540 / 1024x576 downscales) and routed to Virtual HiDPI, where full-size presets exist.
        let minVisibleMajor = max(minLogicalWidth, Int(Double(major) * 0.38))
        let visibleNativeHiDPIModes = nativeHiDPIModes.filter { max($0.width, $0.height) >= minVisibleMajor }

        if hasUsableNativeHiDPI, !visibleNativeHiDPIModes.isEmpty {
            let options = visibleNativeHiDPIModes.map {
                HiDPIResolutionOption(
                    width: $0.width,
                    height: $0.height,
                    pixelWidth: $0.pixelWidth,
                    pixelHeight: $0.pixelHeight,
                    refreshRate: $0.refreshRate,
                    isHiDPI: true,
                    isVirtual: false
                )
            }
            return .native(options)
        }

        // External monitor without usable native HiDPI -> check Virtual HiDPI eligibility.
        let normalizedRotation = abs(rotationDegrees).truncatingRemainder(dividingBy: 360.0)
        let isUnrotated = normalizedRotation < 1.0 || abs(normalizedRotation - 360.0) < 1.0
        guard isUnrotated else {
            return .unsupported(.rotatedVirtualUnsupported)
        }
        guard virtualDisplayAPIAvailable else {
            return .unsupported(.virtualDisplayAPIUnavailable)
        }

        let safeRefresh = preferredRefreshRate > 1.0 ? preferredRefreshRate : 60.0
        let virtualPresets = generateVirtualHiDPIPresets(
            nativeWidth: nativeWidth,
            nativeHeight: nativeHeight,
            refreshRate: safeRefresh
        )
        guard !virtualPresets.isEmpty else {
            return .unsupported(.noSupportedModes)
        }
        return .virtualFallback(virtualPresets)
    }

    /// Deduplicates aspect-matched usable native display modes per `(width, height)`,
    /// choosing the refresh rate closest to `preferredRefreshRate` (or highest refresh rate).
    public static func deduplicatedModes(
        from modes: [DisplayModeDescriptor],
        hiDPIOnly: Bool?,
        targetWidth: Int,
        targetHeight: Int,
        preferredRefreshRate: Double
    ) -> [DisplayModeDescriptor] {
        var bestBySize: [String: DisplayModeDescriptor] = [:]

        for mode in modes where mode.isUsableForDesktopGUI {
            if let hiDPIOnly, mode.isHiDPI != hiDPIOnly {
                continue
            }
            guard matchesAspectRatio(
                width: mode.width,
                height: mode.height,
                targetWidth: targetWidth,
                targetHeight: targetHeight,
                tolerance: nativeAspectRatioTolerance
            ) else {
                continue
            }

            let key = "\(mode.width)x\(mode.height)-\(mode.isHiDPI ? 1 : 0)"
            if let existing = bestBySize[key] {
                if isBetterRefreshRate(candidate: mode.refreshRate, than: existing.refreshRate, preferred: preferredRefreshRate) {
                    bestBySize[key] = mode
                }
            } else {
                bestBySize[key] = mode
            }
        }

        return bestBySize.values.sorted { lhs, rhs in
            if lhs.width != rhs.width { return lhs.width < rhs.width }
            if lhs.height != rhs.height { return lhs.height < rhs.height }
            return lhs.isHiDPI && !rhs.isHiDPI
        }
    }

    /// Generates clean, aspect-ratio-preserving 2x HiDPI presets for a sub-4K external monitor,
    /// staying safely within Apple Silicon's virtual display backing-store limits.
    public static func generateVirtualHiDPIPresets(
        nativeWidth: Int,
        nativeHeight: Int,
        refreshRate: Double
    ) -> [HiDPIResolutionOption] {
        guard nativeWidth >= minSupportedMajorAxis, nativeHeight >= minSupportedMinorAxis else {
            return []
        }

        let aspect = Double(nativeHeight) / Double(nativeWidth)
        let canonicalWidths: Set<Int> = [1440, 1600, 1680, 1920, 2048, 2304, 2560, 2752, 2880, 3072, nativeWidth]

        var candidateWidths: [Int] = []
        let factors: [Double] = [0.75, 0.80, 0.85, 0.90, 1.00]
        for factor in factors {
            candidateWidths.append(roundToEven(Double(nativeWidth) * factor))
        }
        for w in canonicalWidths where w >= Int(Double(nativeWidth) * 0.70) && w <= nativeWidth {
            candidateWidths.append(roundToEven(Double(w)))
        }

        var validByWidth: [Int: HiDPIResolutionOption] = [:]
        for w in candidateWidths {
            guard w >= minLogicalWidth, w <= nativeWidth else { continue }
            let h = roundToEven(Double(w) * aspect)
            guard h >= minSupportedMinorAxis, h <= nativeHeight else { continue }
            let pxW = w * 2
            let pxH = h * 2
            guard pxW <= maxVirtualBackingWidth, pxH <= maxVirtualBackingHeight else { continue }
            guard matchesAspectRatio(
                width: w,
                height: h,
                targetWidth: nativeWidth,
                targetHeight: nativeHeight,
                tolerance: virtualAspectRatioTolerance
            ) else {
                continue
            }

            validByWidth[w] = HiDPIResolutionOption(
                width: w,
                height: h,
                pixelWidth: pxW,
                pixelHeight: pxH,
                refreshRate: refreshRate,
                isHiDPI: true,
                isVirtual: true
            )
        }

        // Collapse near-duplicate widths (< 64pt apart), keeping canonical/native widths over fractional ones.
        let sorted = validByWidth.values.sorted { $0.width < $1.width }
        var pruned: [HiDPIResolutionOption] = []
        for candidate in sorted {
            if let last = pruned.last, abs(candidate.width - last.width) < 64 {
                let candidateIsCanonical = canonicalWidths.contains(candidate.width)
                let lastIsCanonical = canonicalWidths.contains(last.width)
                if candidateIsCanonical && !lastIsCanonical {
                    pruned[pruned.count - 1] = candidate
                }
            } else {
                pruned.append(candidate)
            }
        }
        return pruned
    }

    /// Selects the best native HiDPI mode when toggling HiDPI ON from a LoDPI mode.
    public static func preferredNativeHiDPITarget(
        currentWidth: Int,
        currentHeight: Int,
        savedHiDPI: HiDPISavedResolution?,
        availableHiDPIOptions: [HiDPIResolutionOption]
    ) -> HiDPIResolutionOption? {
        guard !availableHiDPIOptions.isEmpty else { return nil }

        // 1. Exact logical size match (e.g. 2560x1440 LoDPI -> 2560x1440 HiDPI)
        if let exact = availableHiDPIOptions.first(where: { $0.width == currentWidth && $0.height == currentHeight }) {
            return exact
        }
        // 2. Last user-selected HiDPI resolution for this monitor
        if let saved = savedHiDPI,
           let match = availableHiDPIOptions.first(where: { $0.width == saved.width && $0.height == saved.height }) {
            return match
        }
        // 3. Closest logical width (e.g. 3840x2160 LoDPI -> highest HiDPI like 3360x1890)
        return availableHiDPIOptions.min { lhs, rhs in
            abs(lhs.width - currentWidth) < abs(rhs.width - currentWidth)
        }
    }

    /// Selects the best native LoDPI mode when toggling HiDPI OFF on a native HiDPI display.
    public static func preferredNativeLoDPITarget(
        currentWidth: Int,
        currentHeight: Int,
        nativeWidth: Int,
        nativeHeight: Int,
        preferredRefreshRate: Double,
        modes: [DisplayModeDescriptor],
        preferredLoDPI: HiDPISavedResolution? = nil
    ) -> DisplayModeDescriptor? {
        let loDPIModes = deduplicatedModes(
            from: modes,
            hiDPIOnly: false,
            targetWidth: nativeWidth,
            targetHeight: nativeHeight,
            preferredRefreshRate: preferredRefreshRate
        )
        guard !loDPIModes.isEmpty else { return nil }

        // 0. Restore the logical resolution the display was at before HiDPI was enabled
        if let preferredLoDPI,
           let restored = loDPIModes.first(where: { $0.width == preferredLoDPI.width && $0.height == preferredLoDPI.height }) {
            return restored
        }
        // 1. Exact logical size match (e.g. 2560x1440 HiDPI -> 2560x1440 LoDPI)
        if let exact = loDPIModes.first(where: { $0.width == currentWidth && $0.height == currentHeight }) {
            return exact
        }
        // 2. Native panel LoDPI mode (e.g. 3840x2160 LoDPI)
        if let native = loDPIModes.first(where: { $0.width == nativeWidth && $0.height == nativeHeight }) {
            return native
        }
        // 3. Closest logical width
        return loDPIModes.min { abs($0.width - currentWidth) < abs($1.width - currentWidth) }
    }

    /// Selects the default virtual HiDPI preset when enabling Virtual HiDPI for a monitor.
    /// Prefers keeping the current logical resolution, then the last saved preset, then 80% of native.
    public static func defaultVirtualPreset(
        nativeWidth: Int,
        saved: HiDPISavedResolution?,
        presets: [HiDPIResolutionOption],
        currentWidth: Int? = nil,
        currentHeight: Int? = nil
    ) -> HiDPIResolutionOption? {
        guard !presets.isEmpty else { return nil }
        // 1. Keep the current logical size so enabling HiDPI does not change the resolution
        if let currentWidth, let currentHeight,
           let current = presets.first(where: { $0.width == currentWidth && $0.height == currentHeight }) {
            return current
        }
        // 2. Last user-selected HiDPI resolution for this monitor
        if let saved,
           let match = presets.first(where: { $0.width == saved.width && $0.height == saved.height }) {
            return match
        }
        // 3. Fallback heuristic: ~80% of the panel's native width
        let targetWidth = Int(round(Double(nativeWidth) * 0.80))
        return presets.min { abs($0.width - targetWidth) < abs($1.width - targetWidth) }
    }

    private static func roundToEven(_ value: Double) -> Int {
        let rounded = Int(round(value))
        return rounded % 2 == 0 ? rounded : rounded + 1
    }

    private static func isBetterRefreshRate(candidate: Double, than existing: Double, preferred: Double) -> Bool {
        if preferred > 1.0 {
            let candidateDelta = abs(candidate - preferred)
            let existingDelta = abs(existing - preferred)
            if abs(candidateDelta - existingDelta) > 0.5 {
                return candidateDelta < existingDelta
            }
        }
        return candidate > existing
    }
}
