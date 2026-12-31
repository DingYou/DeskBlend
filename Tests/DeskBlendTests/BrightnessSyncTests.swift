import Foundation
import Synchronization
import Testing
@testable import DeskBlend

@Suite @MainActor struct BrightnessSyncTests {
    @Test func bothMacsApplyTheirOwnCalibrationAndOffsetsToTheSameSample() async throws {
        let pair = try PairFixture(), local = SimulatedBacklights(), remote = SimulatedBacklights()
        let domain = "local.deskblend.both.\(UUID())"
        let settings = try #require(UserDefaults(suiteName: domain))
        let a = BrightnessSyncController(links: pair.a, defaults: settings, source: .init { 200 },
                                         access: local.access, screens: { local.screens })
        let b = BrightnessSyncController(links: pair.b, defaults: settings, source: .init { nil },
                                         access: remote.access, screens: { remote.screens })
        defer { a.terminate(); b.terminate(); pair.stop(); settings.removePersistentDomain(forName: domain) }
        try await pair.connect()
        try await pair.pair()
        a.set(.init(enabled: true, offsets: ["panel-1": -20, "panel-2": 5],
                    curves: ["panel-1": .init(low: 20, middle: 120, high: 240)]))
        try await eventually { a.local?.hasSensor == true }
        #expect(a.panels.isEmpty && local.state.withLock { $0.reads } == 0)

        // The same panel IDs on the two Macs must never share settings.
        b.set(.init(enabled: true, offsets: ["panel-1": 20]))
        try await eventually { b.panels.compactMap(\.current) == [88, 160] }
        #expect(a.direction == .source && b.direction == .receiver)
        #expect(a.nits == 200 && b.nits == 200)
        try #require(a.panels.map(\.target) == [180, 205])
        try await eventually { a.panels.compactMap(\.current) == [75, 164] }

        var choice = a.options
        choice.offsets["panel-1"] = -8
        a.set(choice)
        try await eventually { a.panels.first?.current == 80 }

        pair.b.disconnectCurrent()
        try await eventually { !a.running && !b.running }
        #expect(a.panels.isEmpty && b.panels.isEmpty)
        #expect(local.state.withLock { $0.values } == [1: 80, 2: 164])
        #expect(remote.state.withLock { $0.values } == [1: 88, 2: 160])
        try await pair.connect()
        try await eventually {
            a.panels.compactMap(\.current) == [80, 164] && b.panels.compactMap(\.current) == [88, 160]
        }
        #expect(a.options == choice && b.options.offsets["panel-1"] == 20)
        b.disable()
        try await eventually {
            local.state.withLock { $0.values } == [1: 50, 2: 72] &&
                remote.state.withLock { $0.values } == [1: 50, 2: 72]
        }
        #expect(a.panels.isEmpty && b.panels.isEmpty)
    }

    @Test func lockingSourceCancelsLocalWriteWhileBacklightReadIsBlocked() async throws {
        let pair = try PairFixture(), screen = SimulatedBacklights().screens[0]
        let domain = "local.deskblend.pending.\(UUID())"
        let settings = try #require(UserDefaults(suiteName: domain))
        let reading = Mutex(false), resume = DispatchSemaphore(value: 0)
        let access = BrightnessAccess { _, _ in
            .success(BrightnessPort(path: 1, read: {
                reading.withLock { $0 = true }
                _ = resume.wait(timeout: .now() + 3)
                return .success(.init(current: 50, maximum: 100))
            }, write: { _, _ in Issue.record("Wrote to a locked Mac's display"); return .cancelled }))
        }
        let a = BrightnessSyncController(links: pair.a, defaults: settings, source: .init { 200 },
                                         access: access, screens: { [screen] })
        let b = BrightnessSyncController(links: pair.b, defaults: settings, screens: { [] })
        defer {
            resume.signal()
            a.terminate()
            b.terminate()
            pair.stop()
            settings.removePersistentDomain(forName: domain)
        }
        try await pair.connect()
        try await pair.pair()
        a.set(.init(enabled: true, role: .source))
        b.set(.init(enabled: true, role: .receiver))
        try await eventually { reading.withLock { $0 } && b.nits == 200 }
        pair.a.desktopAllowed = false
        resume.signal()
        try await eventually { b.direction == nil }
        #expect(a.panels.isEmpty && a.nits == nil)
    }

