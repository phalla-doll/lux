import CoreGraphics
import Foundation

/// Pure brightness stepping, clamping, and screen-coordinate math.
public enum BrightnessMath: Sendable {
    /// Computes the next hardware brightness value for a key press (`direction`: `+1` or `-1`).
    public static func steppedBrightness(
        current: Int,
        max maxValue: Int,
        direction: Int,
        fine: Bool
    ) -> Int {
        guard maxValue > 0, direction != 0 else { return max(0, current) }
        let stepDivisor = fine ? 50.0 : 16.0
        let step = Swift.max(1, Int(round(Double(maxValue) / stepDivisor)))
        let signedDirection = direction > 0 ? 1 : -1
        return Swift.max(0, Swift.min(maxValue, current + step * signedDirection))
    }

    /// Normalizes a hardware brightness value into `0.0...1.0`.
    public static func normalized(current: Int, max maxValue: Int) -> Double {
        guard maxValue > 0 else { return 0 }
        return Swift.max(0, Swift.min(1, Double(current) / Double(maxValue)))
    }

    /// Maps normalized brightness (`0.0...1.0`) to a perceptual gamma LUT multiplier (`0.10...1.0`).
    /// Keeps a safe visible floor at `0%` so a software-dimmed screen never turns completely black.
    public static func gammaScale(forNormalized normalized: Double) -> Double {
        let clamped = Swift.max(0.0, Swift.min(1.0, normalized))
        let minFloor = 0.10
        if clamped >= 1.0 { return 1.0 }
        return minFloor + (1.0 - minFloor) * pow(clamped, 1.35)
    }

    /// Computes a clamped relative brightness offset (`-1.0...1.0`) between an external display
    /// and the built-in Retina display so manual tweaks are preserved during auto-brightness sync.
    public static func syncedOffset(externalNormalized: Double, builtinNormalized: Double) -> Double {
        let ext = Swift.max(0.0, Swift.min(1.0, externalNormalized))
        let builtin = Swift.max(0.0, Swift.min(1.0, builtinNormalized))
        return Swift.max(-1.0, Swift.min(1.0, ext - builtin))
    }

    /// Recommended minimum step threshold before issuing a synced brightness update.
    /// Uses a ~2% deadband for hardware DDC/CI to prevent I2C flicker/spam, and 1 step for software LUTs.
    public static func syncDeadband(max maxValue: Int, isHardwareDDC: Bool) -> Int {
        guard maxValue > 0 else { return 1 }
        guard isHardwareDDC else { return 1 }
        return Swift.max(2, Int(round(Double(maxValue) * 0.02)))
    }

    /// Computes the next synced external brightness given the built-in display's normalized brightness
    /// and the monitor's relative offset. Returns `nil` when the delta is within `minStep` (unless
    /// converging to exact `0` or `maxValue`).
    public static func syncedTargetBrightness(
        builtinNormalized: Double,
        offset: Double,
        current: Int,
        max maxValue: Int,
        minStep: Int = 2
    ) -> Int? {
        guard maxValue > 0 else { return nil }
        let builtin = Swift.max(0.0, Swift.min(1.0, builtinNormalized))
        let clampedOffset = Swift.max(-1.0, Swift.min(1.0, offset))
        let targetNormalized = Swift.max(0.0, Swift.min(1.0, builtin + clampedOffset))
        let target = Int(round(targetNormalized * Double(maxValue)))
        let clampedCurrent = Swift.max(0, Swift.min(maxValue, current))

        guard target != clampedCurrent else { return nil }

        let threshold = Swift.max(1, minStep)
        let delta = abs(target - clampedCurrent)
        if delta < threshold && target != 0 && target != maxValue {
            return nil
        }
        return target
    }

    /// Converts a brightness value to the same proportion of a different maximum.
    public static func rescaled(_ value: Int, fromMax: Int, toMax: Int) -> Int {
        Int(round(normalized(current: value, max: fromMax) * Double(Swift.max(0, toMax))))
    }

    /// Software level to use when hardware control stops while the backlight stays at `hardware`.
    /// The backlight already dims the screen, so software dims only the part below that level.
    public static func softwareLevel(desired: Double, hardware: Double) -> Double {
        guard hardware > 0 else { return 1 }
        return Swift.max(0, Swift.min(1, desired / hardware))
    }

    /// Computes squared Euclidean distance from a point to the nearest point inside a rect (0 if contained).
    public static func distanceSquared(from point: CGPoint, to rect: CGRect) -> CGFloat {
        let dx = Swift.max(rect.minX - point.x, 0, point.x - rect.maxX)
        let dy = Swift.max(rect.minY - point.y, 0, point.y - rect.maxY)
        return dx * dx + dy * dy
    }
}
