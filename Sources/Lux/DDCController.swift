import CoreFoundation
import CoreGraphics
import Foundation
import IOKit

/// Low-level Apple Silicon DDC/CI transport over `DCPAVServiceProxy` (`IOAVService` I2C).
final class DDCService: @unchecked Sendable {
    private typealias IOAVServiceRef = CFTypeRef
    private typealias CreateWithServiceFn = @convention(c) (CFAllocator?, io_service_t) -> Unmanaged<CFTypeRef>?
    private typealias ReadI2CFn = @convention(c) (CFTypeRef, UInt32, UInt32, UnsafeMutableRawPointer, UInt32) -> IOReturn
    private typealias WriteI2CFn = @convention(c) (CFTypeRef, UInt32, UInt32, UnsafeMutableRawPointer, UInt32) -> IOReturn

    private static let ddcChipAddress: UInt32 = 0x37
    private static let ddcDataAddress: UInt32 = 0x51
    private static let vcpBrightness: UInt8 = 0x10

    private static let symbols: (
        create: CreateWithServiceFn,
        read: ReadI2CFn,
        write: WriteI2CFn
    )? = {
        guard let handle = dlopen("/System/Library/Frameworks/IOKit.framework/IOKit", RTLD_LAZY),
              let createSym = dlsym(handle, "IOAVServiceCreateWithService"),
              let readSym = dlsym(handle, "IOAVServiceReadI2C"),
              let writeSym = dlsym(handle, "IOAVServiceWriteI2C") else {
            return nil
        }
        return (
            unsafeBitCast(createSym, to: CreateWithServiceFn.self),
            unsafeBitCast(readSym, to: ReadI2CFn.self),
            unsafeBitCast(writeSym, to: WriteI2CFn.self)
        )
    }()

    private let avService: IOAVServiceRef
    private let queue = DispatchQueue(label: "com.phalla.lux.ddc", qos: .userInteractive)
    private let lock = NSLock()
    private var pendingValue: UInt16?
    private var isDraining = false

    let registryPath: String

    private init(avService: IOAVServiceRef, registryPath: String) {
        self.avService = avService
        self.registryPath = registryPath
    }

    /// Discovers all external `DCPAVServiceProxy` instances and maps them to `CGDirectDisplayID`s.
    static func discoverExternalServices(for displayIDs: [CGDirectDisplayID]) -> [CGDirectDisplayID: DDCService] {
        guard let symbols else { return [:] }

        var iterator: io_iterator_t = 0
        let kr = IOServiceGetMatchingServices(
            kIOMainPortDefault,
            IOServiceMatching("DCPAVServiceProxy"),
            &iterator
        )
        guard kr == KERN_SUCCESS else { return [:] }
        defer { IOObjectRelease(iterator) }

        var candidates: [(service: DDCService, dispTag: String?)] = []

        while case let ioService = IOIteratorNext(iterator), ioService != IO_OBJECT_NULL {
            defer { IOObjectRelease(ioService) }

            guard let locRef = IORegistryEntryCreateCFProperty(
                ioService,
                "Location" as CFString,
                kCFAllocatorDefault,
                0
            )?.takeRetainedValue(),
                  let location = locRef as? String,
                  location == "External" else {
                continue
            }

            var pathBuf = [CChar](repeating: 0, count: 1024)
            IORegistryEntryGetPath(ioService, kIOServicePlane, &pathBuf)
            let path = pathBuf.withUnsafeBufferPointer { buf in
                buf.baseAddress.map { String(cString: $0) } ?? ""
            }

            guard let av = symbols.create(kCFAllocatorDefault, ioService)?.takeRetainedValue() else {
                continue
            }

            let tag = extractDispTag(from: path)
            candidates.append((DDCService(avService: av, registryPath: path), tag))
        }

        let externalDisplays = displayIDs.filter { CGDisplayIsBuiltin($0) == 0 }
        var matched: [CGDirectDisplayID: DDCService] = [:]
        var usedIndices = Set<Int>()

        // Pass 1: Exact match via IODisplayLocation controller tag (e.g. "dispext1")
        for displayID in externalDisplays {
            guard let ioLocation = PrivateDisplayBridge.ioDisplayLocation(for: displayID),
                  let displayTag = extractDispTag(from: ioLocation) else {
                continue
            }
            if let idx = candidates.indices.first(where: { !usedIndices.contains($0) && candidates[$0].dispTag == displayTag }) {
                matched[displayID] = candidates[idx].service
                usedIndices.insert(idx)
            }
        }

        // Pass 2: Fallback positional match for any remaining external display (handles single-monitor or future naming)
        for displayID in externalDisplays where matched[displayID] == nil {
            if let idx = candidates.indices.first(where: { !usedIndices.contains($0) }) {
                matched[displayID] = candidates[idx].service
                usedIndices.insert(idx)
            }
        }

        return matched
    }

