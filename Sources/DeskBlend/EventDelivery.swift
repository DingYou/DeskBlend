import CoreGraphics
import Foundation

/// Single, auditable output path. All incoming events are constructed locally.
enum EventDelivery {
    static func build(_ input: InputFrame, at point: CGPoint, marker: Int64,
                      source: CGEventSource? = nil) -> CGEvent? {
        guard input.valid, point.bounded else { return nil }
        let event: CGEvent?
        switch input.action {
        case .key(let code, let action, let keyboard, let repeated):
            event = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: action == .down)
            if action == .flags { event?.type = .flagsChanged }
            event?.setInteger(8, repeated ? 1 : 0)
            event?.setInteger(9, Int64(code))
            event?.setInteger(10, Int64(keyboard))
        case .media(let code, let down, let repeated):
            event = CGEvent(source: source)
            event?.setInteger(55, 14)
            event?.setInteger(83, 8)
            let state: Int64 = down ? 0xa00 : 0xb00
            event?.setInteger(149, Int64(code) << 16 | state | (repeated ? 1 : 0))
            event?.setInteger(150, -1)
        case .move(let delta, let drag, let pressure):
            let type: CGEventType = switch drag {
            case nil: .mouseMoved
            case 0: .leftMouseDragged
            case 1: .rightMouseDragged
            default: .otherMouseDragged
            }
            event = mouse(source, type, point, drag ?? 0, pressure)
            event?.setNumber(4, delta.x)
            event?.setNumber(5, delta.y)
        case .button(let button, let down, let count, let pressure):
            let type: CGEventType = switch button {
            case 0: down ? .leftMouseDown : .leftMouseUp
            case 1: down ? .rightMouseDown : .rightMouseUp
            default: down ? .otherMouseDown : .otherMouseUp
            }
            event = mouse(source, type, point, button, pressure)
            event?.setInteger(1, Int64(count))
        case .wheel(let wheel):
            event = scroll(wheel, source: source)
        case .gesture(let frame):
            event = GestureAdapter.rebuild(frame, at: point, source: source)
        }
        guard let event else { return nil }
        event.location = point
        event.flags = CGEventFlags(rawValue: input.flags)
        event.setInteger(42, marker)
        event.timestamp = DispatchTime.now().uptimeNanoseconds
        return event
    }

    private static func scroll(_ wheel: ScrollFrame, source: CGEventSource?) -> CGEvent? {
        let fields = wheel.fields
        // AppKit reads point deltas for precise events and line/fixed deltas
        // for a wheel. Drivers can supply only one of these representations.
        // Keep phase-only, momentum and zoom events verbatim, including zeros.
        let unphased = !wheel.zoom && fields[99, default: 0] == 0 &&
            fields[123, default: 0] == 0 && fields[173, default: 0] == 0
        let points = fields[96, default: 0] != 0 || fields[97, default: 0] != 0
        let lines = [11, 12, 93, 94] as [UInt32]
        let hasLines = lines.contains { fields[$0, default: 0] != 0 }
        let precise = fields[88] == 1
        if unphased, !(precise && points) {
            let pixels = points && !hasLines
            func delta(_ line: UInt32, _ fixed: UInt32, _ point: UInt32, _ accelerated: UInt32, _ raw: UInt32) -> Int32 {
                let value = pixels ? fields[point] : fields[line] ?? fields[fixed] ?? fields[accelerated] ?? fields[raw]
                return Int32(clamping: Int64((value ?? 0).rounded(.awayFromZero)))
            }
            let y = delta(11, 93, 96, 176, 178)
            let x = delta(12, 94, 97, 175, 177)
            guard let event = CGEvent(scrollWheelEvent2Source: source, units: pixels ? .pixel : .line,
                                      wheelCount: x == 0 ? 1 : 2, wheel1: y, wheel2: x, wheel3: 0) else { return nil }
            // Preserve the driver's precision when present. Missing fields
            // must not erase Quartz's native conversion from the wheel ticks.
            for key in ScrollFrame.integers where key != 11 && key != 12 && key != 88 {
                if let value = fields[key] { event.setInteger(key, Int64(value)) }
            }
            for key in ScrollFrame.doubles {
                if let value = fields[key] { event.setNumber(key, value) }
            }
            return event
        }
        guard let event = CGEvent(scrollWheelEvent2Source: source, units: precise ? .pixel : .line,
                                  wheelCount: 2, wheel1: 0, wheel2: 0, wheel3: 0) else { return nil }
        for key in ScrollFrame.integers where key != 173 || fields[key] != nil {
            event.setInteger(key, Int64(fields[key] ?? 0))
        }
        for key in ScrollFrame.doubles { event.setNumber(key, fields[key] ?? 0) }
        if wheel.zoom { event.setInteger(55, 28) }
        return event
    }

    private static func mouse(_ source: CGEventSource?, _ type: CGEventType, _ point: CGPoint,
                              _ button: UInt8, _ pressure: Double) -> CGEvent? {
        let which: CGMouseButton = button == 0 ? .left : (button == 1 ? .right : .center)
        let event = CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: point, mouseButton: which)
        event?.setInteger(3, Int64(button))
        event?.setNumber(2, pressure)
        return event
    }
}

