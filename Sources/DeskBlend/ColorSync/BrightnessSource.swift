import CoreGraphics
import Darwin
import Foundation

/// Filter once, before either Mac converts nits to a display-specific level.
/// Never let an unconfirmed value slip through a periodic refresh.
struct BrightnessSampling {
    var nextRead: TimeInterval = 0
    private var fastUntil: TimeInterval = 0
    private var keyUntil: TimeInterval = 0
    private var pending: (nits: Int, since: TimeInterval)?

    mutating func keyPressed(repeated: Bool, now: TimeInterval) {
        keyUntil = now + 0.8
        fastUntil = keyUntil
        if !repeated { nextRead = 0 }
    }

    mutating func filter(_ sample: Int?, current: Int?, now: TimeInterval) -> Int? {
        // Noise around a rounding boundary must not extend the fast window.
        if let value = sample, let current, value != current,
           abs(value - current) <= 2, now >= keyUntil {
            if pending?.nits != value { pending = (value, now) }
            if let pending, now < pending.since + 0.6 {
                nextRead = now + 0.2
                return current
            }
        }
        pending = nil
        if sample != current { fastUntil = now + 0.8 }
        nextRead = now + (now < fastUntil ? 0.1 : 1)
        return sample
    }
}

/// CoreBrightness reports the SDR panel level after automatic brightness
/// adjustments. DisplayNitsKey and the slider position can both diverge from it.
actor BrightnessSource {
    private typealias CopyValue = @convention(c) (AnyObject, Selector, NSString, UInt64) -> Unmanaged<AnyObject>?

    private final class Reader {
        private let client: NSObject
        private let getter = NSSelectorFromString("copyPropertyForKey:andDisplay:")
        private let copyValue: CopyValue

        init?() {
            guard dlopen("/System/Library/PrivateFrameworks/CoreBrightness.framework/CoreBrightness",
                         RTLD_LAZY | RTLD_LOCAL) != nil,
                  let type = NSClassFromString("BrightnessSystemClient") as? NSObject.Type else { return nil }
            client = type.init()
            guard client.responds(to: getter), let method = client.method(for: getter) else { return nil }
            copyValue = unsafeBitCast(method, to: CopyValue.self)
        }

        func nits(_ panel: CGDirectDisplayID) -> Double? {
            func get(_ key: NSString) -> AnyObject? {
                copyValue(client, getter, key, UInt64(panel))?.takeRetainedValue()
            }
            guard let info = get("CBDisplayInfo") as? [String: Any],
                  (info["CBDisplayInfoDisplayID"] as? NSNumber)?.uint32Value == panel,
                  (info["builtIn"] as? NSNumber)?.boolValue == true,
                  let value = get("NitsPhysical") as? NSNumber, CFGetTypeID(value) != CFBooleanGetTypeID()
            else { return nil }
            return value.doubleValue
        }
    }

    private lazy var reader = Reader()
    private let sample: (@Sendable () -> Double?)?
    init(sample: (@Sendable () -> Double?)? = nil) { self.sample = sample }

    func read() -> Double? {
        if let sample { return sample() }
        guard !AmbientSampler.clamshell() else { return nil }
        var ids = [CGDirectDisplayID](repeating: 0, count: 16)
        var count: UInt32 = 0
        guard CGGetActiveDisplayList(UInt32(ids.count), &ids, &count) == .success,
              let panel = ids.prefix(Int(count)).first(where: { CGDisplayIsBuiltin($0) != 0 }),
              CGDisplayIsAsleep(panel) == 0 else { return nil }
        return reader?.nits(panel)
    }

    static func nits(_ value: Double?) -> Int? {
        guard let value, value.isFinite, (0...Double(BrightnessMessage.maximumNits)).contains(value) else { return nil }
        return Int(value.rounded())
    }
}
