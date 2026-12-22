import AppKit
import LoginKit
import Synchronization
import Testing
@testable import DeskBlend

final class OfficeLight: AmbientDevice {
    let light: AmbientLight
    init(_ light: AmbientLight = .init(lux: 320, cct: 3840)) { self.light = light }
    func read() -> AmbientLight? { light }
}

@MainActor final class ColorDesks {
    let domain = "local.deskblend.color.\(UUID())"
    let pair: PairFixture
    let displays = GammaFixture()
    let defaults: UserDefaults
    let source: ColorSyncController
    let receiver: ColorSyncController
    let boardA = NSPasteboard.withUniqueName(), boardB = NSPasteboard.withUniqueName()
    let a: AppModel
    let b: AppModel

    init(sensor: AmbientSampler = AmbientSampler(lidClosed: { false }, open: { OfficeLight() }),
         clock: @escaping @MainActor () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) throws {
        let pair = try PairFixture()
        self.pair = pair
        let settings = try #require(UserDefaults(suiteName: domain))
        defaults = settings
        let noDevice = AmbientSampler(lidClosed: { false }, open: { nil })
        source = ColorSyncController(links: pair.a, defaults: settings, sampler: sensor,
                                     access: displays.access, screens: { [] }, clock: clock)
        receiver = ColorSyncController(links: pair.b, defaults: settings, sampler: noDevice,
                                       access: displays.access, screens: { [displays] in
                                           displays.state.withLock { $0.connected } ? [displays.first, displays.second] : []
                                       }, clock: clock)
        let denied = { Permissions(listen: false, post: false, targets: false, secure: false) }
        a = AppModel(defaults: settings, connections: pair.a, board: boardA,
                     readPermissions: denied, secureInput: { false }, colorSync: source)
        b = AppModel(defaults: settings, connections: pair.b, board: boardB,
                     readPermissions: denied, secureInput: { false }, colorSync: receiver)
        a.access.console = { .desktop }
        b.access.console = { .desktop }
    }

    func close() {
        a.terminate()
        b.terminate()
        pair.stop()
        boardA.releaseGlobally()
        boardB.releaseGlobally()
        defaults.removePersistentDomain(forName: domain)
    }

    func start() async throws {
        try await pair.connect()
        try await pair.pair()
        source.set(.init(enabled: true))
        receiver.set(.init(enabled: true, offsets: ["a": -300, "b": 200]))
        try await synced()
    }

    func synced() async throws {
        try await eventually {
            self.source.tick()
            self.receiver.tick()
            return self.source.direction == .source && self.receiver.direction == .receiver &&
                self.receiver.sample?.light?.cct == 3840 && self.displays.table(4) != self.displays.a &&
                self.displays.table(8) != self.displays.b
        }
    }
}

@MainActor @Suite struct ColorSyncTests {
    @Test func bothDesktopsOptInWithoutAnyInputOrClipboardGrant() async throws {
        let f = try ColorDesks()
        defer { f.close() }
        try await f.pair.connect()
        try await f.pair.pair()
        #expect(!f.source.options.enabled && !f.receiver.options.enabled)
        f.source.set(.init(enabled: true))
        try await eventually { f.source.hasSensor }
        #expect(f.receiver.sample == nil && f.displays.writes.isEmpty)
        f.receiver.set(.init(enabled: true))
        try await f.synced()
        #expect(!f.a.sharing && !f.b.sharing && !f.a.permissions.ready)
        #expect(f.a.exchange.link.local == .off && f.b.exchange.link.local == .off)
        f.a.setSharing(false)
        f.b.setExchange(.off)
        #expect(f.source.direction == .source && f.receiver.direction == .receiver)
        f.source.set(.init(enabled: false))
        try await eventually { f.receiver.direction == nil && f.displays.table(4) == f.displays.a }
        #expect(f.receiver.options.enabled && f.receiver.sample == nil)
        f.source.set(.init(enabled: true))
        try await f.synced()
        f.b.stopAllSharing()
        try await eventually { f.source.direction == nil && f.displays.table(8) == f.displays.b }
        #expect(!f.receiver.options.enabled)
    }

