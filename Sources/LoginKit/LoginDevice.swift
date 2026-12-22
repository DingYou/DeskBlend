import CoreGraphics
import Foundation
import IOKit
import SystemConfiguration

package enum ConsoleState: Equatable, Sendable {
    case desktop, locked, unavailable

    // The lock flag is an undocumented signal. Never assume that an inactive session,
    // sleep, the screen saver, secure input or a notification alone is a locked screen.
    package static func resolve(_ fields: [String: Any], uid: uid_t) -> Self {
        guard uid != 0, fields["kCGSSessionOnConsoleKey"] as? Bool == true,
              fields["kCGSessionLoginDoneKey"] as? Bool == true,
              (fields["kCGSSessionUserIDKey"] as? NSNumber)?.uint32Value == uid else { return .unavailable }
        if let locked = fields["CGSSessionScreenIsLocked"] {
            guard let value = locked as? Bool else { return .unavailable }
            return value ? .locked : .desktop
        }
        return .desktop
    }
    package static func current() -> Self {
        guard let fields = CGSessionCopyCurrentDictionary() as? [String: Any] else { return .unavailable }
        return resolve(fields, uid: getuid())
    }
    package static var atLoginWindow: Bool {
        guard let fields = CGSessionCopyCurrentDictionary() as? [String: Any] else { return false }
        var user: uid_t = 0
        let name = SCDynamicStoreCopyConsoleUser(nil, &user, nil) as String?
        return loginWindow(fields, uid: getuid(), consoleUID: user, name: name)
    }
    package static func loginWindow(_ fields: [String: Any], uid: uid_t, consoleUID: uid_t, name: String?) -> Bool {
        guard uid == 0, consoleUID == 0, name == nil || name == "loginwindow",
              fields["kCGSSessionOnConsoleKey"] as? Bool == true,
              fields["kCGSessionLoginDoneKey"] as? Bool != true,
              fields["CGSSessionScreenIsLocked"] as? Bool != true else { return false }
        if let user = fields["kCGSSessionUserIDKey"] {
            guard (user as? NSNumber)?.uint32Value == 0 else { return false }
        }
        return true
    }
}

/// Check for a quiet console before opening. During control, count only HID
/// hardware events. A private, session-level post can change aggregate idle
/// time and must never advance our baseline or mask a physical takeover.
@MainActor
package final class LoginDevice {
    package struct Activity {
        package let idle: TimeInterval
        package let hardware: UInt64
        package init(idle: TimeInterval, hardware: UInt64) {
            self.idle = idle
            self.hardware = hardware
        }
    }
    package var activity: () -> Activity? = { systemActivity() }
    private var baseline: UInt64?
    private let source = CGEventSource(stateID: .privateState)
    package init() {}

    package static func permitted() -> Bool {
        check(connected: true).permitted
    }
    package static func check(connected: Bool) -> LoginCheck {
        LoginCheck.resolve(post: CGPreflightPostEventAccess(), control: ControlAccess.check(prompt: false),
                           connected: connected)
    }

    private static let hardwareTypes: [CGEventType] = [
        .keyDown, .keyUp, .flagsChanged, .mouseMoved, .scrollWheel,
        .leftMouseDown, .leftMouseUp, .leftMouseDragged,
        .rightMouseDown, .rightMouseUp, .rightMouseDragged,
        .otherMouseDown, .otherMouseUp, .otherMouseDragged,
        .tabletPointer, .tabletProximity
    ]
    private static func systemActivity() -> Activity? {
        let hardware = hardwareTypes.reduce(UInt64(0)) { sum, type in
            sum + UInt64(CGEventSource.counterForEventType(.hidSystemState, eventType: type))
        }
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOHIDSystem"))
        guard service != IO_OBJECT_NULL else { return nil }
        defer { IOObjectRelease(service) }
        guard let number = IORegistryEntryCreateCFProperty(service, "HIDIdleTime" as CFString,
                                                            kCFAllocatorDefault, 0)?.takeRetainedValue() as? NSNumber
        else { return nil }
        return Activity(idle: number.doubleValue / 1_000_000_000, hardware: hardware)
    }
    private func begin() -> Bool {
        baseline = nil
        guard let sample = activity(), sample.idle.isFinite, sample.idle > 0.25,
              sample.hardware > 0 else { return false }
        baseline = sample.hardware
        return true
    }
    private func interrupted() -> Bool {
        guard let baseline, let sample = activity(), sample.idle.isFinite, sample.idle >= 0 else { return true }
        return sample.hardware != baseline
    }
    package func attach(to receiver: LoginReceiver) {
        receiver.beginMonitoring = { [self] in begin() }
        receiver.localActivity = { [self] in interrupted() }
        receiver.post = { [self] in post($0) }
    }
    private func post(_ action: LoginAction) -> Bool {
        guard let source, action.valid, Self.permitted() else { return false }
        let events: [CGEvent]
        switch action {
        case .key(let code, let modifiers):
            guard let down = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: true),
                  let up = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: false) else { return false }
            var flags: CGEventFlags = []
            if modifiers & 1 != 0 { flags.insert(.maskShift) }
            if modifiers & 2 != 0 { flags.insert(.maskAlternate) }
            if modifiers & 4 != 0 { flags.insert(.maskAlphaShift) }
            down.flags = flags
            up.flags = flags
            events = [down, up]
        case .pointer(let x, let y, let click):
            let bounds = CGDisplayBounds(CGMainDisplayID())
            guard bounds.width > 1, bounds.height > 1 else { return false }
            let point = CGPoint(x: bounds.minX + (bounds.width - 1) * x, y: bounds.minY + (bounds.height - 1) * y)
            let types: [CGEventType] = click ? [.leftMouseDown, .leftMouseUp] : [.mouseMoved]
            events = types.compactMap { type in
                let event = CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: point,
                                    mouseButton: .left)
                event?.flags = []
                if click { event?.setIntegerValueField(.mouseEventClickState, value: 1) }
                return event
            }
            guard events.count == types.count else { return false }
        }
        // No injection from a daemon, no HID emulation and no fallback when macOS filters an event.
        for event in events { event.post(tap: .cgSessionEventTap) }
        return true
    }
}
