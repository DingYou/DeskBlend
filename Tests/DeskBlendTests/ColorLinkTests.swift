import CryptoKit
import Foundation
import Testing
@testable import DeskBlend

@MainActor @Suite struct ColorLinkTests {
    private enum Legacy: Codable, Equatable {
        case hello(version: Int, name: String, kind: LinkKind, known: Bool, token: UUID, exchange: Int?, access: Int?)
    }

    @Test func realHelloAddsOnlyAnOptionalCapability() async throws {
        let node = Connections(name: "node", vault: MemoryVault(), localTest: true)
        let peer = try DeviceIdentity(key: P256.Signing.PrivateKey())
        var port: UInt16?
        var greeting: Packet?
        let other = Transport(identity: peer, mode: .auto, localTest: true) { event in
            switch event {
            case .listening(let p): port = p
            case .received(_, let message, _):
                if case .hello = message { greeting = message }
            default: break
            }
        }
        defer { other.stop(); node.stop() }
        other.start()
        node.start(try DeviceIdentity(key: P256.Signing.PrivateKey()), mode: .auto)
        try await eventually { port != nil && node.port != nil }
        node.connectTest(port: try #require(port))
        try await eventually { greeting != nil }
        let bytes = try JSONEncoder().encode(try #require(greeting))
        let old = try JSONDecoder().decode(Legacy.self, from: bytes)
        let data = try JSONSerialization.jsonObject(with: bytes) as? [String: [String: Any]]
        #expect(data?["hello"]?["colorSync"] as? Int == 1)
        #expect(data?["hello"]?["brightnessSync"] as? Int == 2)
        #expect(data?["hello"]?["audio"] as? Int == 1)
        if case .hello(let version, let name, let kind, let known, let nonce, let share, let access) = old {
            #expect(version == 1 && name == "node" && kind == .loopback && !known && share == 1 && access == 1)
            let previous = try JSONDecoder().decode(Packet.self, from: JSONEncoder().encode(old))
            #expect(previous == .hello(version: 1, name: "node", kind: .loopback, known: false, token: nonce,
                                       exchange: 1, access: 1))
        }
    }

    @Test func onlyTheTrustedCurrentDesktopCanExchangeSamples() async throws {
        let pair = try PairFixture()
        defer { pair.stop() }
        var received: [ColorSignal] = []
        pair.b.onColorSignal = { received.append($0) }
        let offer = ColorSignal.offer(.init(role: .source, hasSensor: true))
        try await pair.connect()
        #expect(!pair.a.supportsColorSync && !pair.b.supportsColorSync)
        pair.a.publish(.colorSync(offer))
        try await pair.pair()
        #expect(pair.a.supportsColorSync && pair.b.supportsColorSync && received.isEmpty)
        pair.a.publish(.colorSync(offer))
        try await eventually { received == [offer] }
        pair.b.desktopAllowed = false
        #expect(!pair.b.supportsColorSync)
        pair.a.publish(.colorSync(offer))
        var barrier = false
        pair.b.onAccessSignal = { _ in barrier = true }
        pair.a.publish(.access(.query))
        try await eventually { barrier }
        #expect(received == [offer])
        pair.b.desktopAllowed = true
        let light = ColorSignal.sample(.init(source: UUID(), recipient: UUID(), pin: try #require(pair.a.localPin),
                                             sequence: 1, value: .reading(.init(lux: 320, cct: 3840))))
        pair.a.publish(.colorSync(light))
        try await eventually { received == [offer, light] }
        pair.a.forget()
        try await eventually { pair.b.trusted == nil }
        #expect(!pair.a.supportsColorSync && !pair.b.supportsColorSync)
    }

    @Test func roleElectionHasNoDependencyOnKeyboardControlOrSide() {
        let auto = ColorOffer(role: .automatic, hasSensor: true)
        let mini = ColorOffer(role: .automatic, hasSensor: false)
        let receiver = ColorOffer(role: .receiver, hasSensor: true)
        let forced = ColorOffer(role: .source, hasSensor: true)
        func winner(_ left: ColorOffer, _ right: ColorOffer, _ expected: String?) {
            #expect(left.source(pin: "a", peer: right, peerPin: "z") == expected)
            #expect(right.source(pin: "z", peer: left, peerPin: "a") == expected)
        }
        winner(mini, auto, "z")
        winner(auto, mini, "a")
        winner(auto, auto, "a")
        winner(auto, forced, "z")
        winner(receiver, receiver, nil)
        winner(mini, mini, nil)
        winner(forced, forced, nil)
        winner(auto, .init(role: nil, hasSensor: true), nil)
        winner(auto, .init(role: .source, hasSensor: false), nil)
    }

