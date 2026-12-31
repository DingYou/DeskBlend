import AppKit
import LoginKit
import PersonalSetupKit
import Testing
@testable import DeskBlend

/// Exercise the AppModel and both TLS endpoints without installing a system input tap.
@MainActor final class LocalFilter: EventTap {
    private var active: Mode?
    var starts = 0
    var failures = 0
    override var mode: Mode? { active }
    override var isEnabled: Bool { active != nil }
    override func start(_ requested: Mode) -> Bool {
        starts += 1
        if failures > 0 { failures -= 1; active = nil; return false }
        active = requested
        return true
    }
    override func stop() { active = nil }
}

@MainActor final class Desktop {
    var console = ConsoleState.desktop
    var grants = Permissions(listen: true, post: true, targets: true, secure: false)
    let board = NSPasteboard.withUniqueName()
    let keyboard = TestDevice()
    let tap = LocalFilter(marker: -1)
    let domain = "local.deskblend.desktop.\(UUID())"

    func app(_ links: Connections) throws -> AppModel {
        let prefs = try #require(UserDefaults(suiteName: domain))
        let lights = SimulatedBacklights()
        let displays = GammaFixture()
        let colors = ColorSyncController(links: links, defaults: prefs,
            sampler: AmbientSampler(lidClosed: { false }, open: { OfficeLight() }),
            access: displays.access, screens: { [displays.first, displays.second] })
        let brightness = BrightnessSyncController(links: links, defaults: prefs, source: .init { 222 },
                                                   access: lights.access, screens: { lights.screens })
        let app = AppModel(defaults: prefs, connections: links, board: board, eventTap: tap,
                           sessionDevice: keyboard, readPermissions: { self.grants }, secureInput: { self.grants.secure },
                           colorSync: colors, brightnessSync: brightness)
        app.access.console = { self.console }
        return app
    }

    func cleanUp() {
        board.releaseGlobally()
        UserDefaults(suiteName: domain)?.removePersistentDomain(forName: domain)
    }
}

/// Substitute the foreground panel only. Use the real pad, control and TLS exchange.
@MainActor private final class TestLockPanel: LoginWindowPresenting {
    let access: AccessCenter
    let pad = LoginPad(frame: .zero)
    private(set) var isPresented = false

    init(_ access: AccessCenter) {
        self.access = access
        pad.access = access
        access.inForeground = { [weak self] in self?.isPresented == true }
        access.control.ended = { [weak self] in self?.isPresented = false }
    }

    func showEdge(peer: TrustedPeer, pointer: LockPointer) {
        guard access.edgeOffer != nil, peer.pin == access.links.online?.pin else { return }
        isPresented = true
        pad.pointer = pointer
        access.control.begin(now: access.now)
    }

    func stopEdge() {
        if isPresented { access.control.cancel(.focus) }
    }

    func show(peer: TrustedPeer) { Issue.record("Unexpected manual window") }

    func move(_ app: AppModel, toward seam: Segment, inset: CGFloat, keysUp: Bool = true) {
        let side = seam.edge.side
        let point = side.point(axis: seam.boundary - side.sign * inset, along: (seam.low + seam.high) / 2)
        app.trackEdge(app.now, sample: { (point, 42, 0) }, keysUp: { keysUp })
    }
}

@Suite @MainActor struct LockSharingTests {
    @Test(arguments: [false, true])
    func lockShortcutUsesTheOriginatingMacEvenWhileDriving(lockBoth: Bool) async throws {
        let pair = try PairFixture(), left = Desktop(), right = Desktop()
        defer { pair.stop(); left.cleanUp(); right.cleanUp() }
        let a = try left.app(pair.a), b = try right.app(pair.b)
        defer { a.terminate(); b.terminate() }
        a.desk.updateScreens(SessionFixture.desk.local)
        b.desk.updateScreens(SessionFixture.desk.remote)
        try await pair.connect()
        try await pair.pair()
        a.setSharing(true)
        b.setSharing(true)
        try await eventually { a.desk.session.enabled && b.desk.session.enabled }
        a.desk.session.takeOver(now: a.now)
        try await eventually { a.desk.session.role == .driving && b.desk.session.role == .receiving }
        #expect(!a.lockAllMacs && !b.lockAllMacs)
        a.lockAllMacs = lockBoth
        b.lockAllMacs = !lockBoth
        let down = InputFrame(.key(code: 12, action: .down, keyboard: 0, repeated: false), flags: 0x140000)
        let up = InputFrame(.key(code: 12, action: .up, keyboard: 0, repeated: false), flags: 0x140000)
        // Passing the physical event to macOS locks the source. No real event is posted in this test.
        #expect(left.tap.consume(down, .zero) == !lockBoth)
        #expect(left.tap.consume(up, .zero) == !lockBoth)
        try await eventually { right.keyboard.frames.count >= 3 }
        let keys = right.keyboard.frames.suffix(2)
        #expect(keys.map(\.flags) == [0x140000, 0x140000])
        #expect(keys.map(\.action) == [down.action, up.action])
        #expect(left.keyboard.frames.isEmpty)
        #expect(left.keyboard.parked == !lockBoth)
    }

