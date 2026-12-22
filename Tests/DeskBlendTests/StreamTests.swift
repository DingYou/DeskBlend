import Foundation
import Synchronization
import Testing
@testable import DeskBlend

/// Colour flows B → A even while pointer events travel the other way.
@MainActor private final class StreamColors {
    let receiver: ColorSyncController
    let source: ColorSyncController
    let displays = GammaFixture()
    private(set) var samples = 0

    init(pair: PairFixture, defaults: UserDefaults, live: Bool = false,
         clock: @escaping @MainActor () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) {
        let sensor = live ? AmbientSampler() : AmbientSampler(lidClosed: { false }, open: { OfficeLight() })
        receiver = ColorSyncController(links: pair.a, defaults: defaults, access: displays.access,
                                       screens: { [displays] in [displays.first, displays.second] }, clock: clock)
        source = ColorSyncController(links: pair.b, defaults: defaults, sampler: sensor,
                                     access: displays.access, screens: { [] }, clock: clock)
        let deliver = pair.a.onColorSignal
        pair.a.onColorSignal = { [weak self] signal in
            if case .sample = signal { self?.samples += 1 }
            deliver?(signal)
        }
        receiver.set(.init(enabled: true, role: .receiver, offset: -500))
        source.set(.init(enabled: true, role: .source))
    }

    func tick() { source.tick(); receiver.tick() }
    func stop() { source.terminate(); receiver.terminate() }
    var active: Bool {
        source.direction == .source && receiver.direction == .receiver && receiver.sample?.light != nil &&
            displays.table(4) != displays.a && displays.table(8) != displays.b
    }
}

@MainActor private final class StreamBrightness {
    let a: BrightnessSyncController
    let b: BrightnessSyncController
    let displays = SimulatedBacklights()
    private(set) var samples = 0

    init(pair: PairFixture, defaults: UserDefaults) {
        let step = Mutex(false)
        a = BrightnessSyncController(links: pair.a, defaults: defaults, source: .init { nil },
                                     access: displays.access, screens: { [displays] in displays.screens })
        b = BrightnessSyncController(links: pair.b, defaults: defaults, source: .init {
            step.withLock { $0.toggle(); return $0 ? 211 : 222 }
        }, screens: { [] })
        let receive = pair.a.onBrightnessSignal
        pair.a.onBrightnessSignal = { [weak self] signal in
            if case .sample = signal { self?.samples += 1 }
            receive?(signal)
        }
        a.set(.init(enabled: true, role: .receiver, offsets: ["panel-2": -5]))
        b.set(.init(enabled: true, role: .source))
    }
    func tick() { a.tick(); b.tick() }
    func stop() { a.terminate(); b.terminate() }
    var active: Bool { a.panels.count == 2 && a.panels.allSatisfy { $0.current != nil && $0.issue == nil } }
}

@MainActor @Suite struct StreamTests {
    @Test func independentSwitchesDuringLockAndReconnect() async throws {
        let pair = try PairFixture()
        let suite = "local.deskblend.joint.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { pair.stop(); defaults.removePersistentDomain(forName: suite) }
        try await pair.connect()
        try await pair.pair()
        let light = StreamBrightness(pair: pair, defaults: defaults)
        defer { light.stop() }
        try await eventually { light.tick(); return light.active }
        let colors = StreamColors(pair: pair, defaults: defaults)
        defer { colors.stop() }
        try await eventually { light.tick(); colors.tick(); return light.active && colors.active }
        pair.b.desktopAllowed = false
        try await eventually { light.a.nits == nil && colors.receiver.sample == nil }
        let levels = light.displays.state.withLock { $0.values }
        #expect(levels[1] != 50 && levels[2] != 72)
        pair.b.desktopAllowed = true
        try await eventually { light.tick(); colors.tick(); return light.active && colors.active }
        light.a.disable()
        try await eventually { light.displays.state.withLock { $0.values == [1: 50, 2: 72] } }
        #expect(colors.active && !light.a.options.enabled)
        colors.receiver.disable()
        try await eventually { colors.displays.table(4) == colors.displays.a }
        #expect(!colors.receiver.options.enabled && !light.a.options.enabled)
    }

    @Test func changingInputDirectionDoesNotChangeTheLightSource() async throws {
        let f = try PairFixture()
        let suite = "local.deskblend.color.stream.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { f.stop(); defaults.removePersistentDomain(forName: suite) }
        let screen = [Monitor("panel", 0, 0, 1500, 980)]
        let a = DeskController(links: f.a, device: TestDevice(), screens: screen, defaults: defaults)
        let b = DeskController(links: f.b, device: TestDevice(), screens: screen, defaults: defaults)
        a.setReady(true)
        b.setReady(true)
        try await f.connect()
        try await f.pair()
        var time = 100.0
        let colors = StreamColors(pair: f, defaults: defaults, clock: { time })
        defer { colors.stop() }
        try await eventually {
            time += 0.1
            colors.tick()
            return colors.active && a.session.enabled && b.session.enabled
        }
        let epoch = colors.source.local?.id
        for (first, second) in [(a, b), (b, a)] {
            first.session.takeOver(now: ProcessInfo.processInfo.systemUptime)
            try await eventually { first.session.role == .driving && second.session.role == .receiving }
            let delivered = colors.samples
            time += 3.5
            colors.tick()
            try await eventually { colors.samples > delivered && colors.active }
            #expect(colors.source.local?.id == epoch)
            first.session.stop(now: ProcessInfo.processInfo.systemUptime)
            try await eventually { first.session.role == .local && second.session.role == .local }
            #expect(colors.active)
        }
    }

