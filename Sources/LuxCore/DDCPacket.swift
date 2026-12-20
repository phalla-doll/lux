import Foundation

/// Pure DDC/CI packet construction, reply validation, and IORegistry controller-tag parsing.
public enum DDCPacket: Sendable {
    public static let chipAddress: UInt32 = 0x37
    public static let writeAddressByte: UInt8 = 0x6E // 0x37 << 1
    public static let hostAddressByte: UInt8 = 0x51
    public static let replySourceByte: UInt8 = 0x50
    public static let vcpBrightness: UInt8 = 0x10

    public struct VCPReading: Equatable, Sendable {
        public let current: Int
        public let max: Int

        public init(current: Int, max: Int) {
            self.current = current
            self.max = max
        }
    }

    /// Builds a 4-byte DDC/CI "Get VCP Feature" (`0x01`) payload (excluding chip & data address bytes).
    public static func makeGetVCP(code: UInt8) -> [UInt8] {
        withGetVCPPacket(code: code) { Array($0) }
    }

    /// Zero-heap-allocation Get VCP packet builder for the hot I2C read path.
    public static func withGetVCPPacket<T>(
        code: UInt8,
        _ body: (UnsafeRawBufferPointer) throws -> T
    ) rethrows -> T {
        try withUnsafeTemporaryAllocation(of: UInt8.self, capacity: 4) { buffer in
            let checksum = writeAddressByte ^ hostAddressByte ^ 0x82 ^ 0x01 ^ code
            buffer[0] = 0x82
            buffer[1] = 0x01
            buffer[2] = code
            buffer[3] = checksum
            return try body(UnsafeRawBufferPointer(buffer))
        }
    }

    /// Builds a 6-byte DDC/CI "Set VCP Feature" (`0x03`) payload (excluding chip & data address bytes).
    public static func makeSetVCP(code: UInt8, value: UInt16) -> [UInt8] {
        withSetVCPPacket(code: code, value: value) { Array($0) }
    }

    /// Zero-heap-allocation Set VCP packet builder for the hot I2C write path.
    public static func withSetVCPPacket<T>(
        code: UInt8,
        value: UInt16,
        _ body: (UnsafeRawBufferPointer) throws -> T
    ) rethrows -> T {
        try withUnsafeTemporaryAllocation(of: UInt8.self, capacity: 6) { buffer in
            let hi = UInt8((value >> 8) & 0xFF)
            let lo = UInt8(value & 0xFF)
            let checksum = writeAddressByte ^ hostAddressByte ^ 0x84 ^ 0x03 ^ code ^ hi ^ lo
            buffer[0] = 0x84
            buffer[1] = 0x03
            buffer[2] = code
            buffer[3] = hi
            buffer[4] = lo
            buffer[5] = checksum
            return try body(UnsafeRawBufferPointer(buffer))
        }
    }

    /// Parses and checksum-validates an 11-byte DDC/CI "VCP Feature Reply" (`0x02`).
    public static func parseVCPReply(_ bytes: [UInt8], expectedCode: UInt8) -> VCPReading? {
        bytes.withUnsafeBytes { parseVCPReply($0, expectedCode: expectedCode) }
    }

    /// Buffer-based reply parser so reads can use temporary stack allocation.
    public static func parseVCPReply(_ bytes: UnsafeRawBufferPointer, expectedCode: UInt8) -> VCPReading? {
        guard bytes.count >= 11 else { return nil }
        guard bytes[2] == 0x02, bytes[3] == 0x00, bytes[4] == expectedCode else {
            return nil
        }

        var checksum = replySourceByte
        for i in 0..<10 {
            checksum ^= bytes[i]
        }
        guard checksum == bytes[10] else {
            return nil
        }

        let maxVal = (Int(bytes[6]) << 8) | Int(bytes[7])
        let curVal = (Int(bytes[8]) << 8) | Int(bytes[9])
        return VCPReading(current: curVal, max: max(1, maxVal))
    }

    private static let displayTagRegex = try? NSRegularExpression(pattern: #"disp(?:ext)?\d+"#)

    /// Extracts Apple Silicon display pipeline tag (e.g. `"dispext1"`, `"disp0"`) from an IORegistry path.
    public static func extractDisplayTag(from registryPath: String) -> String? {
        guard let regex = displayTagRegex,
              let match = regex.firstMatch(in: registryPath, range: NSRange(registryPath.startIndex..., in: registryPath)),
              let range = Range(match.range, in: registryPath) else {
            return nil
        }
        return String(registryPath[range])
    }
}
