import Carbon.HIToolbox
import CoreGraphics
import Foundation

enum KeyAction: String, Codable, Sendable { case down, up, flags }

struct ScrollFrame: Equatable, Codable, Sendable {
    // Point, line, 16.16 fixed point, acceleration, direction, momentum and
    // phase must all survive. Pure vertical wheel lines lose Safari navigation.
    // Order matters. Assigning a line delta (11/12) also rewrites its point
    // and fixed-point deltas. Optional phase 173 includes 123's low bits.
    static let integers: [UInt32] = [11, 12, 13, 88, 96, 97, 98, 99, 100, 123, 137, 173]
    static let doubles: Set<UInt32> = [93, 94, 95, 175, 176, 177, 178]
    var fields: [UInt32: Double]
    var zoom = false

    mutating func reverseMouseScroll(vertical: Bool, horizontal: Bool) {
        // Skip precise scrolling, gesture phases, scroll counts and momentum.
        let gestureFields: [UInt32] = [88, 99, 100, 123, 173]
        guard !zoom, gestureFields.allSatisfy({ fields[$0, default: 0] == 0 }) else { return }
        // Keep line, fixed-point, point, accelerated and raw deltas in sync without filling in missing fields.
        if vertical {
            for key in [11, 93, 96, 176, 178] as [UInt32] { fields[key]?.negate() }
        }
        if horizontal {
            for key in [12, 94, 97, 175, 177] as [UInt32] { fields[key]?.negate() }
        }
    }

    var valid: Bool {
        fields.allSatisfy { key, value in
            guard value.isFinite else { return false }
            if Self.integers.contains(key) { return value.rounded() == value && abs(value) <= 4_294_967_295 }
            return Self.doubles.contains(key) && abs(value) <= 1_000_000
        }
    }
    var tracking: Bool {
        let phase = Int(fields[99] ?? 0)
        return phase & 3 != 0 || fields[123] == 1 || fields[123] == 2
    }
    var cancelled: Self {
        .init(fields: (fields[123] ?? 0) == 0 ? [88: 1, 99: 8] : [88: 1, 123: 3], zoom: zoom)
    }
}

struct InputFrame: Codable, Equatable, Sendable {
    enum Action: Codable, Equatable, Sendable {
        case move(delta: CGPoint, drag: UInt8?, pressure: Double)
        case button(index: UInt8, down: Bool, count: Int, pressure: Double)
        case key(code: UInt16, action: KeyAction, keyboard: UInt16, repeated: Bool)
        case media(code: UInt16, down: Bool, repeated: Bool)
        case wheel(ScrollFrame)
        case gesture(GestureFrame)
    }
    let action: Action
    let flags: UInt64
    init(_ action: Action, flags: UInt64 = 0) { self.action = action; self.flags = flags }

    private static let lockModifiers: CGEventFlags = [.maskControl, .maskCommand]
    func isLockPress(repeated: Bool) -> Bool {
        guard case .key(UInt16(kVK_ANSI_Q), .down, _, repeated) = action else { return false }
        let modifiers: CGEventFlags = [.maskControl, .maskCommand, .maskShift, .maskAlternate, .maskSecondaryFn]
        return CGEventFlags(rawValue: flags).intersection(modifiers) == Self.lockModifiers
    }

    static func lockShortcut(_ action: KeyAction) -> Self {
        .init(.key(code: UInt16(kVK_ANSI_Q), action: action, keyboard: 0, repeated: false), flags: lockModifiers.rawValue)
    }

