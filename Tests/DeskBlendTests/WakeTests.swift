import AppKit
import Foundation
import Testing
@testable import DeskBlend

private let localCard = WakeCard(ip: 0xc0a80103, mask: 0xffffff00, mac: Data([2, 3, 4, 5, 6, 7]))
private let remoteCard = WakeCard(ip: 0xc0a80132, mask: 0xffffff00, mac: Data([4, 5, 6, 7, 8, 9]))
private let nic = WakeInterface(name: "en8", card: localCard)

@Suite struct WakeTests {
    @Test @MainActor func menuWakeStaysInTheBackgroundAndReportsProgress() async throws {
        let pair = try PairFixture(), desktop = Desktop()
        defer { pair.stop(); desktop.cleanUp() }
        let app = try desktop.app(pair.a)
        defer { app.terminate() }
        app.page = .input
        let wake = app.access.wake
        wake.interfaces = { [nic] }
        var sends = 0
        wake.send = { _ in sends += 1; return true }
        try await pair.connect()
        try await pair.pair()
        try #require(pair.a.updateAccess { $0.remoteWake = WakeLease(cards: [remoteCard], received: Date()) })
        pair.a.disconnectCurrent()
        try await eventually { wake.canWake }

        let delegate = AppDelegate(model: app)
        let menu = NSMenu()
        menu.autoenablesItems = false
        let title = "唤醒 Test-B"
        func checkStatus(_ title: String) throws {
            delegate.menuWillOpen(menu)
            let item = try #require(menu.item(withTitle: title))
            #expect(!item.isEnabled && item.action == nil)
            #expect(menu.item(withTitle: "登录与唤醒…")?.isEnabled == true)
        }

        wake.request(now: 0)
        try checkStatus("正在唤醒 Test-B…")
        #expect(menu.item(withTitle: title) == nil)
        wake.tick(now: 31)
        try checkStatus("唤醒超时，30 秒内未收到响应")
        let retry = try #require(menu.item(withTitle: title))
        try #require(retry.isEnabled && retry.action != nil)
        let windows = NSApplication.shared.windows.filter(\.isVisible)
        menu.performActionForItem(at: menu.index(of: retry))
        #expect(sends == 2 && wake.status == .waiting)
        #expect(app.page == .input)
        #expect(NSApplication.shared.windows.filter(\.isVisible) == windows)
        try checkStatus("正在唤醒 Test-B…")
        try await pair.connect()
        try await eventually { wake.status == .connected }
        delegate.menuWillOpen(menu)
        #expect(menu.item(withTitle: "正在唤醒 Test-B…") == nil)
        #expect(menu.item(withTitle: title) == nil)
        #expect(app.page == .input)

        // The same menu action can wake an online Mac's sleeping display.
        wake.peerDisplay(true, now: app.now)
        wake.request(now: app.now + 11)
        wake.displayFailed()
        try checkStatus("唤醒失败，未能点亮对端屏幕")
        wake.peerDisplay(false, now: app.now + 12)
        delegate.menuWillOpen(menu)
        #expect(menu.item(withTitle: "唤醒失败，未能点亮对端屏幕") == nil)
        // A later sleep starts a new opportunity, without the previous failure.
        wake.peerDisplay(true, now: app.now + 60)
        delegate.menuWillOpen(menu)
        #expect(menu.item(withTitle: title)?.isEnabled == true)
        #expect(menu.item(withTitle: "唤醒失败，未能点亮对端屏幕") == nil)
        #expect(sends == 2)
    }

    @Test @MainActor func menuWakeShowsFailuresWithoutHidingRetry() async throws {
        let pair = try PairFixture(), desktop = Desktop()
        defer { pair.stop(); desktop.cleanUp() }
        let app = try desktop.app(pair.a)
        defer { app.terminate() }
        let wake = app.access.wake
        wake.send = { _ in false }
        try await pair.connect()
        try await pair.pair()
        try #require(pair.a.updateAccess { $0.remoteWake = WakeLease(cards: [remoteCard], received: Date()) })
        // The last display report can still say "asleep" after the Mac goes offline.
        wake.peerDisplay(true, now: 0)
        pair.a.disconnectCurrent()
        try await eventually { wake.canWake }
        let delegate = AppDelegate(model: app)
        let menu = NSMenu()
        menu.autoenablesItems = false
        wake.interfaces = { [] }
        wake.request(now: 0)
        delegate.menuWillOpen(menu)
        #expect(menu.item(withTitle: "唤醒失败，未找到匹配的局域网")?.isEnabled == false)
        #expect(menu.item(withTitle: "唤醒 Test-B")?.isEnabled == true)
        wake.interfaces = { [nic] }
        wake.request(now: 11)
        delegate.menuWillOpen(menu)
        #expect(menu.item(withTitle: "唤醒失败，未能发送唤醒包")?.isEnabled == false)
        #expect(menu.item(withTitle: "唤醒 Test-B")?.isEnabled == true)
    }

