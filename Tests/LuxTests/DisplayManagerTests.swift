import CoreGraphics
import Foundation
import LuxCore
import Testing
@testable import Lux

/// Uses display IDs that do not exist, so no test changes a real monitor.
@MainActor
@Suite("DisplayManager", .serialized)
struct DisplayManagerTests {
    private let id: CGDirectDisplayID = 900_001
    private let key = "test-monitor"
    private let discovery = FakeDiscovery()
    private let dimming = FakeDimming()
    private let helper = FakeHelper()
    private let defaults = MemoryDefaults(suiteName: nil)!

    private func makeManager() -> DisplayManager {
        DisplayManager(
            defaults: defaults,
            helper: helper,
            discovery: discovery,
            softwareBrightness: dimming,
            hiDPIController: HiDPIController(helper: helper, defaults: defaults, isBuiltinDisplay: { _ in false }),
            observesSystem: false
        )
    }

    private func display(_ transport: FakeTransport?, capability: HiDPICapability = .unsupported(.noSupportedModes)) -> DiscoveredDisplay {
        DiscoveredDisplay(
            id: id, isBuiltin: false, productName: "Test", persistenceKey: key, transport: transport,
            probe: HiDPIProbeResult(
                state: HiDPIState(capability: capability, isEnabled: false, activeWidth: 1920, activeHeight: 1080,
                                  activePixelWidth: 1920, activePixelHeight: 1080, activeRefreshRate: 60),
                nativeWidth: 1920, nativeHeight: 1080
            )
        )
    }

    private func wait(_ what: Comment, until condition: () -> Bool) async {
        let deadline = Date().addingTimeInterval(5)
        while !condition() {
            guard Date() < deadline else {
                Issue.record("Timed out: \(what)")
                return
            }
            try? await Task.sleep(for: .milliseconds(5))
        }
    }

    private func refresh(_ manager: DisplayManager) async {
        let before = discovery.completed.value
        manager.refreshDisplays(reuseExistingDDC: false)
        await wait("refresh") { discovery.completed.value > before }
        try? await Task.sleep(for: .milliseconds(60))
    }

    @Test("A failed write is retried when the monitor still answers")
    func transientWriteFailure() async {
        let transport = FakeTransport(current: 128, max: 255)
        discovery.displays.value = [display(transport)]
        let manager = makeManager()
        await refresh(manager)
        #expect(manager.displays.first?.brightness == 128)

        transport.writeResults.value = [false]
        manager.setBrightness(200, for: id)
        await wait("second write") { transport.writes.value.count == 2 }
        #expect(transport.writes.value == [200, 200])
        #expect(manager.displays.first?.controlMode == .ddc)
        #expect(manager.displays.first?.brightness == 200)
        #expect(dimming.levels.isEmpty)
    }

    @Test("Fallback dims only below the backlight level, on a 0-100 scale")
    func fallbackDoesNotDimTwice() async {
        let transport = FakeTransport(current: 128, max: 255)
        discovery.displays.value = [display(transport)]
        let manager = makeManager()
        await refresh(manager)

        transport.reading.value = nil
        transport.writeResults.value = [false]
        manager.setBrightness(64, for: id)
        await wait("fallback") { manager.displays.first?.controlMode == .software }
        #expect(manager.displays.first?.maxBrightness == 100)
        #expect(manager.displays.first?.brightness == 50)
        #expect(dimming.levels[id] == 0.5)

        // Opening the popover returns the monitor to DDC after it answers again.
        transport.reading.value = .init(current: 128, max: 255)
        manager.refreshAllBrightness()
        await wait("recovery") { manager.displays.first?.controlMode == .ddc }
        #expect(manager.displays.first?.brightness == 128)
        #expect(dimming.levels.isEmpty)
    }

    @Test("Results of a replaced service are ignored")
    func staleWriteFailure() async {
        let old = FakeTransport(current: 50, max: 100)
        discovery.displays.value = [display(old)]
        let manager = makeManager()
        await refresh(manager)
        old.holdsWrites.value = true
        manager.setBrightness(60, for: id)
        manager.setBrightness(70, for: id)

        discovery.displays.value = [display(FakeTransport(current: 70, max: 100))]
        await refresh(manager)
        old.reading.value = nil
        for completion in old.held.value { completion(false) }
        try? await Task.sleep(for: .milliseconds(80))
        #expect(manager.displays.first?.controlMode == .ddc)
        #expect(dimming.levels.isEmpty)
    }

    @Test("The software level returns after a reconnect and after a restart")
    func softwareLevelPersists() async {
        discovery.displays.value = [display(nil)]
        let manager = makeManager()
        await refresh(manager)
        manager.setBrightness(40, for: id)

        discovery.displays.value = []
        await refresh(manager)
        #expect(manager.displays.isEmpty)
        #expect(dimming.levels.isEmpty)

        discovery.displays.value = [display(nil)]
        await refresh(manager)
        #expect(manager.displays.first?.brightness == 40)
        #expect(dimming.levels[id] == 0.4)

        manager.shutdown()
        let relaunched = makeManager()
        await refresh(relaunched)
        #expect(relaunched.displays.first?.brightness == 40)
    }

    @Test("Auto-brightness without a built-in display keeps the visible software level")
    func autoBrightnessInClamshell() async {
        discovery.displays.value = [display(nil)]
        let manager = makeManager()
        await refresh(manager)
        manager.setBrightness(40, for: id)
        manager.syncExternalAutoBrightness = true
        #expect(manager.displays.first?.brightness == 40)
        #expect(dimming.levels[id] == 0.4)
    }

    @Test("A Virtual HiDPI restore that always fails stops at the limit")
    func restoreLimit() async {
        defaults.set([key: true], forKey: "lux.hidpi.virtualEnabled")
        let presets = HiDPIPolicy.generateVirtualHiDPIPresets(nativeWidth: 1920, nativeHeight: 1080, refreshRate: 60)
        discovery.displays.value = [display(nil, capability: .virtualFallback(presets))]
        let manager = makeManager()
        for _ in 0..<6 { await refresh(manager) }
        #expect(helper.enableCount.value == RestoreAttemptLimiter.maxAttempts)
        #expect(manager.hiDPIFailure?.displayID == id)

        manager.refreshDisplaysManually()
        await wait("manual retry") { helper.enableCount.value == RestoreAttemptLimiter.maxAttempts + 1 }
    }

    @Test("A busy helper does not clear the known sessions")
    func busyHelperKeepsSessions() {
        let controller = HiDPIController(helper: helper, defaults: defaults, isBuiltinDisplay: { _ in false })
        let option = HiDPIPolicy.generateVirtualHiDPIPresets(nativeWidth: 1920, nativeHeight: 1080, refreshRate: 60)[0]
        let session = VirtualHiDPISessionInfo(
            physicalID: id, virtualID: 900_002, presets: [option], activeOption: option, persistenceKey: key
        )
        controller.applyHelperQuery(.running(.init(pid: 1, sessions: [session], retiredVirtualDisplayIDs: [])))
        controller.applyHelperQuery(.unresponsive)
        #expect(controller.knownSessions == [id: 900_002])
        controller.applyHelperQuery(.notRunning)
        #expect(controller.knownSessions.isEmpty)
    }
}
