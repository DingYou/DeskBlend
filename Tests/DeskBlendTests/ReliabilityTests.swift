import Foundation
import Testing
@testable import DeskBlend

@Suite @MainActor struct ReliabilityTests {
    @Test func retryAfterConcurrentInvitations() async throws {
        let pair = try PairFixture()
        defer { pair.stop() }
        try await pair.connect()
        pair.a.request(try #require(pair.b.localPin))
        pair.b.request(try #require(pair.a.localPin))
        try await eventually { pair.a.confirmation?.code != nil && pair.b.confirmation?.code != nil }
        #expect(pair.a.confirmation?.code == pair.b.confirmation?.code)
        pair.a.approve()
        pair.b.approve()
        try await eventually { pair.a.online != nil && pair.b.online != nil }
    }

    @Test func permissionsRevokedDuringTransfer() {
        let f = SessionFixture()
        f.begin()
        f.send(.init(.key(code: 58, action: .flags, keyboard: 40, repeated: false), flags: 0x80020))
        f.send(.init(.key(code: 14, action: .down, keyboard: 40, repeated: false), flags: 0x80020))
        f.b.configure(layout: SessionFixture.desk.mirrored(), enabled: false, now: f.t)
        f.deliver()
        #expect(f.a.role == .local && f.b.role == .local)
        #expect(!f.da.parked)
        #expect(f.db.frames.suffix(2).first == .init(.key(code: 14, action: .up, keyboard: 40, repeated: false)))
        #expect(f.db.frames.last == .init(.key(code: 58, action: .flags, keyboard: 40, repeated: false)))
    }

    @Test func pairedControlRequiresFreshHandshakeAfterPathLoss() async throws {
        let pair = try PairFixture()
        defer { pair.stop() }
        try await pair.connect()
        try await pair.pair()
        let screen = [Monitor("sample", 0, 0, 1440, 900)]
        var delivered = 0
        pair.b.onSite = { _, _ in delivered += 1 }
        pair.a.publish(.site(screen, ready: true))
        try await eventually { delivered == 1 }
        pair.a.disconnectCurrent()
        pair.a.publish(.site(screen, ready: false))
        try await eventually { pair.b.online == nil }
        try await pair.connect()
        try await eventually { pair.b.online != nil }
        pair.a.publish(.site(screen, ready: false))
        try await eventually { delivered > 1 }
        #expect(delivered == 2)
    }

    @Test func ackHapticIsOptInAndNotRepeated() {
        let f = SessionFixture()
        f.begin()
        let pressed = InputFrame(.gesture(.init(type: 29, subtype: 32, phase: 2, fields: [143: 2, 148: 0.75])))
        let lifted = InputFrame(.gesture(.init(type: 29, subtype: 32, phase: 4, fields: [143: 0])))
        f.send(pressed)
        f.send(lifted)
        #expect(f.da.haptics == 0)
        f.a.haptics = true
        f.send(pressed)
        f.send(pressed)
        f.send(lifted)
        #expect(f.da.haptics == 1)
    }

    @Test func oldRequestAndEventsDoNotReenter() throws {
        let f = SessionFixture()
        f.a.takeOver(now: f.t)
        let original = try #require(f.fromA.first)
        f.deliver()
        let down = InputFrame(.button(index: 0, down: true, count: 1, pressure: 1))
        _ = f.a.local(down, at: .zero, now: f.t)
        let originalEvent = try #require(f.fromA.first)
        f.deliver()
        f.b.receive(originalEvent, now: f.t)
        #expect(f.db.frames.filter { $0 == down }.count == 1)
        f.b.stop(now: f.t)
        f.deliver()
        f.b.receive(original, now: f.t)
        #expect(f.b.role == .local)
        f.t += 0.5
        f.begin()
        f.b.receive(originalEvent, now: f.t)
        #expect(f.db.frames.filter { $0 == down }.count == 1)
    }

    @Test func guardedDataShapes() throws {
        let foreign = TouchPayload(kind: 3, phase: 0, values: [])
        #expect(!foreign.valid())
        let nested = TouchPayload(kind: 0, phase: 1, values: [], children: [foreign])
        #expect(!nested.valid())
        let overflow = TouchPayload(kind: 11, phase: 2, values: .init(repeating: 0, count: 32))
        #expect(!overflow.valid())
        let huge = Packet.hello(version: 1, name: String(repeating: "x", count: 33_000), kind: .usb, known: true, token: UUID())
        #expect(throws: WireError.self) { try WireCodec.encode(huge) }
    }

    @Test func validServiceNameAndBonjourCollisionSuffix() {
        let raw = "db-" + String(repeating: "9", count: 24)
        #expect(Transport.advertisementID(raw) == raw)
        #expect(Transport.advertisementID(raw + " (2)") == raw)
        #expect(Transport.advertisementID(raw + " fake") == nil)
        #expect(Transport.advertisementID(raw + "b") == nil)
        #expect(Transport.advertisementID("db-xx") == nil)
    }
}
