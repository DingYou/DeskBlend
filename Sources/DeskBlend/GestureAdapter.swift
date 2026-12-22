import CoreGraphics
import Foundation
import GestureBridge

/// A bounded tree of the digitizer / gesture portions of an IOHIDEvent.
/// Field indices are local to a known HID type. We never forward a raw IOHID
/// serialization, device ID, event source, PID, or destination window.
struct TouchPayload: Codable, Equatable, Sendable {
    var kind: UInt32
    var phase: UInt8
    var values: [Double]
    var children: [TouchPayload] = []

    var contactCount: Int {
        if children.isEmpty { return kind == 11 && values.count > 9 && values[9] != 0 ? 1 : 0 }
        return children.reduce(0) { $0 + $1.contactCount }
    }

    // true marks integer fields, false marks continuous fields. The order is
    // the IOHIDEventFieldBase(kind) offset, not the CG event field number.
    private static let layouts: [UInt32: [Bool]] = [
        0: [], 4: [false, false, false], 5: [false, false, false],
        6: [false, false, false, true], 7: [false, false, false],
        8: [false, false, false], 9: [false, false, false],
        11: [false, false, false, true, true, true, true, true, true, true,
             false, false, false, false, false, false, false, false, false,
             false, false, false, true, true, true, true, false, true, true, true, true],
        16: [true, true, false, false, false], 18: [true, false],
        22: [], 23: [true, true, false, false, false, true],
        27: [true, true, false, false, false, true], 28: [false, false, false],
        32: [true, false, true, false], 37: []
    ]

    func valid(depth: Int = 0) -> Bool {
        guard let layout = Self.layouts[kind], depth <= 2, values.count == layout.count,
              children.count <= (depth == 0 ? 16 : 4),
              values.enumerated().allSatisfy({ i, v in
                  v.isFinite && abs(v) <= (layout[i] ? 4_294_967_295 : 1_000_000)
                      && (!layout[i] || v.rounded() == v)
              }),
              children.allSatisfy({ $0.valid(depth: depth + 1) }) else { return false }
        return true
    }

    static func read(_ ptr: UnsafeMutableRawPointer, depth: Int = 0) -> Self? {
        let kind = DBHIDKind(ptr)
        guard depth <= 2, let layout = layouts[kind] else { return nil }
        let values = layout.enumerated().map { index, integer in
            DBReadField(ptr, kind << 16 | UInt32(index), integer)
        }
        var payload = Self(kind: kind, phase: UInt8(truncatingIfNeeded: DBHIDPhase(ptr)), values: values)
        if depth < 2 {
            for i: Int32 in 0..<(depth == 0 ? 16 : 4) {
                guard let child = DBChildAt(ptr, i) else { break }
                if let part = read(child, depth: depth + 1) { payload.children.append(part) }
            }
        }
        return payload.valid(depth: depth) ? payload : nil
    }

    func materialize() -> UnsafeMutableRawPointer? {
        guard valid(), let layout = Self.layouts[kind],
              let ptr = DBCreateHID(kind, UInt16(phase)) else { return nil }
        for (i, v) in values.enumerated() where v != 0 {
            DBWriteField(ptr, kind << 16 | UInt32(i), v, layout[i])
        }
        for child in children {
            guard let raw = child.materialize() else {
                DBReleaseHID(ptr)
                return nil
            }
            DBAppendChild(ptr, raw)
            DBReleaseHID(raw)
        }
        return ptr
    }

    func cancelling() -> Self {
        var result = self
        result.phase = 8
        switch kind {
        case 9: result.values = [0, 0, 0]
        case 11:
            result.values[7] = 3
            for i in [3, 8, 9, 10, 11] { result.values[i] = 0 }
        case 32: result.values = [values[0], 0, 0, 0]
        default: break
        }
        result.children = children.map { $0.cancelling() }
        return result
    }
}

struct GestureFrame: Codable, Equatable, Sendable {
    var type: UInt32
    var subtype: UInt32
    var phase: UInt8
    var fields: [UInt32: Double] = [:]
    var hid: TouchPayload?

    var kind: GestureKind {
        if type == 31 { return .edge }
        switch subtype {
        case 5: return .rotate
        case 8: return .magnify
        case 22: return .smartZoom
        case 23:
            switch fields[123] {
            case 1: return .spaces
            case 2: return .vertical
            case 3: return .pinch
            default: return .edge
            }
        case 27: return .edge
        case 32: return .pressure
        case 16: return .navigation
        case 6, 28: return .scroll
        case 0, 11, 37: return .contacts
        default: return .series
        }
    }

    var valid: Bool {
        guard GestureAdapter.types.contains(type),
              GestureAdapter.subtypes.contains(subtype), phase & ~0x9f == 0,
              fields.allSatisfy({ key, value in
                  guard value.isFinite else { return false }
                  if GestureAdapter.integers.contains(key) {
                      return value.rounded() == value && abs(value) <= 4_294_967_295
                  }
                  return GestureAdapter.doubles.contains(key) && abs(value) <= 1_000_000
              }), hid?.valid() != false else { return false }
        if type == 30 {
            guard subtype == 23, let axis = fields[123], [1, 2, 3].contains(axis),
                  abs(fields[124] ?? 0) <= 100 else { return false }
        }
        return true
    }

    var isTerminal: Bool { phase & 12 != 0 || subtype == 62 }
    var isTracking: Bool { phase & 3 != 0 || subtype == 61 }

    func cancelled() -> Self {
        var result = self
        result.phase = 8
        if result.subtype == 61 { result.subtype = 62 }
        for field: UInt32 in [113, 114, 118, 119, 129, 130, 131, 139, 140, 143, 147, 148] {
            result.fields.removeValue(forKey: field)
        }
        if result.type == 30 { result.fields[134] = 8 }
        result.hid = hid?.cancelling()
        return result
    }