    @Test func lockDisplaySleepAndReconnectRequireFreshSamples() async throws {
        let f = try ColorDesks()
        defer { f.close() }
        try await f.start()
        f.a.reportedLock(true)
        try await eventually { f.receiver.direction == nil && f.displays.table(4) == f.displays.a }
        #expect(f.source.sample == nil && f.receiver.sample == nil && !f.pair.a.supportsColorSync)
        f.a.reportedLock(false)
        try await f.synced()
        f.b.suspend(.display)
        try await eventually { f.source.direction == nil && f.displays.table(8) == f.displays.b }
        f.b.resume(.display)
        try await f.synced()
        f.pair.b.disconnectCurrent()
        try await eventually { f.pair.a.online == nil && f.pair.b.online == nil && f.displays.table(4) == f.displays.a }
        #expect(f.source.options.enabled && f.receiver.options.offsets["a"] == -300)
        try await f.pair.connect()
        try await f.synced()
        f.pair.a.forget()
        try await eventually { f.pair.b.trusted == nil && f.displays.table(8) == f.displays.b }
        #expect(!f.source.options.enabled && !f.receiver.options.enabled)
        try await f.pair.addAgain()
        try await f.pair.pair()
        #expect(!f.source.options.enabled && !f.receiver.options.enabled)
    }

    @Test func conflictingRolesCannotDriveScreensAndQuitRestoresBoth() async throws {
        let f = try ColorDesks()
        defer { f.close() }
        try await f.start()
        f.source.set(.init(enabled: true, role: .receiver))
        try await eventually { f.receiver.direction == nil && f.displays.table(4) == f.displays.a }
        f.source.set(.init(enabled: true, role: .source))
        try await f.synced()
        f.receiver.set(.init(enabled: true, role: .receiver, strength: 0, offset: -500))
        try await eventually { f.displays.table(4) == f.displays.a && f.displays.table(8) == f.displays.b }
        f.receiver.set(.init(enabled: true, role: .receiver, strength: 75))
        try await f.synced()
        f.b.terminate()
        #expect(f.displays.table(4) == f.displays.a && f.displays.table(8) == f.displays.b)
    }

    @Test func replugAfterTurningOffRestoresOnlyRampsThatWeStillOwn() async throws {
        let f = try ColorDesks()
        defer { f.close() }
        try await f.start()
        f.displays.state.withLock { $0.connected = false }
        f.receiver.displaysChanged()
        try await eventually { f.receiver.panels.isEmpty }
        f.receiver.disable()
        try await eventually { f.source.direction == nil }
        f.displays.state.withLock { $0.tables[8] = f.displays.a }
        f.displays.state.withLock { $0.connected = true }
        f.receiver.displaysChanged()
        try await eventually { f.displays.table(4) == f.displays.a }
        #expect(f.displays.table(8) == f.displays.a)
        #expect(!f.receiver.running && !f.receiver.options.enabled)
    }

    @Test func staleLightFadesWithoutAClockSharedBetweenMacs() async throws {
        let elapsed = Mutex(0.0)
        let f = try ColorDesks(clock: { ProcessInfo.processInfo.systemUptime + elapsed.withLock { $0 } })
        defer { f.close() }
        try await f.start()
        elapsed.withLock { $0 += 12 }
        f.receiver.tick()
        #expect(f.receiver.sample == nil && f.receiver.direction == .receiver)
        try await eventually {
            elapsed.withLock { $0 += 0.5 }
            f.receiver.tick()
            return f.displays.table(4) == f.displays.a && f.displays.table(8) == f.displays.b
        }
        #expect(f.receiver.sample == nil && f.source.direction == .source)
        try await f.synced()
    }

