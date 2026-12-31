import Foundation
import Synchronization
import Testing
@testable import DeskBlend

/// Real desktop lifecycle and paired transport, simulated light and backlights.
@MainActor private final class BrightnessDesks {
    let pair: PairFixture
    let desktop = Desktop()
    let app: AppModel
    let peer: BrightnessSyncController
    var source: BrightnessSyncController { app.brightnessSync }
    let local = SimulatedBacklights()
    let remote = SimulatedBacklights()
    @MainActor final class Sensor {
        var now = 0.0
        var attached = true
        nonisolated let level = Mutex<Double?>(125)
        nonisolated let reads = Mutex(0)
        nonisolated func read() -> Double? {
            reads.withLock { $0 += 1 }
            return level.withLock { $0 }
        }
    }
    let sensor = Sensor()

    init() throws {
        let pair = try PairFixture()
        self.pair = pair
        let settings = try #require(UserDefaults(suiteName: desktop.domain))
        let sensor = self.sensor
        let source = BrightnessSyncController(links: pair.a, defaults: settings,
            source: .init { sensor.read() }, access: local.access,
            screens: { [local] in sensor.attached ? local.screens : [] }, clock: { sensor.now })
        peer = BrightnessSyncController(links: pair.b, defaults: settings, source: .init { sensor.read() },
            access: remote.access, screens: { [remote] in remote.screens }, clock: { sensor.now })
        app = AppModel(defaults: settings, connections: pair.a, board: desktop.board, eventTap: desktop.tap,
                       sessionDevice: desktop.keyboard, readPermissions: { [desktop] in desktop.grants },
                       secureInput: { false }, brightnessSync: source)
        app.access.console = { .desktop }
    }

    func start(receiving: Bool = false) async throws {
        try await pair.connect()
        try await pair.pair()
        source.set(.init(enabled: true, role: receiving ? .receiver : .source))
        peer.set(.init(enabled: true, role: receiving ? .source : .receiver))
        try await eventually { self.source.panels.compactMap(\.current) == [50, 100] &&
            self.peer.panels.compactMap(\.current) == [50, 100] }
    }

    func tick(_ now: Double) {
        sensor.now = now
        source.tick()
        peer.tick()
    }

    func sample(_ nits: Double, at now: Double) async throws {
        let reads = sensor.reads.withLock { $0 }
        sensor.level.withLock { $0 = nits }
        tick(now)
        try await eventually(seconds: 1) { self.sensor.reads.withLock { $0 } > reads }
    }

    func close() {
        app.terminate()
        peer.terminate()
        pair.stop()
        desktop.cleanUp()
    }
}

@Suite @MainActor struct BrightnessFollowTests {
    @Test func combinedWakeDoesNotSpendDisplayRetriesWhileLockedOrInactive() async throws {
        let f = try BrightnessDesks()
        defer { f.close() }
        try await f.start()
        f.app.suspend(.sleep)
        f.app.suspend(.display)
        f.app.suspend(.inactive)
        try await eventually { f.peer.direction == nil }
        f.app.reportedLock(true)
        f.local.state.withLock { $0.values[1] = nil }
        let opens = f.local.state.withLock { $0.opens }
        f.app.resume(.sleep)
        f.tick(15)
        f.app.resume(.display)
        f.tick(30)
        f.app.resume(.inactive)
        f.tick(45)
        #expect(!f.source.running && f.local.state.withLock { $0.opens } == opens)
        f.app.reportedLock(false)
        try await eventually { f.source.panels.first?.issue == .noResponse }
        f.local.state.withLock { $0.values[1] = 50 }
        f.tick(46)
        try await eventually { f.source.panels.first?.current == 50 }
    }