    private static let mediaCodes: Set<UInt16> = [0, 1, 2, 3, 4, 5, 7, 10, 11, 12, 13, 14, 15,
                                                  16, 17, 18, 19, 20, 21, 22, 23, 25]
    static let supported: Set<UInt32> = [1, 2, 3, 4, 5, 6, 7, 10, 11, 12, 14, 22, 25, 26, 27, 28, 29, 30, 31]
    var valid: Bool {
        guard flags <= UInt64(UInt32.max) else { return false }
        switch action {
        case .move(let delta, let drag, let pressure):
            return abs(delta.x) <= 32_768 && abs(delta.y) <= 32_768 && (drag ?? 0) < 32 && (0...1).contains(pressure)
        case .button(let index, _, let count, let pressure):
            return index < 32 && (0...255).contains(count) && (0...1).contains(pressure)
        case .key(let code, let action, _, let repeated):
            return code <= 255 && (action != .flags || (54...63).contains(code)) && (!repeated || action == .down)
        case .media(let code, _, _): return Self.mediaCodes.contains(code)
        case .wheel(let f): return f.valid
        case .gesture(let g): return g.valid
        }
    }
    var isIntentional: Bool {
        switch action {
        case .move(let delta, _, _): return abs(delta.x) + abs(delta.y) >= 1
        case .key(_, let action, _, _): return action != .up
        case .media(_, let down, _), .button(_, let down, _, _): return down
        case .gesture(let frame): return frame.kind != .contacts && !frame.isTerminal
        case .wheel(let wheel): return (wheel.fields[123] ?? 0) == 0
        }
    }

    /// Ignore the macOS power key, unrelated system events and unrecognized
    /// types. No text extraction, character mapping or keyboard layout logging.
    static func capture(_ event: CGEvent, type: CGEventType? = nil) -> Self? {
        let kind = type?.rawValue ?? UInt32(truncatingIfNeeded: event.integer(55))
        let action: Action
        let flags = event.flags.rawValue & 0xffff_ffff
        switch kind {
        case 1...7, 25...27:
            let index: UInt8
            switch kind {
            case 1, 2, 5, 6: index = 0
            case 3, 4, 7: index = 1
            default: index = UInt8(clamping: event.integer(3))
            }
            let pressure = min(1, max(0, event.number(2)))
            if [5, 6, 7, 27].contains(kind) {
                action = .move(delta: .init(x: event.number(4), y: event.number(5)),
                               drag: kind == 5 ? nil : index, pressure: pressure)
            } else {
                action = .button(index: index, down: [1, 3, 25].contains(kind),
                                 count: min(255, max(0, Int(event.integer(1)))), pressure: pressure)
            }
        case 10, 11, 12:
            let actionType: KeyAction = kind == 10 ? .down : (kind == 11 ? .up : .flags)
            action = .key(code: UInt16(clamping: event.integer(9)), action: actionType,
                          keyboard: UInt16(clamping: event.integer(10)), repeated: kind == 10 && event.integer(8) != 0)
        case 14:
            guard event.integer(83) == 8 else { return nil }
            let packed = UInt32(truncatingIfNeeded: event.integer(149))
            let state = packed & 0xff00
            guard state == 0x0a00 || state == 0x0b00 else { return nil }
            action = .media(code: UInt16(packed >> 16), down: state == 0x0a00, repeated: packed & 1 != 0)
        case 22, 28:
            // A Quartz system zoom uses the scroll payload, but converts
            // 16.16 fields to Double only when read as a scroll event.
            let wheel = kind == 28 ? event.copy() : event
            guard let wheel else { return nil }
            if kind == 28 { wheel.setInteger(55, 22) }
            var fields: [UInt32: Double] = [:]
            for key in ScrollFrame.integers {
                let value = wheel.integer(key)
                if key == 173, value == wheel.integer(123) { continue }
                if value != 0 { fields[key] = Double(value) }
            }
            for key in ScrollFrame.doubles {
                let value = wheel.number(key)
                if value != 0 { fields[key] = value }
            }
            action = .wheel(.init(fields: fields, zoom: kind == 28))
        case 29...31:
            guard let gesture = GestureAdapter.capture(event) else { return nil }
            action = .gesture(gesture)
        default: return nil
        }
        let input = Self(action, flags: flags)
        return input.valid ? input : nil
    }
}

