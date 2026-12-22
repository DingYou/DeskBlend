import Foundation
import Observation

/// Only a focused, explicitly opened local controller may produce input.
@MainActor @Observable
package final class LoginControl {
    package private(set) var offer: LoginOffer?
    package private(set) var active = false
    package private(set) var stopReason: LoginStopReason?
    package private(set) var roundTripMS: Double?
    @ObservationIgnored private var outstanding: TimeInterval?
    package var pending: Bool { id != nil && !active }
    package var engaged: Bool { id != nil }
    private var id: UUID?
    @ObservationIgnored private var heartbeat: TimeInterval = 0
    @ObservationIgnored private var ping: TimeInterval = 0
    @ObservationIgnored private var sequence: UInt64 = 0
    @ObservationIgnored package var send: (LoginMessage) -> Void = { _ in }
    @ObservationIgnored package var focused: () -> Bool = { false }
    @ObservationIgnored package var ended: (() -> Void)?
    package init() {}

    package func clearStopReason() { stopReason = nil }

    package func reset() {
        offer = nil
        finish(.unavailable)
    }
    private func finish(_ reason: LoginStopReason?) {
        guard id != nil else { return }
        stopReason = reason
        id = nil
        active = false
        roundTripMS = nil
        outstanding = nil
        ended?()
    }
    package func cancel(_ reason: LoginStopReason? = nil) {
        guard let id else { return }
        offer = nil
        finish(reason)
        send(.stop(id))
    }
    package func begin(now: TimeInterval) {
        guard let offer, id == nil, focused() else { return }
        let token = UUID()
        stopReason = nil
        id = token
        heartbeat = now
        ping = now
        sequence = 0
        send(.open(offer.id, token))
    }
    package func receive(_ message: LoginMessage, now: TimeInterval) {
        switch message {
        case .offer(let updated):
            if updated != offer { finish(.unavailable); offer = updated }
        case .stop(let token, let reason) where id == token: finish(reason)
        case .ready(let token) where id == token && pending:
            guard current(now) else { return }
            heartbeat = now
            active = true
        case .pong(let token) where id == token && active:
            guard let outstanding, now >= outstanding else { return }
            guard current(now) else { return }
            roundTripMS = (now - outstanding) * 1000
            self.outstanding = nil
            heartbeat = now
        default: break
        }
    }
    private func current(_ now: TimeInterval) -> Bool {
        guard focused() else { cancel(.focus); return false }
        guard now - heartbeat < LoginTiming.timeout else { cancel(.timeout); return false }
        return true
    }
    package func tick(now: TimeInterval) {
        guard let id, current(now) else { return }
        if active && outstanding == nil && now - ping >= LoginTiming.interval {
            ping = now
            outstanding = now
            send(.ping(id))
        }
    }
    package func perform(_ action: LoginAction, now: TimeInterval) {
        guard let id, active else { return }
        guard current(now) else { return }
        guard action.valid else { cancel(.rejected); return }
        sequence &+= 1
        send(.action(id, sequence, action))
        if action.submits { offer = nil; finish(.submitted) }
    }
}