    @Test func wakeRecoversOnlyUnresponsivePanelsWithoutAnotherScreenNotification() async throws {
        let f = try BrightnessDesks()
        defer { f.close() }
        try await f.start()
        f.app.suspend(.display)
        try await eventually { f.peer.direction == nil }
        f.local.state.withLock { $0.values[1] = nil; $0.values[2] = 42 }
        f.app.resume(.display)
        try await eventually { f.source.panels.first?.issue == .noResponse && f.source.panels.last?.issue == .manual }
        f.local.state.withLock { $0.values[1] = 50 }
        f.tick(1)
        try await eventually(seconds: 1) { f.source.panels.first?.current == 50 }
        #expect(f.source.panels.last?.issue == .manual)
        #expect(f.local.state.withLock { $0.values[2] } == 42)
    }

    @Test func wakeChecksOnReceiverAreBoundedAndLeaveHealthyPortsOpen() async throws {
        let f = try BrightnessDesks()
        defer { f.close() }
        try await f.start(receiving: true)
        f.app.suspend()
        try await eventually { f.peer.direction == nil }
        _ = f.local.state.withLock { $0.missing.insert(1) }
        f.app.resume()
        try await eventually { f.source.panels.first?.issue == .unavailable && f.source.panels.last?.current == 100 }
        let initial = f.local.state.withLock { $0.opens }
        let count = try #require(initial[1])
        for (index, deadline) in [1.0, 3, 6, 10].enumerated() {
            f.tick(deadline - 0.01)
            #expect(f.local.state.withLock { $0.opens[1] } == count + index)
            f.tick(deadline)
            try await eventually { f.local.state.withLock { $0.opens[1] } == count + index + 1 }
        }
        f.local.state.withLock { $0.missing = [] }
        f.sensor.level.withLock { $0 = 150 }
        f.tick(15)
        try await eventually { f.source.panels.last?.current == 120 }
        let opens = f.local.state.withLock { $0.opens }
        #expect(opens[1] == count + 4 && opens[2] == initial[2])
        #expect(f.source.panels.first?.issue == .unavailable)
        f.source.displaysChanged(retry: true)
        try await eventually { f.source.panels.first?.current == 60 }
    }

    @Test func lateDisplayAfterWakeIsDetectedButLockCancelsTheRemainingChecks() async throws {
        let f = try BrightnessDesks()
        defer { f.close() }
        try await f.start()
        f.app.suspend()
        try await eventually { f.peer.direction == nil }
        f.sensor.attached = false
        f.app.resume()
        try await eventually { f.source.nits == 125 }
        #expect(f.source.panels.isEmpty)
        f.sensor.attached = true
        f.local.state.withLock { $0.values[1] = nil }
        f.tick(1)
        try await eventually { f.source.panels.first?.issue == .noResponse && f.source.panels.last?.current == 100 }
        f.app.reportedLock(true)
        try await eventually { f.peer.direction == nil }
        f.app.reportedLock(false)
        try await eventually { f.source.panels.first?.issue == .noResponse && f.source.panels.last?.current == 100 }
        f.local.state.withLock { $0.values[1] = 50 }
        f.sensor.level.withLock { $0 = 150 }
        f.tick(6)
        try await eventually { f.source.panels.last?.current == 120 }
        #expect(f.source.panels.first?.issue == .noResponse)
    }

    @Test func stableLightSlowsDownAndChangesAccelerateSamplingOnBothDesktops() async throws {
        let f = try BrightnessDesks()
        defer { f.close() }
        try await f.start()
        let initial = f.sensor.reads.withLock { $0 }
        f.tick(2)
        try await eventually { f.sensor.reads.withLock { $0 } > initial }
        f.tick(2.5)
        try await Task.sleep(for: .milliseconds(40))
        #expect(f.sensor.reads.withLock { $0 } == initial + 1)
        f.sensor.level.withLock { $0 = 135 }
        f.tick(3)
        try await eventually { f.peer.nits == 135 }
        f.sensor.level.withLock { $0 = 145 }
        f.tick(3.12)
        try await eventually(seconds: 1) { f.peer.nits == 145 }
        #expect(f.source.nits == 145)
        f.sensor.level.withLock { $0 = nil }
        f.tick(3.24)
        try await eventually { f.peer.nits == nil && f.source.nits == nil }
    }

