import CoreGraphics
import Foundation
import LuxCore

/// Software brightness controller for external monitors without working DDC/CI.
/// Scales each display's hardware ColorSync gamma transfer table cleanly via `CGSetDisplayTransferByTable`
/// using reusable scratch buffers (zero heap allocations while dragging sliders) and restores original
/// baseline tables on exit or when switching back to hardware DDC.
@MainActor
final class SoftwareBrightnessController {
    private struct GammaTable {
        let red: [CGGammaValue]
        let green: [CGGammaValue]
        let blue: [CGGammaValue]
        let count: UInt32
    }

    private var baselines: [CGDirectDisplayID: GammaTable] = [:]
    private var activeLevels: [CGDirectDisplayID: Double] = [:]
    private var lastAppliedScales: [CGDirectDisplayID: CGGammaValue] = [:]

    // Reusable per-frame scratch buffers to avoid allocations during continuous slider drags
    private var scratchR: [CGGammaValue] = []
    private var scratchG: [CGGammaValue] = []
    private var scratchB: [CGGammaValue] = []

    /// Applies normalized brightness (`0.0...1.0`) to an external display via its gamma LUT.
    func setBrightness(normalized: Double, for displayID: CGDirectDisplayID, force: Bool = false) {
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

        let n = Int(baseline.count)
        if scratchR.count != n {
            scratchR = [CGGammaValue](repeating: 0, count: n)
            scratchG = [CGGammaValue](repeating: 0, count: n)
            scratchB = [CGGammaValue](repeating: 0, count: n)
        }
        for i in 0..<n {
            scratchR[i] = baseline.red[i] * scale
            scratchG[i] = baseline.green[i] * scale
            scratchB[i] = baseline.blue[i] * scale
        }
        _ = CGSetDisplayTransferByTable(displayID, baseline.count, scratchR, scratchG, scratchB)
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
