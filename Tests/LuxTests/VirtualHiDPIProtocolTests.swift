import Foundation
import LuxCore
import Testing

@Suite("VirtualHiDPIProtocol")
struct VirtualHiDPIProtocolTests {
    @Test("Socket path uses the support directory when within Unix sun_path limit")
    func socketPathWithinLimit() {
        let path = VirtualHiDPIProtocol.socketPath(
            directory: "/Users/alice/Library/Application Support",
            uid: 501
        )
        #expect(path == "/Users/alice/Library/Application Support/com.phalla.lux/hidpi.sock")
        #expect(path.utf8.count <= VirtualHiDPIProtocol.maxUnixSocketPathBytes)
        #expect(VirtualHiDPIProtocol.lockPath(forSocketPath: path) == "/Users/alice/Library/Application Support/com.phalla.lux/hidpi.lock")
    }

    @Test("Socket path trims trailing slash and falls back to /tmp when path is too long or nil")
    func socketPathFallbacks() {
        let trimmed = VirtualHiDPIProtocol.socketPath(
            directory: "/Users/bob/Library/Application Support/",
            uid: 501
        )
        #expect(trimmed == "/Users/bob/Library/Application Support/com.phalla.lux/hidpi.sock")

        let veryLongDir = "/Users/" + String(repeating: "a", count: 95) + "/Library/Application Support"
        let fallbackLong = VirtualHiDPIProtocol.socketPath(directory: veryLongDir, uid: 502)
        #expect(fallbackLong == "/tmp/lux-hidpi-502.sock")

        let fallbackNil = VirtualHiDPIProtocol.socketPath(directory: nil, uid: 503)
        #expect(fallbackNil == "/tmp/lux-hidpi-503.sock")

        let appLock = VirtualHiDPIProtocol.appLockPath(directory: nil, uid: 503)
        #expect(appLock == "/tmp/lux-app-503.lock")
    }

    @Test("Line-framed JSON round-trips all VirtualHiDPIRequest cases")
    func requestRoundTrip() throws {
        let option = HiDPIResolutionOption(
            width: 1920,
            height: 1080,
            pixelWidth: 3840,
            pixelHeight: 2160,
            refreshRate: 60.0,
            isHiDPI: true,
            isVirtual: true
        )
        let requests: [VirtualHiDPIRequest] = [
            .status,
            .enable(
                physicalID: 3,
                displayName: "DELL P2414H",
                option: option,
                presets: [option],
                persistenceKey: "10ac-a09b-859003212"
            ),
            .unmirror(physicalID: 3),
            .disable(physicalID: 3),
            .pruneDisconnected(onlineIDs: [1, 3]),
            .shutdown
        ]

        for request in requests {
            let encoded = try VirtualHiDPIProtocol.encodeLine(request)
            #expect(encoded.last == 0x0A)
            let decoded = try VirtualHiDPIProtocol.decodeLine(VirtualHiDPIRequest.self, from: encoded)
            #expect(decoded == request)
        }
    }

    @Test("ProcessFileLock enforces single-holder exclusivity and releases cleanly")
    func processFileLockExclusivity() {
        let path = NSTemporaryDirectory() + "lux-lock-test-\(UUID().uuidString).lock"
        defer { try? FileManager.default.removeItem(atPath: path) }

        let first = ProcessFileLock(path: path)
        #expect(first != nil)

        let secondWhileHeld = ProcessFileLock(path: path)
        #expect(secondWhileHeld == nil)

        first?.release()

        let thirdAfterRelease = ProcessFileLock(path: path)
        #expect(thirdAfterRelease != nil)
        thirdAfterRelease?.release()
    }

    @Test("Line-framed JSON round-trips VirtualHiDPIResponse and computes owned display sets")
    func responseRoundTripAndDisplaySets() throws {
        let option = HiDPIResolutionOption(
            width: 1600,
            height: 900,
            pixelWidth: 3200,
            pixelHeight: 1800,
            refreshRate: 60.0,
            isHiDPI: true,
            isVirtual: true
        )
        let session = VirtualHiDPISessionInfo(
            physicalID: 3,
            virtualID: 7,
            presets: [option],
            activeOption: option,
            persistenceKey: "10ac-a09b-1"
        )
        let status = VirtualHiDPIHelperStatus(
            pid: 4242,
            protocolVersion: VirtualHiDPIProtocol.version,
            sessions: [session],
            retiredVirtualDisplayIDs: [6]
        )

        #expect(status.ownedVirtualDisplayIDs == Set([6, 7]))
        #expect(status.activePhysicalDisplayIDs == Set([3]))

        let responses: [VirtualHiDPIResponse] = [
            .status(status),
            .mutation(success: true, status: status, error: nil),
            .mutation(success: false, status: status, error: "enable_failed"),
            .ack,
            .error("invalid_request")
        ]

        for response in responses {
            let encoded = try VirtualHiDPIProtocol.encodeLine(response)
            #expect(encoded.last == 0x0A)
            let decoded = try VirtualHiDPIProtocol.decodeLine(VirtualHiDPIResponse.self, from: encoded)
            #expect(decoded == response)
        }
    }
}
