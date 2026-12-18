import CoreGraphics
import Testing
@testable import LuxCore

@Suite("BrightnessMath")
struct BrightnessMathTests {
    @Test("Normal and fine brightness stepping on 0..100 range")
    func steppingStandardRange() {
        // Normal step = round(100 / 16) = 6
        #expect(BrightnessMath.steppedBrightness(current: 20, max: 100, direction: 1, fine: false) == 26)
        #expect(BrightnessMath.steppedBrightness(current: 20, max: 100, direction: -1, fine: false) == 14)

        // Fine step = round(100 / 50) = 2
        #expect(BrightnessMath.steppedBrightness(current: 20, max: 100, direction: 1, fine: true) == 22)
        #expect(BrightnessMath.steppedBrightness(current: 20, max: 100, direction: -1, fine: true) == 18)
    }

    @Test("Clamps cleanly at lower and upper bounds")
    func steppingClamping() {
        #expect(BrightnessMath.steppedBrightness(current: 2, max: 100, direction: -1, fine: false) == 0)
        #expect(BrightnessMath.steppedBrightness(current: 0, max: 100, direction: -1, fine: true) == 0)
        #expect(BrightnessMath.steppedBrightness(current: 97, max: 100, direction: 1, fine: false) == 100)
        #expect(BrightnessMath.steppedBrightness(current: 100, max: 100, direction: 1, fine: true) == 100)
    }

    @Test("Always steps by at least 1 on small max ranges")
    func steppingSmallRange() {
        #expect(BrightnessMath.steppedBrightness(current: 3, max: 10, direction: 1, fine: true) == 4)
        #expect(BrightnessMath.steppedBrightness(current: 3, max: 10, direction: -1, fine: true) == 2)
    }

    @Test("Normalized brightness clamps out-of-range inputs and guards zero max")
    func normalizedValues() {
        #expect(BrightnessMath.normalized(current: 50, max: 100) == 0.5)
        #expect(BrightnessMath.normalized(current: 120, max: 100) == 1.0)
        #expect(BrightnessMath.normalized(current: -10, max: 100) == 0.0)
        #expect(BrightnessMath.normalized(current: 20, max: 0) == 0.0)
    }

    @Test("Converts Quartz top-left window coordinates to Cocoa bottom-left center")
    func quartzToCocoaCenter() {
        // Primary screen: 1800 x 1169; window on external monitor to the right at Quartz (2000, 100, 800, 600)
        let center = BrightnessMath.cocoaWindowCenter(
            quartzOrigin: CGPoint(x: 2000, y: 100),
            size: CGSize(width: 800, height: 600),
            primaryScreenHeight: 1169
        )
        #expect(center == CGPoint(x: 2400, y: 769))

        // Invalid zero-sized window returns nil
        #expect(BrightnessMath.cocoaWindowCenter(
            quartzOrigin: .zero,
            size: CGSize(width: 0, height: 100),
            primaryScreenHeight: 1169
        ) == nil)
    }

    @Test("Distance squared from point to rect")
    func distanceSquaredToRect() {
        let rect = CGRect(x: 0, y: 0, width: 100, height: 100)
        #expect(BrightnessMath.distanceSquared(from: CGPoint(x: 50, y: 50), to: rect) == 0)
        #expect(BrightnessMath.distanceSquared(from: CGPoint(x: 100, y: 100), to: rect) == 0)
        #expect(BrightnessMath.distanceSquared(from: CGPoint(x: 103, y: 104), to: rect) == 25)
    }

    @Test("Software gamma scale preserves safe floor, full output, and monotonicity")
    func softwareGammaScale() {
        #expect(BrightnessMath.gammaScale(forNormalized: 0.0) == 0.10)
        #expect(BrightnessMath.gammaScale(forNormalized: -0.5) == 0.10)
        #expect(BrightnessMath.gammaScale(forNormalized: 1.0) == 1.0)
        #expect(BrightnessMath.gammaScale(forNormalized: 1.5) == 1.0)

        let low = BrightnessMath.gammaScale(forNormalized: 0.25)
        let mid = BrightnessMath.gammaScale(forNormalized: 0.50)
        let high = BrightnessMath.gammaScale(forNormalized: 0.75)
        #expect(low > 0.10 && low < mid && mid < high && high < 1.0)
    }

    @Test("Synced offset captures and clamps relative difference between external and built-in displays")
    func syncedOffsetMath() {
        #expect(abs(BrightnessMath.syncedOffset(externalNormalized: 0.75, builtinNormalized: 0.60) - 0.15) < 1e-9)
        #expect(abs(BrightnessMath.syncedOffset(externalNormalized: 0.40, builtinNormalized: 0.60) - (-0.20)) < 1e-9)
        #expect(BrightnessMath.syncedOffset(externalNormalized: 1.5, builtinNormalized: -0.2) == 1.0)
        #expect(BrightnessMath.syncedOffset(externalNormalized: -0.5, builtinNormalized: 1.2) == -1.0)
    }

    @Test("Synced target brightness applies offset, respects DDC deadband, and reaches endpoints")
    func syncedTargetBrightnessMath() {
        // Built-in drops from 0.60 to 0.35 with +0.15 offset => target 50 (current 75 -> delta 25 >= 2)
        #expect(BrightnessMath.syncedTargetBrightness(
            builtinNormalized: 0.35,
            offset: 0.15,
            current: 75,
            max: 100,
            minStep: 2
        ) == 50)

        // Tiny 1-step change inside deadband is skipped for DDC gentleness
        #expect(BrightnessMath.syncedTargetBrightness(
            builtinNormalized: 0.61,
            offset: 0.15,
            current: 75,
            max: 100,
            minStep: 2
        ) == nil)

        // Exact endpoints (0 and max) always converge even if delta < minStep
        #expect(BrightnessMath.syncedTargetBrightness(
            builtinNormalized: 0.0,
            offset: 0.0,
            current: 1,
            max: 100,
            minStep: 2
        ) == 0)
        #expect(BrightnessMath.syncedTargetBrightness(
            builtinNormalized: 0.90,
            offset: 0.15,
            current: 99,
            max: 100,
            minStep: 2
        ) == 100)

        // Already at target returns nil
        #expect(BrightnessMath.syncedTargetBrightness(
            builtinNormalized: 0.50,
            offset: 0.0,
            current: 50,
            max: 100,
            minStep: 2
        ) == nil)
    }

    @Test("Sync deadband scales for hardware DDC and stays 1 for software")
    func syncDeadbandMath() {
        #expect(BrightnessMath.syncDeadband(max: 100, isHardwareDDC: true) == 2)
        #expect(BrightnessMath.syncDeadband(max: 255, isHardwareDDC: true) == 5)
        #expect(BrightnessMath.syncDeadband(max: 100, isHardwareDDC: false) == 1)
        #expect(BrightnessMath.syncDeadband(max: 0, isHardwareDDC: true) == 1)
    }
}
