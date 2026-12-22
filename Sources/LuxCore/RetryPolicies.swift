import Foundation

/// Decides what to do after each DDC write, so one failed write does not end hardware control.
public struct DDCWriteHealth: Equatable, Sendable {
    public enum Action: Equatable, Sendable {
        case none
        /// Read the monitor. If it answers, write the value again.
        case verify
        case fallBack
    }

    private var consecutiveFailures = 0

    public init() {}

    public mutating func record(success: Bool) -> Action {
        if success {
            consecutiveFailures = 0
            return .none
        }
        consecutiveFailures += 1
        if consecutiveFailures < 2 {
            return .verify
        }
        consecutiveFailures = 0
        return .fallBack
    }
}

/// Limits automatic Virtual HiDPI restores. A failed restore adds and removes a virtual display,
/// which causes a display refresh, which would start the restore again without a limit.
public struct RestoreAttemptLimiter: Equatable, Sendable {
    public static let maxAttempts = 3

    private var failures: [UInt32: Int] = [:]

    public init() {}

    public func canAttempt(_ displayID: UInt32) -> Bool {
        failures[displayID, default: 0] < Self.maxAttempts
    }

    public mutating func recordFailure(_ displayID: UInt32) {
        failures[displayID, default: 0] += 1
    }

    public mutating func reset(_ displayID: UInt32) {
        failures.removeValue(forKey: displayID)
    }

    public mutating func resetAll() {
        failures.removeAll()
    }

    /// Clears the count of displays that went offline, so a reconnected monitor starts again.
    public mutating func retainOnline(_ onlineIDs: Set<UInt32>) {
        failures = failures.filter { onlineIDs.contains($0.key) }
    }
}