    @Test func lockAllStaysLocalToTheSettingAndNeverQueuesAnOfflinePress() async throws {
        let pair = try PairFixture(), left = Desktop(), right = Desktop()
        defer { pair.stop(); left.cleanUp(); right.cleanUp() }
        let first = try right.app(pair.b)
        first.lockAllMacs = true
        first.terminate()
        let a = try left.app(pair.a), b = try right.app(pair.b)
        defer { a.terminate(); b.terminate() }
        a.desk.updateScreens(SessionFixture.desk.local)
        b.desk.updateScreens(SessionFixture.desk.remote)
        try await pair.addAgain()
        try await pair.pair()
        #expect(!a.lockAllMacs && b.lockAllMacs && !b.quitOnCommandQ)
        a.setSharing(true)
        b.setSharing(true)
        func ready() -> Bool {
            a.desk.session.keyboard.state != nil && b.desk.session.keyboard.state != nil
        }
        try await eventually { ready() }
        let key = InputFrame(.key(code: 12, action: .down, keyboard: 40, repeated: false), flags: 0x140000)
        b.reportedLock(true)
        try await eventually { !a.desk.session.enabled }
        b.reportedLock(false)
        try await eventually { ready() }
        #expect(left.keyboard.frames.isEmpty)
        pair.b.disconnectCurrent()
        try await eventually { pair.a.online == nil && pair.b.online == nil }
        #expect(!right.tap.consume(key, .zero))
        try await pair.connect()
        try await eventually { ready() }
        #expect(left.keyboard.frames.isEmpty)
        #expect(!right.tap.consume(key, .zero))
        try await eventually { left.keyboard.frames.count == 2 }
    }

