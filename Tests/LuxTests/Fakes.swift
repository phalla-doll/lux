import CoreGraphics
import Foundation
import LuxCore
@testable import Lux

/// Lock-protected value for fakes that are used from more than one thread.
final class Box<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Value
    init(_ value: Value) { stored = value }
    var value: Value {
        get { lock.withLock { stored } }
        set { lock.withLock { stored = newValue } }
    }
    @discardableResult
    func update<T>(_ change: (inout Value) -> T) -> T { lock.withLock { change(&stored) } }
}

/// Keeps values in memory, so tests share no state with other test processes and write no files.
/// It overrides only the accessors that Lux uses.
final class MemoryDefaults: UserDefaults {
    private var values: [String: Any] = [:]
    override func object(forKey key: String) -> Any? { values[key] }
    override func string(forKey key: String) -> String? { values[key] as? String }
    override func bool(forKey key: String) -> Bool { values[key] as? Bool ?? false }
    override func dictionary(forKey key: String) -> [String: Any]? { values[key] as? [String: Any] }
    override func set(_ value: Any?, forKey key: String) { values[key] = value }
    override func set(_ value: Bool, forKey key: String) { values[key] = value }
}

final class FakeTransport: BrightnessTransport {
    let reading: Box<DDCPacket.VCPReading?>
    /// Results of the next writes. A write succeeds when the list is empty.
    let writeResults = Box<[Bool]>([])
    let writes = Box<[Int]>([])
    /// When `true`, tests complete the writes themselves through `held`.
    let holdsWrites = Box(false)
    let held = Box<[@Sendable (Bool) -> Void]>([])

    init(current: Int, max: Int) { reading = Box(.init(current: current, max: max)) }

    func readBrightness() -> DDCPacket.VCPReading? { reading.value }

    func setBrightnessCoalesced(_ value: Int, completion: @escaping @Sendable (Bool) -> Void) {
        writes.update { $0.append(value) }
        if holdsWrites.value {
            held.update { $0.append(completion) }
        } else {
            completion(writeResults.update { $0.isEmpty ? true : $0.removeFirst() })
        }
    }
}

@MainActor
final class FakeDimming: SoftwareDimming {
    var levels: [CGDirectDisplayID: Double] = [:]
    func setBrightness(normalized: Double, for displayID: CGDirectDisplayID, force: Bool) { levels[displayID] = normalized }
    func reapplyIfActive(for displayID: CGDirectDisplayID) {}
    func restore(displayID: CGDirectDisplayID) { levels.removeValue(forKey: displayID) }
    func restoreAll() { levels.removeAll() }
    func pruneDisconnected(onlineIDs: Set<CGDirectDisplayID>) { levels = levels.filter { onlineIDs.contains($0.key) } }
}

final class FakeHelper: VirtualHiDPIHelperServing {
    let query = Box<HelperQuery>(.notRunning)
    let enableCount = Box(0)
    func queryStatusBlocking() -> HelperQuery { query.value }
    func enable(physicalID: CGDirectDisplayID, displayName: String, option: HiDPIResolutionOption,
                presets: [HiDPIResolutionOption], persistenceKey: String) async -> HelperResult {
        enableCount.update { $0 += 1 }
        return HelperResult(success: false, helper: query.value)
    }
    func unmirror(physicalID: CGDirectDisplayID) async -> HelperResult { .init(success: true, helper: query.value) }
    func disable(physicalID: CGDirectDisplayID) async -> HelperResult { .init(success: true, helper: query.value) }
    func pruneDisconnected(onlineIDs: [CGDirectDisplayID]) async -> HelperQuery { query.value }
    func retireLegacyHelperBlocking() {}
}

final class FakeDiscovery: DisplayDiscovering {
    let displays = Box<[DiscoveredDisplay]>([])
    let helper = Box<HelperQuery>(.notRunning)
    let completed = Box(0)
    func onlineDisplayIDs() -> [CGDirectDisplayID]? { displays.value.map(\.id) }
    func discover(onlineIDs: [CGDirectDisplayID], reusing: [CGDirectDisplayID: any BrightnessTransport],
                  knownSessions: [CGDirectDisplayID: CGDirectDisplayID]) -> DisplayDiscoverySnapshot {
        completed.update { $0 += 1 }
        return DisplayDiscoverySnapshot(displays: displays.value, helper: helper.value)
    }
}