    @Test func packetAndScope() throws {
        let routes = WakeNetwork.routes(cards: [remoteCard, remoteCard], interfaces: [nic], mode: .auto)
        let route = try #require(routes.first)
        #expect(routes.count == 1 && route.broadcast == 0xc0a801ff)
        #expect(route.packet.count == 102 && route.packet.prefix(6) == Data(repeating: 255, count: 6))
        for n in 1...16 { #expect(route.packet[(n * 6)..<(n * 6 + 6)] == remoteCard.mac) }
        #expect(WakeNetwork.routes(cards: [remoteCard], interfaces: [nic], mode: .direct).isEmpty)
        #expect(WakeNetwork.routes(cards: [remoteCard], interfaces: [nic], mode: .lan).count == 1)
        for card in [localCard, WakeCard(ip: 0xc0a80203, mask: remoteCard.mask, mac: remoteCard.mac),
                     WakeCard(ip: 0x7f000001, mask: remoteCard.mask, mac: remoteCard.mac),
                     WakeCard(ip: 0xc0a801ff, mask: remoteCard.mask, mac: remoteCard.mac),
                     WakeCard(ip: remoteCard.ip, mask: 0xffff00f0, mac: remoteCard.mac),
                     WakeCard(ip: remoteCard.ip, mask: 0, mac: remoteCard.mac),
                     WakeCard(ip: remoteCard.ip, mask: remoteCard.mask, mac: Data(repeating: 0, count: 6)),
                     WakeCard(ip: remoteCard.ip, mask: remoteCard.mask, mac: Data([1, 2, 3, 4, 5, 6])),
                     WakeCard(ip: remoteCard.ip, mask: remoteCard.mask, mac: Data([2, 3, 4]))] {
            #expect(WakeNetwork.routes(cards: [card], interfaces: [nic], mode: .auto).isEmpty)
        }
    }

    @Test func onLinkNetworksOutsideRFC1918StillUseOnlyTheLocalBroadcast() {
        let local = WakeCard(ip: 0xc0000202, mask: 0xffffff00, mac: localCard.mac)
        let peer = WakeCard(ip: 0xc0000205, mask: local.mask, mac: remoteCard.mac)
        let routes = WakeNetwork.routes(cards: [peer], interfaces: [.init(name: "en0", card: local)], mode: .lan)
        #expect(routes.map(\.broadcast) == [0xc00002ff])
        #expect(!WakeCard(ip: 0xe0000004, mask: local.mask, mac: local.mac).valid)
        #expect(!WakeCard(ip: 0x7f000002, mask: local.mask, mac: local.mac).valid)
    }

    @Test func edgeRequiresTravelDwellAndReentry() throws {
        for side in Side.allCases {
            var layout = DisplayLayout.arrange(local: [Monitor("a", 0, 0, 1000, 1000)],
                                               remote: [Monitor("b", 0, 0, 1000, 1000)], side: side)
            let segment = try #require(layout.segments.first { $0.edge.side == side })
            let edge = side.point(axis: segment.boundary - side.sign, along: 400)
            let inner = side.point(axis: segment.boundary - side.sign * 20, along: 400)
            var dwell = WakeDwell()
            #expect(dwell.sample(inner, in: layout, now: 0) == false)
            #expect(dwell.sample(edge, in: layout, now: 0.1) == false)
            #expect(dwell.sample(edge, in: layout, now: 0.6) == false)
            #expect(dwell.sample(inner, in: layout, now: 0.7) == false)
            #expect(dwell.sample(edge, in: layout, now: 0.8) == false)
            #expect(dwell.sample(edge, in: layout, now: 1.6) == true)
            #expect(dwell.sample(edge, in: layout, now: 3) == false)
            layout.settings.disabled = [segment.edge]
            #expect(dwell.sample(inner, in: layout, now: 4) == false)
            #expect(dwell.sample(edge, in: layout, now: 4.1) == false)
            #expect(dwell.sample(edge, in: layout, now: 5) == false)
        }
    }

    @Test @MainActor func onlyExplicitPeerGrantThenReconnectAndRevoke() async throws {
        let f = try PairFixture()
        let a = AccessCenter(links: f.a)
        let b = AccessCenter(links: f.b)
        defer { f.stop() }
        a.console = { .desktop }
        b.console = { .desktop }
        a.wake.interfaces = { [nic] }
        b.wake.interfaces = { [WakeInterface(name: "en1", card: remoteCard)] }
        var sends = 0
        a.wake.send = { _ in sends += 1; return true }
        try await f.connect()
        try await f.pair()
        #expect(!a.wake.canWake && a.wake.remote == nil && !a.wake.automatic)
        #expect(b.wake.setSharing(true))
        try await eventually { a.wake.remote?.cards == [remoteCard] }
        #expect(!a.wake.canWake && a.wake.setAutomatic(true))
        #expect(a.wake.resumeWake == .off)
        #expect(a.wake.setResumeWake(.all) && a.wake.resumeWake == .all)
        f.a.disconnectCurrent()
        try await eventually { f.b.online == nil }
        #expect(a.wake.canWake)
        a.wake.request(now: 100)
        a.wake.request(now: 101)
        #expect(a.wake.status == .waiting && sends == 1)
        a.wake.tick(now: 131)
        #expect(a.wake.status == .timedOut)
        a.wake.request(now: 132)
        #expect(a.wake.status == .waiting && sends == 2)
        try await f.connect()
        try await eventually { f.a.online != nil && a.wake.status == .connected }
        #expect(b.wake.setSharing(false))
        try await eventually { a.wake.remote == nil && !a.wake.automatic && a.wake.resumeWake == .off }
        f.a.disconnectCurrent()
        a.wake.request(now: 205)
        a.wake.request(now: 206, onResume: true)
        #expect(sends == 2)
    }

    @Test func resumeWakePreservesExistingPairRecords() throws {
        let record = Data(#"{"lock":true,"resumeWake":"direct"}"#.utf8)
        let grant = try JSONDecoder().decode(AccessGrant.self, from: record)
        #expect(grant.lock && grant.resumeWake == .direct)
        #expect(try JSONDecoder().decode(AccessGrant.self, from: JSONEncoder().encode(grant)) == grant)
        for (value, mode) in [("true", ResumeWakeMode.all), ("false", .off), (#""unknown""#, .off)] {
            let legacy = Data("{\"lock\":true,\"resumeWake\":\(value)}".utf8)
            let restored = try JSONDecoder().decode(AccessGrant.self, from: legacy)
            #expect(restored.lock && restored.resumeWake == mode)
        }
    }

    @Test @MainActor func directSessionCanShareLANWakeCardsWithoutEnablingManualBroadcast() async throws {
        let pair = try PairFixture()
        defer { pair.stop() }
        let a = AccessCenter(links: pair.a), b = AccessCenter(links: pair.b)
        a.console = { .desktop }
        b.console = { .desktop }
        pair.a.nextLoopbackLabel = Route(kind: .usb, name: "en5")
        pair.b.nextLoopbackLabel = Route(kind: .usb, name: "en8")
        b.wake.interfaces = { [WakeInterface(name: "en0", card: remoteCard)] }
        a.wake.interfaces = { [nic] }
        a.wake.send = { _ in Issue.record("仅直连时手动唤醒不能广播"); return false }
        try await pair.connect()
        try await pair.pair()
        pair.a.changeMode(.direct)
        pair.b.changeMode(.direct)
        #expect(b.wake.setSharing(true))
        try #require(b.wake.advertised == 1)
        // Transport will retire the real loopback socket in direct mode.
        a.wake.receive([remoteCard])
        #expect(a.wake.remote?.cards == [remoteCard])
        #expect(!a.wake.setAutomatic(true))
        try #require(a.wake.setResumeWake(.direct))
        pair.a.disconnectCurrent()
        #expect(!a.wake.canWake)
        a.wake.request(now: 100)
        #expect(a.wake.status == .idle)
        var routes = [WakeRoute]()
        a.wake.send = { routes.append($0); return true }
        a.wake.directActive = { $0 == Route(kind: .usb, name: "en5") }
        a.wake.request(now: 101, onResume: true)
        #expect(routes.map(\.name) == [nic.name])
        #expect(routes.first?.broadcast == 0xc0a801ff && a.wake.status == .waiting)
    }

    @Test(arguments: [LinkKind.ethernet, .wifi])
    @MainActor func directOnlyNeverWakesOverALANSessionAlone(_ kind: LinkKind) async throws {
        let pair = try PairFixture(), desktop = Desktop()
        defer { pair.stop(); desktop.cleanUp() }
        let app = try desktop.app(pair.a)
        defer { app.terminate() }
        pair.a.nextLoopbackLabel = Route(kind: kind, name: "en7")
        pair.b.nextLoopbackLabel = Route(kind: .wifi, name: "en0")
        let wake = app.access.wake
        wake.interfaces = { [nic] }
        wake.directActive = { _ in true }
        var sends = 0
        wake.send = { _ in sends += 1; return true }
        try await pair.connect()
        try await pair.pair()
        try #require(pair.a.updateAccess { $0.remoteWake = WakeLease(cards: [remoteCard], received: Date()) })
        try #require(wake.setResumeWake(.direct))
        wake.peerDisplay(true, now: 0)
        wake.request(now: 1, onResume: true)
        #expect(wake.status == .idle)
        pair.a.disconnectCurrent()
        try await eventually { wake.canWake }
        wake.request(now: 20, onResume: true)
        #expect(sends == 0 && wake.status == .idle)
        try #require(wake.setResumeWake(.off))
        wake.request(now: 21, onResume: true)
        #expect(sends == 0 && wake.status == .idle)
        try #require(wake.setResumeWake(.all))
        wake.request(now: 22, onResume: true)
        #expect(sends == 1 && wake.status == .waiting)
    }

    @Test @MainActor func resumeWaitsForTheSameDirectInterfaceBeforeSendingOverLAN() async throws {
        let pair = try PairFixture(), desktop = Desktop()
        defer { pair.stop(); desktop.cleanUp() }
        let app = try desktop.app(pair.a)
        defer { app.terminate() }
        let wake = app.access.wake
        let cable = Route(kind: .thunderbolt, name: "bridge0")
        pair.a.nextLoopbackLabel = cable
        pair.b.nextLoopbackLabel = Route(kind: .thunderbolt, name: "bridge1")
        var active = Route(kind: .usb, name: "en5")
        var checks: [Route] = []
        var packets = [WakeRoute]()
        wake.directActive = { checks.append($0); return $0 == active }
        wake.interfaces = { [nic] }
        wake.send = { packets.append($0); return true }
        try await pair.connect()
        try await pair.pair()
        try #require(pair.a.updateAccess { $0.remoteWake = WakeLease(cards: [remoteCard], received: Date()) })
        app.autoResumeWake(.direct)
        #expect(pair.vaultA.record?.access?.resumeWake == .direct)
        app.launch()
        app.suspend(.sleep)
        pair.a.disconnectCurrent()
        try await eventually { wake.canWake && pair.b.online == nil }
        app.resume(.sleep)
        try await eventually { !checks.isEmpty }
        #expect(checks == [cable] && packets.isEmpty)
        active = cable
        try await eventually { packets.count == 1 }
        #expect(checks == [cable, cable])
        #expect(packets.map(\.name) == [nic.name])

        // A fallback over Wi-Fi must not receive the pending display request.
        pair.a.nextLoopbackLabel = Route(kind: .wifi, name: "en0")
        pair.b.nextLoopbackLabel = Route(kind: .ethernet, name: "en7")
        try await pair.connect()
        try await eventually { wake.status == .connected }
        wake.peerDisplay(true, now: app.now)
        #expect(wake.status == .connected)
        pair.a.disconnectCurrent()
        wake.request(now: app.now + 15, onResume: true)
        #expect(packets.count == 1)
    }

    @Test @MainActor func directOnlyChecksTheCableAgainForAnOnlineDisplay() async throws {
        let pair = try PairFixture()
        defer { pair.stop() }
        let a = AccessCenter(links: pair.a), b = AccessCenter(links: pair.b)
        a.console = { .desktop }
        b.console = { .desktop }
        let cable = Route(kind: .usb, name: "en5")
        pair.a.nextLoopbackLabel = cable
        pair.b.nextLoopbackLabel = Route(kind: .usb, name: "en8")
        b.wake.interfaces = { [WakeInterface(name: "en0", card: remoteCard)] }
        var displays = 0
        b.wake.wakeDisplay = { displays += 1; return true }
        a.wake.send = { _ in Issue.record("在线时不应广播"); return false }
        try await pair.connect()
        try await pair.pair()
        try #require(b.wake.setSharing(true))
        try await eventually { a.wake.remote?.current == true }
        try #require(a.wake.setResumeWake(.direct))
        b.wake.displaySleep(true)
        try await eventually { a.wake.canWake }
        a.wake.directActive = { _ in false }
        a.wake.request(now: 10, onResume: true)
        #expect(a.wake.status == .idle)
        a.wake.directActive = { $0 == cable }
        a.wake.request(now: 11, onResume: true)
        try await eventually { displays == 1 }
        #expect(a.wake.status == .waiting)
    }

    @Test(arguments: [true, false])
    @MainActor func combinedWakeWaitsForTheLastSleepReason(displayFirst: Bool) async throws {
        let pair = try PairFixture(), desktop = Desktop()
        defer { pair.stop(); desktop.cleanUp() }
        let app = try desktop.app(pair.a)
        defer { app.terminate() }
        let wake = app.access.wake
        wake.interfaces = { [nic] }
        var sends: [TimeInterval] = []
        wake.send = { [weak app] _ in sends.append(app?.now ?? 0); return true }
        try await pair.connect()
        try await pair.pair()
        try #require(pair.a.updateAccess {
            $0.remoteWake = WakeLease(cards: [remoteCard], received: Date())
            $0.resumeWake = .all
        })
        pair.a.disconnectCurrent()
        try await eventually { wake.canWake }
        app.launch()
        let workspace = NotificationCenter()
        let delegate = AppDelegate(model: app)
        delegate.observeWorkspace(workspace)
        defer { workspace.removeObserver(delegate) }
        workspace.post(name: NSWorkspace.screensDidSleepNotification, object: nil)
        workspace.post(name: NSWorkspace.willSleepNotification, object: nil)
        app.desk.updateScreens(SessionFixture.desk.local)
        let first = displayFirst ? NSWorkspace.screensDidWakeNotification : NSWorkspace.didWakeNotification
        let last = displayFirst ? NSWorkspace.didWakeNotification : NSWorkspace.screensDidWakeNotification
        workspace.post(name: first, object: nil)
        workspace.post(name: first, object: nil)
        #expect(app.desk.screens == SessionFixture.desk.local)
        try await Task.sleep(for: .seconds(1))
        #expect(sends.isEmpty && app.access.state == .unavailable)
        let ready = app.now
        workspace.post(name: last, object: nil)
        workspace.post(name: last, object: nil)
        try await eventually { !sends.isEmpty }
        #expect(sends.count == 1 && sends[0] >= ready + 0.75)
        #expect(app.desk.screens == Monitor.current())
    }

    @Test @MainActor func combinedWakeRestoresInputOnTheSameLinkOnlyAfterUnlock() async throws {
        let pair = try PairFixture(), left = Desktop(), right = Desktop()
        defer { pair.stop(); left.cleanUp(); right.cleanUp() }
        let a = try left.app(pair.a), b = try right.app(pair.b)
        defer { a.terminate(); b.terminate() }
        try await pair.connect()
        try await pair.pair()
        a.setSharing(true)
        b.setSharing(true)
        let sender = a.desk.session, receiver = b.desk.session
        try await eventually { sender.enabled && receiver.enabled }
        let channel = try #require(pair.a.activeMetrics)
        sender.takeOver(now: a.now)
        try await eventually { sender.role == .driving && receiver.role == .receiving }
        let down = InputFrame(.key(code: 16, action: .down, keyboard: 40, repeated: false))
        let up = InputFrame(.key(code: 16, action: .up, keyboard: 40, repeated: false))
        #expect(sender.local(down, at: .zero, now: a.now))
        try await eventually { right.keyboard.frames.last == down }

        let center = NotificationCenter()
        let delegate = AppDelegate(model: b)
        delegate.observeWorkspace(center)
        defer { center.removeObserver(delegate) }
        center.post(name: NSWorkspace.willSleepNotification, object: nil)
        center.post(name: NSWorkspace.screensDidSleepNotification, object: nil)
        try await eventually { !sender.enabled && !receiver.enabled && sender.role == .local }
        #expect(right.keyboard.frames.last == up && !left.keyboard.parked)
        center.post(name: NSWorkspace.didWakeNotification, object: nil)
        #expect(b.access.state == .unavailable && !b.desk.localReady)
        right.console = .locked
        center.post(name: NSWorkspace.screensDidWakeNotification, object: nil)
        #expect(b.access.state == .locked && !b.desk.localReady && b.inputRequested)
        #expect(pair.a.activeMetrics === channel)
        right.console = .desktop
        b.updateConsole()
        try await eventually { sender.enabled && receiver.enabled }
        #expect(sender.role == .local && receiver.role == .local)
        receiver.takeOver(now: b.now)
        try await eventually { receiver.role == .driving && sender.role == .receiving }
        #expect(pair.a.activeMetrics === channel)
    }

    @Test @MainActor func resumeWakeRequestsPeerOnceAfterCombinedWakeNotifications() async throws {
        let pair = try PairFixture(), desktop = Desktop()
        defer { pair.stop(); desktop.cleanUp() }
        let app = try desktop.app(pair.a)
        defer { app.terminate() }
        let wake = app.access.wake
        wake.interfaces = { [nic] }
        var sends = 0
        wake.send = { _ in sends += 1; return true }
        try await pair.connect()
        try await pair.pair()
        try #require(pair.a.updateAccess {
            $0.remoteWake = WakeLease(cards: [remoteCard], received: Date())
            $0.resumeWake = .all
        })
        pair.a.disconnectCurrent()
        try await eventually { wake.canWake }
        app.launch()

