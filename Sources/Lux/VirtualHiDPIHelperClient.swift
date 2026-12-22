import CoreGraphics
import Darwin
import Foundation
import LuxCore
import MachO

/// State of `LuxHiDPIHelper`. "Did not answer" is not "not running": a busy helper still owns its
/// virtual displays, so callers must keep the sessions that they know.
enum HelperQuery: Equatable, Sendable {
    case notRunning
    case unresponsive
    case running(VirtualHiDPIHelperStatus)
}

struct HelperResult: Sendable {
    let success: Bool
    let helper: HelperQuery
}

protocol VirtualHiDPIHelperServing: Sendable {
    /// Blocks for up to 2.5 s if the helper is busy. Never starts the helper.
    func queryStatusBlocking() -> HelperQuery
    func enable(
        physicalID: CGDirectDisplayID,
        displayName: String,
        option: HiDPIResolutionOption,
        presets: [HiDPIResolutionOption],
        persistenceKey: String
    ) async -> HelperResult
    func unmirror(physicalID: CGDirectDisplayID) async -> HelperResult
    func disable(physicalID: CGDirectDisplayID) async -> HelperResult
    func pruneDisconnected(onlineIDs: [CGDirectDisplayID]) async -> HelperQuery
    /// Blocks. Stops a helper that an older Lux version started at its previous socket path.
    func retireLegacyHelperBlocking()
}

/// Local Unix-socket IPC client for managing the standalone `LuxHiDPIHelper` background process.
struct VirtualHiDPIHelperClient: VirtualHiDPIHelperServing {
    private enum Reply {
        case response(VirtualHiDPIResponse)
        case notRunning
        case unresponsive
    }

    var socketPath: String = VirtualHiDPIPaths.socketPath

    // MARK: - Transport

    private func send(_ request: VirtualHiDPIRequest, timeout: TimeInterval) -> Reply {
        guard let payload = try? VirtualHiDPIProtocol.encodeLine(request),
              var sa = UnixSocketIO.makeSockAddr(path: socketPath) else { return .notRunning }
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return .unresponsive }
        defer { close(fd) }

        var noSigPipe: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
        UnixSocketIO.setTimeouts(fd: fd, seconds: timeout)