    @Test func slideBackWithoutUnlockingStopsInputAndAllowsANewApproach() async throws {
        let pair = try PairFixture(), left = Desktop(), right = Desktop()
        defer { pair.stop(); left.cleanUp(); right.cleanUp() }
        let a = try left.app(pair.a), b = try right.app(pair.b)
        defer { a.terminate(); b.terminate() }
        a.desk.updateScreens(SessionFixture.desk.local)
        b.desk.updateScreens(SessionFixture.desk.remote)
        pair.a.nextLoopbackLabel = Route(kind: .usb, name: "en3")
        pair.b.nextLoopbackLabel = Route(kind: .usb, name: "en4")
        try await pair.connect()
        try await pair.pair()
        b.access.canPost = { true }
        b.access.receiver.beginMonitoring = { true }
        b.access.receiver.localActivity = { false }
        var posted: [LoginAction] = []
        b.access.receiver.post = { posted.append($0); return true }
        try #require(b.access.setLockGrant(true))
        a.setSharing(true)
        b.setSharing(true)
        try await eventually { a.desk.session.enabled && b.desk.session.enabled && a.desk.layout != nil }
        let panel = TestLockPanel(a.access)
        a.controller = panel
        let seam = try #require(a.desk.layout?.enabledSegments.first)
        let side = seam.edge.side
        right.console = .locked
        b.updateConsole()
        try await eventually { a.access.edgeOffer != nil }
        panel.move(a, toward: seam, inset: 30)
        panel.move(a, toward: seam, inset: 1)
        try await eventually { a.access.control.active && b.access.receiver.active }
        let pad = panel.pad
        pad.frame = CGRect(x: 0, y: 0, width: 380, height: 68)
        pad.refreshPointer()
        try pad.pressForTest(48)
        try await eventually { posted.count == 2 }
        let delta = side.point(axis: -40 * side.sign, along: 0)
        let motion = try #require(CGEvent(mouseEventSource: nil, mouseType: .mouseMoved,
                                          mouseCursorPosition: .zero, mouseButton: .left))
        motion.setDoubleValueField(.mouseEventDeltaX, value: delta.x)
        motion.setDoubleValueField(.mouseEventDeltaY, value: delta.y)
        pad.mouseMoved(with: try #require(NSEvent(cgEvent: motion)))
        try #require(!panel.isPresented && !a.access.control.engaged)
        let target = try #require(pad.pointer?.returnTarget)
        #expect(side.axis(target) == seam.boundary - 4 * side.sign)
        try pad.pressForTest(36)
        try await eventually { !b.access.receiver.active && a.access.edgeOffer != nil }
        #expect(posted.count == 2 && !a.sharing && b.access.state == .locked)
        panel.move(a, toward: seam, inset: 1)
        #expect(!panel.isPresented)
        panel.move(a, toward: seam, inset: 30)
        panel.move(a, toward: seam, inset: 1)
        try await eventually { a.access.control.active }
        #expect(pad.pointer?.returnTarget == nil)
        try pad.pressForTest(53)
        try await eventually { !panel.isPresented && !b.access.receiver.active }
        #expect(posted.count == 2 && b.access.state == .locked)
        right.console = .desktop
        b.updateConsole()
        try await eventually { a.desk.peerReady }
        a.refreshPermissions()
        #expect(a.sharing && a.desk.session.role == .local)
    }

    @Test(arguments: [true, false]) func edgeSubmitWaitsForDesktopAndRespectsCancellation(_ cancel: Bool) async throws {
        let pair = try PairFixture(), left = Desktop(), right = Desktop()
        defer { pair.stop(); left.cleanUp(); right.cleanUp() }
        let a = try left.app(pair.a), b = try right.app(pair.b)
        defer { a.terminate(); b.terminate() }
        a.desk.updateScreens(SessionFixture.desk.local)
        b.desk.updateScreens(SessionFixture.desk.remote)
        pair.a.nextLoopbackLabel = Route(kind: .usb, name: "en3")
        pair.b.nextLoopbackLabel = Route(kind: .usb, name: "en4")
        try await pair.connect()
        try await pair.pair()
        b.access.canPost = { true }
        var posted: [LoginAction] = []
        b.access.receiver.beginMonitoring = { true }
        b.access.receiver.localActivity = { false }
        b.access.receiver.post = { posted.append($0); return true }
        try #require(b.access.setLockGrant(true))
        #expect(a.access.edgeLockMode == .direct)
        a.colorSync.set(.init(enabled: true, role: .source))
        b.colorSync.set(.init(enabled: true, role: .receiver))
        a.brightnessSync.set(.init(enabled: true, role: .source))
        b.brightnessSync.set(.init(enabled: true, role: .receiver, offsets: ["panel-2": -5]))
        func displaysReady() -> Bool {
            a.colorSync.tick()
            b.colorSync.tick()
            a.brightnessSync.tick()
            b.brightnessSync.tick()
            return b.colorSync.sample?.light != nil && b.brightnessSync.panels.compactMap(\.current) == [89, 174]
        }
        a.setSharing(true)
        b.setSharing(true)
        try await eventually { a.desk.session.enabled && b.desk.session.enabled && displaysReady() }
        right.console = .locked
        b.updateConsole()
        try await eventually { a.access.control.offer?.surface == .locked }
        try await eventually { a.colorSync.direction == nil && a.brightnessSync.direction == nil }
        #expect(!b.brightnessSync.running && !b.colorSync.running)
        let segment = try #require(a.desk.layout?.enabledSegments.first)
        let panel = TestLockPanel(a.access)
        a.controller = panel
        panel.move(a, toward: segment, inset: 30)
        panel.move(a, toward: segment, inset: 1, keysUp: false)
        #expect(!panel.isPresented && a.sharing)
        panel.move(a, toward: segment, inset: 30)
        panel.move(a, toward: segment, inset: 1)
        let control = a.access.control
        let pad = panel.pad
        let pointer = try #require(pad.pointer)
        try await eventually { control.active }
        // The panel enables Secure Event Input itself. A periodic permission
        // check while normal sharing is paused must not tear down the panel.
        left.grants.secure = true
        a.refreshPermissions()
        try #require(panel.isPresented && control.active && !a.sharing && !left.tap.isEnabled)
        pad.refreshPointer()
        try pad.pressForTest(48)
        try pad.pressForTest(36)
        try pad.pressForTest(48)
        try await eventually { !b.access.receiver.active }
        let expected: [LoginAction] = [.pointer(pointer.point.x, pointer.point.y, click: false),
                                       .key(48, 0), .key(36, 0)]
        #expect(posted == expected && !control.engaged)
        left.grants.secure = false
        if cancel { a.setSharing(false) }
        a.refreshPermissions()
        #expect(!a.sharing)
        right.console = .desktop
        b.updateConsole()
        try await eventually { a.desk.peerReady }
        a.refreshPermissions()
        #expect(a.sharing != cancel && a.desk.session.role == .local && posted == expected)
        try await eventually { displaysReady() }
        a.stopAllSharing()
        #expect(!a.access.edgeLockEnabled && !a.brightnessSync.options.enabled && !a.colorSync.options.enabled)
        #expect(b.access.lockEnabled)
    }

    @Test func unlockingHereKeepsTheSeamButWiFiFallbackEndsControl() async throws {
        let pair = try PairFixture(), left = Desktop(), right = Desktop()
        defer { pair.stop(); left.cleanUp(); right.cleanUp() }
        let a = try left.app(pair.a), b = try right.app(pair.b)
        defer { a.terminate(); b.terminate() }
        let panel = TestLockPanel(a.access)
        a.controller = panel
        a.desk.updateScreens(SessionFixture.desk.local)
        b.desk.updateScreens(SessionFixture.desk.remote)
        pair.a.nextLoopbackLabel = Route(kind: .thunderbolt, name: "bridge0")
        pair.b.nextLoopbackLabel = Route(kind: .thunderbolt, name: "bridge1")
        try await pair.connect()
        try await pair.pair()
        b.access.canPost = { true }
        b.access.receiver.beginMonitoring = { true }
        b.access.receiver.localActivity = { false }
        b.access.receiver.post = { _ in Issue.record("Unexpected input"); return false }
        try #require(b.access.setLockGrant(true))
        try await eventually { a.desk.layout != nil }
        let segment = try #require(a.desk.layout?.enabledSegments.first)
        panel.move(a, toward: segment, inset: 30)
        right.console = .locked
        b.updateConsole()
        try await eventually { a.access.edgeOffer != nil }
        left.console = .locked
        a.updateConsole()
        panel.move(a, toward: segment, inset: 1)
        #expect(!panel.isPresented)
        left.console = .desktop
        a.updateConsole()
        try await eventually { a.access.edgeOffer != nil }
        panel.move(a, toward: segment, inset: 1)
        #expect(!panel.isPresented)
        panel.move(a, toward: segment, inset: 30)
        panel.move(a, toward: segment, inset: 1)
        try #require(panel.isPresented)
        try await eventually { a.access.control.active }
        pair.a.disconnectCurrent()
        try await eventually { !panel.isPresented && !a.access.control.engaged && pair.b.online == nil }
        pair.a.nextLoopbackLabel = Route(kind: .wifi, name: "en0")
        pair.b.nextLoopbackLabel = Route(kind: .ethernet, name: "en5")
        try await pair.connect()
        try await eventually { a.access.control.offer?.surface == .locked }
        panel.move(a, toward: segment, inset: 30)
        panel.move(a, toward: segment, inset: 1)
        #expect(!panel.isPresented && !a.access.control.engaged && a.access.edgeOffer == nil)
        #expect(a.prepareController() != nil)
        a.setEdgeLock(.all)
        panel.move(a, toward: segment, inset: 1)
        #expect(!panel.isPresented)
        panel.move(a, toward: segment, inset: 30)
        panel.move(a, toward: segment, inset: 1)
        try await eventually { a.access.control.active }
        try panel.pad.pressForTest(53)
        #expect(!panel.isPresented && !a.access.control.engaged)
        try await eventually { !b.access.receiver.active }
    }

    enum ManagementEnd: CaseIterable {
        case installed, cancelled, failed, manualStop, selectiveStop, permissionLost, secureInput, disconnected, unpaired
    }

    @Test(.serialized, arguments: ManagementEnd.allCases)
    func managementPausesOnlyAfterConfirmationAndRespectsLaterChanges(_ end: ManagementEnd) async throws {
        try await withSharing { app, desktop, pair in
            let (fixture, payload) = try await SetupFixture.prepared { try $0.payload(10).0 }
            let inventory = PersonalInventory(paths: fixture.paths)
            let plan = try inventory.plan(for: payload.identity)
            let login = app.access.login
            login.inspect = {
                guard let current = try? inventory.plan(for: payload.identity) else {
                    return .init(personal: true, state: .damaged)
                }
                return .personalInstallation(current)
            }
            login.operation = { _ in
                #expect(login.managing == .install && !app.sharing && app.exchange.link.local == .off)
                return .status(nil)
            }
            let both = ShareOptions(clipboard: true, files: true)
            app.setExchange(both)
            app.startProbe(intercept: false)
            let deadline = app.probe.until
            await login.refresh()
            try #require(app.sharing && app.probe.isActive && app.exchange.link.local == both)
            try #require(login.canManage())
            var called = false
            login.executeSetup = { _, _ in
                called = true
                #expect(!app.sharing && !app.desk.localReady && !app.probe.isActive && app.filter == .idle)
                #expect(app.exchangeChoice == both && app.exchange.link.local == .off)
                app.refreshPermissions()
                #expect(!app.sharing && app.exchange.link.local == .off)
                switch end {
                case .installed: return try fixture.installer.apply(.install, payload: payload, confirmed: plan)
                case .cancelled: break
                case .failed: throw SetupError.system
                case .manualStop: app.stopAllSharing()
                case .selectiveStop:
                    app.setSharing(false)
                    app.setExchange(.init(clipboard: false, files: true))
                    app.setSharing(true)
                    app.setExchange(both)
                case .permissionLost: desktop.grants.listen = false
                case .secureInput: desktop.grants.secure = true
                case .disconnected:
                    pair.a.disconnectCurrent()
                    try await eventually { pair.b.online == nil }
                case .unpaired: app.forget()
                }
                throw SetupError.cancelled
            }
            await login.manage(.install, confirmed: plan)
            try #require(called && login.managing == nil)
            switch end {
            case .installed, .cancelled, .failed:
                #expect(app.sharing && app.desk.localReady && app.desk.session.role == .local)
                #expect(app.exchange.link.local == both)
                #expect(app.probe.until == deadline && app.probe.isActive)
            case .manualStop, .unpaired:
                #expect(!app.inputRequested && !app.probe.isActive && app.exchangeChoice == .off)
            case .selectiveStop:
                #expect(!app.inputRequested && !app.sharing)
                #expect(app.exchange.link.local == ShareOptions(clipboard: false, files: true))
            case .permissionLost:
                #expect(app.inputRequested && !app.sharing && !app.probe.isActive)
                desktop.grants.listen = true
                app.refreshPermissions()
                #expect(app.sharing && app.desk.localReady && app.exchangeChoice == both)
            case .secureInput, .disconnected:
                #expect(app.sharing == (end == .secureInput) && app.exchange.link.local == .off)
                desktop.grants.secure = false
                if end == .disconnected { try await pair.connect() }
                app.refreshPermissions()
                try await eventually { app.sharing && app.exchange.link.local == both }
            }
        }
    }

    @Test func setupSuspendsDiagnosticsWithoutExtendingTheirDeadlineOrEnablingInput() async throws {
        let (fixture, payload) = try await SetupFixture.prepared { try $0.payload(10).0 }
        let plan = try PersonalInventory(paths: fixture.paths).plan(for: payload.identity)
        let pair = try PairFixture()
        let desktop = Desktop()
        let app = try desktop.app(pair.a)
        defer { app.terminate(); pair.stop(); desktop.cleanUp() }
        let login = app.access.login
        login.inspect = { .personalInstallation(plan) }
        await login.refresh()
        app.startProbe(intercept: true)
        let deadline = try #require(app.probe.until)
        login.executeSetup = { _, _ in
            #expect(!app.probe.isActive && !app.probeIntercept && app.filter == .idle)
            app.startProbe(intercept: true)
            #expect(!app.probe.isActive)
            throw SetupError.cancelled
        }
        await login.manage(.install, confirmed: plan)
        #expect(app.probeIntercept && app.probe.until == deadline && !app.inputRequested)
        app.stopProbe()
        app.windowProbe.start(now: app.now)
        login.executeSetup = { _, _ in
            app.windowProbe.advance(now: app.now)
            #expect(!app.windowProbe.active)
            throw SetupError.cancelled
        }
        await login.manage(.install, confirmed: plan)
        #expect(app.windowProbe.active && !app.sharing && app.exchange.link.local == .off)
        app.windowProbe.start(now: app.now - 21)
        await login.manage(.install, confirmed: plan)
        #expect(!app.windowProbe.active)
    }

    @Test func restrictedInputBlocksSetupButNotStatusRefresh() async throws {
        let (fixture, payload) = try await SetupFixture.prepared { try $0.payload(10).0 }
        let plan = try PersonalInventory(paths: fixture.paths).plan(for: payload.identity)
        let pair = try PairFixture()
        let desktop = Desktop()
        let model = try desktop.app(pair.a)
        defer { model.terminate(); pair.stop(); desktop.cleanUp() }
        let control = model.access.control, login = model.access.login
        control.focused = { true }
        control.receive(.offer(LoginOffer(surface: .locked)), now: model.now)
        control.begin(now: model.now)
        try #require(control.engaged)
        login.inspect = { .personalInstallation(plan) }
        login.executeSetup = { _, _ in Issue.record("Setup during restricted input"); throw SetupError.cancelled }
        await login.refresh()
        #expect(login.setupPlan == plan && !login.canManage())
        await login.manage(.install, confirmed: plan)
        #expect(control.engaged && login.issue != nil)
    }

    private func withSharing(_ check: (AppModel, Desktop, PairFixture) async throws -> Void) async throws {
        let pair = try PairFixture()
        let desktop = Desktop()
        defer { pair.stop(); desktop.cleanUp() }
        let app = try desktop.app(pair.a)
        defer { app.terminate() }
        app.desk.updateScreens(SessionFixture.desk.local)
        try await pair.connect()
        try await pair.pair()
        app.setSharing(true)
        try #require(app.sharing && app.desk.localReady)
        try await check(app, desktop, pair)
    }

    @Test(arguments: [false, true])
    func handoffTimeoutKeepsTheSwitchAndNextRequestAvailable(reserved: Bool) async throws {
        try await withSharing { app, _, pair in
            let options = ShareOptions(clipboard: true, files: true)
            app.setExchange(options)
            pair.b.publish(.site(SessionFixture.desk.remote, ready: true))
            let session = app.desk.session
            try await eventually { session.enabled }
            let start = app.now
            if reserved {
                session.receive(.request(UUID(), CGPoint(x: 80, y: 80)), now: start)
                try #require(session.role == .reserved)
            } else {
                session.takeOver(now: start)
                try #require(session.role == .requesting)
            }
            app.desk.tick(now: start + 0.9)
            #expect(session.role == .local && app.links.online != nil)
            #expect(app.inputRequested && app.sharing && app.desk.localReady)
            #expect(app.exchangeChoice == options && app.exchange.link.local == options)
            #expect(app.filter == .running && session.enabled)
            session.takeOver(now: start + 1.3)
            #expect(session.role == .requesting)
        }
    }

    @Test func sleepBeforeLockAndSecureInputAfterUnlockDoNotLoseTheSwitch() async throws {
        try await withSharing { app, desktop, _ in
            app.suspend(.display)
            app.reportedLock(true)
            app.suspend(.sleep)
            app.reportedLock(false)
            app.resume(.display)
            #expect(!app.sharing && !app.links.desktopAllowed)
            desktop.grants.secure = true
            app.resume(.sleep)
            #expect(app.sharing && app.desk.localReady && app.filter == .idle)
            desktop.grants.secure = false
            app.refreshPermissions()
            #expect(app.sharing && app.desk.localReady && app.filter == .running)
            #expect(!app.desk.session.enabled)
        }
    }

    @Test func lockIsObservedEvenIfSecureInputReachesThePermissionCheckFirst() async throws {
        try await withSharing { app, desktop, _ in
            desktop.console = .locked
            desktop.grants.secure = true
            app.refreshPermissions()
            #expect(!app.sharing && app.filter == .idle)
            app.reportedLock(true)
            desktop.console = .desktop
            desktop.grants.secure = false
            app.reportedLock(false)
            #expect(app.sharing && app.desk.localReady)
        }
    }

    @Test func unlockWaitsForTheSamePeerToReconnect() async throws {
        try await withSharing { app, desktop, pair in
            desktop.console = .locked
            app.updateConsole()
            pair.a.disconnectCurrent()
            try await eventually { pair.b.online == nil }
            desktop.console = .desktop
            app.updateConsole()
            #expect(app.inputRequested && !app.sharing && app.filter == .idle)
            try await pair.connect()
            try await eventually { app.sharing && app.desk.localReady }
            #expect(!app.desk.session.enabled)
        }
    }

    enum Stop: CaseIterable { case manual, permission, unpair, sleepOnly, displayOnly, secureOnly, inactive, earlySecure }

    @Test(arguments: Stop.allCases)
    func onlyManualStopAndUnpairCancelRecovery(_ stop: Stop) async throws {
        try await withSharing { app, desktop, pair in
            switch stop {
            case .manual, .permission, .unpair:
                app.reportedLock(true)
                switch stop {
                case .manual: app.setSharing(false)
                case .permission:
                    desktop.grants.post = false
                    app.refreshPermissions()
                    desktop.grants.post = true
                default:
                    pair.b.forget()
                    try await eventually { pair.a.trusted == nil }
                }
                app.reportedLock(false)
            case .sleepOnly: app.suspend(); app.resume()
            case .displayOnly: app.suspend(.display); app.resume(.display)
            case .inactive: app.suspend(.inactive); app.resume(.inactive)
            case .secureOnly, .earlySecure:
                desktop.grants.secure = true
                app.refreshPermissions()
                #expect(app.inputRequested && app.sharing && app.desk.localReady && !desktop.tap.isEnabled)
                if stop == .earlySecure { app.reportedLock(true); app.reportedLock(false) }
                desktop.grants.secure = false
            }
            app.refreshPermissions()
            let resume = stop != .manual && stop != .unpair
            #expect(app.inputRequested == resume && app.sharing == resume)
            app.reportedLock(true)
            app.reportedLock(false)
            #expect(app.inputRequested == resume && app.sharing == resume && app.desk.localReady == resume)
            #expect(app.filter == (resume ? .running : .idle))
        }
    }

    @Test func keyboardStateFollowsOnlyOrdinaryUnlockedSharing() async throws {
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
        try await eventually { b.desk.peerReady }
        right.keyboard.usingLatinInput = false
        b.setSharing(true)
        try await eventually { !left.keyboard.usingLatinInput }
        left.keyboard.capsLocked = true
        try await eventually {
            a.desk.tick(now: a.now)
            return right.keyboard.capsLocked
        }
        right.console = .locked
        #expect(!b.desk.session.keyboard.allowed())
        b.updateConsole()
        try await eventually { !a.desk.session.enabled }
        left.keyboard.usingLatinInput = true
        a.desk.tick(now: a.now + 0.2)
        #expect(!right.keyboard.usingLatinInput)
        right.console = .desktop
        right.keyboard.capsLocked = false
        b.updateConsole()
        try await eventually { a.desk.session.enabled && !left.keyboard.capsLocked }
        #expect(!left.keyboard.usingLatinInput)
        left.grants.secure = true
        #expect(!a.desk.session.keyboard.allowed())
        a.refreshPermissions()
        #expect(a.desk.session.enabled && b.desk.session.enabled && !left.tap.isEnabled)
        right.keyboard.capsLocked = true
        b.desk.tick(now: b.now + 0.2)
        #expect(!left.keyboard.capsLocked)
    }

    @Test func unlockRestoresOnlyPreviouslyEnabledInputAndLeavesControlLocal() async throws {
        let pair = try PairFixture()
        let left = Desktop(), right = Desktop()
        defer { pair.stop(); left.cleanUp(); right.cleanUp() }
        let a = try left.app(pair.a), b = try right.app(pair.b)
        defer { a.terminate(); b.terminate() }
        a.desk.updateScreens(SessionFixture.desk.local)
        b.desk.updateScreens(SessionFixture.desk.remote)
        try await pair.connect()
        try await pair.pair()
        a.access.canPost = { true }
        try #require(a.access.setLockGrant(true))
        a.setSharing(true)
        b.setSharing(true)
        a.setExchange(.init(clipboard: true, files: true))
        try await eventually { a.desk.session.enabled && b.desk.session.enabled }

        a.reportedLock(true)
        left.console = .locked
        a.updateConsole()
        a.reportedLock(true)
        try await eventually { !b.desk.session.enabled }
        #expect(!a.sharing && !a.desk.localReady && a.filter == .idle)
        #expect(a.exchange.link.local == .off && b.sharing)
        a.suspend(.display)
        a.resume(.display)
        a.reportedLock(false)
        #expect(!a.sharing && !a.links.desktopAllowed)
        left.console = .desktop
        a.updateConsole()
        try #require(a.sharing && a.filter == .running)
        try await eventually { a.desk.session.enabled && b.desk.session.enabled }
        #expect(a.desk.session.role == .local && b.desk.session.role == .local)
        #expect(a.exchange.link.local == .init(clipboard: true, files: true))
        #expect(a.exchange.link.effective == .off)

        // If both lock, the first desktop back cannot drive the other one.
        b.setExchange(.init(clipboard: true, files: false))
        try await eventually { a.exchange.link.ready && b.exchange.link.ready }
        a.reportedLock(true)
        b.reportedLock(true)
        a.reportedLock(false)
        #expect(a.sharing && !a.desk.session.enabled && !b.sharing)
        #expect(!a.exchange.link.ready && !b.exchange.link.ready)
        b.reportedLock(false)
        try await eventually { a.desk.session.enabled && b.desk.session.enabled }
        try await eventually { a.exchange.link.ready && b.exchange.link.ready }

        // Entering the separately authorized lock controller pauses its host too.
        left.console = .locked
        a.updateConsole()
        try await eventually { b.access.control.offer?.surface == .locked }
        try #require(b.prepareController()?.pin == pair.a.localPin)
        b.refreshPermissions()
        #expect(!b.sharing && b.inputRequested && b.filter == .idle)
        b.access.control.reset()
        b.refreshPermissions()
        #expect(!b.sharing)
        #expect(b.exchangeChoice.clipboard && b.exchange.link.local == .off)
        left.console = .desktop
        a.updateConsole()
        try await eventually { b.desk.peerReady }
        b.refreshPermissions()
        try await eventually { a.desk.session.enabled && b.desk.session.enabled }
        try await eventually { a.exchange.link.effective.clipboard && b.exchange.link.effective.clipboard }
        #expect(!a.access.busy && !b.access.busy)

        a.setSharing(false)
        a.reportedLock(true)
        a.reportedLock(false)
        #expect(!a.sharing && !a.desk.localReady && a.filter == .idle)
    }

    @Test func unchangedDisplaysExchangeReadinessAfterOneSideUnlocks() async throws {
        let pair = try PairFixture()
        let domain = "local.deskblend.lock.tests.\(UUID())"
        let prefs = try #require(UserDefaults(suiteName: domain))
        defer { pair.stop(); prefs.removePersistentDomain(forName: domain) }
        let source = TestDevice(), target = TestDevice()
        let a = DeskController(links: pair.a, device: source, screens: SessionFixture.desk.local, defaults: prefs)
        let b = DeskController(links: pair.b, device: target, screens: SessionFixture.desk.remote, defaults: prefs)
        try await pair.connect()
        try await pair.pair()
        a.setReady(true)
        b.setReady(true)
        try await eventually { a.session.enabled && b.session.enabled }
        let now = { ProcessInfo.processInfo.systemUptime }
        a.session.takeOver(now: now())
        try await eventually { a.session.role == .driving && b.session.role == .receiving }

        a.setReady(false)
        pair.a.desktopAllowed = false
        try await eventually { !b.session.enabled }
        #expect(!source.parked && a.session.role == .local && b.session.role == .local)
        #expect(!a.session.enabled && pair.a.online != nil)

        // Mark the round trip on the same ordered stream as the readiness messages.
        var replied = false
        pair.b.onAccessSignal = { [weak links = pair.b] _ in links?.publish(.access(.query)) }
        pair.a.onAccessSignal = { _ in replied = true }
        pair.a.desktopAllowed = true
        a.setReady(true)
        pair.a.publish(.access(.query))
        try await eventually { replied }
        try #require(b.session.enabled)
        try #require(a.session.enabled)
        #expect(a.session.role == .local && b.session.role == .local)
        b.session.takeOver(now: now())
        try await eventually { a.session.role == .receiving && b.session.role == .driving }
        b.session.sendCapsPress(now: now())
        try await eventually { !source.usingLatinInput }
        #expect(!target.usingLatinInput)
        b.session.stop(now: now())
    }

    @Test(arguments: [ShareOptions(clipboard: true, files: false), ShareOptions(clipboard: false, files: true),
                      ShareOptions(clipboard: true, files: true)])
    func permissionReopenRestoresIdleSharingEvenAfterLaunchFailure(_ options: ShareOptions) async throws {
        let pair = try PairFixture()
        let left = Desktop(), right = Desktop()
        defer { pair.stop(); left.cleanUp(); right.cleanUp() }
        let a = try left.app(pair.a), b = try right.app(pair.b)
        defer { b.terminate() }
        let id = try #require(pair.a.controllerIdentity)
        try await pair.connect()
        try await pair.pair()
        a.setExchange(options)
        b.setExchange(options)
        try await eventually { a.exchange.link.ready && b.exchange.link.ready }
        try #require(a.reopenBlocker == nil)
        await a.reopenForPermissions(open: { _, _ in
            #expect(a.exchange.link.local == .off && a.exchangeChoice == options)
            throw CocoaError(.fileNoSuchFile)
        }, quit: { Issue.record("Quit after failed launch") })
        try await eventually { pair.b.online == nil }
        try await pair.connect()
        try await eventually { a.exchange.link.effective == options && b.exchange.link.ready }
        var quit = false
        await a.reopenForPermissions(open: { _, _ in
            #expect(!a.running && a.exchangeChoice == options)
            return 42
        }, quit: { quit = true; a.terminate() })
        try #require(quit)
        try await eventually { pair.b.online == nil }
        left.board.clearContents()
        left.board.setString("before reconnect", forType: .string)
        let reopened = try left.app(pair.a)
        defer { reopened.terminate() }
        pair.a.start(id, mode: .auto)
        try await pair.connect()
        try await eventually { reopened.exchange.link.effective == options && b.exchange.link.ready }
        #expect(!reopened.inputRequested && !reopened.sharing)
        reopened.exchange.tick()
        #expect(reopened.reopenBlocker == nil)
        if options.clipboard {
            try await Task.sleep(for: .milliseconds(100))
            #expect(right.board.string(forType: .string) == nil)
            left.board.clearContents()
            left.board.setString("after reconnect", forType: .string)
            reopened.exchange.tick()
            try await eventually { right.board.string(forType: .string) == "after reconnect" }
        }
    }

    @Test func relaunchRestoresOnlyTheChosenOptionsForThePairedMac() async throws {
        let pair = try PairFixture()
        let left = Desktop(), right = Desktop()
        defer { pair.stop(); left.cleanUp(); right.cleanUp() }
        let a = try left.app(pair.a), b = try right.app(pair.b)
        defer { b.terminate() }
        let id = try #require(pair.a.controllerIdentity)
        try await pair.connect()
        try await pair.pair()
        let both = ShareOptions(clipboard: true, files: true)
        let files = ShareOptions(clipboard: false, files: true)
        a.setExchange(both)
        b.setExchange(both)
        try await eventually { a.exchange.link.ready && b.exchange.link.ready }
        a.setExchange(files)
        a.terminate()
        try await eventually { pair.b.online == nil }
        let reopened = try left.app(pair.a)
        defer { reopened.terminate() }
        pair.a.start(id, mode: .auto)
        #expect(!reopened.exchange.link.ready)
        try await pair.connect()
        try await eventually { pair.a.online != nil && pair.b.online != nil }
        try #require(reopened.exchange.link.local == files)
        try await eventually { reopened.exchange.link.effective == files && b.exchange.link.effective == files }
        #expect(!reopened.inputRequested && !reopened.sharing)
        reopened.setExchange(.off)
        reopened.reportedLock(true)
        reopened.reportedLock(false)
        #expect(reopened.exchange.link.local == .off)
        b.forget()
        try await eventually { pair.a.trusted == nil && pair.b.trusted == nil }
        try await pair.addAgain()
        try await pair.pair()
        #expect(reopened.exchange.link.local == .off && b.exchange.link.local == .off)
    }

    @Test func unlockDoesNotCopyOldContentOrOverrideTheOtherSide() async throws {
        let pair = try PairFixture()
        let left = Desktop(), right = Desktop()
        defer { pair.stop(); left.cleanUp(); right.cleanUp() }
        let a = try left.app(pair.a), b = try right.app(pair.b)
        defer { a.terminate(); b.terminate() }
        try await pair.connect()
        try await pair.pair()
        let clipboard = ShareOptions(clipboard: true, files: false)
        a.setExchange(.init(clipboard: true, files: true))
        b.setExchange(.init(clipboard: true, files: true))
        try await eventually { a.exchange.link.ready && b.exchange.link.ready }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = directory.appendingPathComponent("old.txt")
        try Data([1]).write(to: source)
        let selection = try #require(SelectedFiles([source]))
        let invitation = try #require(a.exchange.files.publish(selection))
        a.reportedLock(true)
        try await eventually { !b.exchange.link.ready }
        #expect(a.exchange.link.local == .off && !a.links.desktopAllowed)
        left.board.clearContents()
        left.board.setString("while locked", forType: .string)
        left.grants.secure = true
        b.setExchange(clipboard)
        a.reportedLock(false)
        #expect(a.exchange.link.local == .off)
        left.grants.secure = false
        a.refreshPermissions()
        try #require(a.exchange.link.local.clipboard)
        try await eventually { a.exchange.link.effective == clipboard && b.exchange.link.effective == clipboard }
        a.exchange.tick()
        try await Task.sleep(for: .milliseconds(100))
        #expect(right.board.string(forType: .string) == nil)
        left.board.clearContents()
        left.board.setString("after unlock", forType: .string)
        a.exchange.tick()
        try await eventually { right.board.string(forType: .string) == "after unlock" }
        b.setExchange(.init(clipboard: true, files: true))
        try await eventually { a.exchange.link.effective.files && b.exchange.link.effective.files }
        let destination = directory.appendingPathComponent("retrieved.txt")
        await #expect(throws: TransferError.self) {
            _ = try await b.exchange.files.fetch(invitation, index: 0, destination: destination)
        }
        #expect(!FileManager.default.fileExists(atPath: destination.path))
        a.stopAllSharing()
        a.reportedLock(true)
        a.reportedLock(false)
        #expect(a.exchange.link.local == .off)
    }

    @Test func aNewPairingWithTheSameKeysCannotReviveOfflineConsent() async throws {
        let pair = try PairFixture()
        let left = Desktop(), right = Desktop()
        defer { pair.stop(); left.cleanUp(); right.cleanUp() }
        let a = try left.app(pair.a), b = try right.app(pair.b)
        defer { a.terminate(); b.terminate() }
        try await pair.connect()
        try await pair.pair()
        a.setSharing(true)
        b.setSharing(true)
        try await eventually { a.desk.session.enabled && b.desk.session.enabled }
        let both = ShareOptions(clipboard: true, files: true)
        a.setExchange(both)
        b.setExchange(both)
        try await eventually { a.exchange.link.ready && b.exchange.link.ready }
        pair.a.disconnectCurrent()
        try await eventually { pair.a.online == nil && pair.b.online == nil }
        a.forget()
        try #require(pair.b.trusted != nil)
        try await pair.addAgain()
        #expect(pair.b.needsPairing?.pin == pair.a.localPin && pair.b.available.isEmpty)
        try await pair.offer()
        pair.a.approve()
        pair.b.approve()
        try await eventually { pair.a.online != nil && pair.b.online != nil }
        #expect(!a.inputRequested && !b.inputRequested)
        #expect(!a.desk.localReady && !b.desk.localReady)
        #expect(a.exchangeChoice == .off && b.exchangeChoice == .off)
        #expect(!a.exchange.link.ready && !b.exchange.link.ready)
    }

    @Test func aSameNamedMacWithADifferentKeyCannotLoadSavedChoices() async throws {
        let old = try PairFixture(), changed = try PairFixture()
        let left = Desktop()
        defer { old.stop(); changed.stop(); left.cleanUp() }
        let a = try left.app(old.a)
        let id = try #require(old.a.controllerIdentity)
        try await old.connect()
        try await old.pair()
        a.setSharing(true)
        a.setExchange(.init(clipboard: true, files: true))
        let peer = try #require(old.a.trusted)
        a.terminate()
        changed.a.start(id, mode: .auto)
        try await changed.connect()
        try await changed.pair()
        try #require(changed.a.trusted?.name == peer.name && changed.a.trusted?.pin != peer.pin)
        let next = try left.app(changed.a)
        defer { next.terminate() }
        next.refreshPermissions()
        #expect(!next.inputRequested && !next.sharing)
        #expect(next.exchangeChoice == .off && next.exchange.link.local == .off)
    }

    @Test func disconnectDisarmsTheLinkAndOfflineChangesAreRespected() async throws {
        let pair = try PairFixture()
        let left = Desktop(), right = Desktop()
        defer { pair.stop(); left.cleanUp(); right.cleanUp() }
        let a = try left.app(pair.a), b = try right.app(pair.b)
        defer { a.terminate(); b.terminate() }
        try await pair.connect()
        try await pair.pair()
        let both = ShareOptions(clipboard: true, files: true)
        a.setExchange(both)
        b.setExchange(both)
        try await eventually { a.exchange.link.ready && b.exchange.link.ready }
        pair.a.disconnectCurrent()
        try await eventually { pair.a.online == nil && pair.b.online == nil }
        #expect(a.exchange.link.local == .off && b.exchange.link.local == .off)
        let clipboard = ShareOptions(clipboard: true, files: false)
        a.setExchange(clipboard)
        try await pair.connect()
        try await eventually { a.exchange.link.ready && b.exchange.link.ready }
        #expect(a.exchange.link.effective == clipboard && b.exchange.link.local == both)
        a.reportedLock(true)
        a.setExchange(.off)
        a.reportedLock(false)
        #expect(a.exchange.link.local == .off)
    }
}
