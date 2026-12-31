import CryptoKit
import Foundation
import Observation
import Synchronization
import Testing
@testable import DeskBlend

@Suite @MainActor struct TimingMetricsTests {
    @Test func publishedRTTWindowExpiresEvenBetweenUpdates() throws {
        var meter = Latency()
        let first = meter.due(now: 1)
        let accepted = meter.reply(try #require(first), now: 1.01)
        let next = meter.due(now: 2)
        let replied = meter.reply(try #require(next), now: 2.02)
        #expect(accepted && replied)
        let displayed = meter.display
        #expect(displayed.window(at: 60.99).samples.count == 2)
        #expect(displayed.window(at: 61).samples.map(\.sent) == [2])
        #expect(displayed.window(at: 62).samples.isEmpty)
        #expect(meter.samples.count == 2 && displayed.lastReply == 2.02)
    }

    @Test func exactStallCountsAndUnclippedMaxExpireWithTheirOwnSecond() throws {
        let metrics = TimingMetrics()
        for _ in 0..<95 { metrics.record(.post, from: 1, to: 1.003) }
        for seconds in [0.05, 0.05001, 0.10, 0.10001] { metrics.record(.post, from: 1, to: 1 + seconds) }
        metrics.record(.post, from: 2, to: 7.1)
        let all = try #require(metrics.summary(now: 8)[.post])
        #expect(all.count == 100 && all.median == 3 && all.p95 == 3 && all.p99 == 100)
        #expect(all.maximum == 5100 && all.over50 == 4 && all.over100 == 2)
        let remaining = try #require(metrics.summary(now: 61)[.post])
        #expect(remaining.count == 1 && remaining.over50 == 1 && remaining.over100 == 1)
        #expect(metrics.summary(now: 67)[.post] == nil)
    }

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

    @Test func receiverBacklogMergesOnlyPlainMotionAndReturnsOriginalReadCredit() async throws {
        let a = try DeviceIdentity(key: P256.Signing.PrivateKey())
        let b = try DeviceIdentity(key: P256.Signing.PrivateKey())
        let log = NetworkLog(), other = NetworkLog()
        var received: [InputCommand] = []
        let id = UUID(), fixture = SessionFixture()
        let target = fixture.b
        target.resistance = 5
        target.receive(.request(id, CGPoint(x: 9, y: 400)), now: 100)
        target.receive(.start(id), now: 100)
        let server = Transport(identity: a, mode: .auto, localTest: true) { event in
            log.record(event)
            if case .received(_, .input(let command), let receipt) = event {
                received.append(command)
                target.receive(command, now: 100.5, originalMoves: receipt.originalMoves)
            }
        }
        let client = Transport(identity: b, mode: .auto, localTest: true) { other.record($0) }
        defer { server.stop(); client.stop() }
        server.start()
        try await eventually { log.listening != nil }
        client.dialLoopback(port: try #require(log.listening))
        try await eventually { log.opened != nil && other.opened != nil }
        let local = try #require(log.opened).0
        let remote = try #require(other.opened).0
        func move(_ index: UInt64, _ dx: CGFloat, drag: UInt8? = nil) -> InputCommand {
            .event(id, index, .init(.move(delta: .init(x: dx, y: 0), drag: drag, pressure: 0)))
        }
        let click = InputCommand.event(id, 9, .init(.button(index: 0, down: true, count: 1, pressure: 1)))
        let up = InputCommand.event(id, 12, .init(.button(index: 0, down: false, count: 1, pressure: 0)))
        let barriers = [click, move(10, 1, drag: 0), move(11, 2, drag: 0), up, .pulse(id)]
        let commands = (1...8).map { move(UInt64($0), -1) } + barriers + [move(13, 3), move(14, 1)]
        // Occupy MainActor and force separate socket reads. The sender never
        // has more than one packet outstanding, so only the receiver can merge.
        func queue(_ packet: Packet, count: Int) throws {
            client.send(packet, to: remote)
            for _ in 0..<200 {
                if server.backlog(for: local).packets == count { return }
                Thread.sleep(forTimeInterval: 0.001)
            }
            try #require(server.backlog(for: local).packets == count)
        }
        try queue(.ping(1), count: 1)
        for (index, command) in commands.enumerated() { try queue(.input(command), count: index + 2) }
        try await eventually { server.backlog(for: local).packets == 0 }
        #expect(server.backlog(for: local).bytes == 0)
        #expect(received == [move(8, -8)] + barriers + [move(14, 4)])
        // Only the final 1 pt reached the seam. Counting all 8 pt as
        // outward pressure would incorrectly send the pointer back.
        #expect(target.role == .receiving && fixture.db.point.x == 8)
        #expect(fixture.db.frames.count == 14) // entry + eight pushes + four drag events + one interior move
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
