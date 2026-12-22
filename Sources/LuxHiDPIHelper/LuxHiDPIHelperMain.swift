import AppKit
import CoreGraphics
import Darwin
import Foundation
import LuxCore

@main
struct LuxHiDPIHelperEntry {
    static func main() {
        MainActor.assumeIsolated {
            VirtualHiDPIHelperServer.run()
        }
    }
}

/// Standalone headless helper (`LuxHiDPIHelper`) that owns `CGVirtualDisplay` sessions so
/// Virtual HiDPI remains active after the Lux menu bar app quits, and is restored when an
/// unplugged monitor reconnects. Lives at
/// `Lux.app/Contents/Helpers/LuxHiDPIHelper` (outside `Contents/MacOS/Lux`) so LaunchServices
/// never mistakes it for the `com.phalla.lux` GUI app when relaunching Lux.
@MainActor
final class VirtualHiDPIHelperServer {
    private let socketPath: String
    private let lock: ProcessFileLock
    private let sessionManager = VirtualHiDPISessionManager()
    private var serverFD: Int32 = -1
    private var acceptSource: DispatchSourceRead?
    private var signalHandler: TerminationSignalHandler?
    private var idleExitWorkItem: DispatchWorkItem?
    private var reconcileWorkItem: DispatchWorkItem?
    private var workspaceObservers: [NSObjectProtocol] = []
    private var isSystemSleeping = false
    private var inFlightRequests = 0
    private var isReconciling = false
    private var isShuttingDown = false

    static func run() -> Never {
        signal(SIGPIPE, SIG_IGN)
        let socketPath = VirtualHiDPIPaths.socketPath
        let lockPath = VirtualHiDPIPaths.helperLockPath
        guard let lock = ProcessFileLock(path: lockPath) else {
            exit(0)
        }

        // Run a headless `.prohibited` NSApplication loop so SkyLight/WindowServer delivers
        // `CGSDisplayNotifyProc` updates (required for newly created `CGVirtualDisplay` modes
        // to become visible to `CGGetOnlineDisplayList` / `CGDisplayCopyAllDisplayModes`).
        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)

