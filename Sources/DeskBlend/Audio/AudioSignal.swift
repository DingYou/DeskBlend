import CryptoKit
import Foundation

enum AudioSide: String, CaseIterable, Codable, Sendable {
    case output, input

    var channels: Int { self == .output ? 2 : 1 }
    var bytesPerPacket: Int { 480 * channels * MemoryLayout<Int16>.size }
}

struct AudioDevice: Codable, Equatable, Identifiable, Sendable {
    enum Kind: String, Codable, Sendable { case builtIn, bluetooth, other }
    let id: String
    let owner: String
    let name: String
    let kind: Kind
    let side: AudioSide

    init(uid: String, name: String, kind: Kind, owner: String, side: AudioSide) {
        // UIDs can contain Bluetooth addresses. Send an opaque, owner-scoped reference.
        let key = Data("\(owner):\(side.rawValue):\(uid)".utf8)
        self.id = SHA256.hash(data: key).prefix(16).map { String(format: "%02x", $0) }.joined()
        self.owner = owner
        self.name = Self.clean(name)
        self.kind = kind
        self.side = side
    }

    private static func clean(_ name: String) -> String {
        let safe = name.unicodeScalars.filter {
            !CharacterSet.controlCharacters.contains($0) && !(0x202A...0x202E).contains($0.value) &&
                !(0x2066...0x2069).contains($0.value)
        }
        let text = String(String.UnicodeScalarView(safe.prefix(48))).trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? "音频设备" : text
    }

    fileprivate var priority: Int {
        let label = name.lowercased().filter { !$0.isWhitespace }
        if kind == .bluetooth && label.contains("airpods") { return label.contains("pro") ? 0 : 1 }
        if kind == .builtIn { return label.contains("macbook") ? 2 : 3 }
        return 4
    }

    var valid: Bool {
        id.utf8.count == 32 && id.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) } &&
            name == Self.clean(name)
    }
}

/// Only device preferences converge. Consent, mic access, and gain belong
/// to the local Mac and are never adopted from the peer.
struct AudioPolicy: Codable, Equatable, Sendable {
    private(set) var primary: AudioDevice?
    private(set) var backup: AudioDevice?
    private(set) var revision: UInt64 = 0
    private(set) var editor = ""

    mutating func edit(primary: AudioDevice?, backup: AudioDevice?, editor: String) {
        self.primary = primary
        self.backup = backup?.id == primary?.id ? nil : backup
        revision += 1
        self.editor = editor
    }

    func newest(_ other: Self) -> Self {
        (revision, editor) < (other.revision, other.editor) ? other : self
    }

    func choose(_ candidates: [AudioDevice]) -> AudioDevice? {
        // Both Macs see a different enumeration order. Never resolve a tie
        // by choosing the first local endpoint or a transient HAL object ID.
        let ordered = candidates.sorted { ($0.priority, $0.id) < ($1.priority, $1.id) }
        func connected(_ choice: AudioDevice) -> AudioDevice? {
            ordered.first { $0.id == choice.id && $0.owner == choice.owner }
        }
        if let primary {
            if let device = connected(primary) { return device }
        } else if let pods = ordered.first(where: { $0.priority < 2 }) { return pods }
        if let backup { return connected(backup) }
        return ordered.first { $0.kind == .builtIn }
    }

    func valid(from owner: String, peer: String, side: AudioSide) -> Bool {
        guard revision < UInt64.max / 2, (revision == 0 ? editor.isEmpty : [owner, peer].contains(editor)) else {
            return false
        }
        return [primary, backup].compactMap { $0 }.allSatisfy {
            $0.valid && $0.side == side && [owner, peer].contains($0.owner)
        }
    }
}

struct AudioOffer: Codable, Equatable, Sendable {
    let id: UUID
    var policy: AudioPolicy
    let devices: [AudioDevice]
    enum State: String, Codable, Sendable { case idle, active, failed }
    var muted = false
    var state: State = .idle

    func valid(from owner: String, peer: String, side: AudioSide) -> Bool {
        devices.count <= 24 && Set(devices.map(\.id)).count == devices.count &&
            devices.allSatisfy { $0.valid && $0.side == side && $0.owner == owner } &&
            policy.valid(from: owner, peer: peer, side: side) && (!muted || side == .input)
    }
}

enum AudioSignal: Codable, Equatable, Sendable {
    case options(AudioSide, AudioOffer?)
    case listen(AudioSide, sender: UUID, receiver: UUID, device: String, port: UInt16, ticket: UUID)
    case stop
}
