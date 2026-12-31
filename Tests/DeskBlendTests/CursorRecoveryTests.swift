import CoreGraphics
import Foundation
import Testing
@testable import DeskBlend

@Suite @MainActor struct CursorRecoveryTests {
    private func motion(_ dx: CGFloat, _ dy: CGFloat = 0, drag: UInt8? = nil) -> InputFrame {
        .init(.move(delta: .init(x: dx, y: dy), drag: drag, pressure: 0))
    }

    @Test func smallRecipientMotionIsSuppressedUntilAnIntentionalPush() {
        let f = SessionFixture()
        f.begin()
        #expect(f.b.local(motion(1), at: f.db.point, now: f.t))
        #expect(f.b.local(motion(2), at: f.db.point, now: f.t + 0.02))
        #expect(f.b.role == .receiving && f.fromB.isEmpty)
        #expect(!f.b.local(motion(1), at: f.db.point, now: f.t + 0.05))
        f.deliver()
        #expect(f.b.role == .local && f.a.role == .local && !f.da.parked)
    }

    @Test func recipientMotionUsesARollingWindowAndCancelsJitter() {
        let f = SessionFixture()
        f.begin()
        for (millis, dx) in [(0, 2), (10, -2), (20, 2), (25, -2), (51, 2), (65, 1)] {
            #expect(f.b.local(motion(CGFloat(dx)), at: .zero, now: f.t + Double(millis) / 1000))
        }
        #expect(f.b.role == .receiving)
        #expect(!f.b.local(motion(1), at: .zero, now: f.t + 0.08))
        #expect(f.b.role == .local)
    }

    @Test func motionNeverAccumulatesAcrossDifferentSessionsOrGaps() {
        let f = SessionFixture()
        f.begin()
        #expect(f.b.local(motion(3), at: .zero, now: f.t))
        f.a.stop(now: f.t)
        f.deliver()
        f.begin()
        #expect(f.b.local(motion(3), at: .zero, now: f.t))
        #expect(f.b.local(motion(2), at: .zero, now: f.t + 0.051))
        #expect(!f.b.local(motion(-4), at: .zero, now: f.t + 0.06))
        #expect(f.b.role == .local)
    }

    @Test func deliberateInputWinsImmediatelyAndReservationStaysCancellable() {
        for frame in [motion(4), motion(3, 3), motion(1, drag: 0),
                      .init(.key(code: 42, action: .down, keyboard: 40, repeated: false)),
                      .init(.button(index: 0, down: true, count: 1, pressure: 1)),
                      .init(.wheel(.init(fields: [11: 1]))),
                      .init(.gesture(.init(type: 29, subtype: 8, phase: 1)))] {
            let f = SessionFixture()
            f.begin()
            #expect(!f.b.local(frame, at: .zero, now: f.t))
            f.deliver()
            #expect(f.a.role == .local && f.b.role == .local)
        }
        let f = SessionFixture()
        f.da.waitingForActivation = true
        f.a.takeOver(now: f.t)
        f.deliver()
        #expect(f.b.role == .reserved)
        #expect(!f.b.local(motion(1), at: .zero, now: f.t))
        f.deliver()
        #expect(f.a.role == .local && f.b.role == .local)
    }

    private let edge = CGPoint(x: 1199, y: 422)

    @Test func thirtyMinutesOfSimulatedTicksWithJitterNeverTransfersControl() {
        let f = SessionFixture()
        f.begin()
        let start = f.t
        for tick in 1...36_000 {
            f.t = start + Double(tick) / 20
            f.a.tick(now: f.t)
            f.b.tick(now: f.t)
            if tick.isMultiple(of: 4) { _ = f.b.local(motion(1), at: .zero, now: f.t) }
            f.deliver()
            if f.a.role != .driving || f.b.role != .receiving {
                Issue.record("Unintentional release at \(tick)")
                return
            }
        }
        f.a.stop(now: f.t)
        f.deliver()
        #expect(f.a.history.first?.durationMS == 1_800_000 && f.da.restores == 1)
        #expect(!f.da.parked && f.a.role == .local && f.b.role == .local)
    }

