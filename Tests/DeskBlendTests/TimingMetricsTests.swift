import CryptoKit
import Foundation
import Observation
import Synchronization
import Testing
@testable import DeskBlend

@Suite @MainActor struct TimingMetricsTests {
    @Test func stagesUseOneClockAndExpireIndependently() throws {
        let metrics = TimingMetrics()
        let send = ProbeSend(start: 1, encoding: 1.001, submitted: 1.004)
        metrics.probe(send, receipt: .init(arrived: 1.011, decoded: 1.012), handled: 1.015)
        let snapshot = metrics.summary(now: 1.1)
        #expect(snapshot[.queue]?.median == 1)
        #expect(snapshot[.encoding]?.median == 3)
        #expect(snapshot[.exchange]?.median == 7)
        #expect(snapshot[.decoding]?.median == 1)
        #expect(snapshot[.dispatch]?.median == 3)
        #expect(snapshot[.post] == nil)
        metrics.record(.post, from: 2, to: 2.007)
        metrics.record(.post, from: 2, to: 2.001)
        metrics.record(.post, from: 2, to: 1)
        let after = metrics.summary(now: 61.1)
        #expect(after.count == 1)
        #expect(after[.post]?.count == 2)
        #expect(after[.post]?.median == 4)
        #expect(after[.post]?.p95 == 7)
        #expect(metrics.summary(now: 62.1).isEmpty)
    }

    @Test func uncongestedMovesPreserveTheIntermediatePoint() async throws {
        let pair = try PairFixture()
        defer { pair.stop() }
        try await pair.connect()
        try await pair.pair()
        var received: [InputCommand] = []
        pair.b.onInput = { received.append($0) }
        let id = UUID()
        let right = InputCommand.event(id, 1, .init(.move(delta: .init(x: 5, y: 0), drag: nil, pressure: 0)))
        let down = InputCommand.event(id, 2, .init(.move(delta: .init(x: 0, y: 4), drag: nil, pressure: 0)))
        pair.a.publish(.input(right))
        pair.a.publish(.input(down))
        // A merged diagonal has the same endpoint and final sequence number.
        try await eventually {
            if case .event(_, 2, _) = received.last { return true }
            return false
        }
        #expect(received == [right, down])
    }

    @Test func queuedBatchesKeepReadingWhileMainIsBusy() async throws {
        let a = try DeviceIdentity(key: P256.Signing.PrivateKey())
        let b = try DeviceIdentity(key: P256.Signing.PrivateKey())
        let log = NetworkLog(), other = NetworkLog()
        var values = [UInt64]()
        let server = Transport(identity: a, mode: .auto, localTest: true) { event in
            log.record(event)
            if case .received(_, .ping(let value), _) = event { values.append(value) }
        }
        let client = Transport(identity: b, mode: .auto, localTest: true) { other.record($0) }
        defer { server.stop(); client.stop() }
        server.start()
        try await eventually { log.listening != nil }
        client.dialLoopback(port: try #require(log.listening))
        try await eventually { log.opened != nil && other.opened != nil }
        let local = try #require(log.opened).0
        let remote = try #require(other.opened).0
        // Keep the actor occupied while separate network reads arrive.
        func waitUntilBuffered(_ target: Int) -> Int {
            for _ in 0..<60 {
                let count = server.backlog(for: local).packets
                if count >= target { return count }
                Thread.sleep(forTimeInterval: 0.001)
            }
            return server.backlog(for: local).packets
        }
        client.send(.ping(1), to: remote)
        #expect(waitUntilBuffered(1) == 1)
        client.send(.ping(2), to: remote)
        #expect(waitUntilBuffered(2) == 2)
        #expect(values.isEmpty)
        try await eventually { values.count == 2 }
        #expect(values == [1, 2])
        try await eventually { server.backlog(for: local).packets == 0 }
        // Confirm receipt of each group, so this exercises read credit
        // independently of the sender's separate 256-message overload guard.
        for group in 0..<5 {
            for offset in 0..<64 { client.send(.ping(UInt64(3 + group * 64 + offset)), to: remote) }
            if group < 4 { try #require(waitUntilBuffered((group + 1) * 64) == (group + 1) * 64) }
        }
        #expect(waitUntilBuffered(257) >= 257)
        let high = server.backlog(for: local)
        #expect(!high.canRead && high.peakPackets <= Transport.Backlog.packetLimit)
        #expect(high.peakBytes <= Transport.Backlog.byteLimit)
        print("TLS backlog peak · \(high.peakPackets) messages · \(high.peakBytes) bytes")
        try await eventually { values.count == 322 && server.backlog(for: local).packets == 0 }
        #expect(values == Array(1...322))
        client.send(.ping(323), to: remote)
        #expect(waitUntilBuffered(1) == 1)
        server.disconnect(local)
        #expect(server.backlog(for: local).packets == 0)
        try await eventually { log.closed }
        #expect(values.count == 322)
    }

    @Test func readCreditCoversBothSmallPacketsAndSplitFrames() {
        var many = Transport.Backlog()
        many.add(256, 8000)
        #expect(many.canRead)
        many.add(256, 8000)
        #expect(!many.canRead)
        #expect(many.peakPackets == 512)
        var large = Transport.Backlog()
        large.add(3, 90_000)
        #expect(!large.canRead)
        #expect(large.peakBytes == 90_000)
    }

    @Test func probesAreMatchedToTheActiveChannelOnly() async throws {
        let pair = try PairFixture()
        defer { pair.stop() }
        try await pair.connect()
        try await pair.pair()
        try await eventually { pair.a.timings[.exchange]?.count ?? 0 > 0 }
        #expect(pair.a.timings[.dispatch]?.count == pair.a.latency.samples.count)
        pair.a.disconnectCurrent()
        #expect(pair.a.timings.isEmpty)
    }

    @Test func sendingAProbeDoesNotPublishTheOldReadingAgain() async throws {
        let pair = try PairFixture()
        defer { pair.stop() }
        try await pair.connect()
        try await pair.pair()
        try await eventually { pair.a.latency.median != nil }
        // The first change after pairing must already carry the next completed
        // measurement. Observe synchronously in willSet, inspect on the next turn.
        let first = Mutex<Bool?>(nil)
        let previous = pair.a.latency.samples
        withObservationTracking {
            _ = pair.a.latency
        } onChange: {
            DispatchQueue.main.async {
                let changed = pair.a.latency.samples != previous
                first.withLock { $0 = changed }
            }
        }
        try await eventually { first.withLock { $0 != nil } }
        #expect(first.withLock { $0 == true })
    }
}
