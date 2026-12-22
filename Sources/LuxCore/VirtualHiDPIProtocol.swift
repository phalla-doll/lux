import Darwin
import Foundation

/// Serializable snapshot of an active Virtual HiDPI mirror session owned by `LuxHiDPIHelper`.
public struct VirtualHiDPISessionInfo: Codable, Equatable, Sendable {
    public let physicalID: UInt32
    public let virtualID: UInt32
    public let presets: [HiDPIResolutionOption]
    public let activeOption: HiDPIResolutionOption
    public let persistenceKey: String

    public init(
        physicalID: UInt32,
        virtualID: UInt32,
        presets: [HiDPIResolutionOption],
        activeOption: HiDPIResolutionOption,
        persistenceKey: String
    ) {
        self.physicalID = physicalID
        self.virtualID = virtualID
        self.presets = presets
        self.activeOption = activeOption
        self.persistenceKey = persistenceKey
    }
}

/// Complete live state reported by the `LuxHiDPIHelper` background process.
public struct VirtualHiDPIHelperStatus: Codable, Equatable, Sendable {
    public let pid: Int32
    public let protocolVersion: Int
    public let sessions: [VirtualHiDPISessionInfo]
    public let retiredVirtualDisplayIDs: [UInt32]

    public init(
        pid: Int32,
        protocolVersion: Int = VirtualHiDPIProtocol.version,
        sessions: [VirtualHiDPISessionInfo],
        retiredVirtualDisplayIDs: [UInt32]
    ) {
        self.pid = pid
        self.protocolVersion = protocolVersion
        self.sessions = sessions
        self.retiredVirtualDisplayIDs = retiredVirtualDisplayIDs
    }

    public var ownedVirtualDisplayIDs: Set<UInt32> {
        var ids = Set(retiredVirtualDisplayIDs)
        for session in sessions {
            ids.insert(session.virtualID)
        }
        return ids
    }

    public var activePhysicalDisplayIDs: Set<UInt32> {
        Set(sessions.map(\.physicalID))
    }
}

/// Requests sent from the Lux UI app (or CLI `--check`) to `LuxHiDPIHelper`.
public enum VirtualHiDPIRequest: Codable, Equatable, Sendable {
    case status
    case enable(
        physicalID: UInt32,
        displayName: String,
        option: HiDPIResolutionOption,
        presets: [HiDPIResolutionOption],
        persistenceKey: String
    )
    /// Un-mirrors `physicalID` while keeping the virtual display alive briefly so the GUI app
    /// can relocate windows from the virtual display back onto `physicalID` before `disable`.
    case unmirror(physicalID: UInt32)
    case disable(physicalID: UInt32)
    case pruneDisconnected(onlineIDs: [UInt32])
    case shutdown
}

/// Responses returned by `LuxHiDPIHelper` over its local Unix domain socket.
public enum VirtualHiDPIResponse: Codable, Equatable, Sendable {
    case status(VirtualHiDPIHelperStatus)
    case mutation(success: Bool, status: VirtualHiDPIHelperStatus, error: String?)
    case ack
    case error(String)
}

/// Pure helpers for framing and addressing Lux's local Virtual HiDPI helper IPC.
public enum VirtualHiDPIProtocol: Sendable {
    public static let version = 1
    public static let helperExecutableName = "LuxHiDPIHelper"
    /// macOS `sockaddr_un.sun_path` is 104 bytes including NUL; leave headroom for safety.
    public static let maxUnixSocketPathBytes = 100
    public static let maxMessageBytes = 256 * 1024

    public static func socketPath(directory: String?, uid: UInt32) -> String {
        if let directory, !directory.isEmpty {
            let trimmed = directory.hasSuffix("/")
                ? String(directory.dropLast())
                : directory
            let candidate = "\(trimmed)/com.phalla.lux/hidpi.sock"
            if candidate.utf8.count <= maxUnixSocketPathBytes {
                return candidate
            }
        }
        return "/tmp/lux-hidpi-\(uid).sock"
    }

    public static func lockPath(forSocketPath socketPath: String) -> String {
        if socketPath.hasSuffix(".sock") {
            return String(socketPath.dropLast(5)) + ".lock"
        }
        return socketPath + ".lock"
    }

    public static func appLockPath(directory: String?, uid: UInt32) -> String {
        if let directory, !directory.isEmpty {
            let trimmed = directory.hasSuffix("/")
                ? String(directory.dropLast())
                : directory
            return "\(trimmed)/com.phalla.lux/app.lock"
        }
        return "/tmp/lux-app-\(uid).lock"
    }

    public static func encodeLine<T: Encodable>(_ value: T) throws -> Data {
        var data = try JSONEncoder().encode(value)
        data.append(0x0A)
        return data
    }

    public static func decodeLine<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        let trimmed: Data
        if let newlineIndex = data.firstIndex(of: 0x0A) {
            trimmed = data[..<newlineIndex]
        } else {
            trimmed = data
        }
        return try JSONDecoder().decode(type, from: trimmed)
    }
}

public enum VirtualHiDPIPaths {
    /// Application Support, because macOS and cleanup tools can delete files in Caches. Without
    /// its socket and lock files a running helper is unreachable and a second one can start.
    private static var supportDirectory: String? { path(of: .applicationSupportDirectory) }
    /// The location used by Lux versions that stored these files in Caches.
    private static var legacyDirectory: String? { path(of: .cachesDirectory) }

