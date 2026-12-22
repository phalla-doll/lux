import AppKit
import CoreGraphics
import LuxCore
import Testing

@Suite("BrightnessKeyDecoder")
struct BrightnessKeyDecoderTests {
    /// Builds a real AppKit media key event, to detect a change of the undocumented event fields.
    private func mediaKey(_ code: Int, state: Int, flags: NSEvent.ModifierFlags = [], subtype: Int16 = 8) throws -> CGEvent {
        let event = try #require(NSEvent.otherEvent(
            with: .systemDefined, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: 0,
            context: nil, subtype: subtype, data1: (code << 16) | (state << 8), data2: -1
        ))
        return try #require(event.cgEvent)
    }

    private func decode(_ event: CGEvent) -> BrightnessKeyDecoder.KeyEvent? {
        BrightnessKeyDecoder.decode(type: event.type, event: event)
    }

    @Test("Decodes media brightness keys")
    func mediaKeys() throws {
        guard case .press(let key, 1, false) = decode(try mediaKey(2, state: 0x0A)) else {
            Issue.record("Brightness up was not decoded")
            return
        }
        #expect(decode(try mediaKey(2, state: 0x0B)) == .release(key: key))
        guard case .press(_, -1, true) = decode(try mediaKey(3, state: 0x0A, flags: [.option, .shift])) else {
            Issue.record("Fine brightness down was not decoded")
            return
        }
    }

    @Test("Ignores other media keys and other system events")
    func otherMediaKeys() throws {
        #expect(decode(try mediaKey(0, state: 0x0A)) == nil) // volume up
        #expect(decode(try mediaKey(4, state: 0x0A)) == nil) // Caps Lock
        #expect(decode(try mediaKey(2, state: 0x0A, subtype: 7)) == nil)
    }

    @Test("Decodes F14/F15, and leaves typing and shortcuts alone")
    func virtualKeys() throws {
        let up = try #require(CGEvent(keyboardEventSource: nil, virtualKey: 113, keyDown: true))
        up.flags = []
        #expect(decode(up) == .press(key: 113, direction: 1, fine: false))
        up.flags = .maskCommand
        #expect(decode(up) == nil)
        let down = try #require(CGEvent(keyboardEventSource: nil, virtualKey: 107, keyDown: false))
        #expect(decode(down) == .release(key: 107))
        let letter = try #require(CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: true))
        #expect(decode(letter) == nil)
    }
}