        let connected = withUnsafePointer(to: &sa.addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                connect(fd, sockPtr, sa.length)
            }
        }
        guard connected == 0 else {
            return errno == ENOENT || errno == ECONNREFUSED ? .notRunning : .unresponsive
        }
        // The /tmp fallback path is writable by other users. Talk only to our own helper.
        var peerUID: uid_t = 0
        var peerGID: gid_t = 0
        guard getpeereid(fd, &peerUID, &peerGID) == 0, peerUID == geteuid() else {
            LuxLog.helper.error("The helper socket belongs to a different user")
            return .notRunning
        }
        guard UnixSocketIO.writeAll(fd: fd, data: payload),
              let line = UnixSocketIO.readLine(fd: fd),
              let response = try? VirtualHiDPIProtocol.decodeLine(VirtualHiDPIResponse.self, from: line) else {
            LuxLog.helper.error("The helper did not answer in \(timeout) s")
            return .unresponsive
        }
        return .response(response)
    }

    private func query(timeout: TimeInterval) -> HelperQuery {
        switch send(.status, timeout: timeout) {
        case .response(.status(let status)): return .running(status)
        case .response, .unresponsive: return .unresponsive
        case .notRunning: return .notRunning
        }
    }

    func queryStatusBlocking() -> HelperQuery {
        let first = query(timeout: 0.5)
        // The helper cannot answer while macOS applies a display configuration.
        return first == .unresponsive ? query(timeout: 2.0) : first
    }

    private func inBackground<T: Sendable>(_ work: @escaping @Sendable () -> T) async -> T {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(returning: work())
            }
        }
    }

    private func mutate(_ request: VirtualHiDPIRequest, timeout: TimeInterval) async -> HelperResult {
        await inBackground {
            switch send(request, timeout: timeout) {
            case .response(.mutation(let success, let status, let error)):
                if let error {
                    LuxLog.helper.error("Helper request failed: \(error, privacy: .public)")
                }
                return HelperResult(success: success, helper: .running(status))
            case .response, .unresponsive:
                return HelperResult(success: false, helper: queryStatusBlocking())
            case .notRunning:
                return HelperResult(success: false, helper: .notRunning)
            }
        }
    }

    // MARK: - Requests

    /// Ensures a compatible `LuxHiDPIHelper` process is running and accepting connections.
    private func ensureHelperRunning() async -> Bool {
        var state = await inBackground { queryStatusBlocking() }
        if case .running(let status) = state {
            if status.protocolVersion == VirtualHiDPIProtocol.version { return true }
            _ = await inBackground { stopHelperBlocking() }
            state = .notRunning
        }
        if state == .notRunning {
            guard Self.spawnHelperDetached() else {
                LuxLog.helper.error("Cannot start LuxHiDPIHelper")
                return false
            }
        }

        let deadline = Date().addingTimeInterval(2.5)
        while Date() < deadline {
            if case .running(let status) = await inBackground({ query(timeout: 0.3) }),
               status.protocolVersion == VirtualHiDPIProtocol.version {
                return true
            }
            try? await Task.sleep(for: .milliseconds(50))
        }
        LuxLog.helper.error("LuxHiDPIHelper did not become ready")
        return false
    }

    /// Returns `true` when no helper listens at `socketPath`.
    private func stopHelperBlocking() -> Bool {
        _ = send(.shutdown, timeout: 2.0)
        let deadline = Date().addingTimeInterval(3.0)
        while Date() < deadline {
            if query(timeout: 0.2) == .notRunning { return true }
            usleep(50_000)
        }
        return false
    }

    func enable(
        physicalID: CGDirectDisplayID,
        displayName: String,
        option: HiDPIResolutionOption,
        presets: [HiDPIResolutionOption],
        persistenceKey: String
    ) async -> HelperResult {
        let request = VirtualHiDPIRequest.enable(
            physicalID: physicalID,
            displayName: displayName,
            option: option,
            presets: presets,
            persistenceKey: persistenceKey
        )
        var result = HelperResult(success: false, helper: .notRunning)
        // The helper can exit because it is idle between the status check and this request.
        for _ in 0..<2 {
            guard await ensureHelperRunning() else { break }
            result = await mutate(request, timeout: 12.0)
            guard result.helper == .notRunning else { return result }
        }
        return HelperResult(success: false, helper: await inBackground { queryStatusBlocking() })
    }

    func unmirror(physicalID: CGDirectDisplayID) async -> HelperResult {
        await mutate(.unmirror(physicalID: physicalID), timeout: 4.0)
    }

    func disable(physicalID: CGDirectDisplayID) async -> HelperResult {
        await mutate(.disable(physicalID: physicalID), timeout: 6.0)
    }

    func pruneDisconnected(onlineIDs: [CGDirectDisplayID]) async -> HelperQuery {
        await mutate(.pruneDisconnected(onlineIDs: onlineIDs), timeout: 3.0).helper
    }

    func retireLegacyHelperBlocking() {
        let legacyPath = VirtualHiDPIPaths.legacySocketPath
        guard legacyPath != socketPath, access(legacyPath, F_OK) == 0 else { return }
        guard VirtualHiDPIHelperClient(socketPath: legacyPath).stopHelperBlocking() else {
            LuxLog.helper.error("Cannot stop the helper of an older Lux version")
            return
        }
        _ = unlink(legacyPath)
        _ = unlink(VirtualHiDPIProtocol.lockPath(forSocketPath: legacyPath))
        // An older Lux that still runs holds this lock. Keep the file in that case.
        if let lock = ProcessFileLock(path: VirtualHiDPIPaths.legacyAppLockPath) {
            _ = unlink(VirtualHiDPIPaths.legacyAppLockPath)
            lock.release()
        }
    }

    // MARK: - Process Launch

    nonisolated private static func currentExecutablePath() -> String? {
        if let bundlePath = Bundle.main.executablePath, !bundlePath.isEmpty {
            return bundlePath
        }
        var size: UInt32 = 0
        _NSGetExecutablePath(nil, &size)
        guard size > 0 else { return nil }
        var buffer = [CChar](repeating: 0, count: Int(size))
        guard _NSGetExecutablePath(&buffer, &size) == 0 else { return nil }
        let bytes = buffer.prefix(while: { $0 != 0 }).map { UInt8(bitPattern: $0) }
        return String(decoding: bytes, as: UTF8.self)
    }

    /// Resolves `LuxHiDPIHelper` inside `Lux.app/Contents/Helpers/` first, falling back to
    /// a sibling executable next to the running binary (for `swift build` / `swift run`).
    nonisolated static func helperExecutablePath() -> String? {
        let name = VirtualHiDPIProtocol.helperExecutableName
        let bundled = Bundle.main.bundleURL
            .appendingPathComponent("Contents/Helpers/\(name)")
            .path
        if access(bundled, X_OK) == 0 {
            return bundled
        }
        if let execPath = currentExecutablePath() {
            let execDir = (execPath as NSString).deletingLastPathComponent
            let sibling = (execDir as NSString).appendingPathComponent(name)
            if access(sibling, X_OK) == 0 {
                return sibling
            }
            let parentHelpers = ((execDir as NSString).deletingLastPathComponent as NSString)
                .appendingPathComponent("Helpers/\(name)")
            if access(parentHelpers, X_OK) == 0 {
                return parentHelpers
            }
        }
        return nil
    }

    /// Launches `LuxHiDPIHelper` in its own POSIX session (`POSIX_SPAWN_SETSID`) with stdio
    /// redirected to `/dev/null` so quitting Lux or closing a terminal never terminates it.
    nonisolated private static func spawnHelperDetached() -> Bool {
        guard let helperPath = helperExecutablePath() else { return false }

        var attr: posix_spawnattr_t?
        guard posix_spawnattr_init(&attr) == 0 else { return false }
        defer { _ = posix_spawnattr_destroy(&attr) }

        var flags: Int16 = Int16(POSIX_SPAWN_SETSID)
        #if os(macOS)
        flags |= Int16(POSIX_SPAWN_CLOEXEC_DEFAULT)
        #endif
        _ = posix_spawnattr_setflags(&attr, flags)

        var fileActions: posix_spawn_file_actions_t?
        guard posix_spawn_file_actions_init(&fileActions) == 0 else { return false }
        defer { _ = posix_spawn_file_actions_destroy(&fileActions) }

        _ = posix_spawn_file_actions_addopen(&fileActions, STDIN_FILENO, "/dev/null", O_RDONLY, 0)
        _ = posix_spawn_file_actions_addopen(&fileActions, STDOUT_FILENO, "/dev/null", O_WRONLY, 0)
        _ = posix_spawn_file_actions_addopen(&fileActions, STDERR_FILENO, "/dev/null", O_WRONLY, 0)

        let cExec = strdup(helperPath)
        guard let cExec else { return false }
        defer { free(cExec) }

        var argv: [UnsafeMutablePointer<CChar>?] = [cExec, nil]
        var pid: pid_t = 0
        let rc = posix_spawn(&pid, helperPath, &fileActions, &attr, &argv, environ)
        guard rc == 0, pid > 0 else { return false }
        reapChildOnExit(pid: pid)
        return true
    }

    nonisolated(unsafe) private static var childReapers: [pid_t: DispatchSourceProcess] = [:]
    private static let childReapersLock = NSLock()

    /// Event-driven kqueue reaper so a spawned `LuxHiDPIHelper` that later auto-exits while Lux
    /// is still running never lingers as a zombie process (`0` idle threads / `0` wakeups).
    nonisolated private static func reapChildOnExit(pid: pid_t) {
        let source = DispatchSource.makeProcessSource(
            identifier: pid,
            eventMask: .exit,
            queue: .global(qos: .utility)
        )
        source.setEventHandler {
            var status: Int32 = 0
            _ = waitpid(pid, &status, WNOHANG)
            childReapersLock.lock()
            let existing = childReapers.removeValue(forKey: pid)
            childReapersLock.unlock()
            existing?.cancel()
        }
        childReapersLock.lock()
        childReapers[pid] = source
        childReapersLock.unlock()
        source.resume()
    }
}
