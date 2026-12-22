import Foundation

/// Only the protocol version appears in hello. Offers and samples use the
/// current paired desktop channel, never the login or bulk-transfer socket.
enum ColorSignal: Equatable, Codable, Sendable {
    case offer(ColorOffer)
    case sample(ColorMessage)
}

struct ColorOffer: Equatable, Codable, Sendable {
    var id = UUID()
    let role: ColorRole?
    let hasSensor: Bool

    func source(pin: String, peer: Self, peerPin: String) -> String? {
        guard let role, let other = peer.role, pin != peerPin else { return nil }
        if role == .source && other == .source { return nil }
        let local = hasSensor && role != .receiver && other != .source
        let remote = peer.hasSensor && other != .receiver && role != .source
        if local && remote { return min(pin, peerPin) }
        return local ? pin : remote ? peerPin : nil
    }
}

struct ColorMessage: Equatable, Codable, Sendable {
    let source: UUID
    let recipient: UUID
    let pin: String
    let sequence: UInt64
    let value: AmbientSample
}

/// Each side changes its offer ID on route, desktop and role changes.
/// Freshness uses only the receiving Mac's clock. Old data cannot extend it.
struct ColorInbox {
    let source: UUID
    let recipient: UUID
    let pin: String
    private var sequence: UInt64 = 0
    private var last: (time: TimeInterval, value: AmbientSample)?
    var expiresAt: TimeInterval? { last.map { $0.time + 12 } }

    init(source: UUID, recipient: UUID, pin: String) {
        self.source = source
        self.recipient = recipient
        self.pin = pin
    }

    mutating func accept(_ message: ColorMessage, now: TimeInterval) -> Bool {
        guard message.source == source, message.recipient == recipient, message.pin == pin,
              message.sequence > sequence else { return false }
        if case .reading(let light) = message.value, !light.usable { return false }
        sequence = message.sequence
        last = (now, message.value)
        return true
    }

    func current(now: TimeInterval) -> AmbientSample? {
        guard let last, let expiresAt, now >= last.time, now < expiresAt else { return nil }
        return last.value
    }
}
