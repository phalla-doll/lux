import CoreGraphics
import Foundation
import ObjectiveC

/// Safe, dynamic Objective-C runtime bridge to macOS's private `CGVirtualDisplay` API.
/// Fails gracefully (returns `isAvailable == false`) if Apple removes or renames any private class/selector.
public enum VirtualDisplayBridge {
    private static let descriptorClass: AnyClass? = NSClassFromString("CGVirtualDisplayDescriptor")
    private static let modeClass: AnyClass? = NSClassFromString("CGVirtualDisplayMode")
    private static let settingsClass: AnyClass? = NSClassFromString("CGVirtualDisplaySettings")
    private static let displayClass: AnyClass? = NSClassFromString("CGVirtualDisplay")

    private static let selAlloc = NSSelectorFromString("alloc")
    private static let selInit = NSSelectorFromString("init")
    private static let selSetName = NSSelectorFromString("setName:")
    private static let selSetMaxPixelsWide = NSSelectorFromString("setMaxPixelsWide:")
    private static let selSetMaxPixelsHigh = NSSelectorFromString("setMaxPixelsHigh:")
    private static let selSetSizeInMillimeters = NSSelectorFromString("setSizeInMillimeters:")
    private static let selSetVendorID = NSSelectorFromString("setVendorID:")
    private static let selSetProductID = NSSelectorFromString("setProductID:")
    private static let selSetSerialNum = NSSelectorFromString("setSerialNum:")
    private static let selSetRedPrimary = NSSelectorFromString("setRedPrimary:")
    private static let selSetGreenPrimary = NSSelectorFromString("setGreenPrimary:")
    private static let selSetBluePrimary = NSSelectorFromString("setBluePrimary:")
    private static let selSetWhitePoint = NSSelectorFromString("setWhitePoint:")
    private static let selSetQueue = NSSelectorFromString("setQueue:")
    private static let selSetTerminationHandler = NSSelectorFromString("setTerminationHandler:")

    private static let selInitMode = NSSelectorFromString("initWithWidth:height:refreshRate:")
    private static let selSetHiDPI = NSSelectorFromString("setHiDPI:")
    private static let selSetModes = NSSelectorFromString("setModes:")

    private static let selInitWithDescriptor = NSSelectorFromString("initWithDescriptor:")
    private static let selApplySettings = NSSelectorFromString("applySettings:")
    private static let selDisplayID = NSSelectorFromString("displayID")

    private typealias AllocFn = @convention(c) (AnyClass, Selector) -> UnsafeMutableRawPointer?
    private typealias InitFn = @convention(c) (UnsafeMutableRawPointer, Selector) -> UnsafeMutableRawPointer?
    private typealias InitWithObjectFn = @convention(c) (UnsafeMutableRawPointer, Selector, AnyObject) -> UnsafeMutableRawPointer?
    private typealias InitModeFn = @convention(c) (UnsafeMutableRawPointer, Selector, UInt32, UInt32, Double) -> UnsafeMutableRawPointer?
    private typealias SetObjectFn = @convention(c) (AnyObject, Selector, AnyObject) -> Void
    private typealias SetUInt32Fn = @convention(c) (AnyObject, Selector, UInt32) -> Void
    private typealias SetCGSizeFn = @convention(c) (AnyObject, Selector, CGSize) -> Void
    private typealias SetCGPointFn = @convention(c) (AnyObject, Selector, CGPoint) -> Void
    private typealias SetBlockFn = @convention(c) (AnyObject, Selector, AnyObject) -> Void
    private typealias ApplySettingsFn = @convention(c) (AnyObject, Selector, AnyObject) -> Bool
    private typealias GetUInt32Fn = @convention(c) (AnyObject, Selector) -> UInt32

    /// Synthetic vendor ID of Lux virtual displays ('LX').
    public static let vendorID: UInt32 = 0x4C58

    /// Identifies a Lux virtual display without the helper. A real monitor cannot match, because
    /// its EDID model number has only 16 bits.
    public static func isLuxVirtualDisplay(_ displayID: CGDirectDisplayID) -> Bool {
        isLuxVirtualDisplay(
            vendor: CGDisplayVendorNumber(displayID),
            model: CGDisplayModelNumber(displayID)
        )
    }

    public static func isLuxVirtualDisplay(vendor: UInt32, model: UInt32) -> Bool {
        vendor == vendorID && model > 0xFFFF
    }