/// Volatile, per-session state. A teardown emits only releases/cancellations.
/// A repeated key-down never creates a second obligation to release the key.
struct InputLedger {
    private var buttons: Set<UInt8> = []
    private var keys: [UInt16: UInt16] = [:]
    private var modifiers: [UInt16: UInt16] = [:]
    private var media: Set<UInt16> = []
    private var gestures: [GestureKind: GestureFrame] = [:]
    private var wheel: ScrollFrame?
    private var gestureTime: TimeInterval?
    private static let modifierMasks: [UInt16: (UInt64, UInt64, UInt64)] = [
        54: (0x10, 0x18, 0x100000), 55: (8, 0x18, 0x100000),
        56: (2, 6, 0x20000), 60: (4, 6, 0x20000),
        58: (0x20, 0x60, 0x80000), 61: (0x40, 0x60, 0x80000),
        59: (1, 0x2001, 0x40000), 62: (0x2000, 0x2001, 0x40000),
        63: (0x800000, 0x800000, 0x800000)
    ]
    var neutral: Bool {
        buttons.isEmpty && keys.isEmpty && media.isEmpty && modifiers.isEmpty && !hasGesture
    }
    var dragging: Bool { !buttons.isEmpty }
    var primaryOnly: Bool {
        buttons == [0] && keys.isEmpty && modifiers.isEmpty && media.isEmpty &&
        wheel == nil && gestures.keys.allSatisfy { $0 == .contacts }
    }
    mutating func endFileDrag() {
        buttons.remove(0)
        gestures[.contacts] = nil
    }
    var hasGesture: Bool {
        wheel != nil || gestures.contains { kind, frame in
            kind != .contacts || (frame.hid?.contactCount ?? 0) > 1
        }
    }

    mutating func apply(_ input: InputFrame, now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        switch input.action {
        case .button(let button, let down, _, _):
            if down { buttons.insert(button) } else { buttons.remove(button) }
        case .move(_, let drag, _):
            if let drag { buttons.insert(drag) }
        case .key(let code, let action, let keyboard, _):
            switch action {
            case .down: keys[code] = keyboard
            case .up: keys[code] = nil
            case .flags:
                // Caps Lock is a toggle, not a momentary modifier. On release
                // the other side can remain down, hence the per-side NX bits.
                guard let (mine, both, common) = Self.modifierMasks[code] else { return }
                let pressed = input.flags & both == 0 ? input.flags & common != 0 : input.flags & mine != 0
                modifiers[code] = pressed ? keyboard : nil
            }
        case .media(let code, let down, _):
            if down { media.insert(code) } else { media.remove(code) }
        case .gesture(let gesture):
            if gesture.subtype == 62 {
                gestures[.series] = nil
            } else if gesture.isTerminal {
                gestures[gesture.kind] = nil
            } else if gesture.kind == .contacts {
                gestures[.contacts] = (gesture.hid?.contactCount ?? 0) > 0 ? gesture : nil
            } else if gesture.isTracking {
                gestures[gesture.kind] = gesture
            }
            if gesture.kind != .contacts || gesture.hid != nil { gestureTime = now }
        case .wheel(let scroll):
            wheel = scroll.tracking ? scroll : nil
            gestureTime = now
        }
    }

    /// A missing end notification must not permanently lock an otherwise
    /// idle desk. Never time out physical held keys or buttons this way.
    mutating func expireGestures(now: TimeInterval) -> [InputFrame] {
        guard let gestureTime, now - gestureTime > 5 else { return [] }
        return cancelGestures()
    }
    private mutating func cancelGestures() -> [InputFrame] {
        var result = gestures.values.map { InputFrame(.gesture($0.cancelled())) }
        if let wheel { result.append(.init(.wheel(wheel.cancelled))) }
        wheel = nil
        gestures = [:]
        gestureTime = nil
        return result
    }
    mutating func releaseAll() -> [InputFrame] {
        var frames = cancelGestures()
        for button in buttons.sorted() {
            frames.append(.init(.button(index: button, down: false, count: 1, pressure: 0)))
        }
        for (key, keyboard) in keys.sorted(by: { $0.key < $1.key }) {
            frames.append(.init(.key(code: key, action: .up, keyboard: keyboard, repeated: false)))
        }
        for code in media.sorted() { frames.append(.init(.media(code: code, down: false, repeated: false), flags: 0xb00)) }
        for (key, keyboard) in modifiers.sorted(by: { $0.key < $1.key }) {
            frames.append(.init(.key(code: key, action: .flags, keyboard: keyboard, repeated: false)))
        }
        self = Self()
        return frames
    }
}
