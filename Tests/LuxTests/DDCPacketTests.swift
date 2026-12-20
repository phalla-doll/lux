import Testing
@testable import LuxCore

@Suite("DDCPacket")
struct DDCPacketTests {
    @Test("Get VCP Brightness packet has valid framing and checksum")
    func getVCPBrightnessPacket() {
        let packet = DDCPacket.makeGetVCP(code: DDCPacket.vcpBrightness)
        #expect(packet == [0x82, 0x01, 0x10, 0xAC])
    }

    @Test("Set VCP Brightness packet encodes 16-bit big-endian value and checksum")
    func setVCPBrightnessPacket() {
        let packet = DDCPacket.makeSetVCP(code: DDCPacket.vcpBrightness, value: 20)
        // 0x6E ^ 0x51 ^ 0x84 ^ 0x03 ^ 0x10 ^ 0x00 ^ 0x14 = 0xBC
        #expect(packet == [0x84, 0x03, 0x10, 0x00, 0x14, 0xBC])

        let widePacket = DDCPacket.makeSetVCP(code: DDCPacket.vcpBrightness, value: 0x012C) // 300
        let expectedChecksum: UInt8 = 0x6E ^ 0x51 ^ 0x84 ^ 0x03 ^ 0x10 ^ 0x01 ^ 0x2C
        #expect(widePacket == [0x84, 0x03, 0x10, 0x01, 0x2C, expectedChecksum])
    }

    @Test("Parses real DELL U3223QE VCP reply with valid checksum")
    func parseRealDellReply() {
        let rawReply: [UInt8] = [0x6E, 0x88, 0x02, 0x00, 0x10, 0x00, 0x00, 0x64, 0x00, 0x14, 0xD4]
        let reading = DDCPacket.parseVCPReply(rawReply, expectedCode: DDCPacket.vcpBrightness)
        #expect(reading == DDCPacket.VCPReading(current: 20, max: 100))
    }

    @Test("Rejects corrupted checksum, wrong VCP code, error status, and short buffers")
    func rejectInvalidReplies() {
        // Bad checksum
        let badChecksum: [UInt8] = [0x6E, 0x88, 0x02, 0x00, 0x10, 0x00, 0x00, 0x64, 0x00, 0x14, 0xD5]
        #expect(DDCPacket.parseVCPReply(badChecksum, expectedCode: 0x10) == nil)

        // Wrong VCP code (0x12 contrast instead of 0x10 brightness)
        let wrongCode: [UInt8] = [0x6E, 0x88, 0x02, 0x00, 0x12, 0x00, 0x00, 0x64, 0x00, 0x14, 0xD6]
        #expect(DDCPacket.parseVCPReply(wrongCode, expectedCode: 0x10) == nil)

        // Non-zero result code (unsupported VCP)
        let unsupported: [UInt8] = [0x6E, 0x88, 0x02, 0x01, 0x10, 0x00, 0x00, 0x64, 0x00, 0x14, 0xD5]
        #expect(DDCPacket.parseVCPReply(unsupported, expectedCode: 0x10) == nil)

        // Truncated reply
        #expect(DDCPacket.parseVCPReply([0x6E, 0x88, 0x02], expectedCode: 0x10) == nil)
    }

    @Test("Stack-buffer packet builders and raw-buffer reply parsing match array APIs")
    func bufferBasedAPIs() {
        let getPacket = DDCPacket.withGetVCPPacket(code: DDCPacket.vcpBrightness) { Array($0) }
        #expect(getPacket == DDCPacket.makeGetVCP(code: DDCPacket.vcpBrightness))

        let setPacket = DDCPacket.withSetVCPPacket(code: DDCPacket.vcpBrightness, value: 300) { Array($0) }
        #expect(setPacket == DDCPacket.makeSetVCP(code: DDCPacket.vcpBrightness, value: 300))

        let rawReply: [UInt8] = [0x6E, 0x88, 0x02, 0x00, 0x10, 0x00, 0x00, 0x64, 0x00, 0x14, 0xD4]
        let parsed = rawReply.withUnsafeBytes {
            DDCPacket.parseVCPReply($0, expectedCode: DDCPacket.vcpBrightness)
        }
        #expect(parsed == DDCPacket.VCPReading(current: 20, max: 100))
    }

    @Test("Extracts Apple Silicon display pipeline tag from IORegistry paths")
    func extractDisplayTag() {
        let fbLocation = "IOService:/AppleARMPE/arm-io/AppleT602xIO/dispext1@14000000/IOMobileFramebufferShim"
        let avProxyPath = "IOService:/AppleARMPE/arm-io/AppleT602xIO/dcpext1@15C00000/AppleASCWrapV4/iop-dcpext1-nub/RTBuddy(DCPEXT1)/DCPEXT1Endpoint9/AFKDCPEXT1Endpoint9/AFKEPInterfaceServiceKextV2/dispext1:dcpav-service-epic:0/DCPAVServiceProxy"
        let builtinPath = "IOService:/AppleARMPE/arm-io/AppleT602xIO/disp0@88000000/IOMobileFramebufferShim"

        #expect(DDCPacket.extractDisplayTag(from: fbLocation) == "dispext1")
        #expect(DDCPacket.extractDisplayTag(from: avProxyPath) == "dispext1")
        #expect(DDCPacket.extractDisplayTag(from: builtinPath) == "disp0")
        #expect(DDCPacket.extractDisplayTag(from: "IOService:/AppleARMPE/no-display-here") == nil)
    }
}
