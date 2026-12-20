import CoreFoundation
import CoreGraphics
import Foundation
import IOKit
import LuxCore

/// Low-level Apple Silicon DDC/CI transport over `DCPAVServiceProxy` (`IOAVService` I2C).
final class DDCService: @unchecked Sendable {
    private typealias IOAVServiceRef = CFTypeRef
    private typealias CreateWithServiceFn = @convention(c) (CFAllocator?, io_service_t) -> Unmanaged<CFTypeRef>?
    private typealias ReadI2CFn = @convention(c) (CFTypeRef, UInt32, UInt32, UnsafeMutableRawPointer, UInt32) -> IOReturn
    private typealias WriteI2CFn = @convention(c) (CFTypeRef, UInt32, UInt32, UnsafeMutableRawPointer, UInt32) -> IOReturn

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
    private var pendingFailureHandler: (@Sendable () -> Void)?
    private var isDraining = false

    let registryPath: String

    private init(avService: IOAVServiceRef, registryPath: String) {
        self.avService = avService
        self.registryPath = registryPath
    }

    /// Discovers all external `DCPAVServiceProxy` instances and maps them to `CGDirectDisplayID`s.
    /// When `existing` is supplied, services with matching registry paths are reused to preserve
    /// their coalescing queues and avoid churning `IOAVService` handles on manual refreshes.
    static func discoverExternalServices(
        for displayIDs: [CGDirectDisplayID],
        reusing existing: [CGDirectDisplayID: DDCService] = [:],
        displayLocations: [CGDirectDisplayID: String]? = nil
    ) -> [CGDirectDisplayID: DDCService] {
        guard let symbols else { return [:] }

        var iterator: io_iterator_t = 0
        let kr = IOServiceGetMatchingServices(
            kIOMainPortDefault,
            IOServiceMatching("DCPAVServiceProxy"),
            &iterator
        )
        guard kr == KERN_SUCCESS else { return [:] }
        defer { IOObjectRelease(iterator) }

        var existingByPath: [String: DDCService] = [:]
        for service in existing.values {
            existingByPath[service.registryPath] = service
        }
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

            let tag = DDCPacket.extractDisplayTag(from: path)
            if let reused = existingByPath[path] {
                candidates.append((reused, tag))
                continue
            }

            guard let av = symbols.create(kCFAllocatorDefault, ioService)?.takeRetainedValue() else {
                continue
            }

            candidates.append((DDCService(avService: av, registryPath: path), tag))
        }

        let externalDisplays = displayIDs.filter { CGDisplayIsBuiltin($0) == 0 }
        var matched: [CGDirectDisplayID: DDCService] = [:]
        var usedIndices = Set<Int>()

        // Pass 1: Exact match via IODisplayLocation controller tag (e.g. "dispext1")
        for displayID in externalDisplays {
            let ioLocation: String?
            if let displayLocations {
                ioLocation = displayLocations[displayID]
            } else {
                ioLocation = PrivateDisplayBridge.ioDisplayLocation(for: displayID)
            }
            guard let ioLocation,
                  let displayTag = DDCPacket.extractDisplayTag(from: ioLocation) else {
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
    func readBrightness() -> DDCPacket.VCPReading? {
        queue.sync {
            readVCP(DDCPacket.vcpBrightness)
        }
    }

    /// Coalesced async write: rapid key presses skip stale intermediate I2C packets and immediately converge to the latest value.
    func setBrightnessCoalesced(_ value: Int, onFailure: (@Sendable () -> Void)? = nil) {
        let clamped = UInt16(max(0, min(65535, value)))
        lock.lock()
        pendingValue = clamped
        if let onFailure {
            pendingFailureHandler = onFailure
        }
        let shouldStart = !isDraining
        if shouldStart {
            isDraining = true
        }
        lock.unlock()

        guard shouldStart else { return }
        scheduleDrain(after: 0)
    }

    private func scheduleDrain(after delay: TimeInterval) {
        queue.asyncAfter(deadline: .now() + delay) { [weak self] in
            self?.drainOneWrite()
        }
    }

    private func drainOneWrite() {
        lock.lock()
        guard let target = pendingValue else {
            pendingFailureHandler = nil
            isDraining = false
            lock.unlock()
            return
        }
        let failureHandler = pendingFailureHandler
        pendingValue = nil
        lock.unlock()

        let ok = writeVCP(DDCPacket.vcpBrightness, value: target)
        if !ok {
            failureHandler?()
        }

        lock.lock()
        let hasMore = pendingValue != nil
        if !hasMore {
            pendingFailureHandler = nil
            isDraining = false
            lock.unlock()
            return
        }
        lock.unlock()

        // Pace consecutive I2C writes so the monitor's MCU never drops packets.
        // Scheduling via asyncAfter leaves the serial queue idle between writes so
        // coalesced reads can interleave instead of starving behind a busy drain loop.
        scheduleDrain(after: 0.028)
    }

    /// Synchronous VCP write (useful for diagnostics).
    @discardableResult
    func writeBrightnessSync(_ value: Int) -> Bool {
        let clamped = UInt16(max(0, min(65535, value)))
        return queue.sync {
            writeVCP(DDCPacket.vcpBrightness, value: clamped)
        }
    }

    // MARK: - Private I2C Helpers

    private func readVCP(_ code: UInt8) -> DDCPacket.VCPReading? {
        guard let symbols = Self.symbols else { return nil }

        let interval = LuxSignpost.signposter.beginInterval("DDCRead")
        defer { LuxSignpost.signposter.endInterval("DDCRead", interval) }

        return withUnsafeTemporaryAllocation(of: UInt8.self, capacity: 11) { recv in
            recv.baseAddress!.initialize(repeating: 0, count: recv.count)

            for attempt in 0..<3 {
                let wr = DDCPacket.withGetVCPPacket(code: code) { buf in
                    symbols.write(
                        avService,
                        DDCPacket.chipAddress,
                        UInt32(DDCPacket.hostAddressByte),
                        UnsafeMutableRawPointer(mutating: buf.baseAddress!),
                        UInt32(buf.count)
                    )
                }

                if wr == kIOReturnSuccess {
                    usleep(45_000)
                    let rd = symbols.read(avService, DDCPacket.chipAddress, 0x00, recv.baseAddress!, 11)
                    if rd == kIOReturnSuccess,
                       let reading = DDCPacket.parseVCPReply(
                           UnsafeRawBufferPointer(recv),
                           expectedCode: code
                       ) {
                        return reading
                    }
                }

                if attempt < 2 {
                    usleep(wr == kIOReturnSuccess ? 40_000 : 20_000)
                }
            }
            return nil
        }
    }

    private func writeVCP(_ code: UInt8, value: UInt16) -> Bool {
        guard let symbols = Self.symbols else { return false }

        let interval = LuxSignpost.signposter.beginInterval("DDCWrite")
        defer { LuxSignpost.signposter.endInterval("DDCWrite", interval) }

        for attempt in 0..<2 {
            let wr = DDCPacket.withSetVCPPacket(code: code, value: value) { buf in
                symbols.write(
                    avService,
                    DDCPacket.chipAddress,
                    UInt32(DDCPacket.hostAddressByte),
                    UnsafeMutableRawPointer(mutating: buf.baseAddress!),
                    UInt32(buf.count)
                )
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
}
