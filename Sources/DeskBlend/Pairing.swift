import Foundation
import CryptoKit

enum PairError: Error { case invalidTranscript, invalidOrder, rejected, expired }

/// Both sides commit to a fresh random secret before either side reveals it.
/// The comparison binds the two TLS public keys, attempt UUID and both nonces.
/// A failed/replaced connection discards this whole state.
struct Pairing {
    let id: UUID
    let local: String
    let peer: String
    let deadline: TimeInterval
    private let secret: Data
    private var remoteCommitment: Data?
    private var transcript: Data?
    private(set) var approved = false
    private(set) var peerAccepted = false
    var complete: Bool { approved && peerAccepted && transcript != nil }

    init(id: UUID, local: String, peer: String, now: TimeInterval) {
        self.id = id
        self.local = local
        self.peer = peer
        deadline = now + 60
        secret = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
    }

    private func hash(_ label: String, _ first: String, _ second: String, _ material: Data) -> Data {
        let context = "DeskBlend/1/\(label)/\(id.uuidString)/\(first)/\(second)/"
        return Data(SHA256.hash(data: Data(context.utf8) + material))
    }
    var commitment: Data { hash("commit", local, peer, secret) }
    var code: String? {
        guard let transcript else { return nil }
        let bits = transcript.prefix(8).reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
        return String(format: "%08llu", bits % 100_000_000)
    }
    func expired(now: TimeInterval) -> Bool { now >= deadline }
    mutating func receive(commitment: Data) throws -> Data {
        guard remoteCommitment == nil, commitment.count == 32 else { throw PairError.invalidOrder }
        remoteCommitment = commitment
        return secret
    }
    mutating func reveal(_ nonce: Data) throws {
        guard transcript == nil, nonce.count == 32, let remoteCommitment,
              hash("commit", peer, local, nonce) == remoteCommitment else { throw PairError.invalidTranscript }
        transcript = local < peer ? hash("check", local, peer, secret + nonce) : hash("check", peer, local, nonce + secret)
    }
    mutating func approve() throws -> Data {
        guard let transcript, !approved else { throw PairError.invalidOrder }
        approved = true
        return hash("agreed", local, peer, transcript)
    }
    mutating func peerApproved(_ digest: Data) throws {
        guard let transcript, !peerAccepted, hash("agreed", peer, local, transcript) == digest else {
            throw PairError.invalidTranscript
        }
        peerAccepted = true
    }
}

struct CableNoticeGate {
    private var seen: Set<String> = []
    mutating func insert(pin: String, route: LinkKind) -> Bool {
        route.isDirect && seen.insert(pin).inserted
    }
    mutating func prune(active: Set<String>) { seen.formIntersection(active) }
}