    @Test func brightnessKeysPromptAReadWithoutConsumingThePressOrWaitingForTheIdlePoll() async throws {
        let f = try BrightnessDesks()
        defer { f.close() }
        try await f.start()
        let before = f.sensor.reads.withLock { $0 }
        // The first sample may predate the actual macOS backlight change.
        let up = InputFrame(.media(code: 2, down: true, repeated: false))
        #expect(!f.desktop.tap.consume(up, .zero))
        try await eventually(seconds: 1) { f.sensor.reads.withLock { $0 } > before }
        f.sensor.level.withLock { $0 = 145 }
        f.tick(0.12)
        try await eventually { f.peer.nits == 145 }
        f.sensor.level.withLock { $0 = 125 }
        f.app.desk.session.onDelivered(.init(.media(code: 3, down: true, repeated: false)))
        try await eventually { f.peer.nits == 125 }
    }

    @Test func largeChangesMoveInBoundedStepsAndBothDesktopsReachTheExactTarget() async throws {
        let f = try BrightnessDesks()
        defer { f.close() }
        f.local.state.withLock { $0.values[1] = 0 }
        try await f.start()
        let initial = f.local.state.withLock { $0.writes.filter { $0.0 == 1 }.map(\.1) }
        #expect(initial.count > 1 && initial.last == 50)
        f.local.state.withLock { $0.writes.removeAll() }
        f.sensor.level.withLock { $0 = 600 }
        f.tick(1)
        try await eventually {
            f.source.panels.compactMap(\.current) == [100, 200] && f.peer.panels.compactMap(\.current) == [100, 200]
        }
        for lights in [f.local, f.remote] {
            let writes = lights.state.withLock { $0.writes.filter { $0.0 == 1 }.map(\.1) }
            #expect((2...5).contains(writes.count))
            #expect(zip([50] + writes, writes).allSatisfy { $1 > $0 && $1 - $0 <= 15 })
            lights.state.withLock { $0.writes.removeAll() }
        }
        f.sensor.level.withLock { $0 = 44 }
        f.tick(1.12)
        try await eventually {
            f.source.panels.compactMap(\.current) == [18, 35] && f.peer.panels.compactMap(\.current) == [18, 35]
        }
        for lights in [f.local, f.remote] {
            let writes = lights.state.withLock { $0.writes.filter { $0.0 == 2 }.map(\.1) }
            #expect((2...8).contains(writes.count))
            #expect(zip([200] + writes, writes).allSatisfy { $0 > $1 && $0 - $1 <= 30 })
        }
        f.source.disable()
        try await eventually { f.local.state.withLock { $0.values } == [1: 0, 2: 72] &&
            f.remote.state.withLock { $0.values } == [1: 50, 2: 72] }
    }

    @Test func slowPortUsesTheLatestTargetFromOneReadInsteadOfStarving() async throws {
        let screen = SimulatedBacklights().screens[0]
        let reads = Mutex(0), release = DispatchSemaphore(value: 0)
        let writes = Mutex([Int]())
        let output = BrightnessOutput(access: .init { _, _ in
            .success(BrightnessPort(path: 1, read: {
                let index = reads.withLock { $0 += 1; return $0 }
                if index == 1 { _ = release.wait(timeout: .now() + 3) }
                return .success(.init(current: writes.withLock { $0.last ?? 50 }, maximum: 100))
            }, write: { value, _ in writes.withLock { $0.append(value) }; return .sent }))
        })
        defer { release.signal(); output.pause(); output.finish() }
        var final: Int?
        func send(_ nits: Int) {
            output.apply(screen: screen, attached: [screen], target: nits, retry: false) { final = $0.current }
        }
        send(250)
        try await eventually { reads.withLock { $0 } == 1 }
        for nits in stride(from: 240, through: 100, by: -10) { send(nits) }
        release.signal()
        try await eventually { final == 40 }
        #expect(writes.withLock { $0 } == [40])
        #expect(reads.withLock { $0 } == 2) // initial read plus verification
    }