    @Test func bothMonitorsPauseAcrossLockAndRestoreOnlyOwnedLevels() async throws {
        let pair = try PairFixture(), local = SimulatedBacklights(), lights = SimulatedBacklights()
        let domain = "local.deskblend.follow.\(UUID())"
        let settings = try #require(UserDefaults(suiteName: domain))
        let a = BrightnessSyncController(links: pair.a, defaults: settings, source: .init { 222 },
                                         access: local.access, screens: { local.screens })
        let b = BrightnessSyncController(links: pair.b, defaults: settings, source: .init { nil },
                                         access: lights.access, screens: { lights.screens })
        defer { a.terminate(); b.terminate(); pair.stop(); settings.removePersistentDomain(forName: domain) }
        try await pair.connect()
        try await pair.pair()
        a.set(.init(enabled: true, role: .source))
        b.set(.init(enabled: true, role: .receiver, offsets: ["panel-2": -5]))
        try await eventually {
            a.panels.compactMap(\.current) == [89, 178] && b.panels.compactMap(\.current) == [89, 174]
        }
        pair.a.desktopAllowed = false
        try await eventually { b.direction == nil }
        #expect(local.state.withLock { $0.values } == [1: 89, 2: 178])
        #expect(lights.state.withLock { $0.values } == [1: 89, 2: 174])
        local.state.withLock { $0.values[2] = 65 }
        lights.state.withLock { $0.values[1] = 42 }
        pair.a.desktopAllowed = true
        try await eventually { a.panels.first?.current == 89 && a.panels.last?.issue == .manual }
        try await eventually { b.panels.first?.issue == .manual && b.panels.last?.current == 174 }
        a.displaysChanged(retry: true)
        try await eventually { a.panels.last?.current == 178 }
        b.set(.init(enabled: true, role: .receiver, offsets: ["panel-2": 90]))
        try await eventually { b.panels.last?.current == 200 }
        #expect(b.options.offsets["panel-2"] == 30)
        a.disable()
        try await eventually { local.state.withLock { $0.values } == [1: 50, 2: 65] }
        try await eventually { lights.state.withLock { $0.values } == [1: 42, 2: 72] }
        #expect(b.options.enabled)
        b.forgetChoice()
        b.loadChoice()
        #expect(!b.options.enabled && b.options.offsets.isEmpty)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["DESKBLEND_TEST_PANEL"] == "1"))
    func builtInReadOnly() async throws {
        let source = BrightnessSource()
        let value = await source.read()
        let nits = try #require(BrightnessSource.nits(value))
        print("Built-in physical brightness · \(nits) nits")
    }

    @Test func sourceFollowsPanelWhileDriving() async throws {
        let pair = try PairFixture()
        let domain = "local.deskblend.brightness.\(UUID())"
        let settings = try #require(UserDefaults(suiteName: domain))
        let now = Mutex(0.0)
        let level = Mutex<Double?>(221.8251)
        let lights = SimulatedBacklights()
        let attached = Mutex([ColorScreen]())
        let a = BrightnessSyncController(links: pair.a, defaults: settings, source: .init { level.withLock { $0 } },
                                         access: lights.access, screens: { attached.withLock { $0 } },
                                         clock: { now.withLock { $0 } })
        let b = BrightnessSyncController(links: pair.b, defaults: settings, source: .init { nil },
                                         screens: { [] }, clock: { now.withLock { $0 } })
        defer { a.terminate(); b.terminate(); pair.stop(); settings.removePersistentDomain(forName: domain) }
        try await pair.connect()
        try await pair.pair()
        a.set(.init(enabled: true))
        #expect(a.direction == nil && !b.options.enabled)
        b.set(.init(enabled: true))
        try await eventually { a.tick(); b.tick(); return b.nits == 222 }
        #expect(a.direction == .source && b.direction == .receiver)
        #expect(a.panels.isEmpty)
        attached.withLock { $0 = lights.screens }
        a.displaysChanged()
        try await eventually { a.panels.compactMap(\.current) == [89, 178] }
        level.withLock { $0 = 211.1059 }
        now.withLock { $0 = 0.5 }
        try await eventually { a.tick(); b.tick(); return b.nits == 211 }
        try await eventually { a.panels.compactMap(\.current) == [84, 169] }
        level.withLock { $0 = nil }
        now.withLock { $0 = 1 }
        try await eventually { a.tick(); b.tick(); return b.nits == nil }
        #expect(a.panels.isEmpty && lights.state.withLock { $0.values } == [1: 84, 2: 169])
        level.withLock { $0 = 600.0 }
        now.withLock { $0 = 1.5 }
        try await eventually { a.tick(); b.tick(); return b.nits == 600 }
        try await eventually { a.panels.compactMap(\.current) == [100, 200] }
        now.withLock { $0 = 13.5 }
        b.tick()
        #expect(b.nits == nil)
        pair.a.desktopAllowed = false
        try await eventually { b.direction == nil }
        pair.a.desktopAllowed = true
        try await eventually { a.tick(); b.tick(); return b.nits == 600 }
        b.set(.init(enabled: true, role: .source))
        try await eventually { a.direction == nil && b.direction == nil }
        b.disable()
        b.loadChoice()
        #expect(!b.options.enabled)
        #expect(BrightnessSource.nits(.nan) == nil && BrightnessSource.nits(-0.1) == nil)
        #expect(BrightnessSource.nits(10001) == nil && BrightnessSource.nits(0) == 0)
    }

    @Test func mediaKeyOwnershipFollowsTheFirstPress() {
        let f = SessionFixture()
        var source = true
        f.a.keepsBrightnessKeys = { source }
        f.begin()
        let initial = f.db.frames.count
        func media(_ code: UInt16, down: Bool = true, repeatKey: Bool = false) -> InputFrame {
            .init(.media(code: code, down: down, repeated: repeatKey))
        }
        func local(_ event: InputFrame) -> Bool { !f.a.local(event, at: .zero, now: f.t) }
        #expect(local(media(2)))
        source = false
        #expect(local(media(2, repeatKey: true)) && local(media(2, down: false)))
        f.send(media(3))
        source = true
        f.send(media(3, repeatKey: true))
        f.send(media(3, down: false))
        f.send(media(7))
        f.send(.init(.key(code: 122, action: .down, keyboard: 40, repeated: false)))
        #expect(Array(f.db.frames.dropFirst(initial)) == [
            media(3), media(3, repeatKey: true), media(3, down: false), media(7),
            .init(.key(code: 122, action: .down, keyboard: 40, repeated: false))
        ])
        #expect(local(media(2)))
        f.a.stop(now: f.t)
        #expect(local(media(2, down: false)))
    }
}