    /// Returns `true` only when every private `CGVirtualDisplay*` class and required selector is present.
    public static let isAvailable: Bool = {
        guard let descCls = descriptorClass,
              let modeCls = modeClass,
              let settingsCls = settingsClass,
              let dispCls = displayClass else {
            return false
        }

        let descSelectors = [
            selInit, selSetName, selSetMaxPixelsWide, selSetMaxPixelsHigh,
            selSetSizeInMillimeters, selSetVendorID, selSetProductID, selSetSerialNum,
            selSetRedPrimary, selSetGreenPrimary, selSetBluePrimary, selSetWhitePoint,
            selSetQueue, selSetTerminationHandler
        ]
        for sel in descSelectors where class_getInstanceMethod(descCls, sel) == nil {
            return false
        }

        guard class_getInstanceMethod(modeCls, selInitMode) != nil,
              class_getInstanceMethod(settingsCls, selInit) != nil,
              class_getInstanceMethod(settingsCls, selSetHiDPI) != nil,
              class_getInstanceMethod(settingsCls, selSetModes) != nil,
              class_getInstanceMethod(dispCls, selInitWithDescriptor) != nil,
              class_getInstanceMethod(dispCls, selApplySettings) != nil,
              class_getInstanceMethod(dispCls, selDisplayID) != nil else {
            return false
        }
        return true
    }()

    /// Mode passed to `CGVirtualDisplayMode`. `width`/`height` are the logical point
    /// dimensions; with `hiDPI` enabled macOS also synthesizes the 2x backing mode up to
    /// the descriptor's `maxPixelsWide`/`maxPixelsHigh` limits.
    public struct ModeSpec: Equatable, Sendable {
        public let width: UInt32
        public let height: UInt32
        public let refreshRate: Double

        public init(width: UInt32, height: UInt32, refreshRate: Double) {
            self.width = width
            self.height = height
            self.refreshRate = refreshRate
        }
    }

    /// Owns an active `CGVirtualDisplay` instance. Dropping or calling `invalidate()` tears it down.
    @MainActor
    public final class Handle {
        private var displayObject: AnyObject?
        public let displayID: CGDirectDisplayID

        fileprivate init(displayObject: AnyObject, displayID: CGDirectDisplayID) {
            self.displayObject = displayObject
            self.displayID = displayID
        }

        public func invalidate() {
            displayObject = nil
        }
    }

    /// Creates and configures a HiDPI `CGVirtualDisplay` with the given backing pixel limits and modes.
    @MainActor
    public static func createDisplay(
        name: String,
        maxPixelsWide: UInt32,
        maxPixelsHigh: UInt32,
        sizeInMillimeters: CGSize,
        serialNum: UInt32,
        productID: UInt32,
        modes: [ModeSpec],
        onTermination: @escaping @Sendable () -> Void
    ) -> Handle? {
        guard isAvailable,
              let descCls = descriptorClass,
              let dispCls = displayClass,
              !modes.isEmpty else {
            return nil
        }

        guard let descriptor = allocInit(descCls) else { return nil }

        callSetObject(descriptor, selSetName, name as NSString)
        callSetUInt32(descriptor, selSetMaxPixelsWide, maxPixelsWide)
        callSetUInt32(descriptor, selSetMaxPixelsHigh, maxPixelsHigh)

        let safeSize = (sizeInMillimeters.width > 50 && sizeInMillimeters.height > 50)
            ? sizeInMillimeters
            : CGSize(width: 600, height: 338)
        callSetCGSize(descriptor, selSetSizeInMillimeters, safeSize)

        // Distinct non-Apple synthetic vendor/product IDs for Lux virtual displays
        callSetUInt32(descriptor, selSetVendorID, vendorID)
        callSetUInt32(descriptor, selSetProductID, productID)
        callSetUInt32(descriptor, selSetSerialNum, max(1, serialNum))

        // Standard sRGB/Rec.709 primaries
        callSetCGPoint(descriptor, selSetRedPrimary, CGPoint(x: 0.64, y: 0.33))
        callSetCGPoint(descriptor, selSetGreenPrimary, CGPoint(x: 0.30, y: 0.60))
        callSetCGPoint(descriptor, selSetBluePrimary, CGPoint(x: 0.15, y: 0.06))
        callSetCGPoint(descriptor, selSetWhitePoint, CGPoint(x: 0.3127, y: 0.3290))

        callSetObject(descriptor, selSetQueue, DispatchQueue.main)
        let terminationBlock: @convention(block) (AnyObject, AnyObject?) -> Void = { _, _ in
            onTermination()
        }
        callSetBlock(descriptor, selSetTerminationHandler, unsafeBitCast(terminationBlock, to: AnyObject.self))

        guard let displayObj = allocInitWithObject(dispCls, selector: selInitWithDescriptor, argument: descriptor) else {
            return nil
        }

        guard applySettings(to: displayObj, modes: modes, hiDPI: true) else {
            return nil
        }

        let displayID = callGetUInt32(displayObj, selDisplayID)
        guard displayID != 0, displayID != kCGNullDirectDisplay else {
            return nil
        }

        return Handle(displayObject: displayObj, displayID: displayID)
    }

    private static func applySettings(to displayObj: AnyObject, modes: [ModeSpec], hiDPI: Bool) -> Bool {
        guard let modeCls = modeClass,
              let settingsCls = settingsClass,
              let settingsObj = allocInit(settingsCls) else {
            return false
        }

        var modeObjects: [AnyObject] = []
        modeObjects.reserveCapacity(modes.count)
        for spec in modes {
            if let modeObj = allocInitMode(modeCls, width: spec.width, height: spec.height, refreshRate: spec.refreshRate) {
                modeObjects.append(modeObj)
            }
        }
        guard !modeObjects.isEmpty else { return false }

        callSetUInt32(settingsObj, selSetHiDPI, hiDPI ? 1 : 0)
        callSetObject(settingsObj, selSetModes, modeObjects as NSArray)

        guard let imp = methodIMP(for: displayObj, selector: selApplySettings) else { return false }
        let fn = unsafeBitCast(imp, to: ApplySettingsFn.self)
        return fn(displayObj, selApplySettings, settingsObj)
    }

