import CryptoKit
import Foundation
import LoginKit
import Testing
@testable import DeskBlend

@Suite @MainActor
struct LoginTransportTests {
    @Test func boundedFramesAndDirection() throws {
        let token = UUID()
        let bytes = try LoginWire.frame(.open(token, UUID()))
        #expect(bytes.count < 1024)
        #expect(LoginWire.length(Data(bytes.prefix(2))) == bytes.count - 2)
        #expect(LoginWire.length(Data([0, 0])) == nil)
        #expect(LoginWire.length(Data([4, 1])) == nil)
        #expect(LoginWire.length(Data([1])) == nil)
        #expect(LoginWire.decode(Data(bytes.dropFirst(2)), atServer: true) != nil)
        #expect(LoginWire.decode(Data(bytes.dropFirst(2)), atServer: false) == nil)
        let ordinary = try JSONEncoder().encode(Packet.ping(53))
        #expect(LoginWire.decode(ordinary, atServer: true) == nil)
        #expect(LoginWire.decode(Data(repeating: 1, count: 1200), atServer: false) == nil)
    }

    @Test func pinnedLoginChannelWithRealTLS() async throws {
        let host = try DeviceIdentity(key: .init())
        let user = try DeviceIdentity(key: .init())
        let server = LoginTransport(identity: host, pin: user.pin, mode: .auto, server: true, localTest: true)
        let client = LoginTransport(identity: user, pin: host.pin, mode: .auto, server: false, localTest: true)
        defer { client.stop(); server.stop() }
        let control = LoginControl(), receiver = LoginReceiver()
        var posted = 0
        receiver.allowed = { .loginWindow }
        receiver.localActivity = { false }
        receiver.post = { _ in posted += 1; return true }
        control.focused = { true }
        receiver.send = { [weak server] in server?.send($0) }
        control.send = { [weak client] in client?.send($0) }
        server.changed = { connected in
            if connected { receiver.announce(now: 0) } else { receiver.reset() }
        }
        client.changed = { if !$0 { control.reset() } }
        server.message = { receiver.receive($0, now: 0.1) }
        client.message = { control.receive($0, now: 0.1) }
        server.start()
        try await eventually { server.port != nil }
        client.start(testPort: server.port)
        try await eventually { control.offer?.surface == .loginWindow }
        #expect(server.connected && client.connected && !control.engaged)
        control.begin(now: 0.1)
        try await eventually { control.active }
        control.perform(.key(48, 0), now: 0.2)
        try await eventually { posted == 1 }
        client.stop()
        try await eventually { !receiver.active && !server.connected }
        #expect(!control.active && control.offer == nil)
    }

    @Test func mismatchedIdentitiesNeverReachController() async throws {
        for side in [true, false] {
            let host = try DeviceIdentity(key: .init())
            let user = try DeviceIdentity(key: .init())
            let other = try DeviceIdentity(key: .init())
            let server = LoginTransport(identity: host, pin: side ? user.pin : other.pin, mode: .auto,
                                        server: true, localTest: true)
            let client = LoginTransport(identity: user, pin: side ? other.pin : host.pin, mode: .auto,
                                        server: false, localTest: true)
            defer { client.stop(); server.stop() }
            var messages = 0
            client.message = { _ in messages += 1 }
            server.message = { _ in messages += 1 }
            server.start()
            try await eventually { server.port != nil }
            client.start(testPort: server.port)
            try await eventually { client.failures > 0 || server.failures > 0 }
            try await eventually { !server.connected && !client.connected }
            #expect(messages == 0)
        }
    }
}