import AppKit
import Carbon.HIToolbox
import GestureBridge

@MainActor
final class NativeInputDevice: InputDevice {
    static let activationMenuBarHotZone: CGFloat = 16
    static let activationSafeInset: CGFloat = 32

    let marker: Int64 = .random(in: 1...Int64.max)
    let capsLock = CapsLockMonitor()
    private let source: CGEventSource?
    private let cursor = CursorHold()
    private let locator = PointerLocator()
    private var previousApplication: NSRunningApplication?
    weak var windows: WindowPresence?
    var checkPermissions: () -> Permissions = Permissions.current
    var mainMenu: () -> NSMenu? = { NSApp?.mainMenu }
    var postKeyEvent: (CGEvent) -> Void = { $0.post(tap: .cghidEventTap) }
    var screens: @MainActor () -> [Monitor] = Monitor.current
    var onActivationRequest: () -> Void = {}
    private var consumedEscape = false
    private var lastMotion: TimeInterval = 0
    let keyboard: any KeyboardDevice

    init(keyboard: (any KeyboardDevice)? = nil) {
        self.keyboard = keyboard ?? capsLock
        source = CGEventSource(stateID: .privateState)
        source?.localEventsSuppressionInterval = 0
        let all: CGEventFilterMask = [.permitLocalMouseEvents, .permitLocalKeyboardEvents, .permitSystemDefinedEvents]
        source?.setLocalEventsFilterDuringSuppressionState(all, state: .eventSuppressionStateSuppressionInterval)
        source?.setLocalEventsFilterDuringSuppressionState(all, state: .eventSuppressionStateRemoteMouseDrag)
    }

    var pointerFocus: PointerFocus {
        guard let front = NSWorkspace.shared.frontmostApplication else { return .other }
        if NSApp.isActive && front == .current { return .current }
        return !NSApp.isActive && front == previousApplication ? .previous : .other
    }

    /// Quartz supports disassociation in the foreground. Request activation
    /// once. The activation callback and the fallback tick both verify focus.
    func park() -> PointerCapture {
        guard !cursor.held else { return .failed }
        guard let front = NSWorkspace.shared.frontmostApplication else { return .waiting }
        if !NSApp.isActive || front != .current {
            if let previousApplication {
                return front == previousApplication || front == .current ? .waiting : .lostFocus
            }
            if front == .current || NSApp.isActive { return .waiting }
            let grants = checkPermissions()
            guard grants.ready else { return grants.secure ? .secureInput : .permissionDenied }
            if let current = CGEvent(source: nil)?.location,
               let safe = Self.activationSafePoint(for: current, in: screens()) {
                guard cursor.prepareForActivation(from: current, to: safe) else { return .failed }
            }
            previousApplication = front
            onActivationRequest()
            windows?.beginPointerActivation()
            // Ordering a key panel can itself complete or cancel activation.
            if previousApplication != nil, pointerFocus == .previous {
                NSApp.activate(ignoringOtherApps: true)
            }
            return .waiting
        }
        let grants = checkPermissions()
        guard grants.ready else { return grants.secure ? .secureInput : .permissionDenied }
        guard pointerFocus == .current else { return .lostFocus }
        guard let current = CGEvent(source: nil)?.location else { return .failed }
        guard let screen = screens().first(where: { $0.rect.hasPoint(current) }) else { return .failed }
        let target = screen.rect.insetBy(dx: 12, dy: 12).clamped(current)
        guard cursor.acquire(at: target) else { return .failed }
        capsLock.start()
        return .held
    }

    /// Keep AppKit's activation panel from completing an auto-hidden menu bar reveal.
    static func activationSafePoint(for point: CGPoint, in screens: [Monitor]) -> CGPoint? {
        guard let screen = screens.first(where: { $0.rect.hasPoint(point) }),
              point.y <= screen.rect.minY + activationMenuBarHotZone else { return nil }
        let safe = screen.rect.insetBy(dx: activationSafeInset, dy: activationSafeInset)
        guard !safe.isEmpty else { return nil }
        return safe.clamped(point)
    }

    func maintainAnchor() -> Bool {
        cursor.held
    }

    // Verify the initial placement even when Quartz reports success.
    static func hold(_ anchor: CGPoint, read: () -> CGPoint?, warp: (CGPoint) -> Bool) -> Bool {
        guard let position = read() else { return false }
        if position.distanceSquared(to: anchor) <= 2 { return true }
        guard warp(anchor), let corrected = read() else { return false }
        return corrected.distanceSquared(to: anchor) <= 2
    }

    @discardableResult func restore(to target: CGPoint?) -> (() -> Bool)? {
        defer { windows?.endPointerActivation() }
        capsLock.stop()
        cursor.release(to: target)
        let previous = previousApplication
        previousApplication = nil
        guard let previous, !previous.isTerminated, NSApp.isActive,
              NSWorkspace.shared.frontmostApplication == .current else { return nil }
        NSApp.yieldActivation(to: previous)
        guard previous.activate(from: .current, options: []) else { return nil }
        return { previous.isActive }
    }

