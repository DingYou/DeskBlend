import AppKit
import LoginKit
import Testing
@testable import DeskBlend

@MainActor @Suite
struct AccessFlowTests {
    private enum LegacyHello: Codable {
        case hello(version: Int, name: String, kind: LinkKind, known: Bool, token: UUID, exchange: Int? = nil)
    }

    @Test func newAndPreviousHelloNegotiateOptionalCapabilities() throws {
        let token = UUID()
        let old = LegacyHello.hello(version: 1, name: "B", kind: .wifi, known: false, token: token, exchange: 1)
        let current = Packet.hello(version: 1, name: "B", kind: .wifi, known: false, token: token, exchange: 1,
                                   access: 1, colorSync: 1, brightnessSync: 2)
        let downgraded = try JSONDecoder().decode(LegacyHello.self, from: JSONEncoder().encode(current))
        if case .hello(let version, let name, let kind, let known, let nonce, let share) = downgraded {
            #expect(version == 1 && name == "B" && kind == .wifi && !known && nonce == token && share == 1)
        }
        let previous = try JSONDecoder().decode(Packet.self, from: JSONEncoder().encode(old))
        #expect(previous == .hello(version: 1, name: "B", kind: .wifi, known: false, token: token, exchange: 1, access: nil))
    }

    @Test func oldTrustedRecordsAreClosedByDefault() throws {
        let original = Data(#"{"pin":"abcd","name":"Mac"}"#.utf8)
        let peer = try JSONDecoder().decode(TrustedPeer.self, from: original)
        #expect(peer.access == nil)
        let hello = Packet.hello(version: 1, name: "Mac", kind: .wifi, known: false, token: UUID())
        var decoder = WireCodec()
        #expect(try decoder.append(WireCodec.encode(hello)) == [hello])
    }

    @Test func consoleBoundaries() {
        let user: [String: Any] = ["kCGSSessionOnConsoleKey": true, "kCGSessionLoginDoneKey": true,
                                   "kCGSSessionUserIDKey": 503]
        var locked = user
        locked["CGSSessionScreenIsLocked"] = true
        #expect(ConsoleState.resolve(user, uid: 503) == .desktop)
        #expect(ConsoleState.resolve(locked, uid: 503) == .locked)
        #expect(ConsoleState.resolve(locked, uid: 502) == .unavailable)
        locked["kCGSSessionOnConsoleKey"] = false
        #expect(ConsoleState.resolve(locked, uid: 503) == .unavailable)
        #expect(ConsoleState.resolve([:], uid: 503) == .unavailable)
        #expect(ConsoleState.resolve(user, uid: 0) == .unavailable)
    }

    @Test func loginAgentOnlyAcceptsTheSystemConsoleBeforeLogin() {
        var fields: [String: Any] = ["kCGSSessionOnConsoleKey": true, "kCGSessionLoginDoneKey": false,
                                     "kCGSSessionUserIDKey": 0]
        #expect(ConsoleState.loginWindow(fields, uid: 0, consoleUID: 0, name: "loginwindow"))
        #expect(!ConsoleState.loginWindow(fields, uid: 501, consoleUID: 0, name: "loginwindow"))
        #expect(!ConsoleState.loginWindow(fields, uid: 0, consoleUID: 501, name: "user"))
        fields["kCGSessionLoginDoneKey"] = true
        #expect(!ConsoleState.loginWindow(fields, uid: 0, consoleUID: 0, name: nil))
        fields["kCGSessionLoginDoneKey"] = false
        fields["CGSSessionScreenIsLocked"] = true
        #expect(!ConsoleState.loginWindow(fields, uid: 0, consoleUID: 0, name: nil))
        #expect(!ConsoleState.loginWindow([:], uid: 0, consoleUID: 0, name: nil))
    }

    @Test func foregroundInputHasNoShortcutOrRepeatPath() {
        #expect(LoginPad.action(code: 0, flags: [.shift, .option], repeatKey: false) == .key(0, 3))
        #expect(LoginPad.action(code: 9, flags: [.command], repeatKey: false) == nil)
        #expect(LoginPad.action(code: 48, flags: [.control], repeatKey: false) == nil)
        #expect(LoginPad.action(code: 36, flags: [], repeatKey: true) == nil)
        #expect(LoginPad.action(code: 53, flags: [], repeatKey: false) == nil)
        #expect(LoginPad.action(code: 55, flags: [], repeatKey: false) == nil)
    }

    @Test func displayWakeAndFastSwitchAreNotUnlocks() throws {
        let pair = try PairFixture()
        let board = NSPasteboard.withUniqueName()
        let app = AppModel(connections: pair.a, board: board, secureInput: { false })
        defer { app.terminate(); pair.stop(); board.releaseGlobally() }
        var state = ConsoleState.desktop
        app.access.console = { state }
        app.reportedLock(true)
        #expect(app.access.state == .unavailable && !app.links.desktopAllowed)
        state = .locked
        app.updateConsole()
        #expect(app.access.state == .locked && !app.links.desktopAllowed)
        app.suspend(.display)
        app.suspend(.sleep)
        app.resume(.display)
        #expect(app.access.state == .unavailable)
        app.resume(.sleep)
        #expect(app.access.state == .locked)
        app.reportedLock(false)
        #expect(app.access.state == .locked && !app.sharing)
        app.suspend(.inactive)
        state = .desktop
        app.resume(.display)
        #expect(app.access.state == .unavailable)
        app.resume(.inactive)
        #expect(app.access.state == .desktop && app.links.desktopAllowed)
        #expect(!app.sharing && app.exchange.link.local == .off)
    }

    @Test func lockedMacRefusesNewPairing() async throws {
        let f = try PairFixture()
        defer { f.stop() }
        try await f.connect()
        f.b.desktopAllowed = false
        f.a.request(try #require(f.b.localPin))
        try await eventually { f.a.error != nil }
        #expect(f.b.confirmation == nil && f.a.trusted == nil && f.b.trusted == nil)
        f.b.desktopAllowed = true
        try await f.offer()
        f.b.desktopAllowed = false
        f.a.approve()
        f.b.approve()
        try await eventually { f.a.confirmation == nil }
        #expect(f.a.trusted == nil && f.b.trusted == nil)
    }

    @Test func restrictedRouteDropsDesktopFramesAndRestoresOnlyAfterUnlock() async throws {
        let f = try PairFixture()
        let peer = AccessCenter(links: f.b)
        defer { f.stop() }
        var ordinary = 0
        f.b.onInput = { _ in ordinary += 1 }
        f.b.onSite = { _, _ in ordinary += 1 }
        f.b.onShareSignal = { _ in ordinary += 1 }
        f.b.onLayout = { _ in ordinary += 1 }
        try await f.connect()
        try await f.pair()
        peer.console = { .locked }
        peer.setConsole(.locked)
        #expect(!f.b.supportsExchange && f.b.supportsAccess && f.b.exchangePath() == nil)
        func desktopTraffic() {
            f.a.publish(.input(.pulse(UUID())))
            f.a.publish(.site([Monitor("m", 0, 0, 100, 100)], ready: true))
            f.a.publish(.share(.options(UUID(), .init(clipboard: true, files: true))))
            f.a.publish(.layout(.init(key: "test", settings: .init(offset: .zero), generation: 1, author: "a")))
        }
        // A pong can belong to a probe sent before desktopTraffic. Instead,
        // follow each batch with a signal on the same ordered TLS stream.
        // This fixture has no AccessCenter on A, so only this test sends queries.
        var batches = 0
        let forward = f.b.onAccessSignal
        f.b.onAccessSignal = { signal in
            if case .query = signal { batches += 1 }
            forward?(signal)
        }
        desktopTraffic()
        f.a.publish(.access(.query))
        try await eventually { batches == 1 }
        #expect(ordinary == 0)
        peer.console = { .desktop }
        peer.setConsole(.desktop)
        #expect(f.b.supportsExchange)
        desktopTraffic()
        f.a.publish(.access(.query))
        try await eventually { batches == 2 }
        #expect(ordinary == 4)
    }

    @Test func noRemoteGrantAndFailedRevocationRemainsSuspendedAcrossLaunch() async throws {
        let suite = "local.deskblend.access.tests.\(UUID())"
        let prefs = try #require(UserDefaults(suiteName: suite))
        defer { prefs.removePersistentDomain(forName: suite) }
        let f = try PairFixture()
        defer { f.stop() }
        let peer = AccessCenter(links: f.b, defaults: prefs)
        peer.console = { .desktop }
        peer.canPost = { true }
        peer.localControl = { false }
        try await f.connect()
        try await f.pair()
        #expect(!peer.setLockGrant(true) && !peer.wake.setSharing(true))
        peer.localControl = { true }
        peer.wake.interfaces = { [] }
        #expect(peer.setLockGrant(true) && peer.wake.setSharing(true))
        f.vaultB.fail = true
        #expect(!peer.setLockGrant(false) && !peer.wake.setSharing(false))
        #expect(!peer.lockEnabled && !peer.wake.sharing)
        let restored = AccessCenter(links: f.b, defaults: prefs)
        #expect(!restored.lockEnabled && !restored.wake.sharing)
        f.vaultB.fail = false
        restored.console = { .desktop }
        #expect(restored.setLockGrant(false) && restored.wake.setSharing(false))
        #expect(f.b.trusted?.access?.lock == false && f.b.trusted?.access?.shareWake == false)
    }

    @Test func pairedLockedFlowAndRevoke() async throws {
        let f = try PairFixture()
        let a = AccessCenter(links: f.a)
        let b = AccessCenter(links: f.b)
        defer { f.stop() }
        var state = ConsoleState.desktop
        var delivered = 0
        var foreground = true
        a.console = { .desktop }
        a.inForeground = { foreground }
        b.console = { state }
        b.canPost = { true }
        let device = LoginDevice()
        device.activity = { .init(idle: delivered == 0 ? 1 : 0, hardware: 22) }
        device.attach(to: b.receiver)
        b.receiver.post = { _ in delivered += 1; return true }
        try await f.connect()
        #expect(!b.setLockGrant(true))
        try await f.pair()
        #expect(f.a.supportsAccess && f.b.supportsAccess)
        state = .locked
        b.setConsole(.locked)
        #expect(!b.setLockGrant(true))
        #expect(a.control.offer == nil)
        state = .desktop
        b.setConsole(.desktop)
        f.vaultB.fail = true
        #expect(!b.setLockGrant(true) && !b.lockEnabled)
        f.vaultB.fail = false
        #expect(b.setLockGrant(true) && b.lockEnabled && !a.lockEnabled)
        state = .locked
        b.setConsole(.locked)
        try await eventually { a.control.offer?.surface == .locked }
        a.control.begin(now: a.now)
        try await eventually { a.control.active && b.receiver.active }
        for i in 0..<20 {
            a.control.perform(.key(UInt16(i), 0), now: a.now)
            if i == 10 { a.tick(); b.tick() }
        }
        try await eventually { delivered == 20 }
        #expect(a.control.active && b.receiver.active)
        state = .desktop
        a.control.perform(.key(12, 0), now: a.now)
        try await eventually { !a.control.active && a.control.offer == nil }
        #expect(delivered == 20 && !b.receiver.active)
        delivered = 0
        b.setConsole(.desktop)
        state = .locked
        b.setConsole(.locked)
        try await eventually { a.control.offer != nil }
        a.control.begin(now: a.now)
        try await eventually { a.control.active }
        foreground = false
        a.tick()
        try await eventually { !b.receiver.active }
        foreground = true
        try await eventually { a.control.offer != nil }
        a.control.begin(now: a.now)
        try await eventually { a.control.active }
        f.a.forget()
        try await eventually { f.b.trusted == nil }
        #expect(a.control.offer == nil && !a.control.active && !b.lockEnabled && !b.receiver.active)
        #expect(f.vaultB.record == nil)
    }
}