    private static func path(of directory: FileManager.SearchPathDirectory) -> String? {
        FileManager.default.urls(for: directory, in: .userDomainMask).first?.path
    }

    public static var socketPath: String {
        VirtualHiDPIProtocol.socketPath(directory: supportDirectory, uid: getuid())
    }

    public static var helperLockPath: String {
        VirtualHiDPIProtocol.lockPath(forSocketPath: socketPath)
    }

    public static var appLockPath: String {
        VirtualHiDPIProtocol.appLockPath(directory: supportDirectory, uid: getuid())
    }

    public static var legacySocketPath: String {
        VirtualHiDPIProtocol.socketPath(directory: legacyDirectory, uid: getuid())
    }

    public static var legacyAppLockPath: String {
        VirtualHiDPIProtocol.appLockPath(directory: legacyDirectory, uid: getuid())
    }

    public static func ensureParentDirectory(for path: String) {
        let dir = (path as NSString).deletingLastPathComponent
        guard !dir.isEmpty else { return }
        try? FileManager.default.createDirectory(
            atPath: dir,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
    }
}

/// Non-blocking exclusive advisory file lock (`flock`) automatically released by the kernel on exit.
public final class ProcessFileLock {
    private var fd: Int32

    public init?(path: String) {
        VirtualHiDPIPaths.ensureParentDirectory(for: path)
        let opened = open(path, O_CREAT | O_RDWR | O_CLOEXEC, S_IRUSR | S_IWUSR)
        guard opened >= 0 else { return nil }
        if flock(opened, LOCK_EX | LOCK_NB) != 0 {
            close(opened)
            return nil
        }
        self.fd = opened
    }

    public func release() {
        guard fd >= 0 else { return }
        _ = flock(fd, LOCK_UN)
        close(fd)
        fd = -1
    }

    deinit {
        release()
    }
}

/// Minimal POSIX `AF_UNIX` stream framing helpers shared by `Lux` and `LuxHiDPIHelper`.
public enum UnixSocketIO {
    public static func makeSockAddr(path: String) -> (addr: sockaddr_un, length: socklen_t)? {
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8CString)
        let maxLen = MemoryLayout.size(ofValue: addr.sun_path)
        guard bytes.count <= maxLen else { return nil }
        withUnsafeMutableBytes(of: &addr.sun_path) { rawBuf in
            bytes.withUnsafeBytes { src in
                rawBuf.copyMemory(from: src)
            }
        }
        let len = socklen_t(MemoryLayout.offset(of: \sockaddr_un.sun_path)! + bytes.count)
        return (addr, len)
    }

    public static func setTimeouts(fd: Int32, seconds: TimeInterval) {
        let clamped = max(0.05, seconds)
        let secs = Int(clamped)
        let usecs = Int32((clamped - Double(secs)) * 1_000_000.0)
        var tv = timeval(tv_sec: secs, tv_usec: usecs)
        _ = setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        _ = setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
    }

    public static func writeAll(fd: Int32, data: Data) -> Bool {
        data.withUnsafeBytes { rawBuf in
            guard let base = rawBuf.baseAddress else { return true }
            var totalWritten = 0
            while totalWritten < rawBuf.count {
                let n = Darwin.write(fd, base.advanced(by: totalWritten), rawBuf.count - totalWritten)
                if n > 0 {
                    totalWritten += n
                } else if n < 0 && errno == EINTR {
                    continue
                } else {
                    return false
                }
            }
            return true
        }
    }

    public static func readLine(fd: Int32, maxBytes: Int = VirtualHiDPIProtocol.maxMessageBytes) -> Data? {
        var buffer = Data()
        var chunk = [UInt8](repeating: 0, count: 4096)
        while buffer.count < maxBytes {
            let n = Darwin.read(fd, &chunk, chunk.count)
            if n > 0 {
                let slice = chunk[0..<n]
                if let nl = slice.firstIndex(of: 0x0A) {
                    buffer.append(contentsOf: slice[..<nl])
                    return buffer
                }
                buffer.append(contentsOf: slice)
            } else if n == 0 {
                return buffer.isEmpty ? nil : buffer
            } else if errno == EINTR {
                continue
            } else {
                return nil
            }
        }
        return nil
    }
}

/// Delivers termination signals (`SIGTERM`, `SIGINT`, `SIGHUP`) to a handler on the given queue,
/// where the default disposition would otherwise kill the process immediately and skip cleanup.
public final class TerminationSignalHandler {
    private static let handledSignals = [SIGTERM, SIGINT, SIGHUP]
    private var sources: [DispatchSourceSignal] = []

    public init(queue: DispatchQueue, onTerminate: @escaping @Sendable () -> Void) {
        for sig in Self.handledSignals {
            signal(sig, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: sig, queue: queue)
            source.setEventHandler(handler: onTerminate)
            source.resume()
            sources.append(source)
        }
    }

    public func cancel() {
        for source in sources {
            source.cancel()
        }
        sources.removeAll()
        for sig in Self.handledSignals {
            signal(sig, SIG_DFL)
        }
    }
}
