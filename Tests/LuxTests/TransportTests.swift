import Darwin
import Foundation
import LuxCore
import Testing
@testable import Lux

private final class SlowPort: BrightnessPort {
    let written = Box<[UInt16]>([])
    func read() -> DDCPacket.VCPReading? { nil }
    func write(_ value: UInt16) -> Bool {
        written.update { $0.append(value) }
        usleep(20_000)
        return value != 13
    }
}

@Suite("Transport")
struct TransportTests {
    @Test("Rapid writes skip old values and end at the last value")
    func coalescing() async {
        let port = SlowPort()
        let service = DDCService(port: port, registryPath: "test")
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            for value in 1...50 {
                service.setBrightnessCoalesced(value) { _ in
                    if value == 50 { done.resume() }
                }
            }
        }
        #expect(port.written.value.last == 50)
        #expect(port.written.value.count < 10)
    }

    @Test("A failed write reports failure")
    func failure() async {
        let service = DDCService(port: SlowPort(), registryPath: "test")
        let success = await withCheckedContinuation { done in
            service.setBrightnessCoalesced(13) { done.resume(returning: $0) }
        }
        #expect(!success)
    }

    /// Listens on a socket. Sends `reply` to each client, or nothing if `reply` is `nil`.
    private func withServer(reply: VirtualHiDPIResponse?, _ body: (VirtualHiDPIHelperClient) -> Void) throws {
        let path = "/tmp/lux-test-\(UUID().uuidString.prefix(8)).sock"
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        var sa = try #require(UnixSocketIO.makeSockAddr(path: path))
        let bound = withUnsafePointer(to: &sa.addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, sa.length) }
        }
        try #require(bound == 0 && listen(fd, 4) == 0)
        defer { close(fd); unlink(path) }
        let payload = try reply.map { try VirtualHiDPIProtocol.encodeLine($0) }
        Thread.detachNewThread {
            var clients: [Int32] = []
            while case let client = accept(fd, nil, nil), client >= 0 {
                clients.append(client)
                guard let payload else { continue }
                _ = UnixSocketIO.readLine(fd: client)
                _ = UnixSocketIO.writeAll(fd: client, data: payload)
            }
            clients.forEach { close($0) }
        }
        body(VirtualHiDPIHelperClient(socketPath: path))
    }

    @Test("The client separates not running, busy and running")
    func helperStates() throws {
        #expect(VirtualHiDPIHelperClient(socketPath: "/tmp/lux-test-missing.sock").queryStatusBlocking() == .notRunning)
        let status = VirtualHiDPIHelperStatus(pid: 7, sessions: [], retiredVirtualDisplayIDs: [])
        try withServer(reply: .status(status)) { #expect($0.queryStatusBlocking() == .running(status)) }
        try withServer(reply: nil) { #expect($0.queryStatusBlocking() == .unresponsive) }
    }
}