    /// Exercise the real transport and both cooldowns without touching HID.
    @Test func repeatedEdgeRoundTrips() async throws {
        let pair = try PairFixture()
        let left = Desktop(), right = Desktop()
        defer { pair.stop(); left.cleanUp(); right.cleanUp() }
        let a = try left.app(pair.a), b = try right.app(pair.b)
        defer { a.terminate(); b.terminate() }
        a.desk.updateScreens(SessionFixture.desk.local)
        b.desk.updateScreens(SessionFixture.desk.remote)
        try await pair.connect()
        try await pair.pair()
        a.setSharing(true)
        b.setSharing(true)
        let source = a.desk.session, target = b.desk.session
        try await eventually { source.enabled && target.enabled }
        a.desk.save(SessionFixture.desk)
        try await eventually { b.desk.layout == SessionFixture.desk.mirrored() }
        let count = min(100, max(2, Int(ProcessInfo.processInfo.environment["DESKBLEND_CROSSINGS"] ?? "") ?? 2))
        var handoffs: [Int] = []
        for _ in 0..<count {
            try await Task.sleep(for: .milliseconds(330))
            #expect(!source.local(motion(20), at: edge, now: a.now))
            try await eventually { source.role == .driving && target.role == .receiving }
            #expect(target.local(motion(1), at: right.keyboard.point, now: b.now))
            for _ in 0..<7 {
                try await Task.sleep(for: .milliseconds(50))
                a.desk.tick(now: a.now)
                b.desk.tick(now: b.now)
            }
            try #require(source.role == .driving && target.role == .receiving && left.keyboard.parked)
            #expect(source.local(motion(-20), at: edge, now: a.now))
            try await eventually { source.role == .local && target.role == .local }
            #expect(!left.keyboard.parked && source.history.first?.reason == .edge && target.history.first?.reason == .edge)
            handoffs.append(try #require(source.history.first?.handoffMS))
        }
        #expect(left.keyboard.restores == count && source.history.count == min(count, 30))
        print("TLS edge round trips · \(count) · handoff p95 \(handoffs.sorted()[(95 * count - 1) / 100]) ms · max \(handoffs.max() ?? 0) ms")
    }

    @Test func delayedPhysicalMovementUsesTheQuartzTimestamp() throws {
        let event = try #require(CGEvent(source: nil))
        event.timestamp = 100_041_000_000
        #expect(EventTap.movementTime(event, now: 100.25) == 100.041)
        event.timestamp = 0
        #expect(EventTap.movementTime(event, now: 100.25) == 100.25)
        event.timestamp = 101_000_000_000
        #expect(EventTap.movementTime(event, now: 100.25) == 100.25)
    }

    @Test func heartbeatPrecedesInputSourcePollingButNeverOutlivesAnAnchor() {
        let f = SessionFixture()
        f.begin()
        var pulseBeforePoll = false
        f.a.keyboard.allowed = { [weak f] in
            pulseBeforePoll = f?.fromA.contains { if case .pulse = $0 { true } else { false } } ?? false
            return true
        }
        f.a.tick(now: f.t + 0.26)
        #expect(pulseBeforePoll)
        f.deliver()
        f.da.canHoldPointer = false
        f.a.tick(now: f.t + 0.52)
        #expect(f.a.role == .local && !f.fromA.contains { if case .pulse = $0 { true } else { false } })
    }

    @Test func lostAnchorAllowsOnlyFreshEdgePressureAfter150ms() {
        let f = SessionFixture()
        _ = f.a.local(motion(5), at: edge, now: f.t)
        f.deliver()
        f.da.canHoldPointer = false
        f.a.tick(now: f.t)
        f.deliver()
        f.da.canHoldPointer = true
        _ = f.a.local(motion(6), at: edge, now: f.t + 0.149)
        _ = f.a.local(motion(3), at: edge, now: f.t + 0.15)
        #expect(f.a.role == .local)
        _ = f.a.local(motion(1), at: edge, now: f.t + 0.151)
        #expect(f.a.role == .requesting)
    }

    @Test(arguments: ["early", "otherApp", "later", "key", "manual", "noRequest", "anchor"])
    func focusLossReleasesImmediatelyAndRequiresFreshInput(_ cause: String) {
        let f = SessionFixture()
        f.da.waitingForActivation = true
        if cause == "manual" { f.a.takeOver(now: f.t) }
        else { _ = f.a.local(motion(6), at: edge, now: f.t) }
        f.deliver()
        if cause != "noRequest" { f.a.activationRequested(now: f.t) }
        f.da.waitingForActivation = false
        f.a.activationChanged(active: true, frontmost: true, now: f.t)
        f.deliver()
        if cause == "key" { f.send(.init(.key(code: 0, action: .down, keyboard: 40, repeated: false))) }
        f.t += cause == "later" ? 0.16 : 0.075
        f.da.pointerFocus = cause == "otherApp" ? .other : .previous
        if cause == "anchor" {
            f.da.canHoldPointer = false
            f.a.tick(now: f.t)
        } else {
            f.a.activationChanged(active: false, frontmost: false, now: f.t)
        }
        f.deliver()
        #expect(!f.da.parked && f.a.role == .local && f.b.role == .local)
        #expect(f.a.history.first?.reason == .focus)
        let delay = cause == "early" || cause == "anchor" ? 0.08 : 0.32
        _ = f.a.local(motion(10), at: edge, now: f.t + delay - 0.001)
        f.a.tick(now: f.t + delay)
        _ = f.a.local(motion(10), at: edge, now: f.t + delay, captured: f.t - 0.01)
        #expect(f.a.role == .local && f.fromA.isEmpty)
        _ = f.a.local(motion(4), at: edge, now: f.t + delay)
        #expect(f.a.role == .requesting)
    }

    @Test func noStartIfFocusChangesDuringCaptureOrResignsWhileWaiting() {
        for waiting in [true, false] {
            let f = SessionFixture()
            f.da.waitingForActivation = waiting
            f.da.pointerFocus = .other
            f.a.takeOver(now: f.t)
            f.deliver()
            if waiting { f.a.activationChanged(active: false, frontmost: false, now: f.t) }
            f.da.waitingForActivation = false
            f.da.pointerFocus = .current
            f.a.activationChanged(active: true, frontmost: true, now: f.t + 0.01)
            f.deliver()
            #expect(f.da.restores == 1 && !f.da.parked && f.db.frames.isEmpty)
            #expect(f.a.role == .local && f.b.role == .local)
            #expect(f.a.history.first?.reason == .focus)
        }
    }

    @Test func aFailedAnchorCannotForwardAKeyBeforeTheResignNotification() {
        let f = SessionFixture()
        f.begin()
        f.da.pointerFocus = .other
        f.da.canHoldPointer = false
        let before = f.db.frames.count
        let key = InputFrame(.key(code: 12, action: .down, keyboard: 40, repeated: false))
        _ = f.a.local(key, at: .zero, now: f.t + 0.02)
        f.deliver()
        #expect(f.db.frames.count == before && f.a.history.first?.reason == .focus)
        #expect(f.a.role == .local && f.b.role == .local && !f.da.parked)
    }

    @Test func postingSamplesBelongToJustOneRecipientSession() throws {
        let f = SessionFixture()
        f.begin()
        f.b.onPosted = { 0.101 }
        f.send(motion(1))
        f.a.stop(now: f.t)
        f.deliver()
        #expect(f.a.history.first?.posting.summary == nil)
        let post = try #require(f.b.history.first?.posting.summary)
        #expect(post.count == 1 && post.p99 == 101 && post.over50 == 1 && post.over100 == 1)
        f.begin()
        f.b.stop(now: f.t)
        #expect(f.b.history.first?.posting.summary == nil)
    }

    @Test func aLatePulseUpdatesOnlyTheMatchingHistoryRecord() throws {
        let f = SessionFixture()
        f.begin()
        f.b.tick(now: f.t + 0.26)
        let delayed = try #require(f.fromB.first)
        f.fromB.removeAll()
        f.t += 1.45
        f.a.tick(now: f.t)
        f.deliver()
        f.begin()
        f.a.stop(now: f.t)
        f.deliver()
        f.a.receive(delayed, now: f.t + 0.05, arrived: f.t - 1.18)
        #expect(f.a.history.map(\.reason) == [.manual, .heartbeatTimeout])
        #expect(f.a.history.map(\.queueMS) == [0, 1230])
        #expect(f.a.role == .local && f.b.role == .local)
    }

    @Test func stopHistoryTracksTheReasonAtBothEnds() throws {
        let f = SessionFixture()
        f.da.waitingForActivation = true
        f.a.takeOver(now: f.t)
        f.deliver()
        f.da.waitingForActivation = false
        f.t += 0.061
        f.a.activationChanged(active: true, frontmost: true, now: f.t)
        f.deliver()
        f.t += 0.1
        _ = f.b.local(motion(6), at: .zero, now: f.t)
        f.deliver()
        let local = try #require(f.a.history.first)
        #expect(local.role == .driving && local.reason == .localInput)
        #expect(local.durationMS == 161 && local.handoffMS == 61 && local.lateMS == 111)
        let receiver = try #require(f.b.history.first)
        #expect(receiver.role == .receiving && receiver.reason == .localInput && receiver.handoffMS == 61)
        f.a.stop(now: f.t)
        #expect(f.a.history.count == 1 && f.b.history.count == 1)
        for _ in 0..<30 {
            f.begin()
            f.a.stop(now: f.t)
            f.deliver()
        }
        #expect(f.a.history.count == 30 && f.b.history.count == 30)
        #expect(f.a.history.allSatisfy { $0.reason == .manual })
        #expect(f.b.history.allSatisfy { $0.reason == .manual })
    }

    @Test func focusStopReasonReachesThePeer() throws {
        let f = SessionFixture()
        f.begin()
        f.a.stop(now: f.t, reason: .focus)
        f.deliver()
        let local = try #require(f.a.history.first)
        let peer = try #require(f.b.history.first)
        #expect(local.reason == .focus && peer.reason == .focus)
    }

    @Test func missingStopReasonRemainsUnknownForLegacyPeer() throws {
        let f = SessionFixture()
        let id = UUID()
        let monitor = try #require(SessionFixture.desk.mirrored().local.first)
        let point = monitor.rect
        f.b.receive(.request(id, .init(x: point.midX, y: point.midY)), now: f.t)
        f.b.receive(.start(id), now: f.t)
        f.b.receive(.stop(id, nil), now: f.t)
        #expect(f.b.history.first?.reason == .peer)
    }
}
