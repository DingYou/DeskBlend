import CryptoKit
import Foundation
import Testing
@testable import DeskBlend

final class MemoryVault: PeerStore {
    var record: TrustedPeer?
    var pendingRemoval = false
    var pendingLoginCleanup = false
    var fail = false
    func read() throws -> TrustedPeer? { record }
    func save(_ peer: TrustedPeer?) throws {
        if fail { throw IdentityError.invalid }
        record = peer
    }
}

@MainActor
struct PairFixture {
    let idA: DeviceIdentity
    let idB: DeviceIdentity
    let a: Connections
    let b: Connections
    let vaultA = MemoryVault()
    let vaultB = MemoryVault()
    init() throws {
        a = Connections(name: "Test-A", vault: vaultA, localTest: true)
        b = Connections(name: "Test-B", vault: vaultB, localTest: true)
        idA = try DeviceIdentity(key: P256.Signing.PrivateKey())
        idB = try DeviceIdentity(key: P256.Signing.PrivateKey())
        a.start(idA, mode: .auto)
        b.start(idB, mode: .auto)
    }
    func connect() async throws {
        try await eventually { a.port != nil && b.port != nil }
        a.connectTest(port: try #require(b.port))
        try await eventually {
            (a.online != nil || a.needsPairing != nil || !a.available.isEmpty) &&
            (b.online != nil || b.needsPairing != nil || !b.available.isEmpty)
        }
    }
    func addAgain() async throws {
        if a.state == .idle { a.start(idA, mode: .auto) }
        if b.state == .idle { b.start(idB, mode: .auto) }
        try await connect()
    }
    func offer() async throws {
        a.request(try #require(a.available.first).pin)
        try await eventually { a.confirmation?.code != nil && b.confirmation?.code != nil }
    }
    func pair() async throws {
        try await offer()
        a.approve()
        try await eventually { b.confirmation?.peerAccepted == true }
        #expect(a.online == nil && b.online == nil)
        #expect(vaultA.record == nil && vaultB.record == nil)
        b.approve()
        try await eventually { a.online != nil && b.online != nil }
    }
    func stop() { a.stop(); b.stop() }
}

@Suite @MainActor struct PairFlowTests {
    @Test func twoMacLifecycle() async throws {
        let pair = try PairFixture()
        defer { pair.stop() }
        try await pair.connect()
        #expect(pair.a.online == nil && pair.b.online == nil)
        try await pair.pair()
        #expect(pair.a.confirmation == nil && pair.b.confirmation == nil)
        #expect(pair.a.available.isEmpty && pair.b.available.isEmpty)
        #expect(pair.a.online?.name == "Test-B")
        #expect(pair.vaultA.record?.pin == pair.b.localPin)
        #expect(pair.vaultB.record?.pin == pair.a.localPin)
        try await eventually { pair.a.latency.median != nil && pair.b.latency.median != nil }
        pair.a.disconnectCurrent()
        try await eventually { pair.a.online == nil && pair.b.online == nil }
        #expect(pair.a.latency.samples.isEmpty)
        try await pair.connect()
        try await eventually { pair.a.online != nil && pair.b.online != nil }
        pair.b.forget()
        try await eventually { pair.vaultA.record == nil && pair.vaultB.record == nil }
        #expect(pair.a.online == nil && pair.b.online == nil)
        #expect(pair.a.state == .idle && pair.b.state == .idle)
    }

    @Test func rejectAndInterruptedPairNeverTrust() async throws {
        let pair = try PairFixture()
        defer { pair.stop() }
        try await pair.connect()
        try await pair.offer()
        #expect(pair.a.confirmation?.code == pair.b.confirmation?.code)
        pair.b.decline()
        try await eventually { pair.a.confirmation == nil && pair.b.confirmation == nil }
        #expect(pair.vaultA.record == nil && pair.vaultB.record == nil)
        try await pair.offer()
        pair.b.approve()
        pair.a.stop()
        try await eventually { pair.b.confirmation == nil }
        #expect(pair.vaultA.record == nil && pair.vaultB.record == nil)
        #expect(pair.b.online == nil)
    }

    @Test func changedIdentityIsNotRecognizedByName() async throws {
        let pair = try PairFixture()
        defer { pair.stop() }
        try await pair.connect()
        try await pair.pair()
        let old = pair.a.trusted
        pair.b.stop()
        try await eventually { pair.a.online == nil }
        pair.b.start(try DeviceIdentity(key: P256.Signing.PrivateKey()), mode: .auto)
        try await eventually { pair.b.port != nil }
        pair.a.connectTest(port: try #require(pair.b.port))
        try await eventually { pair.a.error?.contains("身份") == true }
        #expect(pair.a.trusted == old)
        #expect(pair.a.online == nil && pair.b.online == nil)
        #expect(pair.a.available.isEmpty && pair.a.needsPairing == nil)
    }

    @Test func storageFailureDoesNotOpenSession() async throws {
        let pair = try PairFixture()
        defer { pair.stop() }
        try await pair.connect()
        try await pair.offer()
        pair.vaultB.fail = true
        pair.a.approve()
        pair.b.approve()
        try await eventually { pair.b.error != nil }
        #expect(pair.a.online == nil && pair.b.online == nil)
        try await eventually { pair.a.needsPairing != nil && pair.a.confirmation == nil && pair.b.confirmation == nil }
        pair.vaultB.fail = false
        pair.a.request(try #require(pair.a.needsPairing).pin)
        try await eventually { pair.a.confirmation?.code != nil && pair.b.confirmation?.code != nil }
        pair.a.approve()
        pair.b.approve()
        try await eventually { pair.a.online != nil && pair.b.online != nil }
    }

    @Test func failedRevocationBlocksRestartUntilTheStaleKeyIsRemoved() async throws {
        let pair = try PairFixture()
        defer { pair.stop() }
        try await pair.connect()
        try await pair.pair()
        pair.vaultA.fail = true
        pair.a.forget()
        #expect(pair.a.state == .failed)
        #expect(pair.a.online == nil && pair.a.trusted == nil)
        #expect(pair.vaultA.pendingRemoval && pair.vaultA.record != nil)
        let restart = Connections(name: "Retry", vault: pair.vaultA, localTest: true)
        defer { restart.stop() }
        let identity = try DeviceIdentity(key: P256.Signing.PrivateKey())
        restart.start(identity, mode: .auto)
        #expect(restart.state == .failed && restart.port == nil && restart.trusted == nil)
        pair.vaultA.fail = false
        restart.start(identity, mode: .auto)
        try await eventually { restart.port != nil }
        #expect(!pair.vaultA.pendingRemoval && pair.vaultA.record == nil)
        #expect(restart.trusted == nil)
    }

    @Test func remoteRemovalAlsoRevokesLocalConsent() async throws {
        let pair = try PairFixture()
        defer { pair.stop() }
        try await pair.connect()
        try await pair.pair()
        var revoked = 0
        pair.a.onTrustRevoked = { revoked += 1 }
        pair.vaultA.fail = true
        pair.b.forget()
        try await eventually { pair.a.state == .failed }
        #expect(revoked == 1 && pair.a.online == nil && pair.a.trusted == nil)
        #expect(pair.vaultA.pendingRemoval)
    }
}