extension BrightnessSyncTests {
    @Test func upgradePreservesRoleButNeverReusesPercentOffsets() async throws {
        let pair = try PairFixture(), domain = "local.deskblend.nits.\(UUID())"
        let preferences = try #require(UserDefaults(suiteName: domain))
        let sync = BrightnessSyncController(links: pair.a, defaults: preferences, source: .init { nil }, screens: { [] })
        defer { sync.terminate(); pair.stop(); preferences.removePersistentDomain(forName: domain) }
        try await pair.connect()
        try await pair.pair()
        let peer = try #require(pair.a.trusted?.pin)
        let key = "brightnessSync.v1." + (try #require(pair.a.localPin))
        let old = try JSONSerialization.data(withJSONObject: [
            "peer": peer, "options": ["role": "receiver", "enabled": true, "offsets": ["panel-1": 20]] as [String: Any]
        ])
        preferences.set(old, forKey: key)
        sync.loadChoice()
        #expect(sync.options == .init(enabled: true, role: .receiver))
        let configured = BrightnessOptions(enabled: true, role: .receiver, offsets: ["panel-1": 8],
                                           curves: ["panel-2": .init(low: 20, middle: 115, high: 232)])
        sync.set(configured)
        sync.loadChoice()
        #expect(sync.options == configured && preferences.data(forKey: key) == old)
        sync.forgetChoice()
        sync.loadChoice()
        #expect(sync.options == .init() && preferences.data(forKey: key) == nil)
    }
}
