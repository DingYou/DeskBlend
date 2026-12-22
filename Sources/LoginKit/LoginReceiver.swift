import Foundation

/// One instance per authenticated route. Every action is checked on the GUI thread,
/// including the console boundary, immediately before posting an atomic press.
@MainActor
package final class LoginReceiver {
    private struct Session {
        let id: UUID
        let started: TimeInterval
        var heartbeat: TimeInterval
        var lastAction: TimeInterval
        var sequence: UInt64 = 0
        var window: TimeInterval
        var count = 0
        var presses = 0

        mutating func accept(_ action: LoginAction, sequence next: UInt64, now: TimeInterval) -> Bool {
            guard next == sequence &+ 1, action.valid else { return false }
            if now - window >= 1 { window = now; count = 0; presses = 0 }
            count += 1
            if !action.isMove { presses += 1 }
            guard count <= 160, presses <= 32 else { return false }
            sequence = next
            lastAction = now
            return true
        }
    }
    private var offer: LoginOffer?
    private var session: Session?
    private var cooldown: TimeInterval = 0
    package var allowed: () -> LoginSurface? = { nil }
    package var beginMonitoring: () -> Bool = { true }
    package var localActivity: () -> Bool = { true }
    package var post: (LoginAction) -> Bool = { _ in false }
    package var send: (LoginMessage) -> Void = { _ in }
    package var active: Bool { session != nil }
    package init() {}

    package func reset() {
        session = nil
        offer = nil
    }
    package func cancel(_ reason: LoginStopReason? = nil) {
        if let session { send(.stop(session.id, reason: reason)) }
        if offer != nil { send(.offer(nil)) }
        reset()
    }
    package func announce(now: TimeInterval) {
        let previous = offer
        refresh(now: now)
        if previous == offer { send(.offer(offer)) }
    }
    package func refresh(now: TimeInterval) {
        let surface = now >= cooldown ? allowed() : nil
        if offer?.surface != surface { cancel(.unavailable) }
        if let session {
            if now - session.heartbeat >= LoginTiming.timeout { cancel(.timeout) }
            else if now - session.lastAction >= LoginTiming.idle || now - session.started >= LoginTiming.maximum {
                cancel(.expired)
            } else if localActivity() { cancel(.localActivity) }
        }
        if offer == nil, let surface {
            offer = LoginOffer(surface: surface)
            send(.offer(offer))
        }
    }
    package func receive(_ message: LoginMessage, now: TimeInterval) {
        guard message.toReceiver else { return }
        refresh(now: now)
        switch message {
        case .open(let token, let id):
            guard session == nil, offer?.id == token else { send(.stop(id, reason: .unavailable)); return }
            guard beginMonitoring(), !localActivity() else {
                send(.stop(id, reason: .localActivity))
                return
            }
            session = Session(id: id, started: now, heartbeat: now, lastAction: now, window: now)
            send(.ready(id))
        case .action(let id, let sequence, let action):
            guard var current = session, current.id == id else { return }
            guard current.accept(action, sequence: sequence, now: now) else { cancel(.rejected); return }
            guard allowed() == offer?.surface else { cancel(.unavailable); return }
            guard !localActivity() else { cancel(.localActivity); return }
            guard post(action) else { cancel(.posting); return }
            session = current
            if action.submits {
                cooldown = now + LoginTiming.cooldown
                cancel()
            }
        case .ping(let id):
            guard session?.id == id else { return }
            session?.heartbeat = now
            send(.pong(id))
        case .stop(let id, _):
            if session?.id == id { cancel(); refresh(now: now) }
        default: break
        }
    }
}
