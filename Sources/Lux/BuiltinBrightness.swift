import CoreFoundation
import CoreGraphics
import Foundation

/// Safe dynamic bindings to macOS private DisplayServices & CoreDisplay APIs.
enum PrivateDisplayBridge {
    private typealias DSGetBrightnessFn = @convention(c) (CGDirectDisplayID, UnsafeMutablePointer<Float>) -> Int32
    private typealias DSSetBrightnessFn = @convention(c) (CGDirectDisplayID, Float) -> Int32
    private typealias CDInfoDictFn = @convention(c) (CGDirectDisplayID) -> Unmanaged<CFDictionary>?

    private static let dsGet: DSGetBrightnessFn? = {
        guard let handle = dlopen("/System/Library/PrivateFrameworks/DisplayServices.framework/DisplayServices", RTLD_LAZY),
              let sym = dlsym(handle, "DisplayServicesGetBrightness") else {
            return nil
        }
        return unsafeBitCast(sym, to: DSGetBrightnessFn.self)
    }()

    private static let dsSet: DSSetBrightnessFn? = {
        guard let handle = dlopen("/System/Library/PrivateFrameworks/DisplayServices.framework/DisplayServices", RTLD_LAZY),
              let sym = dlsym(handle, "DisplayServicesSetBrightness") else {
            return nil
        }
        return unsafeBitCast(sym, to: DSSetBrightnessFn.self)
    }()

    private static let cdInfo: CDInfoDictFn? = {
        guard let handle = dlopen("/System/Library/Frameworks/CoreDisplay.framework/CoreDisplay", RTLD_LAZY),
              let sym = dlsym(handle, "CoreDisplay_DisplayCreateInfoDictionary") else {
            return nil
        }
        return unsafeBitCast(sym, to: CDInfoDictFn.self)
    }()

    static func getBuiltinBrightness(for displayID: CGDirectDisplayID) -> Float? {
        guard let dsGet else { return nil }
        var value: Float = 0
        let status = dsGet(displayID, &value)
        return status == 0 ? max(0, min(1, value)) : nil
    }

    @discardableResult
    static func setBuiltinBrightness(for displayID: CGDirectDisplayID, value: Float) -> Bool {
        guard let dsSet else { return false }
        let clamped = max(0, min(1, value))
        return dsSet(displayID, clamped) == 0
    }

    static func ioDisplayLocation(for displayID: CGDirectDisplayID) -> String? {
        guard let dict = cdInfo?(displayID)?.takeRetainedValue() as? [String: Any] else {
            return nil
        }
        return dict["IODisplayLocation"] as? String
    }

    static func productName(for displayID: CGDirectDisplayID) -> String? {
        guard let dict = cdInfo?(displayID)?.takeRetainedValue() as? [String: Any],
              let names = dict["DisplayProductName"] as? [String: String] else {
            return nil
        }
        return names["en_US"] ?? names.values.first
    }
}