    /// Reads current and maximum hardware brightness (VCP `0x10`).
    func readBrightness() -> (current: Int, max: Int)? {
        queue.sync {
            readVCP(Self.vcpBrightness)
        }
    }

    /// Coalesced async write: rapid key presses skip stale intermediate I2C packets and immediately converge to the latest value.
    func setBrightnessCoalesced(_ value: Int) {
        let clamped = UInt16(max(0, min(65535, value)))
        lock.lock()
        pendingValue = clamped
        let shouldStart = !isDraining
        if shouldStart {
            isDraining = true
        }
        lock.unlock()

        guard shouldStart else { return }

        queue.async { [weak self] in
            guard let self else { return }
            while true {
                self.lock.lock()
                let next = self.pendingValue
                self.pendingValue = nil
                if next == nil {
                    self.isDraining = false
                    self.lock.unlock()
                    return
                }
                self.lock.unlock()

                if let target = next {
                    _ = self.writeVCP(Self.vcpBrightness, value: target)
                    // Pace consecutive I2C writes so the monitor's MCU never drops packets
                    usleep(28_000)
                }
            }
        }
    }

    /// Synchronous VCP write (useful for diagnostics).
    @discardableResult
    func writeBrightnessSync(_ value: Int) -> Bool {
        let clamped = UInt16(max(0, min(65535, value)))
        return queue.sync {
            writeVCP(Self.vcpBrightness, value: clamped)
        }
    }

    // MARK: - Private I2C Helpers

    private func readVCP(_ code: UInt8) -> (current: Int, max: Int)? {
        guard let symbols = Self.symbols else { return nil }

        var send: [UInt8] = [0x82, 0x01, code, 0]
        send[3] = 0x6E ^ 0x51 ^ send[0] ^ send[1] ^ send[2]
        var recv = [UInt8](repeating: 0, count: 12)

        for _ in 0..<3 {
            let wr = send.withUnsafeMutableBytes { buf in
                symbols.write(avService, Self.ddcChipAddress, Self.ddcDataAddress, buf.baseAddress!, UInt32(buf.count))
            }
            usleep(45_000)

            if wr == kIOReturnSuccess {
                let rd = recv.withUnsafeMutableBytes { buf in
                    symbols.read(avService, Self.ddcChipAddress, 0x00, buf.baseAddress!, 11)
                }
                if rd == kIOReturnSuccess && recv[2] == 0x02 && recv[3] == 0x00 && recv[4] == code {
                    // Verify DDC/CI reply checksum (source addr 0x50 XOR bytes 0..9)
                    var checksum: UInt8 = 0x50
                    for i in 0..<10 {
                        checksum ^= recv[i]
                    }
                    if checksum == recv[10] {
                        let maxVal = (Int(recv[6]) << 8) | Int(recv[7])
                        let curVal = (Int(recv[8]) << 8) | Int(recv[9])
                        return (current: curVal, max: max(1, maxVal))
                    }
                }
            }
            usleep(40_000)
        }
        return nil
    }

    private func writeVCP(_ code: UInt8, value: UInt16) -> Bool {
        guard let symbols = Self.symbols else { return false }

        let hi = UInt8((value >> 8) & 0xFF)
        let lo = UInt8(value & 0xFF)
        var send: [UInt8] = [0x84, 0x03, code, hi, lo, 0]
        send[5] = 0x6E ^ 0x51 ^ send[0] ^ send[1] ^ send[2] ^ send[3] ^ send[4]

        for attempt in 0..<2 {
            let wr = send.withUnsafeMutableBytes { buf in
                symbols.write(avService, Self.ddcChipAddress, Self.ddcDataAddress, buf.baseAddress!, UInt32(buf.count))
            }
            if wr == kIOReturnSuccess {
                return true
            }
            if attempt == 0 {
                usleep(20_000)
            }
        }
        return false
    }

    private static func extractDispTag(from path: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: #"disp(?:ext)?\d+"#),
              let match = regex.firstMatch(in: path, range: NSRange(path.startIndex..., in: path)),
              let range = Range(match.range, in: path) else {
            return nil
        }
        return String(path[range])
    }
}
