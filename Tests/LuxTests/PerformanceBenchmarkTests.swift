import Foundation
import Testing
@testable import LuxCore

/// Lightweight regression guards for the pure hot paths called during key presses and refresh.
@Suite("PerformanceBenchmarks")
struct PerformanceBenchmarkTests {
    /// Best of several runs, so other work on the machine does not fail the test. The budgets are
    /// about 5 to 10 times the debug-build time on Apple Silicon.
    private func bestTime(_ work: () -> Void) -> Duration {
        let clock = ContinuousClock()
        return (0..<5).map { _ in clock.measure(work) }.min()!
    }

    @Test("DDC packet hot path stays within budget")
    func ddcPacketHotPath() {
        let iterations = 5_000
        var checksumSink: UInt8 = 0

        let elapsed = bestTime {
            for i in 0..<iterations {
                DDCPacket.withSetVCPPacket(code: DDCPacket.vcpBrightness, value: UInt16(i % 101)) { buf in
                    checksumSink ^= buf[5]
                }
                DDCPacket.withGetVCPPacket(code: DDCPacket.vcpBrightness) { buf in
                    checksumSink ^= buf[3]
                }
            }
        }
        _ = checksumSink
        #expect(elapsed < .milliseconds(20))
    }

    @Test("HiDPI policy evaluation stays within budget")
    func hiDPIPolicyHotPath() {
        let modes: [DisplayModeDescriptor] = [
            DisplayModeDescriptor(width: 1920, height: 1080, pixelWidth: 1920, pixelHeight: 1080, refreshRate: 60),
            DisplayModeDescriptor(width: 2560, height: 1440, pixelWidth: 3840, pixelHeight: 2160, refreshRate: 60),
            DisplayModeDescriptor(width: 2560, height: 1440, pixelWidth: 5120, pixelHeight: 2880, refreshRate: 60, isNative: true),
            DisplayModeDescriptor(width: 3840, height: 2160, pixelWidth: 3840, pixelHeight: 2160, refreshRate: 60, isNative: true)
        ]
        let iterations = 2_000

        let elapsed = bestTime {
            for _ in 0..<iterations {
                _ = HiDPIPolicy.generateVirtualHiDPIPresets(
                    nativeWidth: 2560,
                    nativeHeight: 1440,
                    refreshRate: 60
                )
                _ = HiDPIPolicy.evaluateCapability(
                    isBuiltin: false,
                    isExternallyMirrored: false,
                    rotationDegrees: 0,
                    nativeWidth: 3840,
                    nativeHeight: 2160,
                    preferredRefreshRate: 60,
                    modes: modes,
                    virtualDisplayAPIAvailable: true
                )
            }
        }
        #expect(elapsed < .milliseconds(200))
    }

    @Test("Display arrangement geometry stays within budget")
    func displayArrangementHotPath() {
        let builtin = DisplayArrangementFrame(key: "builtin", x: 0, y: 0, width: 1800, height: 1169)
        let externals = [
            DisplayArrangementFrame(key: "e1", x: 1800, y: 0, width: 1920, height: 1080),
            DisplayArrangementFrame(key: "e2", x: 3720, y: 0, width: 1440, height: 900)
        ]
        let iterations = 10_000
        var sink = 0

        let elapsed = bestTime {
            for _ in 0..<iterations {
                for placement in DisplayPlacement.allCases {
                    sink += DisplayArrangementPolicy.targetOrigins(
                        builtin: builtin,
                        externals: externals,
                        placement: placement
                    ).count
                }
                sink += DisplayArrangementPolicy.currentPlacement(
                    builtin: builtin,
                    externals: externals
                )?.rawValue.count ?? 0
            }
        }
        _ = sink
        #expect(elapsed < .milliseconds(500))
    }
}
