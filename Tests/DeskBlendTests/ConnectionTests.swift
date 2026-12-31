import CryptoKit
import Foundation
import Network
import Security
import Testing
@testable import DeskBlend

@Suite struct ConnectionTests {
    private let a = String(repeating: "a", count: 64)
    private let b = String(repeating: "b", count: 64)

    @Test func persistentKeyAndEphemeralCert() throws {
        let key = P256.Signing.PrivateKey()
        let one = try DeviceIdentity(key: key)
        let two = try DeviceIdentity(key: P256.Signing.PrivateKey(rawRepresentation: key.rawRepresentation))
        #expect(one.pin == two.pin)
        #expect(one.pin.count == 64)
        #expect(one.serviceName == "db-" + one.pin.prefix(24))
        #expect(Transport.advertisementID(one.serviceName) == one.serviceName)
        #expect(Transport.advertisementID("mc-" + one.pin.prefix(24)) == nil)
        #expect(one.pin != (try DeviceIdentity(key: P256.Signing.PrivateKey())).pin)
        var cert: SecCertificate?
        #expect(SecIdentityCopyCertificate(one.identity, &cert) == errSecSuccess)
        #expect(DeviceIdentity.pin(for: try #require(cert)) == one.pin)
    }

    func begin() throws -> (Pairing, Pairing) {
        let id = UUID()
        var alice = Pairing(id: id, local: a, peer: b, now: 100)
        var bob = Pairing(id: id, local: b, peer: a, now: 100)
        let aliceCommit = alice.commitment
        let bobCommit = bob.commitment
        let aSecret = try alice.receive(commitment: bobCommit)
        let bSecret = try bob.receive(commitment: aliceCommit)
        try alice.reveal(bSecret)
        try bob.reveal(aSecret)
        return (alice, bob)
    }

    @Test func doubleConsentAndFreshDisplayCode() throws {
        var (alice, bob) = try begin()
        #expect(alice.code?.count == 8)
        #expect(alice.code == bob.code)
        #expect(!alice.complete)
        let digestA = try alice.approve()
        try bob.peerApproved(digestA)
        #expect(!bob.complete && !alice.complete)
        let digestB = try bob.approve()
        try alice.peerApproved(digestB)
        #expect(alice.complete && bob.complete)
        let (next, _) = try begin()
        #expect(next.commitment != alice.commitment)
        #expect(throws: PairError.self) { try alice.peerApproved(digestB) }
    }

    @Test func noDowngradeOrReplay() throws {
        var first = Pairing(id: UUID(), local: a, peer: b, now: 0)
        #expect(throws: PairError.self) { try first.approve() }
        #expect(throws: PairError.self) { try first.reveal(Data(repeating: 0, count: 32)) }
        #expect(throws: PairError.self) { try first.receive(commitment: Data()) }
        let (other, _) = try begin()
        _ = try first.receive(commitment: other.commitment)
        #expect(throws: PairError.self) { try first.reveal(Data(repeating: 1, count: 32)) }
        #expect(first.expired(now: 61))
        var (alice, bob) = try begin()
        _ = try alice.approve()
        let (second, _) = try begin()
        var wrong = second
        let approval = try wrong.approve()
        #expect(throws: PairError.self) { try bob.peerApproved(approval) }
        #expect(!bob.complete)
    }

    @Test func monotonicRTTAndTimeouts() throws {
        var meter = Latency()
        for n in 1...20 {
            let now = Double(n)
            let tokenValue = meter.due(now: now)
            let token = try #require(tokenValue)
            #expect(meter.due(now: now + 0.5) == nil)
            #expect(meter.reply(token, now: now + Double(n) / 1000) == true)
            #expect(!meter.reply(token, now: now + 0.1) == true)
        }
        #expect(abs((meter.median ?? 0) - 10.5) < 0.0001)
        #expect(abs((meter.p95 ?? 0) - 19) < 0.0001)
        let staleValue = meter.due(now: 21)
        let stale = try #require(staleValue)
        meter.advance(now: 24)
        #expect(meter.timeouts == 1)
        #expect(meter.current(now: 24) == nil)
        #expect(!meter.reply(stale, now: 24.01) == true)
        meter.advance(now: 85)
        #expect(meter.samples.isEmpty && meter.p95 == nil)
        #expect(meter.timeouts == 0)
        let newValue = meter.due(now: 86)
        let new = try #require(newValue)
        meter = Latency()
        #expect(!meter.reply(new, now: 86.01) == true)
        #expect(meter.current(now: 86.01) == nil)
    }

    @Test func cableNoticeOnlyOncePerAttachment() {
        var gate = CableNoticeGate()
        #expect(!gate.insert(pin: a, route: .wifi) == true)
        #expect(gate.insert(pin: a, route: .usb) == true)
        #expect(!gate.insert(pin: a, route: .usb) == true)
        #expect(!gate.insert(pin: a, route: .thunderbolt) == true)
        gate.prune(active: [])
        #expect(gate.insert(pin: a, route: .thunderbolt) == true)
    }

    @Test func lateReplyOrTimeoutCannotOverwriteNewerReading() throws {
        for missing in [true, false] {
            var meter = Latency()
            let first = meter.due(now: 0)
            let second = meter.due(now: 1)
            let older = try #require(first)
            let newer = try #require(second)
            let tookLatest = meter.reply(newer, now: 1.005)
            #expect(tookLatest)
            if !missing {
                let tookEarlier = meter.reply(older, now: 1.5)
                #expect(tookEarlier)
            }
            meter.advance(now: 2.2)
            #expect(meter.samples.count == 2)
            #expect(meter.timeouts == (missing ? 1 : 0))
            #expect(abs((meter.current(now: 2.2) ?? 0) - 5) < 0.001)
            #expect(meter.current(now: 4.1) == nil)
            meter.resetWindow()
            #expect(meter.samples.isEmpty && meter.current(now: 4.1) == nil)
        }
    }

    @Test func unsupportedHandoffDoesNotStartPointerControlOrDiscardLaterInput() throws {
        let id = UUID()
        let body = Data("""
        {"input":{"_0":{"request":{"_0":"\(id)","_1":[4,20],"files":{"id":"\(UUID())","items":[{"name":"sample","directory":false}]}}}}}
        """.utf8)
        let extended = withUnsafeBytes(of: UInt32(body.count).bigEndian) { Data($0) } + body
        let pointer = Packet.input(.request(id, CGPoint(x: 4, y: 20)))
        let stop = Packet.input(.stop(id, nil))
        let normal = try WireCodec.encode(pointer) + WireCodec.encode(stop)
        var decoder = WireCodec()
        #expect(try decoder.append(extended + normal) == [pointer, stop])
        #expect(decoder.bufferedBytes == 0)
    }

    @Test func inputStopReasonSurvivesTheWire() throws {
        let id = UUID()
        let packet = Packet.input(.stop(id, nil, reason: ControlEnd.focus.wireValue))
        var decoder = WireCodec()
        #expect(try decoder.append(WireCodec.encode(packet)) == [packet])
    }

    @Test func boundedFramesSurviveChunks() throws {
        let packet = Packet.ping(2345)
        let encoded = try WireCodec.encode(packet)
        var decoder = WireCodec()
        #expect(try decoder.append(encoded.prefix(3)).isEmpty)
        #expect(try decoder.append(encoded.dropFirst(3) + encoded) == [packet, packet])
        #expect(throws: WireError.self) { try decoder.append(Data([0xff, 0xff, 0xff, 0xff])) }
        var bad = WireCodec()
        #expect(throws: WireError.self) { try bad.append(Data([0, 0, 0, 0])) }
    }
}