        let server = VirtualHiDPIHelperServer(socketPath: socketPath, lock: lock)
        guard server.start() else {
            LuxLog.helper.error("Cannot listen on the helper socket: errno \(errno)")
            lock.release()
            exit(1)
        }
        withExtendedLifetime(server) {
            app.run()
        }
        exit(0)
    }

    private init(socketPath: String, lock: ProcessFileLock) {
        self.socketPath = socketPath
        self.lock = lock
    }

    private func start() -> Bool {
        VirtualHiDPIPaths.ensureParentDirectory(for: socketPath)
        _ = unlink(socketPath)

        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        var noSigPipe: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
        let flags = fcntl(fd, F_GETFL, 0)
        if flags >= 0 {
            _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        }
        let fdFlags = fcntl(fd, F_GETFD, 0)
        if fdFlags >= 0 {
            _ = fcntl(fd, F_SETFD, fdFlags | FD_CLOEXEC)
        }

        guard var sa = UnixSocketIO.makeSockAddr(path: socketPath) else {
            close(fd)
            return false
        }
        let bindResult = withUnsafePointer(to: &sa.addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                bind(fd, sockPtr, sa.length)
            }
        }
        guard bindResult == 0 else {
            close(fd)
            return false
        }
        _ = chmod(socketPath, 0o600)
        guard listen(fd, 16) == 0 else {
            close(fd)
            _ = unlink(socketPath)
            return false
        }

        serverFD = fd

        sessionManager.onSessionsChanged = { [weak self] in
            guard let self else { return }
            if self.sessionManager.hasRetainedSessions {
                self.cancelIdleExit()
            } else {
                self.scheduleIdleExit(after: 1.5)
            }
        }

        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: .main)
        source.setEventHandler { [weak self] in
            MainActor.assumeIsolated {
                self?.acceptPendingConnections()
            }
        }
        source.setCancelHandler { [fd] in
            close(fd)
        }
        source.resume()
        acceptSource = source

        CGDisplayRegisterReconfigurationCallback(
            helperDisplayReconfigurationCallback,
            Unmanaged.passUnretained(self).toOpaque()
        )

        let nc = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.willSleepNotification, NSWorkspace.screensDidSleepNotification] {
            let token = nc.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.isSystemSleeping = true
                    self?.reconcileWorkItem?.cancel()
                    self?.reconcileWorkItem = nil
                }
            }
            workspaceObservers.append(token)
        }
        for name in [NSWorkspace.didWakeNotification, NSWorkspace.screensDidWakeNotification] {
            let token = nc.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.isSystemSleeping = false
                    self?.scheduleReconcile(delay: 3.0)
                }
            }
            workspaceObservers.append(token)
        }

        signalHandler = TerminationSignalHandler(queue: .main) { [weak self] in
            MainActor.assumeIsolated {
                self?.shutdownAndExit()
            }
        }

        // Guard against an orphaned startup if the spawner fails before enabling a session.
        scheduleIdleExit(after: 15.0)
        return true
    }

    private func acceptPendingConnections() {
        guard serverFD >= 0, !isShuttingDown else { return }
        while true {
            let clientFD = accept(serverFD, nil, nil)
            if clientFD < 0 {
                if errno == EAGAIN || errno == EWOULDBLOCK {
                    break
                }
                if errno == EINTR {
                    continue
                }
                break
            }

            var peerUID: uid_t = 0
            var peerGID: gid_t = 0
            guard getpeereid(clientFD, &peerUID, &peerGID) == 0,
                  peerUID == geteuid() else {
                close(clientFD)
                continue
            }

            var noSigPipe: Int32 = 1
            _ = setsockopt(clientFD, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
            let fdFlags = fcntl(clientFD, F_GETFD, 0)
            if fdFlags >= 0 {
                _ = fcntl(clientFD, F_SETFD, fdFlags | FD_CLOEXEC)
            }
            let statusFlags = fcntl(clientFD, F_GETFL, 0)
            if statusFlags >= 0 {
                _ = fcntl(clientFD, F_SETFL, statusFlags & ~O_NONBLOCK)
            }
            UnixSocketIO.setTimeouts(fd: clientFD, seconds: 2.0)

            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                guard let line = UnixSocketIO.readLine(fd: clientFD),
                      let request = try? VirtualHiDPIProtocol.decodeLine(VirtualHiDPIRequest.self, from: line) else {
                    if let errData = try? VirtualHiDPIProtocol.encodeLine(VirtualHiDPIResponse.error("invalid_request")) {
                        _ = UnixSocketIO.writeAll(fd: clientFD, data: errData)
                    }
                    close(clientFD)
                    return
                }

                Task { @MainActor [weak self] in
                    guard let self else {
                        close(clientFD)
                        return
                    }
                    await self.handleRequest(request, clientFD: clientFD)
                }
            }
        }
    }

    private func handleRequest(_ request: VirtualHiDPIRequest, clientFD: Int32) async {
        guard !isShuttingDown else {
            sendResponseAndClose(.error("shutting_down"), clientFD: clientFD)
            return
        }

        inFlightRequests += 1
        let isStatusQuery: Bool
        if case .status = request {
            isStatusQuery = true
        } else {
            isStatusQuery = false
            cancelIdleExit()
        }
        defer {
            inFlightRequests -= 1
            if !isShuttingDown, !isStatusQuery, inFlightRequests == 0, !sessionManager.hasRetainedSessions {
                scheduleIdleExit(after: 1.5)
            }
        }

        switch request {
        case .status:
            let snapshot = sessionManager.statusSnapshot()
            sendResponseAndClose(.status(snapshot), clientFD: clientFD)

        case .enable(let physicalID, let displayName, let option, let presets, let persistenceKey):
            let ok = await sessionManager.enable(
                option: option,
                presets: presets,
                for: physicalID,
                displayName: displayName,
                persistenceKey: persistenceKey
            )
            let snapshot = sessionManager.statusSnapshot()
            sendResponseAndClose(
                .mutation(success: ok, status: snapshot, error: ok ? nil : "enable_failed"),
                clientFD: clientFD
            )

        case .unmirror(let physicalID):
            let ok = await sessionManager.unmirror(for: physicalID)
            let snapshot = sessionManager.statusSnapshot()
            sendResponseAndClose(
                .mutation(success: ok, status: snapshot, error: ok ? nil : "unmirror_failed"),
                clientFD: clientFD
            )

        case .disable(let physicalID):
            let ok = await sessionManager.disable(for: physicalID)
            let snapshot = sessionManager.statusSnapshot()
            sendResponseAndClose(
                .mutation(success: ok, status: snapshot, error: ok ? nil : "not_active"),
                clientFD: clientFD
            )

        case .pruneDisconnected(let onlineIDs):
            _ = sessionManager.pruneDisconnected(onlineIDs: Set(onlineIDs))
            // The monitor can already be online again if the caller's display list was old.
            scheduleReconcile()
            let snapshot = sessionManager.statusSnapshot()
            sendResponseAndClose(.mutation(success: true, status: snapshot, error: nil), clientFD: clientFD)

        case .shutdown:
            if let encoded = try? VirtualHiDPIProtocol.encodeLine(VirtualHiDPIResponse.ack) {
                UnixSocketIO.setTimeouts(fd: clientFD, seconds: 0.25)
                _ = UnixSocketIO.writeAll(fd: clientFD, data: encoded)
            }
            close(clientFD)
            shutdownAndExit()
        }
    }

    private func sendResponseAndClose(_ response: VirtualHiDPIResponse, clientFD: Int32) {
        let encoded = try? VirtualHiDPIProtocol.encodeLine(response)
        DispatchQueue.global(qos: .userInitiated).async {
            if let encoded {
                UnixSocketIO.setTimeouts(fd: clientFD, seconds: 2.0)
                _ = UnixSocketIO.writeAll(fd: clientFD, data: encoded)
            }
            close(clientFD)
        }
    }

    fileprivate func handleDisplayChange(_ display: CGDirectDisplayID, _ flags: CGDisplayChangeSummaryFlags) {
        sessionManager.noteDisplayChange(
            display,
            added: flags.contains(.addFlag),
            removed: flags.contains(.removeFlag)
        )
        // Remove the virtual display immediately after an unplug. If it stays online without its
        // monitor, macOS can mirror or rescale the built-in display to match it.
        if !isShuttingDown, !isSystemSleeping {
            sessionManager.parkIfUnplugged(display)
        }
        scheduleReconcile()
    }

    fileprivate func scheduleReconcile(delay: TimeInterval = 2.0) {
        guard !isShuttingDown, !isSystemSleeping else { return }
        reconcileWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self, !self.isShuttingDown, !self.isSystemSleeping else { return }
                self.reconcileWorkItem = nil
                guard self.inFlightRequests == 0, !self.isReconciling else {
                    self.scheduleReconcile()
                    return
                }
                self.isReconciling = true
                Task { @MainActor in
                    let needsRetry = await self.sessionManager.reconcile()
                    self.isReconciling = false
                    if needsRetry {
                        self.scheduleReconcile()
                    }
                    if !self.sessionManager.hasRetainedSessions {
                        self.scheduleIdleExit(after: 1.5)
                    }
                }
            }
        }
        reconcileWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func scheduleIdleExit(after delay: TimeInterval) {
        guard !isShuttingDown else { return }
        idleExitWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self, !self.isShuttingDown else { return }
                self.idleExitWorkItem = nil
                if self.inFlightRequests == 0, !self.sessionManager.hasRetainedSessions {
                    self.shutdownAndExit()
                }
            }
        }
        idleExitWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func cancelIdleExit() {
        idleExitWorkItem?.cancel()
        idleExitWorkItem = nil
    }

    private func shutdownAndExit() {
        guard !isShuttingDown else { return }
        isShuttingDown = true
        cancelIdleExit()
        reconcileWorkItem?.cancel()
        reconcileWorkItem = nil
        signalHandler?.cancel()
        signalHandler = nil
        CGDisplayRemoveReconfigurationCallback(
            helperDisplayReconfigurationCallback,
            Unmanaged.passUnretained(self).toOpaque()
        )
        for observer in workspaceObservers {
            NSWorkspace.shared.notificationCenter.removeObserver(observer)
        }
        workspaceObservers.removeAll()
        acceptSource?.cancel()
        acceptSource = nil
        serverFD = -1
        _ = unlink(socketPath)
        sessionManager.teardownAllSync()
        lock.release()
        exit(0)
    }
}

private func helperDisplayReconfigurationCallback(
    _ display: CGDirectDisplayID,
    _ flags: CGDisplayChangeSummaryFlags,
    _ userInfo: UnsafeMutableRawPointer?
) {
    guard !flags.contains(.beginConfigurationFlag), let userInfo else { return }
    let server = Unmanaged<VirtualHiDPIHelperServer>.fromOpaque(userInfo).takeUnretainedValue()
    Task { @MainActor in
        server.handleDisplayChange(display, flags)
    }
}
