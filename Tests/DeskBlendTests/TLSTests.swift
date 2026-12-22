import CryptoKit
import Foundation
import Network
import Testing
@testable import DeskBlend

@MainActor
final class NetworkLog {
    var listening: UInt16?
    var opened: (UUID, String, Route)?
    var latest: Packet?
    var closed = false
    var errors: [String] = []
    func record(_ event: Transport.Event) {
        switch event {
        case .listening(let port): listening = port
        case .opened(let id, let pin, let route): opened = (id, pin, route)
        case .received(_, let packet, _): latest = packet
        case .closed(_, let detail): closed = true; if let detail { errors.append(detail) }
        case .problem(let detail): errors.append(detail)
        default: break
        }
    }
}

@MainActor
func eventually(seconds: Double = 5, sourceLocation: SourceLocation = #_sourceLocation,
                _ test: @MainActor () -> Bool) async throws {
    let start = ContinuousClock.now
    while !test() {
        if ContinuousClock.now - start > .seconds(seconds) {
            Issue.record("Timed out waiting for test condition", sourceLocation: sourceLocation)
            throw WireError.timeout
        }
        try await Task.sleep(for: .milliseconds(10))
    }
}

@Suite @MainActor struct TLSTests {
    @Test func certificatesInBothDirectionsAndRealEcho() async throws {
        let a = try DeviceIdentity(key: P256.Signing.PrivateKey())
        let b = try DeviceIdentity(key: P256.Signing.PrivateKey())
        let logA = NetworkLog(), logB = NetworkLog()
        let client = Transport(identity: a, mode: .auto, localTest: true) { logA.record($0) }
        let server = Transport(identity: b, mode: .auto, localTest: true) { logB.record($0) }
        defer { client.stop(); server.stop() }
        server.start()
        try await eventually { logB.listening != nil || !logB.errors.isEmpty }
        let port = try #require(logB.listening, "\(logB.errors)")
        client.dialLoopback(port: port)
        try await eventually {
            logA.opened != nil && logB.opened != nil || !logA.errors.isEmpty || !logB.errors.isEmpty
        }
        let infoA = try #require(logA.opened, "\(logA.errors) / \(logB.errors)")
        let infoB = try #require(logB.opened, "\(logA.errors) / \(logB.errors)")
        #expect(infoA.1 == b.pin)
        #expect(infoB.1 == a.pin)
        #expect(infoA.2.kind == .loopback)
        #expect(infoB.2.kind == .loopback)
        client.send(.ping(9876), to: infoA.0)
        try await eventually { logB.latest != nil }
        #expect(logB.latest == .ping(9876))
        server.send(.pong(9876), to: infoB.0)
        try await eventually { logA.latest != nil }
        #expect(logA.latest == .pong(9876))
        client.stop()
        try await eventually { logB.closed }
    }

    @Test func rejectSameIdentity() async throws {
        let one = try DeviceIdentity(key: P256.Signing.PrivateKey())
        let logA = NetworkLog(), logB = NetworkLog()
        let client = Transport(identity: one, mode: .auto, localTest: true) { logA.record($0) }
        let server = Transport(identity: one, mode: .auto, localTest: true) { logB.record($0) }
        defer { client.stop(); server.stop() }
        server.start()
        try await eventually { logB.listening != nil }
        client.dialLoopback(port: try #require(logB.listening))
        try await eventually { logA.closed || logB.closed }
        #expect(logA.opened == nil && logB.opened == nil)
    }
}
