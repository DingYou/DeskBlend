import AppKit
import CoreAudio
import Carbon.HIToolbox
import IOKit.hid
import IOKit.hidsystem

/// Source IDs stay on the Mac that owns them. Each receiver chooses among its
/// own enabled keyboard layouts and input modes.
struct KeyboardSource: Equatable {
    let id: String
    let ascii: Bool?

    init(id: String, ascii: Bool, languages: [String]) {
        self.id = id
        // Other non-Latin layouts must never be chosen as Chinese.
        let chinese = languages.contains {
            let code = $0.prefix { $0 != "-" && $0 != "_" }
            return code == "zh" || code == "yue" || code == "cmn"
        }
        self.ascii = ascii ? true : (chinese ? false : nil)
    }

    static func match(ascii: Bool, in enabled: [Self], preferred: Self?) -> Self? {
        if let preferred, preferred.ascii == ascii, enabled.contains(preferred) { return preferred }
        return enabled.first { $0.ascii == ascii }
    }
}

@MainActor
extension KeyboardSource {
    private init?(_ source: TISInputSource) {
        guard let name = TISGetInputSourceProperty(source, kTISPropertyInputSourceID),
              let capable = TISGetInputSourceProperty(source, kTISPropertyInputSourceIsASCIICapable) else { return nil }
        let ascii = CFBooleanGetValue(Unmanaged<CFBoolean>.fromOpaque(capable).takeUnretainedValue())
        var languages: [String] = []
        if !ascii, let list = TISGetInputSourceProperty(source, kTISPropertyInputSourceLanguages) {
            languages = Unmanaged<CFArray>.fromOpaque(list).takeUnretainedValue() as? [String] ?? []
        }
        self.init(id: Unmanaged<CFString>.fromOpaque(name).takeUnretainedValue() as String,
                  ascii: ascii, languages: languages)
    }

    static var current: Self? {
        guard let source = TISCopyCurrentKeyboardInputSource()?.takeRetainedValue() else { return nil }
        return Self(source)
    }

    static var enabled: [TISInputSource] {
        let filter = [kTISPropertyInputSourceCategory!: kTISCategoryKeyboardInputSource!,
                      kTISPropertyInputSourceIsSelectCapable!: kCFBooleanTrue!] as CFDictionary
        return TISCreateInputSourceList(filter, false)?.takeRetainedValue() as? [TISInputSource] ?? []
    }

    func select(from sources: [TISInputSource]) -> Bool {
        guard let target = sources.first(where: { Self($0) == self }) else { return false }
        return TISSelectInputSource(target) == noErr
    }

    static func select(ascii: Bool, preferred: Self?) -> Self? {
        guard let source = current else { return nil }
        if source.ascii == ascii { return source }
        let sources = enabled
        guard let target = match(ascii: ascii, in: sources.compactMap(Self.init), preferred: preferred),
              target.select(from: sources) else { return nil }
        return target
    }
}

struct CapsLockPress {
    enum Result { case tap, hold }
    private var began: TimeInterval?

    mutating func key(down: Bool, now: TimeInterval) -> Result? {
        if down {
            if began == nil { began = now }
            return nil
        }
        guard let start = began else { return nil }
        began = nil
        return now - start < 0.5 ? .tap : .hold
    }
}

/// Only observe this physical key while driving the other desktop. A session
/// tap alone can miss it, or deliver several representations of one press.
@MainActor
final class CapsLockMonitor: KeyboardDevice {
    var permitted: () -> Bool = { false }
    var perform: (CapsLockPress.Result) -> Void = { _ in }
    var warning: (String) -> Void = { _ in }
    private var manager: IOHIDManager?
    private var keyboardConnection: io_connect_t = 0
    private var press = CapsLockPress()
    private var preferred: [Bool: KeyboardSource] = [:]

