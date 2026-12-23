import Carbon.HIToolbox
import CoreGraphics
import Foundation
import IOKit.hidsystem

/// These two bits are the only keyboard preferences sent to the other Mac.
struct KeyboardState: Equatable, Codable, Sendable {
    var ascii: Bool? // nil leaves the language alone when using another script
    var capsLock: Bool

    // The system posts both a modifier and an auxiliary pair for Caps Lock.
    // Only the physical press may change the shared state.
    func forwarding(_ input: InputFrame) -> InputFrame? {
        switch input.action {
        case .key(UInt16(kVK_CapsLock), _, _, _), .media(UInt16(NX_KEYTYPE_CAPS_LOCK), _, _): return nil
        default: break
        }
        let mask = CGEventFlags.maskAlphaShift.rawValue
        let flags = capsLock ? input.flags | mask : input.flags & ~mask
        return flags == input.flags ? input : InputFrame(input.action, flags: flags)
    }
}

@MainActor
protocol KeyboardDevice: AnyObject {
    func readKeyboard() -> KeyboardState?
    /// Return the attainable state. A missing input source must not undo the
    /// selection on the other machine.
    func applyKeyboard(_ desired: KeyboardState) -> KeyboardState?
}

/// Lives for one period of bilateral readiness, across any number of pointer
/// handoffs. A fresh destination ID invalidates packets from earlier periods.
@MainActor
final class KeyboardSync {
    private let device: any KeyboardDevice
    var send: (InputCommand) -> Void = { _ in }
    var allowed: () -> Bool = { true }
    private var local: UUID?
    private var peer: UUID?
    private var version: UInt64 = 0
    private var supportsLock = false
    private var sentLocks: UInt64 = 0
    private var receivedLocks: UInt64 = 0
    private var readyDuration: TimeInterval = 0
    private var observed: KeyboardState?
    private var nextRead: TimeInterval = 0
    private var settleUntil: TimeInterval?
    private var returning: (active: () -> Bool, deadline: TimeInterval)?
    private(set) var state: KeyboardState?

    init(device: any KeyboardDevice) { self.device = device }

    func configure(enabled: Bool, readyDuration: TimeInterval) {
        local = enabled ? UUID() : nil
        peer = nil
        version = 0
        supportsLock = false
        sentLocks = 0
        receivedLocks = 0
        self.readyDuration = readyDuration
        state = nil
        observed = nil
        nextRead = 0
        settleUntil = nil
        returning = nil
        if let local { send(.keyboardReady(local, readyDuration: readyDuration, lockShortcut: 1)) }
    }

    func connect(_ id: UUID, readyDuration other: TimeInterval, lockShortcut: Int?) {
        guard let local, id != local, peer == nil, other.isFinite, other >= 0 else { return }
        peer = id
        supportsLock = lockShortcut == 1
        guard allowed(), let current = device.readKeyboard() else { return }
        observed = current
        state = current
        // Bootstrap from the Mac that most recently enabled or resumed sharing.
        // Compare elapsed times once, never device IDs or wall clocks.
        if readyDuration < other { publish(current) }
    }

    // Lock requests belong to the current bilateral keyboard session, even without a pointer handoff.
    func requestLock() -> Bool {
        guard let peer, supportsLock, allowed() else { return false }
        sentLocks += 1
        send(.lockScreen(peer, sentLocks))
        return true
    }

    func acceptLock(_ id: UUID, sequence: UInt64) -> Bool {
        guard local == id, supportsLock, sequence > receivedLocks, allowed() else { return false }
        receivedLocks = sequence
        return true
    }

    private func publish(_ value: KeyboardState) {
        state = value
        guard let peer else { return }
        version += 1
        send(.keyboard(peer, version, value))
    }

    func receive(_ id: UUID, version new: UInt64, state value: KeyboardState, now: TimeInterval) {
        guard local == id, peer != nil, allowed(), new > version, new <= UInt64(Int64.max)
        else { return }
        version = new
        state = value
        apply(value, now: now)
    }

    private func apply(_ target: KeyboardState, now: TimeInterval) {
        observed = device.applyKeyboard(target)
        // The next genuine change must be visible immediately. Suppress a
        // stale read only if macOS has not finished applying this selection.
        settleUntil = observed != nil && device.readKeyboard() == observed ? nil : now + 0.15
    }

    func press(_ action: CapsLockPress.Result, now: TimeInterval) {
        guard local != nil, allowed(), var target = state else { return }
        switch action {
        case .tap: target.ascii = !(target.ascii ?? true)
        case .hold: target.capsLock.toggle()
        }
        apply(target, now: now)
        publish(target)
    }

    /// Observe the desktop in actual use. While driving, an automatic input
    /// source change in DeskBlend itself must not override the remote app.
    func poll(now: TimeInterval, driving: Bool, force: Bool = false) {
        guard local != nil, peer != nil, force || now >= nextRead || returning != nil else { return }
        guard allowed() else { returning = nil; settleUntil = nil; return }
        if let returning {
            if !force && now < returning.deadline && !returning.active() { return }
            resumeInput(now: now)
        }
        nextRead = now + 0.09
        if let until = settleUntil {
            let current = device.readKeyboard()
            if current != nil && current == observed { settleUntil = nil; return }
            guard now >= until else { return }
            settleUntil = nil
            // One absolute retry. A stale readback is never a new user action.
            if let state { _ = device.applyKeyboard(state) }
            observed = device.readKeyboard()
            return
        }
        guard let current = device.readKeyboard(), current != observed else { return }
        if driving, let state {
            apply(state, now: now)
            return
        }
        var target = state ?? current
        if let ascii = current.ascii, observed?.ascii != ascii { target.ascii = ascii }
        if observed?.capsLock != current.capsLock { target.capsLock = current.capsLock }
        observed = current
        if target != state { publish(target) }
    }

    /// A returning app can restore a per-document input source when activated.
    /// Reconcile once, before the next local keystroke or menu selection.
    func resumeInput(now: TimeInterval) {
        guard let pending = returning else { return }
        returning = nil
        guard now < pending.deadline, allowed(), pending.active(), let state else { return }
        apply(state, now: now)
    }

    func beginDriving(now: TimeInterval) {
        guard local != nil, allowed(), let state else { return }
        returning = nil
        apply(state, now: now)
        publish(state)
    }

    // The desktop we just left sampled its state before sending stop. Echoing
    // it back here could overwrite the user's next selection in transit.
    func returnToLocal(now: TimeInterval, afterActivation: (() -> Bool)?) {
        guard local != nil, allowed(), let state else { return }
        returning = afterActivation.map { ($0, now + 0.5) }
        apply(state, now: now)
    }
}