    /// Normal tests run a two-second burst. Set DESKBLEND_STRESS_SECONDS=65
    /// for a full history window with real TLS and no system input injection.
    @Test func rapidMouseAndPeriodicGestures() async throws {
        let f = try PairFixture()
        let suite = "local.deskblend.stream.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { f.stop(); defaults.removePersistentDomain(forName: suite) }
        let da = TestDevice(), db = TestDevice()
        let screen = [Monitor("panel", 0, 0, 1500, 980)]
        let a = DeskController(links: f.a, device: da, screens: screen, defaults: defaults)
        let b = DeskController(links: f.b, device: db, screens: screen, defaults: defaults)
        a.setReady(true)
        b.setReady(true)
        try await f.connect()
        try await f.pair()
        try await eventually { a.session.enabled && b.session.enabled }
        let environment = ProcessInfo.processInfo.environment
        let brightness = environment["DESKBLEND_TEST_BRIGHTNESS_STREAM"] == "1" ?
            StreamBrightness(pair: f, defaults: defaults) : nil
        defer { brightness?.stop() }
        if let brightness { try await eventually { brightness.tick(); return brightness.active } }
        let colors = environment["DESKBLEND_TEST_COLOR_STREAM"] == "1" ?
            StreamColors(pair: f, defaults: defaults, live: environment["DESKBLEND_TEST_ALS"] == "1") : nil
        defer { colors?.stop() }
        if let colors { try await eventually { colors.tick(); return colors.active } }
        let clock = { ProcessInfo.processInfo.systemUptime }
        a.session.takeOver(now: clock())
        try await eventually { a.session.role == .driving && b.session.role == .receiving }
        let seconds = min(120, max(2, Int(ProcessInfo.processInfo.environment["DESKBLEND_STRESS_SECONDS"] ?? "2") ?? 2))
        let count = seconds * 1000
        let start = clock()
        var expectedX = db.point.x
        let key = InputFrame(.key(code: 12, action: .down, keyboard: 40, repeated: false))
        let keyUp = InputFrame(.key(code: 12, action: .up, keyboard: 40, repeated: false))
        var sent: [Double] = [], elapsed: [Double] = []
        let deliver = f.b.onInput
        f.b.onInput = { command in
            deliver?(command)
            // Measure receipt and dispatch in a single process, independently
            // of heartbeat RTT. These are synthetic devices, not OS event taps.
            if case .event(_, _, let frame) = command, frame == keyUp, elapsed.count < sent.count {
                elapsed.append((clock() - sent[elapsed.count]) * 1000)
            }
        }
        var expectedMarks = 0
        for batch in 0..<(count / 10) {
            let stamp = clock()
            a.tick(now: stamp)
            b.tick(now: stamp)
            colors?.tick()
            brightness?.tick()
            if a.session.role != .driving || b.session.role != .receiving {
                Issue.record("Control expired during stream after \(batch) batches")
                return
            }
            let dx: CGFloat = batch % 7 < 3 ? 1 : (batch % 7 < 6 ? -1 : 0)
            let move = InputFrame(.move(delta: CGPoint(x: dx, y: 0), drag: nil, pressure: 0))
            for _ in 0..<10 {
                _ = a.session.local(move, at: da.point, now: stamp)
                expectedX += dx
            }
            if batch % 40 == 0 {
                for phase: UInt8 in [1, 2, 8] {
                    let frame = GestureFrame(type: 30, subtype: 23, phase: phase, fields: [123: 2, 124: 0.25])
                    _ = a.session.local(.init(.gesture(frame)), at: .zero, now: stamp)
                }
                _ = a.session.local(key, at: .zero, now: stamp)
                sent.append(clock())
                _ = a.session.local(keyUp, at: .zero, now: stamp)
                expectedMarks += 1
            }
            let target = start + Double(batch + 1) / 100
            if target > clock() { try await Task.sleep(for: .seconds(target - clock())) }
            else { await Task.yield() }
        }
        _ = a.session.local(key, at: .zero, now: clock())
        try await eventually { db.frames.last == key }
        #expect(db.point.x == expectedX)
        #expect(db.frames.filter { $0 == keyUp }.count == expectedMarks)
        try #require(elapsed.count == expectedMarks)
        let sorted = elapsed.sorted()
        let p95 = sorted[Int(ceil(Double(expectedMarks) * 0.95)) - 1]
        print("Key dispatch · \(expectedMarks) key-ups · median \(Latency.format(sorted[expectedMarks / 2])) ms · p95 \(Latency.format(p95)) ms")
        #expect(db.frames.filter { if case .gesture = $0.action { return true }; return false }.count == 3 * expectedMarks)
        #expect(f.a.latency.timeouts == 0 && f.b.latency.timeouts == 0)
        #expect(f.a.latency.samples.count <= 61)
        #expect((f.a.timings[.capture]?.count ?? 0) > 0)
        #expect((f.b.timings[.post]?.count ?? 0) > 0)
        if let colors {
            #expect(colors.active && colors.samples >= max(1, seconds / 4))
            print("Ambient light · \(colors.samples) samples · two simulated panels")
        }
        if let brightness {
            #expect(brightness.active && brightness.samples >= seconds)
            print("Brightness · \(brightness.samples) samples · two simulated panels")
        }
        if seconds >= 60 {
            #expect(f.a.latency.samples.count >= 50)
            #expect(f.a.latency.samples.allSatisfy { clock() - $0.time <= 60.2 })
        }
        print("TLS loopback · \(count) moves · \(expectedMarks) key pairs · \(expectedMarks * 3) gesture frames · \(f.a.latency.samples.count) RTT samples · median \(Latency.format(f.a.latency.median)) ms · p95 \(Latency.format(f.a.latency.p95)) ms · timeouts \(f.a.latency.timeouts)")
        b.setReady(false)
        try await eventually { a.session.role == .local && !da.parked }
        #expect(db.frames.last == keyUp)
    }
}