    func actual(_ predicted: CGPoint) -> CGPoint {
        // HID posting is asynchronous. Use the prediction only while Quartz
        // still has a previous movement in flight, then read the real cursor.
        if ProcessInfo.processInfo.systemUptime - lastMotion < 0.012 { return predicted }
        return CGEvent(source: nil)?.location ?? predicted
    }

    func post(_ frame: InputFrame, at position: CGPoint) -> Bool {
        guard let event = EventDelivery.build(frame, at: position, marker: marker, source: source) else { return false }
        if case .move = frame.action { lastMotion = ProcessInfo.processInfo.systemUptime }
        // Recognized gesture payloads already belong to the session. Sending
        // them earlier would run a second round of hardware interpretation.
        switch frame.action {
        case .key:
            if !handleForceQuitShortcut(frame) { postKeyEvent(event) }
        case .gesture: event.post(tap: .cgSessionEventTap)
        case .wheel(let wheel) where !wheel.zoom && event.integer(88) == 0:
            event.post(tap: .cgSessionEventTap)
        default: event.post(tap: .cghidEventTap)
        }
        return true
    }

    private func handleForceQuitShortcut(_ frame: InputFrame) -> Bool {
        guard case .key(UInt16(kVK_Escape), let action, _, let repeated) = frame.action else { return false }
        // The release may arrive after the modifiers, or from session teardown.
        if consumedEscape {
            if action == .up { consumedEscape = false }
            return true
        }
        let modifiers = NSEvent.ModifierFlags(rawValue: UInt(frame.flags))
            .intersection(.deviceIndependentFlagsMask).subtracting(.capsLock)
        guard action == .down, !repeated, modifiers == [.option, .command],
              checkPermissions().ready, NSApp?.currentSystemPresentationOptions.contains(.disableForceQuit) == false
        else { return false }

        // AppKit exposes the system Apple menu through accessibility children,
        // and uses the Escape symbol for its shortcut. Never invoke the Shift alternate.
        let escape = "⎋"
        guard let apple = mainMenu()?.accessibilityChildren()?.first as? NSMenuItem,
              apple.title == "", let menu = apple.submenu,
              let items = menu.accessibilityChildren() as? [NSMenuItem] else { return false }
        let matches = items.filter { $0.keyEquivalent == escape && $0.keyEquivalentModifierMask == modifiers }
        guard matches.count == 1, let item = matches.first, !item.isAlternate, !item.isHidden, item.isEnabled,
              let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers,
                                          timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: 0,
                                          context: nil, characters: escape, charactersIgnoringModifiers: escape,
                                          isARepeat: false, keyCode: UInt16(kVK_Escape)) else { return false }
        consumedEscape = menu.performKeyEquivalent(with: event)
        return consumedEscape
    }

    func locatePointer() { locator.show() }
    func dismissPointerLocator() { locator.dismiss() }

    func haptic() {
        NSHapticFeedbackManager.defaultPerformer.perform(.levelChange, performanceTime: .now)
    }
}

/// Only the cursor is shared with restricted input. No event filter or
/// Caps Lock monitor is installed by this helper.
@MainActor final class CursorHold {
    private var anchor: CGPoint?
    private var pendingRestore: CGPoint?
    private var hidden = false
    private var detached = false

    var held: Bool {
        guard hidden, detached, NSApp.isActive, let anchor, let point = CGEvent(source: nil)?.location else { return false }
        return point.distanceSquared(to: anchor) <= 2
    }

    /// Move only during activation and retain the exact point for a failed handoff.
    func prepareForActivation(from origin: CGPoint, to safe: CGPoint) -> Bool {
        guard anchor == nil, !hidden, !detached else { return false }
        pendingRestore = origin
        guard origin.distanceSquared(to: safe) <= 2 ||
              NativeInputDevice.hold(safe, read: { CGEvent(source: nil)?.location },
                                     warp: { CGWarpMouseCursorPosition($0) == .success }) else {
            pendingRestore = nil
            return false
        }
        return true
    }

    func acquire(at position: CGPoint) -> Bool {
        guard anchor == nil, NSApp.isActive, let current = CGEvent(source: nil)?.location else { return false }
        let origin = pendingRestore ?? current
        hidden = CGDisplayHideCursor(CGMainDisplayID()) == .success
        guard hidden else { return false }
        detached = CGAssociateMouseAndMouseCursorPosition(0) == .success
        anchor = position
        guard detached, NativeInputDevice.hold(position, read: { CGEvent(source: nil)?.location },
                                                warp: { CGWarpMouseCursorPosition($0) == .success }) else {
            release(to: origin)
            return false
        }
        return true
    }

    func release(to target: CGPoint?) {
        if let restore = target ?? pendingRestore ?? anchor { CGWarpMouseCursorPosition(restore) }
        if detached { CGAssociateMouseAndMouseCursorPosition(1) }
        if hidden { CGDisplayShowCursor(CGMainDisplayID()) }
        hidden = false
        detached = false
        anchor = nil
        pendingRestore = nil
    }
}
