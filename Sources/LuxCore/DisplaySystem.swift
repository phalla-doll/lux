import CoreGraphics
import Foundation

/// CoreGraphics display queries and mode changes shared by Lux and LuxHiDPIHelper.
public enum DisplaySystem {
    nonisolated(unsafe) private static let modeCopyOptions: CFDictionary = [
        kCGDisplayShowDuplicateLowResolutionModes: kCFBooleanTrue as Any
    ] as CFDictionary

    /// Returns `nil` if CoreGraphics cannot list the displays.
    public static func onlineDisplayIDs() -> [CGDirectDisplayID]? {
        var count: UInt32 = 0
        guard CGGetOnlineDisplayList(0, nil, &count) == .success else { return nil }
        guard count > 0 else { return [] }
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        guard CGGetOnlineDisplayList(count, &ids, &count) == .success else { return nil }
        return Array(ids.prefix(Int(count)))
    }

    /// The key that identifies a monitor in saved settings and in helper sessions.
    public static func persistenceKey(for displayID: CGDirectDisplayID) -> String {
        AutoBrightnessPolicy.displayPersistenceKey(
            vendor: CGDisplayVendorNumber(displayID),
            model: CGDisplayModelNumber(displayID),
            serial: CGDisplaySerialNumber(displayID),
            fallbackID: displayID
        )
    }

    public static func copyAllModes(for displayID: CGDirectDisplayID) -> [CGDisplayMode] {
        (CGDisplayCopyAllDisplayModes(displayID, modeCopyOptions) as? [CGDisplayMode]) ?? []
    }

    /// Finds the usable mode with this logical size, preferring the refresh rate nearest to
    /// `preferredRefreshRate`, then the highest refresh rate.
    public static func bestMatchingMode(
        in modes: [CGDisplayMode],
        width: Int,
        height: Int,
        isHiDPI: Bool,
        preferredRefreshRate: Double
    ) -> CGDisplayMode? {
        let candidates = modes.filter { mode in
            guard mode.isUsableForDesktopGUI() else { return false }
            let modeHiDPI = mode.pixelWidth > mode.width && mode.pixelHeight > mode.height
            return mode.width == width && mode.height == height && modeHiDPI == isHiDPI
        }
        return candidates.min { lhs, rhs in
            if preferredRefreshRate > 1.0 {
                let d1 = abs(lhs.refreshRate - preferredRefreshRate)
                let d2 = abs(rhs.refreshRate - preferredRefreshRate)
                if abs(d1 - d2) > 0.5 {
                    return d1 < d2
                }
            }
            return lhs.refreshRate > rhs.refreshRate
        }
    }

    public static func configureMode(
        _ mode: CGDisplayMode,
        for displayID: CGDirectDisplayID,
        option: CGConfigureOption
    ) -> Bool {
        var config: CGDisplayConfigRef?
        guard CGBeginDisplayConfiguration(&config) == .success, let config else {
            LuxLog.display.error("Cannot begin a mode change for display \(displayID)")
            return false
        }
        let configured = CGConfigureDisplayWithDisplayMode(config, displayID, mode, nil)
        guard configured == .success else {
            CGCancelDisplayConfiguration(config)
            LuxLog.display.error("Mode rejected for display \(displayID): error \(configured.rawValue)")
            return false
        }
        let completed = CGCompleteDisplayConfiguration(config, option)
        if completed != .success {
            LuxLog.display.error("Mode change failed for display \(displayID): error \(completed.rawValue)")
        }
        return completed == .success
    }
}
