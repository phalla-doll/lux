import CoreGraphics

/// Decodes brightness keys from `CGEvent`s. It reads event fields directly and never creates an
/// `NSEvent`, because that conversion can crash off the main thread (for example on Caps Lock).
public enum BrightnessKeyDecoder {
    public enum KeyEvent: Equatable, Sendable {
        case press(key: Int64, direction: Int, fine: Bool)
        case release(key: Int64)
    }

    /// `NX_SYSDEFINED`, the event type of media keys.
    public static let systemDefinedEventType: UInt32 = 14

    // Undocumented CGEvent fields that hold NSEvent.subtype and NSEvent.data1.
    // `BrightnessKeyDecoderTests` fails if a macOS release changes them.
    private static let subtypeField = CGEventField(rawValue: 99)
    private static let data1Field = CGEventField(rawValue: 149)
    private static let mediaKeySubtype: Int64 = 8

    /// Keeps media key codes separate from virtual key codes.
    private static let mediaKeyOffset: Int64 = 0x1_0000

    public static func decode(type: CGEventType, event: CGEvent) -> KeyEvent? {
        if type == .keyDown || type == .keyUp {
            return decodeVirtualKey(isDown: type == .keyDown, event: event)
        }
        if type.rawValue == systemDefinedEventType {
            return decodeMediaKey(event)
        }
        return nil
    }

    private static func decodeVirtualKey(isDown: Bool, event: CGEvent) -> KeyEvent? {
        let key = event.getIntegerValueField(.keyboardEventKeycode)
        let direction: Int
        switch key {
        case 144, 113: direction = 1   // dedicated brightness up, F15
        case 145, 107: direction = -1  // dedicated brightness down, F14
        default: return nil
        }
        guard isDown else { return .release(key: key) }
        let flags = event.flags
        // Leave custom Command/Control shortcuts on F14/F15 to other apps.
        guard flags.isDisjoint(with: [.maskCommand, .maskControl]) else { return nil }
        return .press(key: key, direction: direction, fine: isFine(flags))
    }

    private static func decodeMediaKey(_ event: CGEvent) -> KeyEvent? {
        guard let subtypeField, let data1Field,
              event.getIntegerValueField(subtypeField) == mediaKeySubtype else {
            return nil
        }
        let data1 = event.getIntegerValueField(data1Field)
        let code = (data1 >> 16) & 0xFFFF
        let direction: Int
        switch code {
        case 2: direction = 1   // NX_KEYTYPE_BRIGHTNESS_UP
        case 3: direction = -1  // NX_KEYTYPE_BRIGHTNESS_DOWN
        default: return nil
        }
        let key = mediaKeyOffset + code
        switch (data1 >> 8) & 0xFF {
        case 0x0A: return .press(key: key, direction: direction, fine: isFine(event.flags))
        case 0x0B: return .release(key: key)
        default: return nil
        }
    }

    private static func isFine(_ flags: CGEventFlags) -> Bool {
        flags.contains([.maskAlternate, .maskShift])
    }
}
