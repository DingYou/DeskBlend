import Foundation

enum Packet: Codable, Equatable, Sendable {
    case hello(version: Int, name: String, kind: LinkKind, known: Bool, token: UUID,
               exchange: Int? = nil, access: Int? = nil, colorSync: Int? = nil, brightnessSync: Int? = nil,
               audio: Int? = nil)
    case audio(AudioSignal)
    case brightnessSync(BrightnessSignal)
    case colorSync(ColorSignal)
    case access(AccessSignal)
    case share(ShareSignal)
    case ping(UInt64)
    case pong(UInt64)
    case offer(UUID, Data)
    case commit(UUID, Data)
    case reveal(UUID, Data)
    case approve(UUID, Data)
    case decline(UUID)
    case established
    case forget
    case site([Monitor], ready: Bool)
    case layout(LayoutUpdate)
    case input(InputCommand)
}

enum WireError: Error {
    case invalidSize, invalidPeer, invalidPath, overload, timeout, protocolViolation, stopped
}

struct WireCodec {
    static let limit = 32_768
    private var buffer = Data()
    private let decoder = JSONDecoder()
    var bufferedBytes: Int { buffer.count }
    static func encode(_ packet: Packet) throws -> Data {
        try encode(packet, using: JSONEncoder())
    }
    static func encode(_ packet: Packet, using encoder: JSONEncoder) throws -> Data {
        let bytes = try encoder.encode(packet)
        guard bytes.count <= limit else { throw WireError.invalidSize }
        var count = UInt32(bytes.count).bigEndian
        return withUnsafeBytes(of: &count) { Data($0) } + bytes
    }
    mutating func append(_ data: Data) throws -> [Packet] {
        buffer.append(data)
        var result: [Packet] = []
        while buffer.count >= 4 {
            let length = buffer.prefix(4).reduce(0) { $0 << 8 | Int($1) }
            guard (1...Self.limit).contains(length) else { throw WireError.invalidSize }
            guard buffer.count >= length + 4 else { break }
            let payload = buffer.dropFirst(4).prefix(length)
            let packet = try decoder.decode(Packet.self, from: payload)
            buffer.removeFirst(4 + length)
            if case .input(.request) = packet {
                // Codable ignores extra arguments. Acknowledge only a plain pointer
                // request, never a partial request from a peer with other capabilities.
                let root = try JSONSerialization.jsonObject(with: payload) as? [String: Any]
                let input = root?["input"] as? [String: Any]
                let command = input?["_0"] as? [String: Any]
                let arguments = command?["request"] as? [String: Any]
                guard arguments?.count == 2 else { continue }
            }
            result.append(packet)
        }
        guard buffer.count <= Self.limit + 4 else { throw WireError.invalidSize }
        return result
    }
}

extension Packet {
    /// Under pressure merge only consecutive undragged moves in the same
    /// session, never across a button, modifier, gesture, phase or heartbeat.
    func combined(with newer: Self) -> Self? {
        guard case .input(.event(let id, let a, let left)) = self,
              case .input(.event(let other, let b, let right)) = newer,
              id == other, a < b, left.flags == right.flags,
              case .move(let start, nil, let p) = left.action,
              case .move(let end, nil, let q) = right.action, p == q, left.valid, right.valid,
              start.x * end.x >= 0, start.y * end.y >= 0,
              start.x * end.x + start.y * end.y > 0 || start == .zero || end == .zero else { return nil }
        let sum = InputFrame(.move(delta: start + end, drag: nil, pressure: p), flags: left.flags)
        return sum.valid ? .input(.event(id, b, sum)) : nil
    }
}
