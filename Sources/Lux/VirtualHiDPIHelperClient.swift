import CoreGraphics
import Darwin
import Foundation
import LuxCore
import MachO

/// Local Unix-socket IPC client for managing the standalone `LuxHiDPIHelper` background process.
enum VirtualHiDPIHelperClient {
    /// Fast, non-spawning status query safe to run on a background queue.
    /// Returns `nil` immediately if the helper socket does not exist or is not listening.
    nonisolated static func queryStatusBlocking(timeout: TimeInterval = 0.5) -> VirtualHiDPIHelperStatus? {
        let path = VirtualHiDPIPaths.socketPath
        guard access(path, F_OK) == 0 else { return nil }
        guard case .status(let status) = sendBlocking(.status, socketPath: path, timeout: timeout) else {
            return nil
        }
        return status
    }

    nonisolated static func sendBlocking(
        _ request: VirtualHiDPIRequest,
        socketPath: String = VirtualHiDPIPaths.socketPath,
        timeout: TimeInterval = 10.0
    ) -> VirtualHiDPIResponse? {
        guard let payload = try? VirtualHiDPIProtocol.encodeLine(request) else { return nil }
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        defer { close(fd) }

        var noSigPipe: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
        UnixSocketIO.setTimeouts(fd: fd, seconds: timeout)

        guard var sa = UnixSocketIO.makeSockAddr(path: socketPath) else { return nil }
        let connectResult = withUnsafePointer(to: &sa.addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                connect(fd, sockPtr, sa.length)
            }
        }
        guard connectResult == 0 else { return nil }
        guard UnixSocketIO.writeAll(fd: fd, data: payload) else { return nil }
        guard let line = UnixSocketIO.readLine(fd: fd) else { return nil }
        return try? VirtualHiDPIProtocol.decodeLine(VirtualHiDPIResponse.self, from: line)
    }

    static func sendAsync(
        _ request: VirtualHiDPIRequest,
        timeout: TimeInterval = 10.0
    ) async -> VirtualHiDPIResponse? {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let response = sendBlocking(request, timeout: timeout)
                continuation.resume(returning: response)
            }
        }
    }

    static func queryStatusAsync(timeout: TimeInterval = 0.5) async -> VirtualHiDPIHelperStatus? {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let status = queryStatusBlocking(timeout: timeout)
                continuation.resume(returning: status)
            }
        }
    }

    /// Ensures a compatible `LuxHiDPIHelper` process is running and accepting connections.
    static func ensureHelperRunning() async -> VirtualHiDPIHelperStatus? {
        if let existing = await queryStatusAsync() {
            if existing.protocolVersion == VirtualHiDPIProtocol.version {
                return existing
            }
            _ = await sendAsync(.shutdown, timeout: 2.0)
            let stopDeadline = Date().addingTimeInterval(2.0)
            while Date() < stopDeadline {
                if await queryStatusAsync(timeout: 0.2) == nil { break }
                try? await Task.sleep(nanoseconds: 50_000_000)
            }
        }

        guard spawnHelperDetached() else { return nil }

        let deadline = Date().addingTimeInterval(2.5)
        while Date() < deadline {
            if let status = await queryStatusAsync(timeout: 0.3),
               status.protocolVersion == VirtualHiDPIProtocol.version {
                return status
            }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        return nil
    }

    static func enable(
        physicalID: CGDirectDisplayID,
        displayName: String,
        option: HiDPIResolutionOption,
        presets: [HiDPIResolutionOption],
        persistenceKey: String
    ) async -> (success: Bool, status: VirtualHiDPIHelperStatus?) {
        guard await ensureHelperRunning() != nil else {
            return (false, nil)
        }
        let response = await sendAsync(
            .enable(
                physicalID: physicalID,
                displayName: displayName,
                option: option,
                presets: presets,
                persistenceKey: persistenceKey
            ),
            timeout: 12.0
        )
        if case .mutation(let ok, let status, _) = response {
            return (ok, status)
        }
        return (false, await queryStatusAsync())
    }

    static func unmirror(physicalID: CGDirectDisplayID) async -> (success: Bool, status: VirtualHiDPIHelperStatus?) {
        let response = await sendAsync(.unmirror(physicalID: physicalID), timeout: 4.0)
        if case .mutation(let ok, let status, _) = response {
            return (ok, status)
        }
        return (false, await queryStatusAsync())
    }

    static func disable(physicalID: CGDirectDisplayID) async -> (success: Bool, status: VirtualHiDPIHelperStatus?) {
        let response = await sendAsync(.disable(physicalID: physicalID), timeout: 6.0)
        if case .mutation(let ok, let status, _) = response {
            return (ok, status)
        }
        return (false, await queryStatusAsync())
    }

    static func pruneDisconnected(onlineIDs: [CGDirectDisplayID]) async -> VirtualHiDPIHelperStatus? {
        guard access(VirtualHiDPIPaths.socketPath, F_OK) == 0 else { return nil }
        let response = await sendAsync(.pruneDisconnected(onlineIDs: onlineIDs), timeout: 3.0)
        if case .mutation(_, let status, _) = response {
            return status
        }
        return nil
    }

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