    @Test func restartKeepsOnlySettingsAndDisablingOfflineSurvivesReconnect() async throws {
        let f = try ColorDesks()
        defer { f.close() }
        try await f.start()
        let saved = f.receiver.options
        f.receiver.terminate()
        try await eventually { f.source.direction == nil }
        let colors = ColorSyncController(links: f.pair.b, defaults: f.defaults,
                                         sampler: AmbientSampler(lidClosed: { false }, open: { nil }),
                                         access: f.displays.access, screens: { [f] in [f.displays.first] })
        defer { colors.terminate() }
        #expect(colors.options == saved && colors.sample == nil && colors.running)
        try await eventually {
            colors.tick()
            f.source.tick()
            return colors.sample?.light != nil && f.displays.table(4) != f.displays.a
        }
        f.pair.b.disconnectCurrent()
        try await eventually { f.pair.a.online == nil && f.pair.b.online == nil && f.displays.table(4) == f.displays.a }
        colors.disable()
        try await f.pair.connect()
        try await eventually { f.pair.a.online != nil && f.pair.b.online != nil && f.source.hasSensor }
        #expect(!colors.options.enabled && !colors.running && colors.sample == nil)
        #expect(colors.options.offsets == saved.offsets && f.source.direction == nil)
        let key = "colorSync.v1." + (try #require(f.pair.b.localPin))
        let persistent = try #require(f.defaults.data(forKey: key))
        let record = try #require(JSONSerialization.jsonObject(with: persistent) as? [String: Any])
        #expect(Set(record.keys) == Set(["peer", "options"]))
    }

    @Test func disablingDuringAHIDReadCannotSendTheLateResult() async throws {
        let entered = Mutex(false)
        let gate = DispatchSemaphore(value: 0)
        let sampler = AmbientSampler(lidClosed: { false }, open: {
            entered.withLock { $0 = true }
            _ = gate.wait(timeout: .now() + 2)
            return OfficeLight()
        })
        let f = try ColorDesks(sensor: sampler)
        defer { f.close() }
        try await f.pair.connect()
        try await f.pair.pair()
        f.receiver.set(.init(enabled: true, role: .receiver))
        f.source.set(.init(enabled: true, role: .source))
        try await eventually { entered.withLock { $0 } }
        f.source.disable()
        gate.signal()
        await sampler.close(session: UUID()) // Wait behind the blocked read.
        await Task.yield()
        #expect(!f.source.running && f.source.sample == nil && f.source.local == nil)
        #expect(f.receiver.sample == nil && f.displays.writes.isEmpty)
        gate.signal()
        f.source.set(.init(enabled: true))
        try await f.synced()
    }

    @Test func lidAndDarknessTravelAsUnavailableStatesThenFreshLightReturns() async throws {
        let elapsed = Mutex(0.0)
        let lid = Mutex(false)
        let covered = Mutex(false)
        let sampler = AmbientSampler(lidClosed: { lid.withLock { $0 } },
                                     open: { OfficeLight(covered.withLock { $0 } ?
                                        .init(lux: 2, cct: 2700) : .init(lux: 320, cct: 3840)) })
        let f = try ColorDesks(sensor: sampler, clock: { ProcessInfo.processInfo.systemUptime + elapsed.withLock { $0 } })
        defer { f.close() }
        try await f.start()
        let epoch = f.source.local?.id
        for (closed, dark, state) in [(true, false, AmbientSample.lidClosed), (false, true, .dark),
                                      (true, true, .lidClosed), (false, false, .reading(.init(lux: 320, cct: 3840)))] {
            lid.withLock { $0 = closed }
            covered.withLock { $0 = dark }
            elapsed.withLock { $0 += 3.5 }
            f.source.tick()
            try await eventually { f.receiver.sample == state }
            #expect(f.source.local?.id == epoch && f.receiver.direction == .receiver)
        }
        try await f.synced()
    }

    @Test func failedRestoreCanBeRetriedWithoutEnablingSync() async throws {
        let f = try ColorDesks()
        defer { f.close() }
        try await f.start()
        f.displays.state.withLock { $0.reject = [8] }
        f.receiver.disable()
        try await eventually { f.receiver.restoreWarning?.contains("竖屏") == true }
        #expect(f.displays.table(4) == f.displays.a && f.displays.table(8) != f.displays.b)
        f.displays.state.withLock { $0.reject = [] }
        f.receiver.displaysChanged(retry: true)
        try await eventually { f.receiver.restoreWarning == nil && f.displays.table(8) == f.displays.b }
        #expect(f.receiver.sample == nil && !f.receiver.options.enabled && !f.receiver.running)
    }
}
