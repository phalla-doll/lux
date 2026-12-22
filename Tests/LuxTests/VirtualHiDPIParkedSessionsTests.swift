import LuxCore
import Testing

@Suite("VirtualHiDPIParkedSessions")
struct VirtualHiDPIParkedSessionsTests {
    private typealias Candidate = VirtualHiDPIParkedSessions.Candidate

    private func session(_ key: String, width: Int = 1920) -> VirtualHiDPIParkedSession {
        let option = HiDPIResolutionOption(
            width: width, height: 1080, pixelWidth: width * 2, pixelHeight: 2160,
            refreshRate: 60, isHiDPI: true, isVirtual: true
        )
        return VirtualHiDPIParkedSession(
            persistenceKey: key, displayName: "DELL", option: option, presets: [option]
        )
    }

    @Test("Same monitor matches after reconnect, with the same or a new display ID")
    func matchesReconnectedMonitor() {
        var store = VirtualHiDPIParkedSessions()
        store.park(session("a"), excluding: [1])
        #expect(store.matches(for: []).isEmpty)
        #expect(store.matches(for: [Candidate(displayID: 3, persistenceKey: "a")]).map(\.displayID) == [3])
        #expect(store.matches(for: [Candidate(displayID: 9, persistenceKey: "a")]).map(\.displayID) == [9])
    }

    @Test("A different monitor never matches")
    func ignoresOtherMonitor() {
        var store = VirtualHiDPIParkedSessions()
        store.park(session("a"), excluding: [])
        let other = Candidate(displayID: 3, persistenceKey: "b")
        #expect(store.matches(for: [other]).isEmpty)
        let result1 = store.remove(for: other)
        #expect(!result1)
        #expect(store.count == 1)
    }

    @Test("An identical monitor that stayed online is not claimed until it reconnects")
    func excludesOnlineTwin() {
        var store = VirtualHiDPIParkedSessions()
        store.park(session("a"), excluding: [4])
        let twin = Candidate(displayID: 4, persistenceKey: "a")
        store.updateOnlineDisplays([1, 4])
        #expect(store.matches(for: [twin]).isEmpty)
        let result2 = store.remove(for: twin)
        #expect(!result2)
        store.updateOnlineDisplays([1])
        #expect(store.matches(for: [twin]).count == 1)
    }

    @Test("Two identical parked monitors claim two different displays")
    func pairsTwinsOneToOne() {
        var store = VirtualHiDPIParkedSessions()
        store.park(session("a", width: 1920), excluding: [])
        store.park(session("a", width: 1600), excluding: [])
        let one = Candidate(displayID: 3, persistenceKey: "a")
        let two = Candidate(displayID: 4, persistenceKey: "a")
        #expect(store.matches(for: [one]).count == 1)
        #expect(store.matches(for: [one, two]).map(\.displayID) == [3, 4])
    }

    @Test("Restore stops after the attempt limit and restarts after the next unplug")
    func limitsRestoreAttempts() {
        var store = VirtualHiDPIParkedSessions()
        store.park(session("a"), excluding: [])
        let monitor = Candidate(displayID: 3, persistenceKey: "a")
        for _ in 1..<VirtualHiDPIParkedSessions.maxRestoreAttempts {
            let result3 = store.recordFailure(for: monitor)
            #expect(result3)
        }
        let result4 = store.recordFailure(for: monitor)
        #expect(!result4)
        #expect(store.matches(for: [monitor]).isEmpty)
        #expect(store.count == 1)
        store.updateOnlineDisplays([1])
        #expect(store.matches(for: [monitor]).count == 1)
        let result5 = store.recordFailure(for: monitor)
        #expect(result5)
    }

    @Test("Unplug resets a partial failure count")
    func resetsPartialFailures() {
        var store = VirtualHiDPIParkedSessions()
        store.park(session("a"), excluding: [])
        let monitor = Candidate(displayID: 3, persistenceKey: "a")
        for _ in 1..<VirtualHiDPIParkedSessions.maxRestoreAttempts {
            _ = store.recordFailure(for: monitor)
        }
        store.updateOnlineDisplays([1])
        let canRetry = store.recordFailure(for: monitor)
        #expect(canRetry)
    }

    @Test("A manual enable or disable clears a session that used up its attempts")
    func removesExhaustedSession() {
        var store = VirtualHiDPIParkedSessions()
        store.park(session("a"), excluding: [])
        let monitor = Candidate(displayID: 3, persistenceKey: "a")
        for _ in 0..<VirtualHiDPIParkedSessions.maxRestoreAttempts {
            _ = store.recordFailure(for: monitor)
        }
        let removed = store.remove(for: monitor)
        #expect(removed)
        #expect(store.isEmpty)
    }

    @Test("Remove drops the parked session")
    func removesSession() {
        var store = VirtualHiDPIParkedSessions()
        store.park(session("a"), excluding: [])
        let result6 = store.remove(for: Candidate(displayID: 3, persistenceKey: "a"))
        #expect(result6)
        #expect(store.isEmpty)
    }
}