    // MARK: - Objective-C Runtime Helpers

    private struct ImpCacheKey: Hashable {
        let classID: ObjectIdentifier
        let selector: Selector
    }

    nonisolated(unsafe) private static var impCache: [ImpCacheKey: IMP] = [:]
    private static let impCacheLock = NSLock()

    private static func cachedIMP(for cls: AnyClass, selector: Selector) -> IMP? {
        let key = ImpCacheKey(classID: ObjectIdentifier(cls), selector: selector)
        impCacheLock.lock()
        if let cached = impCache[key] {
            impCacheLock.unlock()
            return cached
        }
        impCacheLock.unlock()

        guard let method = class_getInstanceMethod(cls, selector) else { return nil }
        let imp = method_getImplementation(method)
        impCacheLock.lock()
        impCache[key] = imp
        impCacheLock.unlock()
        return imp
    }

    private static func allocRaw(_ cls: AnyClass) -> UnsafeMutableRawPointer? {
        guard let metaCls: AnyClass = object_getClass(cls),
              let imp = cachedIMP(for: metaCls, selector: selAlloc) else {
            return nil
        }
        let fn = unsafeBitCast(imp, to: AllocFn.self)
        return fn(cls, selAlloc)
    }

    private static func allocInit(_ cls: AnyClass) -> AnyObject? {
        guard let raw = allocRaw(cls),
              let imp = cachedIMP(for: cls, selector: selInit) else {
            return nil
        }
        let fn = unsafeBitCast(imp, to: InitFn.self)
        guard let initialized = fn(raw, selInit) else { return nil }
        return Unmanaged<AnyObject>.fromOpaque(initialized).takeRetainedValue()
    }

    private static func allocInitWithObject(_ cls: AnyClass, selector: Selector, argument: AnyObject) -> AnyObject? {
        guard let raw = allocRaw(cls),
              let imp = cachedIMP(for: cls, selector: selector) else {
            return nil
        }
        let fn = unsafeBitCast(imp, to: InitWithObjectFn.self)
        guard let initialized = fn(raw, selector, argument) else { return nil }
        return Unmanaged<AnyObject>.fromOpaque(initialized).takeRetainedValue()
    }

    private static func allocInitMode(_ cls: AnyClass, width: UInt32, height: UInt32, refreshRate: Double) -> AnyObject? {
        guard let raw = allocRaw(cls),
              let imp = cachedIMP(for: cls, selector: selInitMode) else {
            return nil
        }
        let fn = unsafeBitCast(imp, to: InitModeFn.self)
        guard let initialized = fn(raw, selInitMode, width, height, refreshRate) else { return nil }
        return Unmanaged<AnyObject>.fromOpaque(initialized).takeRetainedValue()
    }

    private static func methodIMP(for object: AnyObject, selector: Selector) -> IMP? {
        guard let cls: AnyClass = object_getClass(object) else { return nil }
        return cachedIMP(for: cls, selector: selector)
    }

    private static func callSetObject(_ object: AnyObject, _ selector: Selector, _ value: AnyObject) {
        guard let imp = methodIMP(for: object, selector: selector) else { return }
        unsafeBitCast(imp, to: SetObjectFn.self)(object, selector, value)
    }

    private static func callSetUInt32(_ object: AnyObject, _ selector: Selector, _ value: UInt32) {
        guard let imp = methodIMP(for: object, selector: selector) else { return }
        unsafeBitCast(imp, to: SetUInt32Fn.self)(object, selector, value)
    }

    private static func callSetCGSize(_ object: AnyObject, _ selector: Selector, _ value: CGSize) {
        guard let imp = methodIMP(for: object, selector: selector) else { return }
        unsafeBitCast(imp, to: SetCGSizeFn.self)(object, selector, value)
    }

    private static func callSetCGPoint(_ object: AnyObject, _ selector: Selector, _ value: CGPoint) {
        guard let imp = methodIMP(for: object, selector: selector) else { return }
        unsafeBitCast(imp, to: SetCGPointFn.self)(object, selector, value)
    }

    private static func callSetBlock(_ object: AnyObject, _ selector: Selector, _ value: AnyObject) {
        guard let imp = methodIMP(for: object, selector: selector) else { return }
        unsafeBitCast(imp, to: SetBlockFn.self)(object, selector, value)
    }

    private static func callGetUInt32(_ object: AnyObject, _ selector: Selector) -> UInt32 {
        guard let imp = methodIMP(for: object, selector: selector) else { return 0 }
        return unsafeBitCast(imp, to: GetUInt32Fn.self)(object, selector)
    }
}