        app.suspend(.display)
        app.suspend(.sleep)
        app.resume(.display)
        app.resume(.sleep)
        try await eventually { sends == 1 }
        #expect(sends == 1)
        wake.forget()

        desktop.console = .locked
        app.suspend(.display)
        app.resume(.display)
        try await Task.sleep(for: .seconds(1))
        #expect(sends == 1)

        desktop.console = .desktop
        try await eventually { sends == 2 }
        #expect(sends == 2)
    }

    @Test @MainActor func displayWakeRequiresAConnectedGrantAndRealSleep() async throws {
        let f = try PairFixture()
        let a = AccessCenter(links: f.a), b = AccessCenter(links: f.b)
        defer { f.stop() }
        a.console = { .desktop }
        b.console = { .locked }
        var requests = 0
        b.wake.wakeDisplay = { requests += 1; return true }
        b.wake.interfaces = { [] }
        a.wake.send = { _ in Issue.record("已连接时不应广播"); return false }
        try await f.connect()
        try await f.pair()
        b.wake.displaySleep(true)
        b.wake.receiveDisplayRequest(now: 100)
        #expect(requests == 0)
        b.console = { .desktop }
        #expect(b.wake.setSharing(true))
        b.setConsole(.unavailable)
        b.wake.displaySleep(true)
        try await eventually { a.wake.canWake }
        a.wake.request(now: 110)
        try await eventually { requests == 1 }
        #expect(a.wake.status == .waiting)
        b.wake.receiveDisplayRequest(now: b.now)
        #expect(requests == 1)
        b.wake.displaySleep(false)
        b.setConsole(.locked)
        try await eventually { a.wake.status == .connected && !a.wake.canWake }
        b.wake.receiveDisplayRequest(now: b.now + 40)
        #expect(requests == 1)
    }

    @Test func localInterfaceScanOnlyReportsValidatedCards() {
        let cards = WakeNetwork.interfaces()
        #expect(cards.allSatisfy { $0.name.hasPrefix("en") && $0.card.valid })
        print("Wake · \(cards.count) eligible on-link IPv4 interface(s) · no broadcast")
    }

    @Test @MainActor func expiredOrInvalidGrantsNeverSend() async throws {
        let f = try PairFixture()
        let a = AccessCenter(links: f.a)
        defer { f.stop() }
        a.console = { .desktop }
        a.wake.interfaces = { [nic] }
        a.wake.send = { _ in Issue.record("意外唤醒"); return false }
        try await f.connect()
        try await f.pair()
        let old = Date().addingTimeInterval(-15 * 86400)
        f.a.updateAccess { $0.remoteWake = WakeLease(cards: [remoteCard], received: old) }
        f.a.disconnectCurrent()
        #expect(!a.wake.canWake)
        a.wake.request(now: 0)
        #expect(a.wake.status != .waiting)
    }
}
