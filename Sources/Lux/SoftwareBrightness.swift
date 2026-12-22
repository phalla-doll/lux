import CoreGraphics
import Foundation
import LuxCore

/// Software brightness controller for external monitors without working DDC/CI.
/// Scales each display's hardware ColorSync gamma transfer table cleanly via `CGSetDisplayTransferByTable`
/// using reusable scratch buffers (zero heap allocations while dragging sliders) and restores original
/// baseline tables on exit or when switching back to hardware DDC.
@MainActor
final class SoftwareBrightnessController: SoftwareDimming {
    private struct GammaTable {
        let red: [CGGammaValue]
        let green: [CGGammaValue]
        let blue: [CGGammaValue]
        let count: UInt32
    }

    private var baselines: [CGDirectDisplayID: GammaTable] = [:]
    private var activeLevels: [CGDirectDisplayID: Double] = [:]
    private var lastAppliedScales: [CGDirectDisplayID: CGGammaValue] = [:]

    private final class GammaScratch {
        var red: [CGGammaValue]
        var green: [CGGammaValue]
        var blue: [CGGammaValue]

        init(count: Int) {
            red = [CGGammaValue](repeating: 0, count: count)
            green = [CGGammaValue](repeating: 0, count: count)
            blue = [CGGammaValue](repeating: 0, count: count)
        }

        func reset(count: Int) {
            red = [CGGammaValue](repeating: 0, count: count)
            green = [CGGammaValue](repeating: 0, count: count)
            blue = [CGGammaValue](repeating: 0, count: count)
        }
    }

    // Reusable per-display scratch buffers avoid allocations and array copies during slider drags
    private var scratchByDisplay: [CGDirectDisplayID: GammaScratch] = [:]

    /// Applies normalized brightness (`0.0...1.0`) to an external display via its gamma LUT.
    func setBrightness(normalized: Double, for displayID: CGDirectDisplayID, force: Bool) {
        // Built-in Retina displays are brightness-controlled natively via DisplayServices only;
        // never touch their ColorSync gamma tables.
        guard CGDisplayIsBuiltin(displayID) == 0 else { return }
        let clamped = max(0.0, min(1.0, normalized))
        let baseline = captureBaselineIfNeeded(for: displayID)
        activeLevels[displayID] = clamped

        let scale = CGGammaValue(BrightnessMath.gammaScale(forNormalized: clamped))
        if !force, let last = lastAppliedScales[displayID], abs(last - scale) < 0.0001 {
            return
        }
        lastAppliedScales[displayID] = scale

        if scale >= 0.9999 {
            _ = CGSetDisplayTransferByTable(displayID, baseline.count, baseline.red, baseline.green, baseline.blue)
            return
        }

        let interval = LuxSignpost.signposter.beginInterval("GammaApply")
        defer { LuxSignpost.signposter.endInterval("GammaApply", interval) }

        let n = Int(baseline.count)
        let scratch: GammaScratch
        if let existing = scratchByDisplay[displayID] {
            if existing.red.count != n {
                existing.reset(count: n)
            }
            scratch = existing
        } else {
            scratch = GammaScratch(count: n)
            scratchByDisplay[displayID] = scratch
        }
        for i in 0..<n {
            scratch.red[i] = baseline.red[i] * scale
            scratch.green[i] = baseline.green[i] * scale
            scratch.blue[i] = baseline.blue[i] * scale
        }
        _ = CGSetDisplayTransferByTable(displayID, baseline.count, scratch.red, scratch.green, scratch.blue)
    }

    /// Re-applies the current software level (useful after wake or display reconfiguration).
    func reapplyIfActive(for displayID: CGDirectDisplayID) {
        guard let level = activeLevels[displayID] else { return }
        setBrightness(normalized: level, for: displayID, force: true)
    }

    /// Restores the unmodified baseline gamma table for a specific display (e.g., if DDC becomes available).
    func restore(displayID: CGDirectDisplayID) {
        activeLevels.removeValue(forKey: displayID)
        lastAppliedScales.removeValue(forKey: displayID)
        scratchByDisplay.removeValue(forKey: displayID)
        guard let baseline = baselines.removeValue(forKey: displayID) else { return }
        _ = CGSetDisplayTransferByTable(displayID, baseline.count, baseline.red, baseline.green, baseline.blue)
    }

    /// Restores all software-dimmed displays back to their unmodified baseline gamma tables.
    func restoreAll() {
        let ids = Array(baselines.keys)
        for id in ids {
            restore(displayID: id)
        }
    }

    /// Drops cached baselines for displays that are no longer online.
    func pruneDisconnected(onlineIDs: Set<CGDirectDisplayID>) {
        for id in Array(baselines.keys) where !onlineIDs.contains(id) {
            baselines.removeValue(forKey: id)
            activeLevels.removeValue(forKey: id)
            lastAppliedScales.removeValue(forKey: id)
            scratchByDisplay.removeValue(forKey: id)
        }
    }

    private func captureBaselineIfNeeded(for displayID: CGDirectDisplayID) -> GammaTable {
        if let existing = baselines[displayID] {
            return existing
        }

        let capacity = max(256, Int(CGDisplayGammaTableCapacity(displayID)))
        var red = [CGGammaValue](repeating: 0, count: capacity)
        var green = [CGGammaValue](repeating: 0, count: capacity)
        var blue = [CGGammaValue](repeating: 0, count: capacity)
        var sampleCount: UInt32 = 0

        let err = CGGetDisplayTransferByTable(displayID, UInt32(capacity), &red, &green, &blue, &sampleCount)
        if err == .success, sampleCount >= 2 {
            let n = Int(sampleCount)
            let rSlice = Array(red.prefix(n))
            let gSlice = Array(green.prefix(n))
            let bSlice = Array(blue.prefix(n))

            // Guard against capturing a previously dimmed table left behind by an abrupt crash.
            let peak = max(rSlice.last ?? 0, max(gSlice.last ?? 0, bSlice.last ?? 0))
            if peak >= 0.95 {
                let table = GammaTable(red: rSlice, green: gSlice, blue: bSlice, count: sampleCount)
                baselines[displayID] = table
                return table
            }
        }

        // Clean linear fallback ramp (0.0...1.0)
        let count = UInt32(capacity)
        let ramp = (0..<capacity).map { CGGammaValue($0) / CGGammaValue(capacity - 1) }
        let table = GammaTable(red: ramp, green: ramp, blue: ramp, count: count)
        baselines[displayID] = table
        return table
    }
}
