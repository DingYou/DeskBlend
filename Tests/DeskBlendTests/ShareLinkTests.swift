import Foundation
import Testing
@testable import DeskBlend

@Suite @MainActor struct ShareLinkTests {
    @Test func legacyHelloAndBinaryFrames() throws {
        let id = UUID()
        let v1 = Packet.hello(version: 1, name: "Mac", kind: .wifi, known: false, token: id)
        #expect(!String(decoding: try JSONEncoder().encode(v1), as: UTF8.self).contains("exchange"))
        #expect(try JSONDecoder().decode(Packet.self, from: JSONEncoder().encode(v1)) == v1)
        let block = Data(repeating: 245, count: SharePacket.chunkSize)
        for message: SharePacket in [.bind(id, UUID(), UUID()), .bytes(id, block), .cancel(id, .cancelled)] {
            let bytes = try message.encode()
            let size = try SharePacket.payloadSize(bytes.prefix(4))
            #expect(size == bytes.count - 4)
            #expect(try SharePacket.decode(bytes.dropFirst(4)) == message)
        }
        #expect(throws: (any Error).self) { try SharePacket.bytes(id, Data()).encode() }
        #expect(throws: (any Error).self) { try SharePacket.bytes(id, block + Data([1])).encode() }
        #expect(throws: (any Error).self) { try SharePacket.decode(Data([1, 0])) }
        #expect(throws: (any Error).self) { try SharePacket.payloadSize(Data([0xff, 0xff, 0xff, 0xff])) }
        #expect(throws: (any Error).self) { try SharePacket.payloadSize(Data(repeating: 0, count: 4)) }
    }

    @Test func needsPairedActiveRouteAndCommonSwitches() async throws {
        let f = try PairFixture()
        let a = ShareLink(links: f.a), b = ShareLink(links: f.b)
        defer { f.stop() }
        var messages = [SharePacket]()
        b.receive = { messages.append($0) }
        a.set(.init(clipboard: true, files: false))
        b.set(.init(clipboard: false, files: true))
        try await f.connect()
        #expect(!a.ready && !b.ready && a.remote == nil)
        try await f.pair()
        try await eventually { a.remote != nil && b.remote != nil }
        #expect(!a.ready && !b.ready)
        b.set(.init(clipboard: true, files: true))
        try await eventually { a.ready && b.ready }
        #expect(a.effective.clipboard && !a.effective.files && a.effective == b.effective)
        let block = SharePacket.bytes(UUID(), Data(repeating: 42, count: SharePacket.chunkSize))
        try await a.send(block)
        try await eventually { messages == [block] }
        let change = ShareOptions(clipboard: false, files: true)
        a.set(change)
        #expect(!a.ready)
        try await eventually { a.ready && b.ready && a.effective == change && b.effective == change }
        b.set(.off)
        try await eventually { !a.ready && !b.ready }
        #expect(f.a.online != nil && f.b.online != nil)
        await #expect(throws: (any Error).self) { try await a.send(block) }
    }

    @Test func disableOnDisconnectAndForget() async throws {
        let f = try PairFixture()
        defer { f.stop() }
        let a = ShareLink(links: f.a), b = ShareLink(links: f.b)
        a.set(.init(clipboard: true, files: true))
        b.set(.init(clipboard: true, files: true))
        try await f.connect()
        try await f.pair()
        try await eventually { a.ready && b.ready }
        let old = a.generation
        f.a.disconnectCurrent()
        #expect(!a.ready)
        try await eventually { !b.ready }
        try await f.connect()
        try await eventually { a.ready && b.ready }
        #expect(a.generation != old)
        f.b.forget()
        try await eventually { !a.ready && !b.ready && f.a.trusted == nil }
    }
}