    @Test func receiverRejectsOldSessionsWrongIdentityReplaysAndBadValues() {
        let source = UUID(), recipient = UUID()
        var inbox = ColorInbox(source: source, recipient: recipient, pin: "a")
        let light = AmbientLight(lux: 320, cct: 3840)
        func message(_ n: UInt64, from id: UUID? = nil, to target: UUID? = nil,
                     pin: String = "a", value: AmbientSample = .reading(.init(lux: 320, cct: 3840))) -> ColorMessage {
            .init(source: id ?? source, recipient: target ?? recipient, pin: pin, sequence: n, value: value)
        }
        func accept(_ message: ColorMessage, now: Double) -> Bool { inbox.accept(message, now: now) }
        #expect(!accept(message(42, from: UUID()), now: 3))
        #expect(!accept(message(42, to: UUID()), now: 3))
        #expect(!accept(message(42, pin: "b"), now: 3))
        #expect(!accept(message(42, value: .reading(.init(lux: 1, cct: 700))), now: 3))
        #expect(accept(message(2), now: 4))
        #expect(!accept(message(1), now: 10))
        #expect(!accept(message(2), now: 15))
        #expect(inbox.current(now: 15.9)?.light == light)
        #expect(inbox.current(now: 16) == nil)
        #expect(accept(message(3, value: .dark), now: 17))
        #expect(inbox.current(now: 17) == .dark)
    }

    @Test(arguments: [nil, 2] as [Int?])
    func unnegotiatedPeersStillExchangeTheOldMessagesOnly(_ version: Int?) async throws {
        let peer = try DeviceIdentity(key: P256.Signing.PrivateKey())
        let vault = MemoryVault()
        vault.record = .init(pin: peer.pin, name: "Previous")
        let node = Connections(name: "New", vault: vault, localTest: true)
        var port: UInt16?
        var wire: Transport?
        var socket: UUID?
        var sent = false, accepted = false, access = false, site = false
        node.onColorSignal = { _ in accepted = true }
        node.onBrightnessSignal = { _ in accepted = true }
        node.onAccessSignal = { _ in access = true }
        wire = Transport(identity: peer, mode: .auto, localTest: true) { event in
            switch event {
            case .listening(let p): port = p
            case .opened(let id, _, _):
                socket = id
                wire?.send(.hello(version: 1, name: "Previous", kind: .loopback, known: true,
                                  token: id, exchange: 1, access: 1, colorSync: version, brightnessSync: version == nil ? nil : 1), to: id)
            case .received(let id, .ping(let token), _): wire?.send(.pong(token), to: id)
            case .received(_, .colorSync, _), .received(_, .brightnessSync, _): sent = true
            case .received(_, .site, _): site = true
            default: break
            }
        }
        defer { wire?.stop(); wire = nil; node.stop() }
        wire?.start()
        node.start(try DeviceIdentity(key: P256.Signing.PrivateKey()), mode: .auto)
        try await eventually { node.port != nil && port != nil }
        node.connectTest(port: try #require(port))
        try await eventually { node.online != nil }
        let id = try #require(socket)
        let signal = Packet.colorSync(.offer(.init(role: .automatic, hasSensor: true)))
        node.publish(signal)
        let brightness = Packet.brightnessSync(.offer(.init(role: .automatic, hasSensor: true)))
        node.publish(brightness)
        wire?.send(brightness, to: id)
        node.publish(.site([Monitor("a", 0, 0, 100, 100)], ready: false))
        wire?.send(signal, to: id)
        wire?.send(.access(.query), to: id)
        try await eventually { site && access }
        #expect(!sent && !accepted && !node.supportsColorSync && !node.supportsBrightnessSync)
        #expect(node.supportsExchange && node.supportsAccess && node.online != nil)
    }
}
