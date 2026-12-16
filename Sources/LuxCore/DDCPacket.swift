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
        var packet: [UInt8] = [0x82, 0x01, code, 0]
        packet[3] = writeAddressByte ^ hostAddressByte ^ packet[0] ^ packet[1] ^ packet[2]
        return packet
    }

    /// Builds a 6-byte DDC/CI "Set VCP Feature" (`0x03`) payload (excluding chip & data address bytes).
    public static func makeSetVCP(code: UInt8, value: UInt16) -> [UInt8] {
        let hi = UInt8((value >> 8) & 0xFF)
        let lo = UInt8(value & 0xFF)
        var packet: [UInt8] = [0x84, 0x03, code, hi, lo, 0]
        packet[5] = writeAddressByte ^ hostAddressByte ^ packet[0] ^ packet[1] ^ packet[2] ^ packet[3] ^ packet[4]
        return packet
    }

    /// Parses and checksum-validates an 11-byte DDC/CI "VCP Feature Reply" (`0x02`).
    public static func parseVCPReply(_ bytes: [UInt8], expectedCode: UInt8) -> VCPReading? {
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

    /// Extracts Apple Silicon display pipeline tag (e.g. `"dispext1"`, `"disp0"`) from an IORegistry path.
    public static func extractDisplayTag(from registryPath: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: #"disp(?:ext)?\d+"#),
              let match = regex.firstMatch(in: registryPath, range: NSRange(registryPath.startIndex..., in: registryPath)),
              let range = Range(match.range, in: registryPath) else {
            return nil
        }
        return String(registryPath[range])
    }
}
