import AppKit
import Foundation
import Testing
@testable import DeskBlend

@Suite @MainActor struct AppTests {
    @Test func commandQClosesTheWindowByDefaultAndKeepsExplicitQuit() throws {
        let desktop = Desktop()
        defer { desktop.cleanUp() }
        let app = try desktop.app(Connections(name: "Local", localTest: true))
        defer { app.terminate() }
        let main = AppDelegate.makeMainMenu(for: app)
        let menu = try #require(main.items.first?.submenu)
        let quit = try #require(menu.item(withTitle: "退出 DeskBlend"))
        #expect(quit.action == #selector(NSApplication.terminate(_:)))
        #expect(!quit.isHidden && quit.keyEquivalent.isEmpty)
        let close = try #require(menu.items.first { $0.keyEquivalent == "q" })
        try #require(close.action == #selector(NSWindow.performClose(_:)))
        #expect(menu.items.first { $0.keyEquivalent == "w" }?.action == close.action)

        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 120, height: 80),
                              styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.orderFront(nil)
        close.target = window
        let key = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command,
                                               timestamp: 1, windowNumber: window.windowNumber, context: nil,
                                               characters: "q", charactersIgnoringModifiers: "q", isARepeat: false, keyCode: 12))
        #expect(menu.performKeyEquivalent(with: key))
        #expect(!window.isVisible)
    }

    @Test func commandQUpdatesImmediatelyAndOnRelaunch() throws {
        let domain = "local.deskblend.shortcuts.\(UUID())"
        let settings = try #require(UserDefaults(suiteName: domain))
        defer { settings.removePersistentDomain(forName: domain) }
        let app = AppModel(defaults: settings)
        defer { app.terminate() }
        let main = AppDelegate.makeMainMenu(for: app)
        let menu = try #require(main.items.first?.submenu)
        app.quitOnCommandQ = true
        #expect(menu.items.filter { $0.keyEquivalent == "q" }.map(\.action) == [#selector(NSApplication.terminate(_:))])
        #expect(menu.items.first { $0.keyEquivalent == "w" }?.action == #selector(NSWindow.performClose(_:)))
        let reopened = AppModel(defaults: settings)
        defer { reopened.terminate() }
        let newMain = AppDelegate.makeMainMenu(for: reopened)
        let newMenu = try #require(newMain.items.first?.submenu)
        #expect(newMenu.item(withTitle: "退出 DeskBlend")?.keyEquivalent == "q")
        reopened.quitOnCommandQ = false
        #expect(newMenu.items.filter { $0.keyEquivalent == "q" }.map(\.action) == [#selector(NSWindow.performClose(_:))])
    }

    @Test func freshGrantsOnlyChangeTheReopenHint() async throws {
        var live = Permissions(listen: false, post: false, targets: true, secure: false)
        let app = AppModel(readPermissions: { live })
        defer { app.terminate() }
        app.checkFreshPermissions = { Permissions(listen: true, post: false, targets: true, secure: false) }
        app.reviewPermissions()
        try await eventually { app.permissionState(\.listen) == .needsReopen }
        #expect(app.permissionState(\.post) == .missing)
        #expect(app.permissionState(\.targets) == .allowed)
        app.checkFreshPermissions = { Permissions(listen: true, post: true, targets: true, secure: false) }
        app.reviewPermissions()
        try await eventually { app.permissionState(\.post) == .needsReopen }
        app.setSharing(true)
        #expect(!app.permissions.ready && !app.sharing)
        #expect(app.permissions == live)
        live.listen = true
        live.post = true
        app.refreshPermissions()
        #expect(app.permissionState(\.listen) == .allowed)
        #expect(app.permissionState(\.post) == .allowed)
        #expect(!app.sharing)
        live.post = false
        app.refreshPermissions()
        #expect(app.permissionState(\.post) == .missing)
    }

    @Test func failedAndSupersededChecksCannotSuggestAReopen() async throws {
        let granted = Permissions(listen: true, post: true, targets: true, secure: false)
        var live = Permissions(listen: true, post: true, targets: false, secure: true)
        let app = AppModel(readPermissions: { live })
        defer { app.terminate() }
        var started = false, finished = false
        app.checkFreshPermissions = {
            started = true
            try? await Task.sleep(for: .seconds(2))
            finished = true
            return granted
        }
        app.reviewPermissions()
        try await eventually { started }
        var attempts = 0
        app.checkFreshPermissions = { attempts += 1; return nil }
        app.reviewPermissions()
        try await eventually { finished && attempts == 1 }
        #expect(app.permissionState(\.targets) == .missing)
        #expect(app.permissions.issue?.contains("安全输入") == true)
        live = granted
        app.refreshPermissions()
        app.reviewPermissions()
        #expect(attempts == 1)
    }

    @Test func permissionProbeOnlyAcceptsItsOwnExitCodes() {
        for value in 0...7 {
            let grants = Permissions(listen: value & 1 != 0, post: value & 2 != 0,
                                     targets: value & 4 != 0, secure: false)
            #expect(PermissionProbe.decode(PermissionProbe.encode(grants)) == grants)
        }
        for code: Int32 in [-1, 0, 1, 9, 127, 255] { #expect(PermissionProbe.decode(code) == nil) }
    }

    @Test func blockedSharingTracksEffectivePermissionsWithoutAStaleAlert() {
        var grants = Permissions(listen: false, post: false, targets: true, secure: false)
        let app = AppModel(readPermissions: { grants })
        defer { app.terminate() }
        app.setSharing(true)
        #expect(app.page == .permissions)
        #expect(!app.sharing)
        #expect(app.permissions.issue == "输入监听、事件投递尚未生效")
        #expect(app.notice == nil)
        grants.listen = true
        app.refreshPermissions()
        #expect(app.permissions.issue == "事件投递尚未生效")
        grants.post = true
        app.refreshPermissions()
        #expect(app.permissions.issue == nil)
        #expect(app.notice == nil)
        #expect(!app.sharing)
        grants.secure = true
        app.setSharing(true)
        #expect(app.permissions.issue?.contains("安全输入") == true)
        #expect(!app.sharing)
        grants.secure = false
        grants.listen = false
        app.refreshPermissions()
        #expect(app.permissions.issue == "输入监听尚未生效")
    }

    @Test func reopeningUsesTheSameBundleAndPreservesThePair() async throws {
        let pair = try PairFixture(), desktop = Desktop()
        let app = try desktop.app(pair.a)
        defer { app.terminate(); pair.stop(); desktop.cleanUp() }
        try await pair.connect()
        try await pair.pair()
        let peer = try #require(pair.vaultA.record?.pin)
        desktop.console = .locked
        await app.reopenForPermissions(open: { _, _ in
            Issue.record("Reopened while locked")
            return 42
        }, quit: { Issue.record("Quit while locked") })
        #expect(app.running && pair.a.online?.pin == peer)
        desktop.console = .desktop
        var quit = false
        await app.reopenForPermissions(open: { url, config in
            #expect(url == Bundle.main.bundleURL)
            #expect(config.createsNewApplicationInstance)
            #expect(config.arguments == ["--show-permissions"])
            #expect(!app.running)
            #expect(!quit)
            return 42
        }, quit: { quit = true })
        #expect(quit)
        #expect(pair.vaultA.record?.pin == peer)
    }

    @Test func reopeningCannotInterruptPairingOrActiveTransfers() async throws {
        let pair = try PairFixture()
        let board = NSPasteboard.withUniqueName()
        let domain = "local.deskblend.reopen.tests.\(UUID())"
        let settings = try #require(UserDefaults(suiteName: domain))
        defer { settings.removePersistentDomain(forName: domain) }
        let app = AppModel(defaults: settings, connections: pair.a, board: board, secureInput: { false })
        app.access.console = { .desktop }
        defer { app.terminate(); pair.stop(); board.releaseGlobally() }
        try await pair.connect()
        try await pair.offer()
        let code = try #require(pair.a.confirmation?.code)
        func tryWhileBusy() async {
            await app.reopenForPermissions(open: { _, _ in
                Issue.record("Opened a second copy during an active operation")
                return 42
            }, quit: { Issue.record("Interrupted an active operation") })
            #expect(!app.reopening)
        }
        await tryWhileBusy()
        #expect(pair.a.confirmation?.code == code)
        pair.a.approve()
        pair.b.approve()
        try await eventually { pair.a.online != nil && pair.b.online != nil }
        let peerBoard = NSPasteboard.withUniqueName()
        let peer = Sharing(links: pair.b, board: peerBoard)
        defer { peer.set(.off); peerBoard.releaseGlobally() }
        let both = ShareOptions(clipboard: true, files: true)
        app.setExchange(both)
        peer.set(both)
        try await eventually { peer.link.ready && app.exchange.link.ready }
        try #require(app.reopenBlocker == nil)
        board.clearContents()
        board.setString("in flight", forType: .string)
        app.exchange.tick()
        #expect(app.reopenBlocker?.contains("剪贴板") == true)
        try await eventually { peerBoard.string(forType: .string) == "in flight" && app.reopenBlocker == nil }
        let scratch = try ScratchSpace()
        defer { scratch.remove() }
        let file = scratch.url("input")
        try Data([1]).write(to: file)
        let selection = try #require(SelectedFiles([file]))
        let offer = try #require(peer.files.publish(selection))
        peer.link.receive = { _ in }
        let transfer = Task { try await app.exchange.files.fetch(offer, index: 0, destination: scratch.url("copy")) }
        try await eventually { app.exchange.transferringFiles }
        await tryWhileBusy()
        #expect(app.exchange.transferringFiles && app.exchange.link.local == both)
        #expect(pair.a.online != nil)
        app.exchange.files.cancel(offer.id)
        _ = await transfer.result
    }

    @Test(arguments: [false, true])
    func failedReopenKeepsTheAppAndRestartsDiscovery(reusedOldProcess: Bool) async throws {
        let pair = try PairFixture(), desktop = Desktop()
        let app = try desktop.app(pair.a)
        defer { app.terminate(); pair.stop(); desktop.cleanUp() }
        try await pair.connect()
        try await pair.pair()
        let peer = try #require(pair.a.online?.pin)
        await app.reopenForPermissions(open: { _, _ in
            if reusedOldProcess { return getpid() }
            throw CocoaError(.fileNoSuchFile)
        }, quit: { Issue.record("Quit without a replacement process") })
        #expect(!app.reopening)
        #expect(app.notice?.contains("退出 DeskBlend") == true)
        #expect(app.notice?.contains("⌘Q") == false)
        try await eventually { pair.a.port != nil && pair.b.online == nil }
        pair.a.connectTest(port: try #require(pair.b.port))
        try await eventually { pair.a.online?.pin == peer && pair.b.online != nil }
        #expect(!app.sharing)
    }

    @Test func unchangedStatusSkipsAppKitReadsAndRefreshesAReplacementButton() throws {
        final class Button: NSButton {
            var reads = 0
            override var image: NSImage? {
                get { reads += 1; return super.image }
                set { super.image = newValue }
            }
            override var title: String {
                get { reads += 1; return super.title }
                set { super.title = newValue }
            }
            override var toolTip: String? {
                get { reads += 1; return super.toolTip }
                set { super.toolTip = newValue }
            }
        }
        let desktop = Desktop()
        defer { desktop.cleanUp() }
        let app = try desktop.app(Connections(name: "Local", localTest: true))
        defer { app.terminate() }
        app.showLatency = true
        let delegate = AppDelegate(model: app)
        let button = Button(frame: .zero)
        delegate.configureStatusButton(button)
        button.reads = 0
        for _ in 0..<20 { delegate.configureStatusButton(button) }
        #expect(button.reads == 0)
        let replacement = NSButton(frame: .zero)
        delegate.configureStatusButton(replacement)
        #expect(replacement.image != nil && replacement.title == " —")
        #expect(replacement.toolTip == app.serviceTitle)
    }

    @Test func statusButtonOnlyReplacesItsImageWhenTheSymbolChanges() throws {
        final class Button: NSButton {
            var changes = 0
            override var image: NSImage? { didSet { changes += 1 } }
        }
        let desktop = Desktop()
        defer { desktop.cleanUp() }
        let app = try desktop.app(Connections(name: "Local", localTest: true))
        defer { app.terminate() }
        let delegate = AppDelegate(model: app)
        let button = Button(frame: .zero)
        delegate.configureStatusButton(button)
        button.changes = 0
        for _ in 0..<20 { delegate.configureStatusButton(button) }
        #expect(button.changes == 0)
        app.showLatency = true
        delegate.configureStatusButton(button)
        #expect(button.title == " —" && button.changes == 0)
        button.changes = 0
        app.cable = NearbyPeer(pin: "peer", name: "Mac", route: .init(kind: .usb, name: "test"))
        delegate.configureStatusButton(button)
        #expect(button.image != nil && button.changes == 1)
        button.changes = 0
        for _ in 0..<20 { delegate.configureStatusButton(button) }
        #expect(button.changes == 0)
        button.changes = 0
        app.cable = nil
        delegate.configureStatusButton(button)
        #expect(button.image != nil && button.changes == 1)
    }

    @Test func menuLatencyFollowsLiveSocketAndClearsOnDisconnect() async throws {
        let key = "local.deskblend.status.tests.\(UUID())"
        let settings = try #require(UserDefaults(suiteName: key))
        defer { settings.removePersistentDomain(forName: key) }
        let pair = try PairFixture()
        defer { pair.stop() }
        let hardware = StubAudioHardware()
        let app = AppModel(defaults: settings, connections: pair.a, audioHardware: hardware)
        defer { app.terminate() }
        let button = NSButton(frame: .zero)
        let delegate = AppDelegate(model: app)
        app.onUpdate = { delegate.configureStatusButton(button) }
        defer { app.onUpdate = nil }
        app.showLatency = true
        #expect(button.title == " —")
        try await pair.connect()
        try await pair.pair()
        try await eventually { app.links.latency.median != nil }
        app.onUpdate?()
        #expect(button.title.hasSuffix(" ms"))
        #expect(button.toolTip?.contains("Test-B · 本机回环") == true)
        app.showLatency = false
        #expect(button.title.isEmpty)
        app.audio.setEnabled(.input, true)
        hardware.report?(AudioReport(scanned: true, recording: true))
        app.onUpdate?()
        #expect(button.title == " ●" && button.toolTip?.contains("正在共享本机麦克风") == true)
        hardware.report?(AudioReport(scanned: true, recording: false))
        app.onUpdate?()
        #expect(button.title.isEmpty && button.toolTip?.contains("正在共享本机麦克风") == false)
        app.showLatency = true
        pair.a.disconnectCurrent()
        #expect(button.title == " —")
        #expect(button.toolTip?.contains("Test-B") == false)
    }

    @Test func pairedTogglesAndLockRecoveryDoNotNeedInputCapture() async throws {
        let f = try PairFixture()
        let domain = "local.deskblend.exchange.tests.\(UUID())"
        let settings = try #require(UserDefaults(suiteName: domain))
        defer { settings.removePersistentDomain(forName: domain) }
        let boardA = NSPasteboard.withUniqueName(), boardB = NSPasteboard.withUniqueName()
        var secure = false
        let a = AppModel(defaults: settings, connections: f.a, board: boardA, secureInput: { secure })
        let b = AppModel(defaults: settings, connections: f.b, board: boardB, secureInput: { false })
        // The test owns both simulated console states, even on a locked build Mac.
        a.access.console = { .desktop }
        b.access.console = { .desktop }
        defer {
            a.terminate()
            b.terminate()
            boardA.releaseGlobally()
            boardB.releaseGlobally()
        }
        try await f.connect()
        try await f.pair()
        a.setExchange(.init(clipboard: true, files: true))
        b.setExchange(.init(clipboard: true, files: false))
        try await eventually { a.exchange.link.ready && b.exchange.link.ready }
        #expect(!a.exchange.link.effective.files && a.exchange.link.effective.clipboard)
        #expect(!a.sharing && !b.sharing)
        a.suspend()
        #expect(a.exchange.link.local == .off)
        try await eventually { !b.exchange.link.ready }
        a.access.console = { .locked }
        a.resume()
        #expect(!a.exchange.link.ready && !a.links.desktopAllowed)
        a.setExchange(.init(clipboard: true, files: true))
        #expect(a.exchange.link.local == .off)
        a.access.console = { .desktop }
        a.reportedLock(false)
        #expect(!a.exchange.link.ready && a.links.desktopAllowed)
        secure = true
        a.setExchange(.init(clipboard: true, files: true))
        #expect(a.exchange.link.local == .off)
        secure = false
        a.setExchange(.init(clipboard: true, files: true))
        try await eventually { a.exchange.link.ready }
        b.forget()
        try await eventually { a.exchange.link.local == .off && b.exchange.link.local == .off }
    }

    @Test func unpairedSearchIsNotPersistedEvenAfterAnUpgrade() async throws {
        let fixture = try PairFixture(), desktop = Desktop()
        defer { fixture.stop(); desktop.cleanUp() }
        let identity = try #require(fixture.a.controllerIdentity)
        fixture.a.stop()
        let settings = try #require(UserDefaults(suiteName: desktop.domain))
        settings.set(true, forKey: "discoverOnOpen")
        let app = try desktop.app(fixture.a)
        defer { app.terminate() }
        app.access.login.inspect = { .init(personal: true, state: .damaged) }
        app.readIdentity = { identity }
        app.launch()
        #expect(!app.running && !settings.bool(forKey: "discoverOnOpen"))
        app.startDiscovery()
        #expect(app.running && !settings.bool(forKey: "discoverOnOpen"))
        try await fixture.connect()
        try await fixture.pair()
        #expect(settings.bool(forKey: "discoverOnOpen") && app.cable == nil)
        #expect(app.serviceTitle.contains("已连接") && app.sessionTitle.contains("已关闭"))
        app.stopDiscovery()
        #expect(fixture.a.trusted != nil && !app.running && !settings.bool(forKey: "discoverOnOpen"))
        try await eventually { fixture.b.online == nil }
        app.startDiscovery()
        #expect(settings.bool(forKey: "discoverOnOpen"))
        try await fixture.connect()
        try await eventually { fixture.a.online != nil && fixture.b.online != nil }
        #expect(fixture.a.confirmation == nil && fixture.b.confirmation == nil)
    }

    @Test func invitationsExpireWithTheirPairingAttempt() async throws {
        let pair = try PairFixture(), desktop = Desktop()
        defer { pair.stop(); desktop.cleanUp() }
        let app = try desktop.app(pair.b)
        defer { app.terminate() }
        var cleared = [String]()
        app.onClearAlert = { cleared.append($0) }
        try await pair.connect()
        try await pair.offer()
        let first = try #require(app.alertID)
        let pin = try #require(pair.a.localPin)
        #expect(app.currentAlert(first, pin: pin))
        pair.b.decline()
        try await eventually { pair.a.confirmation == nil }
        #expect(!app.currentAlert(first, pin: pin) && cleared == [first])
        try await pair.offer()
        let second = try #require(app.alertID)
        #expect(!app.currentAlert(first, pin: pin) && app.currentAlert(second, pin: pin))
        pair.a.approve()
        pair.b.approve()
        try await eventually { pair.a.online != nil && pair.b.online != nil }
        #expect(!app.currentAlert(second, pin: pin) && cleared == [first, second])
        app.pair(pin)
        #expect(pair.b.confirmation == nil && pair.b.available.isEmpty)
        pair.b.disconnectCurrent()
        #expect(app.connectionTitle == "等待这台 Mac 上线" && app.networkTitle == "服务运行中")
        app.stopDiscovery()
        #expect(app.startTitle == "恢复连接")
        let fresh = Connections(name: "Test-B", vault: pair.vaultB, localTest: true)
        let relaunched = try desktop.app(fresh)
        defer { relaunched.terminate() }
        relaunched.access.login.inspect = { .init(personal: true, state: .damaged) }
        relaunched.launch()
        #expect(!relaunched.running && fresh.port == nil && relaunched.startTitle == "恢复连接")
    }

    @Test func privateUntilOptIn() throws {
        let name = "local.deskblend.app.tests.\(UUID())"
        let settings = try #require(UserDefaults(suiteName: name))
        defer { settings.removePersistentDomain(forName: name) }
        let app = AppModel(defaults: settings)
        #expect(!app.sharing)
        #expect(app.exchange.link.local == .off && !app.exchange.link.ready)
        #expect(app.links.state == .idle)
        #expect(!app.desk.session.enabled)
        #expect(app.filter == .idle)
        #expect(!app.probe.isActive)
        #expect(app.links.trusted == nil)
        #expect(app.links.port == nil)
        #expect(app.links.localPin == nil)
        #expect(app.mode == .auto)
        app.changeMode(.direct)
        app.showLatency = true
        let reboot = AppModel(defaults: settings)
        #expect(reboot.mode == .direct && reboot.showLatency)
        #expect(!reboot.sharing)
        #expect(reboot.exchange.link.local == .off)
        #expect(reboot.links.state == .idle)
        app.stopAllSharing("已通过 ⌃⌥Esc 停止共享。")
        #expect(app.notice == "已通过 ⌃⌥Esc 停止共享。")
        #expect(!app.sharing && !app.probe.isActive)
    }
}
