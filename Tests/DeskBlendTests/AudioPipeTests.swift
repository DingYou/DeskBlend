import Foundation
import Testing
@testable import DeskBlend

@Suite @MainActor struct AudioPipeTests {
    @Test func acknowledgementsReturnExactlyTheReceivedCredit() {
        var pending = 6
        #expect(AudioPipe.acknowledge(Data([3]), pending: &pending))
        #expect(pending == 5)
        #expect(AudioPipe.acknowledge(Data([3, 3, 3, 3]), pending: &pending))
        #expect(pending == 1)
        #expect(AudioPipe.acknowledge(Data([3]), pending: &pending))
        #expect(pending == 0)
        pending = 6
        #expect(AudioPipe.acknowledge(Data(repeating: 3, count: 6), pending: &pending))
        #expect(pending == 0)
    }

    @Test func invalidAcknowledgementsNeverReturnPartialCredit() {
        for (outstanding, bytes) in [(0, Data([3])), (3, Data()), (2, Data([3, 3, 3])),
                                     (4, Data([3, 0, 3])), (3, Data([3, 3, 2])), (1, Data([1]))] {
            var pending = outstanding
            #expect(!AudioPipe.acknowledge(bytes, pending: &pending))
            #expect(pending == outstanding)
        }
    }

    @Test(arguments: AudioSide.allCases)
    func streamsOnlyAfterBindingAndClosesWithThePeer(_ side: AudioSide) async throws {
        let pair = try PairFixture()
        defer { pair.stop() }
        let a = ShareLink(links: pair.a), b = ShareLink(links: pair.b)
        a.set(.init(clipboard: false, files: true))
        b.set(.init(clipboard: false, files: true))
        try await pair.connect()
        try await pair.pair()
        try await eventually { a.ready && b.ready }
        let source = AudioBuffer(side), output = AudioBuffer(side)
        let key = AudioBinding(side: side, sender: UUID(), receiver: UUID(), ticket: UUID())
        var serverEvents: [AudioPipe.Event] = [], clientEvents: [AudioPipe.Event] = []
        let server = try AudioPipe(path: #require(pair.a.audioPath()), binding: key, buffer: output) {
            serverEvents.append($0)
        }
        let client = try AudioPipe(path: #require(pair.b.audioPath()), binding: key, buffer: source) {
            clientEvents.append($0)
        }
        defer { client.close(); server.close() }
        server.start(port: nil)
        try await eventually { !serverEvents.isEmpty }
        guard case .listening(let port) = serverEvents.first else { Issue.record("No audio listener"); return }
        client.start(port: port)
        try await eventually { serverEvents.last == .connected && clientEvents.last == .connected }
        let block = SharePacket.bytes(UUID(), Data(repeating: 27, count: SharePacket.chunkSize))
        var files = 0
        b.receive = { if $0 == block { files += 1 } }
        let transfers = Task { for _ in 0..<32 { try await a.send(block) } }
        for value in 0..<32 {
            let packet = Data(repeating: UInt8(value), count: side.bytesPerPacket)
            #expect(source.push(packet))
            var received: Data?
            try await eventually { received = output.pop(); return received != nil }
            #expect(received == packet)
        }
        try await transfers.value
        try await eventually { files == 32 }
        #expect(source.dropped == 0 && output.dropped == 0)
        server.close()
        try await eventually { clientEvents.last == .failed }
        #expect(a.ready && b.ready)
    }

    @Test func aTicketFromAnEarlierSessionCannotReceiveAudio() async throws {
        let f = try PairFixture()
        defer { f.stop() }
        try await f.connect()
        try await f.pair()
        let key = AudioBinding(side: .input, sender: UUID(), receiver: UUID(), ticket: UUID())
        let old = AudioBinding(side: .input, sender: key.sender, receiver: key.receiver, ticket: UUID())
        var events: [AudioPipe.Event] = []
        let output = AudioBuffer(.input)
        let server = try AudioPipe(path: #require(f.a.audioPath()), binding: key, buffer: output) { events.append($0) }
        let client = try AudioPipe(path: #require(f.b.audioPath()), binding: old, buffer: AudioBuffer(.input)) { _ in }
        defer { client.close(); server.close() }
        server.start(port: nil)
        try await eventually { !events.isEmpty }
        guard case .listening(let port) = events.first else { Issue.record("No audio listener"); return }
        client.start(port: port)
        try await eventually { events.last == .failed }
        #expect(!events.contains(.connected) && output.pop() == nil)
        #expect(f.a.online != nil && f.b.online != nil)
    }

    @Test func batchedSilentAndAudioFramesKeepTheirOrder() async throws {
        let pair = try PairFixture()
        defer { pair.stop() }
        try await pair.connect()
        try await pair.pair()
        let source = AudioBuffer(.input), output = AudioBuffer(.input)
        let key = AudioBinding(side: .input, sender: UUID(), receiver: UUID(), ticket: UUID())
        var serverEvents: [AudioPipe.Event] = [], clientEvents: [AudioPipe.Event] = []
        let server = try AudioPipe(path: #require(pair.a.audioPath()), binding: key, buffer: output) {
            serverEvents.append($0)
        }
        let client = try AudioPipe(path: #require(pair.b.audioPath()), binding: key, buffer: source) {
            clientEvents.append($0)
        }
        defer { client.close(); server.close() }
        server.start(port: nil)
        try await eventually { !serverEvents.isEmpty }
        guard case .listening(let port) = serverEvents.first else { Issue.record("No audio listener"); return }
        client.start(port: port)
        try await eventually { serverEvents.last == .connected && clientEvents.last == .connected }
        let packets = [
            Data(repeating: 0, count: AudioSide.input.bytesPerPacket),
            Data(repeating: 17, count: AudioSide.input.bytesPerPacket),
            Data(repeating: 0, count: AudioSide.input.bytesPerPacket),
            Data(repeating: 33, count: AudioSide.input.bytesPerPacket)
        ]
        for packet in packets { #expect(source.push(packet)) }
        for packet in packets {
            var received: Data?
            try await eventually { received = output.pop(); return received != nil }
            #expect(received == packet)
        }
        #expect(source.dropped == 0 && output.dropped == 0)
    }
}
