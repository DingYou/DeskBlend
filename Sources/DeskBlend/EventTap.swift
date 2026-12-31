import AppKit
import CoreGraphics
import Foundation
import GestureBridge

private let tapCallback: CGEventTapCallBack = { _, type, event, context in
    guard let context else { return Unmanaged.passUnretained(event) }
    let tap = Unmanaged<EventTap>.fromOpaque(context).takeUnretainedValue()
    // The sole run loop source is installed on the main thread.
    nonisolated(unsafe) let borrowed = event
    return MainActor.assumeIsolated { tap.handle(type, borrowed) } ? nil : Unmanaged.passUnretained(event)
}

@MainActor
class EventTap {
    enum Mode { case share, probe }
    enum Interruption { case disabled, timeout, secure, gesture }
    private var port: CFMachPort?
    private var source: CFRunLoopSource?
    private var enabledState = false
    private(set) var mode: Mode?
    private let marker: Int64
    private(set) var capturedAt: TimeInterval?
    var consume: (InputFrame, CGPoint) -> Bool = { _, _ in false }
    var interrupted: (Interruption) -> Void = { _ in }
    var escape: () -> Void = {}
    var isDriving: () -> Bool = { false }
    // Reading CGEvent.tapIsEnabled crosses into SkyLight. Keep the normal
    // path in memory and refresh it only on lifecycle changes or the slow
    // recovery check in AppModel.
    var isEnabled: Bool { enabledState }

    init(marker: Int64) { self.marker = marker }
    func start(_ requested: Mode) -> Bool {
        if mode == requested && isEnabled { return true }
        stop()
        guard CGPreflightListenEventAccess(), requested != .share || CGPreflightPostEventAccess() else { return false }
        let types = requested == .share ? InputFrame.supported : InputFrame.supported.subtracting([5, 10, 11, 12, 14])
        let mask = types.reduce(CGEventMask(0)) { $0 | CGEventMask(1) << $1 }
        guard let port = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap,
                                           options: requested == .share ? .defaultTap : .listenOnly,
                                           eventsOfInterest: mask, callback: tapCallback,
                                           userInfo: Unmanaged.passUnretained(self).toOpaque()) else { return false }
        guard let source = CFMachPortCreateRunLoopSource(nil, port, 0) else {
            CFMachPortInvalidate(port)
            return false
        }
        self.port = port
        self.source = source
        self.mode = requested
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: port, enable: true)
        enabledState = CFMachPortIsValid(port) && CGEvent.tapIsEnabled(tap: port)
        if enabledState { return true }
        stop()
        return false
    }
    func stop() {
        enabledState = false
        if let port { CGEvent.tapEnable(tap: port, enable: false) }
        if let source { CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes) }
        if let port { CFMachPortInvalidate(port) }
        mode = nil
        port = nil
        source = nil
    }

    /// Refresh the cached state at a low frequency. Test doubles without a
    /// native port keep their overridden `isEnabled` behavior.
    @discardableResult
    func refreshEnabled() -> Bool {
        guard let port else { return isEnabled }
        enabledState = CFMachPortIsValid(port) && CGEvent.tapIsEnabled(tap: port)
        return enabledState
    }
    nonisolated static func isInjected(_ event: CGEvent, marker: Int64) -> Bool {
        event.integer(42) == marker
    }
    nonisolated static func movementTime(_ event: CGEvent, now: TimeInterval) -> TimeInterval {
        // A main-thread stall can deliver old physical pushes after cooldown.
        // Quartz timestamps use the local uptime clock, in nanoseconds.
        let stamp = event.timestamp
        return stamp == 0 ? now : min(now, Double(stamp) / 1_000_000_000)
    }
    nonisolated static func isEscape(_ event: CGEvent) -> Bool {
        event.type == .keyDown && event.integer(9) == 53 && event.flags.contains([.maskControl, .maskAlternate])
    }

    fileprivate func handle(_ type: CGEventType, _ event: CGEvent) -> Bool {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            enabledState = false
            interrupted(type == .tapDisabledByTimeout ? .timeout : .disabled)
            return false
        }
        guard let mode, !Self.isInjected(event, marker: marker) else { return false }
        if DBIsSecureInput() {
            interrupted(.secure)
            return false
        }
        if mode == .share && Self.isEscape(event) {
            escape()
            return true
        }
        let now = ProcessInfo.processInfo.systemUptime
        capturedAt = type == .mouseMoved ? Self.movementTime(event, now: now) : now
        defer { capturedAt = nil }
        guard let frame = InputFrame.capture(event, type: type) else {
            if mode == .share, isDriving(), GestureAdapter.types.contains(type.rawValue) {
                interrupted(.gesture)
            }
            return false
        }
        let handled = consume(frame, event.location)
        if mode == .share, handled, case .gesture(let gesture) = frame.action,
           GestureAdapter.neutralizeEnd(event, original: gesture) { return false }
        return mode == .share && handled
    }
}
