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
}
