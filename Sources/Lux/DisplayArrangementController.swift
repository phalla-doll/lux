import CoreGraphics
import Foundation
import LuxCore

/// Applies built-in-relative display arrangement presets through a single CoreGraphics
/// display-configuration transaction.
enum DisplayArrangementController {
    /// A display participating in arrangement, resolved to its effective CoreGraphics display ID
    /// (the mirror-master virtual display while Virtual HiDPI is active, otherwise the physical ID).
    struct Display {
        let key: String
        let displayID: CGDirectDisplayID
        let isBuiltin: Bool
    }

    /// Applies `placement` relative to the built-in display and returns `true` when a display
    /// configuration change was committed. Returns `false` when nothing needed to move, the
    /// built-in display is unavailable, or the transaction failed (e.g. full-screen app active).
    @discardableResult
    static func apply(placement: DisplayPlacement, displays: [Display]) -> Bool {
        // In clamshell the built-in display is offline or asleep; never apply built-in-relative
        // presets without an active anchor display.
        guard let builtin = displays.first(where: \.isBuiltin),
              CGDisplayIsActive(builtin.displayID) != 0 else {
            return false
        }
        let externals = displays.filter { !$0.isBuiltin }
        guard !externals.isEmpty,
              externals.allSatisfy({ CGDisplayIsActive($0.displayID) != 0 }) else {
            return false
        }

        // Setting the origin of a display that mirrors another removes it from its mirror set.
        // Lux's Virtual HiDPI master is never a mirror member (only the physical panel mirrors it),
        // so this guard only blocks manual "Mirror Displays" layouts.
        guard !externals.contains(where: { CGDisplayMirrorsDisplay($0.displayID) != 0 }) else {
            return false
        }

        let builtinFrame = frame(for: builtin)
        let externalFrames = externals.map(frame(for:))
        let targets = DisplayArrangementPolicy.targetOrigins(
            builtin: builtinFrame,
            externals: externalFrames,
            placement: placement
        )
        let currentByKey = Dictionary(
            externalFrames.map { ($0.key, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        let needsChange = targets.contains { target in
            guard let current = currentByKey[target.key] else { return false }
            return current.x != Int(target.x) || current.y != Int(target.y)
        }
        guard needsChange else { return false }

        var config: CGDisplayConfigRef?
        guard CGBeginDisplayConfiguration(&config) == .success, let config else { return false }
        for target in targets {
            guard let display = externals.first(where: { $0.key == target.key }) else { continue }
            guard CGConfigureDisplayOrigin(config, display.displayID, target.x, target.y) == .success else {
                CGCancelDisplayConfiguration(config)
                return false
            }
        }
        guard CGCompleteDisplayConfiguration(config, .permanently) == .success else {
            return false
        }
        return true
    }

    /// Classifies the current arrangement of the external displays relative to the built-in display.
    /// Returns `nil` in clamshell or when any participating display is inactive.
    static func currentPlacement(displays: [Display]) -> DisplayPlacement? {
        guard let builtin = displays.first(where: \.isBuiltin),
              CGDisplayIsActive(builtin.displayID) != 0 else {
            return nil
        }
        let externals = displays.filter { !$0.isBuiltin }
        guard !externals.isEmpty,
              externals.allSatisfy({ CGDisplayIsActive($0.displayID) != 0 }) else {
            return nil
        }
        return DisplayArrangementPolicy.currentPlacement(
            builtin: frame(for: builtin),
            externals: externals.map(frame(for:))
        )
    }

    private static func frame(for display: Display) -> DisplayArrangementFrame {
        let bounds = CGDisplayBounds(display.displayID)
        return DisplayArrangementFrame(
            key: display.key,
            x: Int(bounds.origin.x.rounded()),
            y: Int(bounds.origin.y.rounded()),
            width: Int(bounds.width.rounded()),
            height: Int(bounds.height.rounded())
        )
    }
}