    @Test(arguments: [100, 135, 175])
    func queuedStepMustStillAdvanceTowardTheLatestGoalWithoutOvershoot(_ nits: Int) async throws {
        let screen = SimulatedBacklights().screens[0]
        let blocked = Mutex(false), release = DispatchSemaphore(value: 0)
        let writes = Mutex([Int]())
        let output = BrightnessOutput(access: .init { _, _ in
            .success(BrightnessPort(path: 1, read: {
                .success(.init(current: writes.withLock { $0.last ?? 50 }, maximum: 100))
            }, write: { value, allowed in
                if !blocked.withLock({ $0 }) {
                    blocked.withLock { $0 = true }
                    _ = release.wait(timeout: .now() + 3)
                }
                guard allowed() else { return .cancelled }
                writes.withLock { $0.append(value) }
                return .sent
            }))
        })
        defer { release.signal(); output.pause(); output.finish() }
        output.apply(screen: screen, attached: [screen], target: 150, retry: false) { _ in
            Issue.record("Superseded target was published")
        }
        try await eventually { blocked.withLock { $0 } }
        var current: Int?
        output.apply(screen: screen, attached: [screen], target: nits, retry: false) { current = $0.current }
        release.signal()
        // From 50, the queued step to 60 is still useful for 70. It would
        // overshoot 54 or move away from 40, so those cases must cancel it.
        let expected = nits == 100 ? [40] : nits == 135 ? [54] : [60, 70]
        try await eventually { current == expected.last }
        let sent = writes.withLock { $0 }
        #expect(sent == expected)
    }

    @Test func aNewTargetCannotEraseAWriteVerificationFailure() async throws {
        let screen = SimulatedBacklights().screens[0]
        let writes = Mutex([Int]()), reads = Mutex(0)
        let release = DispatchSemaphore(value: 0)
        let output = BrightnessOutput(access: .init { _, _ in
            .success(BrightnessPort(path: 1, read: {
                let index = reads.withLock { $0 += 1; return $0 }
                if index == 2 {
                    _ = release.wait(timeout: .now() + 3)
                    return .failure(.noResponse)
                }
                return .success(.init(current: writes.withLock { $0.last ?? 50 }, maximum: 100))
            }, write: { value, _ in writes.withLock { $0.append(value) }; return .sent }))
        })
        defer { release.signal(); output.pause(); output.finish() }
        var result: BrightnessPanelState?
        output.apply(screen: screen, attached: [screen], target: 150, retry: false) { result = $0 }
        try await eventually { reads.withLock { $0 } == 2 }
        output.apply(screen: screen, attached: [screen], target: 100, retry: false) { result = $0 }
        release.signal()
        try await eventually { result != nil }
        #expect(result?.issue == .readbackTimeout)
        #expect(result?.failure?.expected.current == 60)
        #expect(result?.target == 100)
        output.apply(screen: screen, attached: [screen], target: 125, refresh: true, retry: false) { result = $0 }
        try await eventually { result?.target == 125 }
        #expect(result?.issue == .readbackTimeout)
        #expect(writes.withLock { $0 } == [60])
    }

    @Test func reversalAndManualControlDuringTransitionUseOnlyVerifiedLevels() async throws {
        let f = try BrightnessDesks()
        defer { f.close() }
        try await f.start()
        f.sensor.level.withLock { $0 = 250 }
        f.tick(1)
        try await eventually { (f.source.panels.first?.current ?? 0) > 50 && (f.source.panels.last?.current ?? 0) > 100 }
        f.local.state.withLock { $0.values[2] = 42 }
        f.sensor.level.withLock { $0 = 75 }
        f.tick(1.12)
        try await eventually { f.source.panels.first?.current == 30 && f.source.panels.last?.issue == .manual }
        let writes = f.local.state.withLock { $0.writes.filter { $0.0 == 1 }.map(\.1) }
        #expect(!writes.contains(100))
        #expect(writes.last == 30)
        f.source.disable()
        try await eventually { f.local.state.withLock { $0.values } == [1: 50, 2: 42] }
    }