    /// Some taps supply CG fields without the accompanying HID object. On
    /// macOS 27 the Dock routes through the HID tree even in this case.
    var fallbackHID: TouchPayload? {
        let f = { (key: UInt32) in fields[key] ?? 0 }
        switch subtype {
        case 23, 27:
            // Only convert legacy CG-only Dock data. A captured HID payload
            // already has its own orientation and must pass through unchanged.
            guard subtype != 23 || type == 30 else { return nil }
            let flip = subtype == 23 && (f(123) == 2 || (f(123) == 3 && f(136) != 0))
            let direction = flip ? -1.0 : 1.0
            var payload = TouchPayload(kind: subtype, phase: phase,
                values: [f(115), f(123), f(124) * direction, f(125), f(126), fields[138] ?? (subtype == 23 ? 3 : 0)])
            if isTerminal || f(129) != 0 || f(130) != 0 {
                let velocity = [f(129) * direction, f(130) * direction, f(131)]
                payload.children.append(.init(kind: 9, phase: 0, values: velocity))
            }
            return payload
        case 32: return .init(kind: 32, phase: phase, values: [f(144), f(147), f(143), f(148)])
        default: return nil
        }
    }
}

enum GestureAdapter {
    static var available: Bool { DBHIDAvailable() }
    static let types: Set<UInt32> = [29, 30, 31]
    static let subtypes: Set<UInt32> = [0, 4, 5, 6, 7, 8, 9, 11, 16, 18, 22, 23, 27, 28, 32, 37, 61, 62]
    static let integers: Set<UInt32> = [111, 115, 117, 123, 133, 134, 135, 136, 137, 138, 143, 144, 165]
    static let doubles: Set<UInt32> = [113, 114, 116, 118, 119, 120, 124, 125, 126, 129, 130, 131,
                                      139, 140, 142, 147, 148]

    static func capture(_ event: CGEvent) -> GestureFrame? {
        let type = UInt32(truncatingIfNeeded: event.integer(55))
        guard types.contains(type) else { return nil }
        var frame = GestureFrame(type: type, subtype: UInt32(truncatingIfNeeded: event.integer(110)),
                                 phase: UInt8(truncatingIfNeeded: event.integer(132)))
        for key in integers {
            let value = event.integer(key)
            if value != 0 { frame.fields[key] = Double(value) }
        }
        for key in doubles {
            let value = event.number(key)
            if value != 0 { frame.fields[key] = value }
        }
        if let ptr = DBCopyHID(event) {
            defer { DBReleaseHID(ptr) }
            frame.hid = TouchPayload.read(ptr)
        }
        if let hid = frame.hid, [23, 27, 32].contains(hid.kind) {
            if frame.subtype == 0 { frame.subtype = hid.kind }
            if frame.phase == 0 { frame.phase = hid.phase }
            if hid.kind == 23 {
                if frame.fields[123] == nil { frame.fields[123] = hid.values[1] }
                if frame.fields[124] == nil { frame.fields[124] = hid.values[2] }
            }
        }
        return frame.valid ? frame : nil
    }

    /// WindowManager on 27 can retain local tracking when every Dock end is
    /// swallowed. Send the full frame to the peer first, then finish only the
    /// local tracking state with zero travel and zero release velocity.
    static func neutralizeEnd(_ event: CGEvent, original: GestureFrame) -> Bool {
        guard original.type == 30, original.subtype == 23, original.phase == 4, original.valid else { return false }
        var end = original
        end.fields = [123: original.fields[123] ?? 0]
        guard let hid = end.fallbackHID, let ptr = hid.materialize() else { return false }
        defer { DBReleaseHID(ptr) }
        guard DBAttachHID(event, ptr) else { return false }
        for key: UInt32 in [124, 125, 126, 129, 130, 131, 142] { event.setNumber(key, 0) }
        event.setInteger(135, 0)
        return true
    }

    static func rebuild(_ frame: GestureFrame, at point: CGPoint, source: CGEventSource? = nil) -> CGEvent? {
        guard frame.valid, let event = CGEvent(source: source) else { return nil }
        event.setInteger(55, Int64(frame.type))
        event.setInteger(110, Int64(frame.subtype))
        event.setInteger(132, Int64(frame.phase))
        if frame.type == 30 {
            event.setInteger(134, Int64(frame.phase))
            event.setInteger(165, Int64(frame.fields[123] ?? 0))
            event.setInteger(135, Int64(Float(frame.fields[124] ?? 0).bitPattern))
        }
        for (key, value) in frame.fields {
            if integers.contains(key) { event.setInteger(key, Int64(value)) }
            else { event.setNumber(key, value) }
        }
        event.location = point
        let payload = frame.type == 30 && frame.hid?.kind != 23 ? frame.fallbackHID : frame.hid ?? frame.fallbackHID
        if let payload, available {
            guard let ptr = payload.materialize() else { return nil }
            defer { DBReleaseHID(ptr) }
            guard DBAttachHID(event, ptr) else { return nil }
        } else if frame.type == 30 { return nil }
        return event
    }
}

extension CGEvent {
    func integer(_ index: UInt32) -> Int64 {
        getIntegerValueField(CGEventField(rawValue: index)!)
    }
    func number(_ index: UInt32) -> Double {
        getDoubleValueField(CGEventField(rawValue: index)!)
    }
    func setInteger(_ index: UInt32, _ value: Int64) {
        setIntegerValueField(CGEventField(rawValue: index)!, value: value)
    }
    func setNumber(_ index: UInt32, _ value: Double) {
        setDoubleValueField(CGEventField(rawValue: index)!, value: value)
    }
}