    func start() {
        guard manager == nil else { return }
        let hid = IOHIDManagerCreate(kCFAllocatorDefault, 0)
        IOHIDManagerSetDeviceMatching(hid, [kIOHIDDeviceUsagePageKey: kHIDPage_GenericDesktop,
                                          kIOHIDDeviceUsageKey: kHIDUsage_GD_Keyboard] as CFDictionary)
        IOHIDManagerSetInputValueMatching(hid, [kIOHIDElementUsagePageKey: kHIDPage_KeyboardOrKeypad,
                                              kIOHIDElementUsageKey: kHIDUsage_KeyboardCapsLock] as CFDictionary)
        IOHIDManagerRegisterInputValueCallback(hid, { context, result, _, value in
            guard let context, result == kIOReturnSuccess else { return }
            let element = IOHIDValueGetElement(value)
            guard IOHIDElementGetUsagePage(element) == kHIDPage_KeyboardOrKeypad,
                  IOHIDElementGetUsage(element) == kHIDUsage_KeyboardCapsLock else { return }
            let down = IOHIDValueGetIntegerValue(value) != 0
            let time = Double(AudioConvertHostTimeToNanos(IOHIDValueGetTimeStamp(value))) / 1_000_000_000
            let monitor = Unmanaged<CapsLockMonitor>.fromOpaque(context).takeUnretainedValue()
            MainActor.assumeIsolated { monitor.evaluate(down, now: time) }
        }, Unmanaged.passUnretained(self).toOpaque())
        manager = hid
        IOHIDManagerScheduleWithRunLoop(hid, CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue)
        guard IOHIDManagerOpen(hid, 0) == kIOReturnSuccess else {
            stop()
            warning("无法检测大写锁定键，暂时无法用它切换对端输入法。")
            return
        }
    }

    func stop() {
        press = CapsLockPress()
        if let hid = manager {
            manager = nil
            IOHIDManagerUnscheduleFromRunLoop(hid, CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue)
            IOHIDManagerClose(hid, 0)
        }
        closeKeyboardConnection()
    }

    private func evaluate(_ down: Bool, now: TimeInterval) {
        guard manager != nil, NSApp.isActive, permitted() else { press = CapsLockPress(); return }
        if let result = press.key(down: down, now: now) { perform(result) }
    }

    // Quartz can still report a previous event's AlphaShift after a change.
    // Read the actual latch through the same IOHID interface used to set it.
    private func closeKeyboardConnection() {
        guard keyboardConnection != 0 else { return }
        IOServiceClose(keyboardConnection)
        keyboardConnection = 0
    }

    private func openKeyboardConnection() -> io_connect_t? {
        if keyboardConnection != 0 { return keyboardConnection }
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOHIDSystem"))
        guard service != IO_OBJECT_NULL else { return nil }
        defer { IOObjectRelease(service) }
        guard IOServiceOpen(service, mach_task_self_, UInt32(kIOHIDParamConnectType), &keyboardConnection) == KERN_SUCCESS
        else { return nil }
        return keyboardConnection
    }

    private func withKeyboardLock(_ body: (io_connect_t, Bool) -> Bool) -> Bool? {
        guard let connection = openKeyboardConnection() else { return nil }
        var locked = false
        guard IOHIDGetModifierLockState(connection, Int32(kIOHIDCapsLockState), &locked) == kIOReturnSuccess
        else {
            closeKeyboardConnection()
            return nil
        }
        return body(connection, locked)
    }

    func readKeyboard() -> KeyboardState? {
        guard let source = KeyboardSource.current,
              let locked = withKeyboardLock({ _, locked in locked }) else { return nil }
        if let ascii = source.ascii { preferred[ascii] = source }
        return KeyboardState(ascii: source.ascii, capsLock: locked)
    }

    func applyKeyboard(_ desired: KeyboardState) -> KeyboardState? {
        guard var actual = readKeyboard() else {
            warning("无法读取本机输入法或大写锁定状态。")
            return nil
        }
        if actual.capsLock != desired.capsLock {
            let changed = withKeyboardLock { connection, current in
                current == desired.capsLock ||
                    IOHIDSetModifierLockState(connection, Int32(kIOHIDCapsLockState), desired.capsLock) == kIOReturnSuccess
            }
            if changed == true { actual.capsLock = desired.capsLock }
            else { warning("未能同步本机大写锁定状态。") }
        }
        if let ascii = desired.ascii, actual.ascii != ascii {
            if let selected = KeyboardSource.select(ascii: ascii, preferred: preferred[ascii]) {
                preferred[ascii] = selected
                actual.ascii = selected.ascii
            } else {
                warning("未能同步输入法，请确认本机已添加 ABC 和中文输入法。")
            }
        }
        return actual
    }
}
