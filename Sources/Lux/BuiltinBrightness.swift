import CoreFoundation
import CoreGraphics
import Foundation

/// Safe dynamic bindings to macOS private DisplayServices & CoreDisplay APIs.
enum PrivateDisplayBridge {
    private typealias DSGetBrightnessFn = @convention(c) (CGDirectDisplayID, UnsafeMutablePointer<Float>) -> Int32
    private typealias DSSetBrightnessFn = @convention(c) (CGDirectDisplayID, Float) -> Int32
    private typealias DSHasALCFn = @convention(c) (CGDirectDisplayID) -> Bool
    private typealias DSGetALCFn = @convention(c) (CGDirectDisplayID, UnsafeMutablePointer<Bool>) -> Int32
    private typealias DSBrightnessCallback = @convention(c) (
        UnsafeMutableRawPointer?,
        UnsafeMutableRawPointer?,
        UnsafeMutableRawPointer?
    ) -> Void
    private typealias DSRegisterBrightnessFn = @convention(c) (
        CGDirectDisplayID,
        UnsafeMutableRawPointer?,
        DSBrightnessCallback
    ) -> Int32
    private typealias DSUnregisterBrightnessFn = @convention(c) (
        CGDirectDisplayID,
        UnsafeMutableRawPointer?
    ) -> Int32
    private typealias CDInfoDictFn = @convention(c) (CGDirectDisplayID) -> Unmanaged<CFDictionary>?

    nonisolated(unsafe) private static let displayServicesHandle: UnsafeMutableRawPointer? = dlopen(
        "/System/Library/PrivateFrameworks/DisplayServices.framework/DisplayServices",
        RTLD_LAZY
    )

    private static func loadDisplayServicesSymbol<T>(_ name: String, as type: T.Type) -> T? {
        guard let handle = displayServicesHandle,
              let sym = dlsym(handle, name) else {
            return nil
        }
        return unsafeBitCast(sym, to: type)
    }

    private static let dsGet: DSGetBrightnessFn? = loadDisplayServicesSymbol("DisplayServicesGetBrightness", as: DSGetBrightnessFn.self)
    private static let dsSet: DSSetBrightnessFn? = loadDisplayServicesSymbol("DisplayServicesSetBrightness", as: DSSetBrightnessFn.self)
    private static let dsHasALC: DSHasALCFn? = loadDisplayServicesSymbol("DisplayServicesHasAmbientLightCompensation", as: DSHasALCFn.self)
    private static let dsGetALC: DSGetALCFn? = loadDisplayServicesSymbol("DisplayServicesAmbientLightCompensationEnabled", as: DSGetALCFn.self)
    private static let dsRegisterBrightness: DSRegisterBrightnessFn? = loadDisplayServicesSymbol(
        "DisplayServicesRegisterForBrightnessChangeNotifications",
        as: DSRegisterBrightnessFn.self
    )
    private static let dsUnregisterBrightness: DSUnregisterBrightnessFn? = loadDisplayServicesSymbol(
        "DisplayServicesUnregisterForBrightnessChangeNotifications",
        as: DSUnregisterBrightnessFn.self
    )

    private static let cdInfo: CDInfoDictFn? = {
        guard let handle = dlopen("/System/Library/Frameworks/CoreDisplay.framework/CoreDisplay", RTLD_LAZY),
              let sym = dlsym(handle, "CoreDisplay_DisplayCreateInfoDictionary") else {
            return nil
        }
        return unsafeBitCast(sym, to: CDInfoDictFn.self)
    }()

    private static let callbackRegistry = BrightnessCallbackRegistry()

    struct BrightnessObserverToken: Sendable {
        let displayID: CGDirectDisplayID
        let id: UInt
    }

    struct DisplayInfo: Sendable {
        let location: String?
        let productName: String?
    }

    /// Fetches the CoreDisplay info dictionary once and extracts the fields Lux needs.
    static func displayInfo(for displayID: CGDirectDisplayID) -> DisplayInfo {
        guard let dict = cdInfo?(displayID)?.takeRetainedValue() as? [String: Any] else {
            return DisplayInfo(location: nil, productName: nil)
        }
        let location = dict["IODisplayLocation"] as? String
        let names = dict["DisplayProductName"] as? [String: String]
        let productName = names?["en_US"] ?? names?.values.first
        return DisplayInfo(location: location, productName: productName)
    }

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

    static func hasBuiltinAutoBrightness(for displayID: CGDirectDisplayID) -> Bool {
        dsHasALC?(displayID) ?? false
    }

    static func isBuiltinAutoBrightnessEnabled(for displayID: CGDirectDisplayID) -> Bool? {
        guard let dsGetALC else { return nil }
        var enabled = false
        let status = dsGetALC(displayID, &enabled)
        return status == 0 ? enabled : nil
    }

    /// Registers a zero-polling DisplayServices brightness change observer for a built-in display.
    /// Uses an opaque integer token backed by a lock-protected registry so late callbacks can never dangle.
    static func registerBuiltinBrightnessObserver(
        for displayID: CGDirectDisplayID,
        handler: @escaping @Sendable () -> Void
    ) -> BrightnessObserverToken? {
        guard let dsRegisterBrightness else { return nil }
        let id = callbackRegistry.insert(handler)
        guard let observerPtr = UnsafeMutableRawPointer(bitPattern: id) else {
            callbackRegistry.remove(id)
            return nil
        }

        let status = dsRegisterBrightness(displayID, observerPtr, displayServicesBrightnessCallback)
        guard status == 0 else {
            callbackRegistry.remove(id)
            return nil
        }
        return BrightnessObserverToken(displayID: displayID, id: id)
    }

    static func unregisterBuiltinBrightnessObserver(_ token: BrightnessObserverToken) {
        callbackRegistry.remove(token.id)
        if let dsUnregisterBrightness,
           let observerPtr = UnsafeMutableRawPointer(bitPattern: token.id) {
            _ = dsUnregisterBrightness(token.displayID, observerPtr)
        }
    }

    fileprivate static func dispatchBrightnessCallback(observer: UnsafeMutableRawPointer?) {
        guard let observer else { return }
        let id = UInt(bitPattern: observer)
        callbackRegistry.handler(for: id)?()
    }

    static func ioDisplayLocation(for displayID: CGDirectDisplayID) -> String? {
        displayInfo(for: displayID).location
    }

    static func productName(for displayID: CGDirectDisplayID) -> String? {
        displayInfo(for: displayID).productName
    }
}

private final class BrightnessCallbackRegistry: @unchecked Sendable {
    private let lock = NSLock()
    private var nextID: UInt = 1
    private var handlers: [UInt: @Sendable () -> Void] = [:]

    func insert(_ handler: @escaping @Sendable () -> Void) -> UInt {
        lock.lock()
        defer { lock.unlock() }
        let id = nextID
        nextID &+= 1
        if nextID == 0 { nextID = 1 }
        handlers[id] = handler
        return id
    }

    func remove(_ id: UInt) {
        lock.lock()
        handlers.removeValue(forKey: id)
        lock.unlock()
    }

    func handler(for id: UInt) -> (@Sendable () -> Void)? {
        lock.lock()
        defer { lock.unlock() }
        return handlers[id]
    }
}

private func displayServicesBrightnessCallback(
    _ reserved: UnsafeMutableRawPointer?,
    _ observer: UnsafeMutableRawPointer?,
    _ info: UnsafeMutableRawPointer?
) {
    PrivateDisplayBridge.dispatchBrightnessCallback(observer: observer)
}
