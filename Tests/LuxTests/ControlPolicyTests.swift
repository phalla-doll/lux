import CoreGraphics
import LuxCore
import Testing

@Suite("ControlPolicies")
struct ControlPolicyTests {
    @Test("One DDC failure is verified; two in a row fall back")
    func writeHealth() {
        var health = DDCWriteHealth()
        #expect(health.record(success: false) == .verify)
        #expect(health.record(success: true) == .none)
        #expect(health.record(success: false) == .verify)
        #expect(health.record(success: false) == .fallBack)
        #expect(health.record(success: false) == .verify)
    }

    @Test("Restore attempts stop at the limit and start again after a reconnect")
    func restoreLimiter() {
        var limiter = RestoreAttemptLimiter()
        for _ in 0..<RestoreAttemptLimiter.maxAttempts {
            #expect(limiter.canAttempt(3))
            limiter.recordFailure(3)
        }
        #expect(!limiter.canAttempt(3))
        #expect(limiter.canAttempt(4))
        limiter.retainOnline([3])
        #expect(!limiter.canAttempt(3))
        limiter.retainOnline([1])
        #expect(limiter.canAttempt(3))
    }

    @Test("Active display: single, focused, containing, nearest")
    func activeDisplay() {
        let left = ActiveDisplayResolver.Candidate(displayID: 1, frame: CGRect(x: 0, y: 0, width: 100, height: 100))
        let right = ActiveDisplayResolver.Candidate(displayID: 2, frame: CGRect(x: 100, y: 0, width: 100, height: 100))
        let offline = ActiveDisplayResolver.Candidate(displayID: 3, frame: .zero)
        func resolve(_ candidates: [ActiveDisplayResolver.Candidate], focused: UInt32? = nil, _ cursor: CGPoint?) -> UInt32? {
            ActiveDisplayResolver.resolve(candidates: candidates, focusedDisplayID: focused, cursor: cursor)
        }
        #expect(resolve([], CGPoint.zero) == nil)
        #expect(resolve([right], nil) == 2)
        #expect(resolve([left, right], focused: 1, CGPoint(x: 150, y: 50)) == 1)
        #expect(resolve([left, right], focused: 9, CGPoint(x: 150, y: 50)) == 2)
        #expect(resolve([left, right], CGPoint(x: 100, y: 50)) == 2)
        #expect(resolve([offline, left, right], CGPoint(x: 260, y: 50)) == 2)
        #expect(resolve([left, right], nil) == nil)
    }

    @Test("Only displays with a Lux vendor and a synthetic model are Lux virtual displays")
    func virtualDisplayIdentity() {
        #expect(VirtualDisplayBridge.isLuxVirtualDisplay(vendor: 0x4C58, model: 0x4F00_0870))
        #expect(!VirtualDisplayBridge.isLuxVirtualDisplay(vendor: 0x4C58, model: 0xA09B))
        #expect(!VirtualDisplayBridge.isLuxVirtualDisplay(vendor: 0x10AC, model: 0x4F00_0870))
    }
}
