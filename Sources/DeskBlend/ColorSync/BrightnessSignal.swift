import Foundation

struct BrightnessOptions: Codable, Equatable, Sendable {
    var enabled = false
    var role = ColorRole.automatic
    var offsets: [String: Int] = [:]
    var curves: [String: BrightnessCurve] = [:]

    mutating func clamp() {
        offsets = offsets.mapValues { min(30, max(-30, $0)) }.filter { $0.value != 0 }
        curves = curves.filter { $0.value.valid }
    }
}

// Reuse the colour link's role election only. Here the reader is the built-in
// panel, independent of the ambient light sensor and its validity thresholds.
enum BrightnessSignal: Codable, Equatable, Sendable {
    case offer(ColorOffer)
    case sample(BrightnessMessage)
    case end(UUID, restore: Bool)
}

struct BrightnessMessage: Codable, Equatable, Sendable {
    static let maximumNits = 10_000
    let source: UUID
    let recipient: UUID
    let pin: String
    let sequence: UInt64
    let nits: Int?
}

struct BrightnessInbox {
    let source: UUID
    let recipient: UUID
    let pin: String
    private var sequence: UInt64 = 0
    private var value: Int?
    private var received: TimeInterval?

    init(source: UUID, recipient: UUID, pin: String) {
        self.source = source
        self.recipient = recipient
        self.pin = pin
    }

    mutating func accept(_ message: BrightnessMessage, now: TimeInterval) -> Bool {
        guard message.source == source, message.recipient == recipient, message.pin == pin,
              message.sequence > sequence, message.nits.map({ (0...BrightnessMessage.maximumNits).contains($0) }) ?? true else { return false }
        sequence = message.sequence
        received = now
        value = message.nits
        return true
    }

    func current(now: TimeInterval) -> Int? {
        guard let received, now >= received, now - received < 12 else { return nil }
        return value
    }
}
