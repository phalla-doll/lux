import Foundation

/// Settings of a Virtual HiDPI session whose monitor was unplugged, kept so `LuxHiDPIHelper`
/// can rebuild the session when the same monitor reconnects.
public struct VirtualHiDPIParkedSession: Equatable, Sendable {
    public let persistenceKey: String
    public let displayName: String
    public let option: HiDPIResolutionOption
    public let presets: [HiDPIResolutionOption]

    /// Displays that were already online when the session was parked, such as an identical second
    /// monitor. They must not claim this session. A display leaves this set when it goes offline.
    fileprivate var excludedDisplayIDs: Set<UInt32> = []
    /// Failed restores for each display since it connected.
    fileprivate var failedAttempts: [UInt32: Int] = [:]

    public init(
        persistenceKey: String,
        displayName: String,
        option: HiDPIResolutionOption,
        presets: [HiDPIResolutionOption]
    ) {
        self.persistenceKey = persistenceKey
        self.displayName = displayName
        self.option = option
        self.presets = presets
    }
}

/// Pure store that matches parked sessions to reconnected monitors.
public struct VirtualHiDPIParkedSessions: Sendable {
    public struct Candidate: Equatable, Sendable {
        public let displayID: UInt32
        public let persistenceKey: String

        public init(displayID: UInt32, persistenceKey: String) {
            self.displayID = displayID
            self.persistenceKey = persistenceKey
        }
    }

    public struct Match: Equatable, Sendable {
        public let displayID: UInt32
        public let session: VirtualHiDPIParkedSession
    }

    public static let maxRestoreAttempts = 3

    private var sessions: [VirtualHiDPIParkedSession] = []

    public init() {}

    public var count: Int { sessions.count }
    public var isEmpty: Bool { sessions.isEmpty }

    public mutating func park(_ session: VirtualHiDPIParkedSession, excluding displayIDs: Set<UInt32>) {
        var session = session
        session.excludedDisplayIDs = displayIDs
        sessions.append(session)
    }

    /// Makes excluded displays eligible again, and resets their failed attempts, after they go offline.
    public mutating func updateOnlineDisplays(_ onlineIDs: Set<UInt32>) {
        for index in sessions.indices {
            sessions[index].excludedDisplayIDs.formIntersection(onlineIDs)
            sessions[index].failedAttempts = sessions[index].failedAttempts.filter { onlineIDs.contains($0.key) }
        }
    }

    /// Pairs each parked session with at most one eligible display that has restore attempts left.
    public func matches(for candidates: [Candidate]) -> [Match] {
        var claimed: Set<UInt32> = []
        var result: [Match] = []
        for session in sessions {
            guard let candidate = candidates.first(where: {
                $0.persistenceKey == session.persistenceKey
                    && !session.excludedDisplayIDs.contains($0.displayID)
                    && session.failedAttempts[$0.displayID, default: 0] < Self.maxRestoreAttempts
                    && !claimed.contains($0.displayID)
            }) else { continue }
            claimed.insert(candidate.displayID)
            result.append(Match(displayID: candidate.displayID, session: session))
        }
        return result
    }

    /// Removes the session that belongs to `candidate`, even if its restore attempts are used up.
    /// Returns `false` if there is none.
    @discardableResult
    public mutating func remove(for candidate: Candidate) -> Bool {
        guard let index = index(for: candidate) else { return false }
        sessions.remove(at: index)
        return true
    }

    /// Records a failed restore. Returns `true` if the caller can try again. After
    /// `maxRestoreAttempts` failures the display does not match until it reconnects.
    public mutating func recordFailure(for candidate: Candidate) -> Bool {
        guard let index = index(for: candidate) else { return false }
        sessions[index].failedAttempts[candidate.displayID, default: 0] += 1
        return sessions[index].failedAttempts[candidate.displayID, default: 0] < Self.maxRestoreAttempts
    }

    private func index(for candidate: Candidate) -> Int? {
        sessions.firstIndex {
            $0.persistenceKey == candidate.persistenceKey
                && !$0.excludedDisplayIDs.contains(candidate.displayID)
        }
    }
}