    @Test func lockCancelsPendingStepsAndDoesNotRestoreWhileLocked() async throws {
        let f = try BrightnessDesks()
        defer { f.close() }
        try await f.start()
        f.sensor.level.withLock { $0 = 250 }
        f.tick(1)
        try await eventually { (f.source.panels.first?.current ?? 0) > 50 }
        f.app.reportedLock(true)
        try await eventually { f.peer.direction == nil }
        let held = f.local.state.withLock { $0.values }
        #expect(held[1] != 100)
        try await Task.sleep(for: .milliseconds(250))
        #expect(f.local.state.withLock { $0.values } == held)
        f.app.reportedLock(false)
        try await eventually { f.source.panels.first?.current == 100 }
        f.source.disable()
        try await eventually { f.local.state.withLock { $0.values } == [1: 50, 2: 72] }
    }

    @Test func repeatedJitterDoesNotKeepTheSourceAtFullSamplingSpeed() {
        var policy = BrightnessSampling()
        var reads = 0
        var current: Int? = 126
        // Simulate 66 seconds at the desktop's 110 ms maintenance cadence.
        for tick in 0..<600 {
            let now = Double(tick) * 0.11
            guard now >= policy.nextRead else { continue }
            reads += 1
            current = policy.filter(126 + (tick / 4) % 2, current: current, now: now)
            #expect(current == 126)
        }
        #expect((60...120).contains(reads))
    }

    @Test func flickerAcrossRoundingBoundaryDoesNotWriteAndAStableChangeStillArrives() async throws {
        let f = try BrightnessDesks()
        defer { f.close() }
        try await f.start()
        try await f.sample(126, at: 1)
        try await f.sample(126, at: 1.7)
        try await eventually { f.source.panels.last?.current == 101 && f.peer.panels.last?.current == 101 }
        for lights in [f.local, f.remote] { lights.state.withLock { $0.writes.removeAll() } }
        // Include a heartbeat in the alternating sequence. The peer must
        // keep receiving the stable level, never a pending candidate.
        for index in 0..<10 {
            let now = 2 + Double(index) * 1.4
            try await f.sample(127, at: now)
            try await f.sample(126, at: now + 0.22)
        }
        #expect(f.source.nits == 126 && f.peer.nits == 126)
        for lights in [f.local, f.remote] { #expect(lights.state.withLock { $0.writes.isEmpty }) }
        try await f.sample(127, at: 16)
        #expect(f.source.nits == 126)
        try await f.sample(127, at: 16.8)
        try await eventually { f.source.panels.first?.current == 51 && f.peer.panels.first?.current == 51 }
        for lights in [f.local, f.remote] {
            #expect(lights.state.withLock { $0.writes.filter { $0.0 == 1 }.map(\.1) } == [51])
        }
    }

    @Test func keyPressBypassesSmallChangeDelayAndInvalidInputPausesImmediately() async throws {
        let f = try BrightnessDesks()
        defer { f.close() }
        try await f.start()
        try await f.sample(127, at: 1)
        #expect(f.source.nits == 125)
        f.source.brightnessKeyPressed(repeated: false)
        try await eventually { f.source.panels.first?.current == 51 && f.peer.panels.first?.current == 51 }
        try await f.sample(128, at: 2)
        #expect(f.source.nits == 127)
        try await f.sample(.nan, at: 2.2)
        try await eventually { f.source.nits == nil && f.peer.nits == nil }
        try await f.sample(128, at: 2.4)
        try await eventually { f.source.nits == 128 && f.peer.nits == 128 }
    }
}
