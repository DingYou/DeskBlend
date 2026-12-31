import AppKit
import Testing
@testable import DeskBlend

/// Two applications talking over real loopback TLS, with simulated local HID
/// devices. No test takes ownership of the Mac's actual pointer or keyboard.
@Suite @MainActor struct InputRecoveryTests {
    enum Fault: CaseIterable { case activation, capture, anchor, gesture, delivery, senderTimeout, receiverTimeout }

    @Test(arguments: Fault.allCases)
    func failedControlAllowsAnotherEdgeCrossing(_ fault: Fault) async throws {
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
        let options = ShareOptions(clipboard: true, files: true)
        a.setExchange(options)
        b.setExchange(options)
        let sender = a.desk.session, receiver = b.desk.session
        try await eventually { sender.enabled && receiver.enabled && a.exchange.link.ready && b.exchange.link.ready }
        let original = a.exchange.link.generation
        left.keyboard.waitingForActivation = fault == .activation
        left.keyboard.allow = fault != .capture
        right.keyboard.allow = fault != .delivery
        var accepted = false
        let receive = pair.a.onInput
        pair.a.onInput = { command in
            if case .accepted = command { accepted = true }
            receive?(command)
        }
        sender.takeOver(now: a.now)
        try await eventually { accepted }
        switch fault {
        case .activation:
            try #require(sender.role == .requesting && receiver.role == .reserved)
            sender.tick(now: a.now + 1)
            #expect(a.lastInputIssue?.reason.contains("指针") == true)
        case .anchor, .gesture, .senderTimeout, .receiverTimeout:
            try await eventually { sender.role == .driving && receiver.role == .receiving }
            let down = InputFrame(.key(code: 17, action: .down, keyboard: 40, repeated: false))
            #expect(sender.local(down, at: .zero, now: a.now))
            try await eventually { right.keyboard.frames.last == down }
            if fault == .anchor { left.keyboard.canHoldPointer = false; sender.tick(now: a.now) }
            else if fault == .gesture { left.tap.interrupted(.gesture) }
            else { (fault == .senderTimeout ? sender : receiver).tick(now: a.now + 1.5) }
        case .capture, .delivery: break
        }
        try await eventually { sender.role == .local && receiver.role == .local }
        let cause: ControlEnd = switch fault {
        case .activation: .captureTimeout
        case .capture, .anchor: .anchor
        case .gesture: .gesture
        case .delivery: .delivery
        case .senderTimeout, .receiverTimeout: .heartbeatTimeout
        }
        #expect(sender.history.first?.reason == cause)
        #expect(receiver.history.first?.reason == cause)
        #expect(a.lastInputIssue != nil || b.lastInputIssue != nil)
        #expect(!left.keyboard.parked && sender.enabled && receiver.enabled)
        #expect(a.inputRequested && b.inputRequested && a.exchange.link.generation == original)
        #expect(a.exchange.link.effective == options && b.exchange.link.effective == options)
        if [.anchor, .gesture, .senderTimeout, .receiverTimeout].contains(fault) {
            #expect(right.keyboard.frames.last == InputFrame(.key(code: 17, action: .up, keyboard: 40, repeated: false)))
        } else { #expect(right.keyboard.frames.isEmpty) }

        left.keyboard.waitingForActivation = false
        left.keyboard.allow = true
        left.keyboard.canHoldPointer = true
        right.keyboard.allow = true
        let oldCount = right.keyboard.frames.count
        let seam = try #require(a.desk.layout?.segments.first)
        let edge = seam.edge.side
        let point = edge.point(axis: seam.boundary - edge.sign, along: (seam.low + seam.high) / 2)
        let movement = edge.point(axis: 30 * edge.sign, along: 0)
        _ = sender.local(.init(.move(delta: movement, drag: nil, pressure: 0)), at: point, now: a.now + 2)
        try await eventually { sender.role == .driving && receiver.role == .receiving }
        #expect(right.keyboard.frames.count == oldCount + 1)
    }

    @Test(arguments: [ControlEnd.permission, .filter, .filterTimeout, .emergency, .locked, .layout, .disconnected, .stopped])
    func interruptionsKeepTheirOriginalCause(_ cause: ControlEnd) async throws {
        let pair = try PairFixture(), left = Desktop(), right = Desktop()
        defer { pair.stop(); left.cleanUp(); right.cleanUp() }
        let a = try left.app(pair.a), b = try right.app(pair.b)
        defer { a.terminate(); b.terminate() }
        try await pair.connect()
        try await pair.pair()
        a.setSharing(true)
        b.setSharing(true)
        let sender = a.desk.session
        try await eventually { sender.enabled && b.desk.session.enabled }
        sender.takeOver(now: a.now)
        try await eventually { sender.role == .driving && b.desk.session.role == .receiving }
        switch cause {
        case .permission: left.grants.post = false; a.refreshPermissions()
        case .filter: left.tap.interrupted(.disabled)
        case .filterTimeout: left.tap.interrupted(.timeout)
        case .emergency: left.tap.escape()
        case .locked: a.reportedLock(true)
        case .layout: a.desk.updateScreens([Monitor("changed", 0, 0, 1000, 700)])
        case .disconnected: pair.a.disconnectCurrent()
        case .stopped: a.setSharing(false)
        default: Issue.record("Unexpected test cause")
        }
        try await eventually { sender.role == .local }
        #expect(sender.history.count == 1 && sender.history.first?.reason == cause)
        #expect(!left.keyboard.parked)
    }

    @Test(arguments: [true, false])
    func heartbeatTimeoutDuringFileCopyKeepsAllThreeSwitchesAndTheTransfer(senderTimesOut: Bool) async throws {
        let pair = try PairFixture(), left = Desktop(), right = Desktop()
        let scratch = try ScratchSpace()
        defer { pair.stop(); left.cleanUp(); right.cleanUp(); scratch.remove() }
        let a = try left.app(pair.a), b = try right.app(pair.b)
        defer { a.terminate(); b.terminate() }
        try await pair.connect()
        try await pair.pair()
        let both = ShareOptions(clipboard: true, files: true)
        for app in [a, b] {
            app.setSharing(true)
            app.setExchange(both)
        }
        try await eventually {
            a.desk.session.enabled && b.desk.session.enabled && a.exchange.link.ready && b.exchange.link.ready
        }
        a.desk.session.takeOver(now: a.now)
        try await eventually { a.desk.session.role == .driving && b.desk.session.role == .receiving }
        let original = [a, b].map { $0.exchange.link.generation }
        let file = scratch.url("source")
        let content = Data(repeating: 37, count: 512 * 1024)
        try content.write(to: file)
        let selection = try #require(SelectedFiles([file]))
        let offer = try #require(a.exchange.files.publish(selection))
        let receive = b.exchange.link.receive
        defer { b.exchange.link.receive = receive }
        var injected = false
        b.exchange.link.receive = { packet in
            if case .bytes = packet, !injected {
                injected = true
                #expect(a.exchange.transferringFiles && b.exchange.transferringFiles)
                left.board.clearContents()
                left.board.setString("while copying", forType: .string)
                a.exchange.tick()
                #expect(a.exchange.clipboard.transferring)
                let stalled = senderTimesOut ? a : b
                stalled.desk.tick(now: stalled.now + 1.5)
                #expect(stalled.lastInputIssue?.reason.contains("心跳超时") == true)
                #expect(stalled.exchange.transferringFiles)
            }
            await receive(packet)
        }
        let copy = try await b.exchange.files.fetch(offer, index: 0, destination: scratch.url("copy"))
        #expect(injected && (try? Data(contentsOf: copy)) == content)
        try await eventually {
            a.desk.session.role == .local && b.desk.session.role == .local &&
                right.board.string(forType: .string) == "while copying"
        }
        for (index, app) in [a, b].enumerated() {
            #expect(app.inputRequested && app.sharing && app.desk.session.enabled)
            #expect(app.exchangeChoice == both && app.exchange.link.effective == both)
            #expect(app.exchange.link.generation == original[index])
        }
    }

    @Test func upgradeUsesExistingTrustButNeverStartsBeforeTheOriginalPeerReturns() async throws {
        let pair = try PairFixture(), left = Desktop(), right = Desktop()
        defer { pair.stop(); left.cleanUp(); right.cleanUp() }
        try await pair.connect()
        try await pair.pair() // pre-upgrade trust, no saved input choice on either Mac
        pair.a.disconnectCurrent()
        try await eventually { pair.b.online == nil }
        let a = try left.app(pair.a), b = try right.app(pair.b)
        defer { a.terminate(); b.terminate() }
        #expect(a.inputRequested && b.inputRequested)
        #expect(!a.sharing && !b.sharing && a.filter == .idle && b.filter == .idle)
        try await pair.connect()
        try await eventually { pair.a.online != nil && pair.b.online != nil }
        try #require(a.sharing && b.sharing)
        try await eventually { a.desk.session.enabled && b.desk.session.enabled }
        #expect(a.desk.session.role == .local && b.desk.session.role == .local)
    }

    enum Choice: CaseIterable { case on, off, stop, emergency, discovery, offline, paused }

    @Test(arguments: Choice.allCases)
    func onlyAnExplicitStopSurvivesAsOffOnRelaunch(_ choice: Choice) async throws {
        let pair = try PairFixture(), left = Desktop()
        defer { pair.stop(); left.cleanUp() }
        let app = try left.app(pair.a)
        let identity = try #require(pair.a.controllerIdentity)
        try await pair.connect()
        try await pair.pair()
        #expect(!app.inputRequested)
        let both = ShareOptions(clipboard: true, files: true)
        app.setExchange(both)
        app.setSharing(true)
        switch choice {
        case .on: break
        case .off: app.setSharing(false)
        case .stop: app.stopAllSharing()
        case .emergency: left.tap.escape()
        case .discovery: app.stopDiscovery()
        case .offline: pair.a.disconnectCurrent(); app.setSharing(false)
        case .paused: app.suspend(.display)
        }
        app.terminate()
        try await eventually { pair.b.online == nil }
        // This fixture reuses its network object. A new process starts on an
        // available desktop even if the previous one exited with displays off.
        pair.a.desktopAllowed = true
        let reopened = try left.app(pair.a)
        defer { reopened.terminate() }
        pair.a.start(identity, mode: .auto)
        try await pair.connect()
        try await eventually { pair.a.online != nil && pair.b.online != nil }
        reopened.refreshPermissions()
        let expected = choice == .on || choice == .paused
        #expect(reopened.inputRequested == expected && reopened.sharing == expected)
        #expect(reopened.desk.localReady == expected)
        let exchange: ShareOptions = [.stop, .emergency, .discovery].contains(choice) ? .off : both
        #expect(reopened.exchangeChoice == exchange && reopened.exchange.link.local == exchange)
        reopened.forget()
        try await eventually { pair.b.trusted == nil }
        try await pair.addAgain()
        try await pair.pair()
        #expect(!reopened.inputRequested && !reopened.sharing)
        #expect(reopened.exchangeChoice == .off)
    }

    @Test(arguments: [false, true])
    func launchRecoversFromAnUnavailableIdentityUnlessDiscoveryWasStopped(_ cancel: Bool) async throws {
        let pair = try PairFixture(), left = Desktop()
        defer { pair.stop(); left.cleanUp() }
        try await pair.connect()
        try await pair.pair()
        let identity = try #require(pair.a.controllerIdentity)
        pair.a.stop()
        try await eventually { pair.b.online == nil }
        let prefs = try #require(UserDefaults(suiteName: left.domain))
        prefs.set(true, forKey: "discoverOnOpen")
        let links = Connections(name: "Test-A", vault: pair.vaultA, localTest: true)
        let app = try left.app(links)
        defer { app.terminate() }
        app.access.login.inspect = { .init(personal: true, state: .damaged) }
        var attempts = 0
        app.readIdentity = {
            attempts += 1
            guard attempts > 1 else { throw IdentityError.invalid }
            return identity
        }
        app.launch()
        try #require(attempts == 1 && !app.sharing)
        if cancel {
            app.stopDiscovery()
            try await Task.sleep(for: .seconds(3))
            #expect(attempts == 1 && !app.running && !app.inputRequested)
        } else {
            try await eventually { links.port != nil }
            links.connectTest(port: try #require(pair.b.port))
            try await eventually { app.sharing && app.desk.localReady }
            #expect(attempts == 2 && links.online?.pin == pair.b.localPin)
        }
    }

    @Test func unattendedRecoveryDoesNotNeedAForegroundWindowOrManualRefresh() async throws {
        let pair = try PairFixture(), left = Desktop(), right = Desktop()
        defer { pair.stop(); left.cleanUp(); right.cleanUp() }
        let prefs = try #require(UserDefaults(suiteName: left.domain))
        prefs.set(false, forKey: "discoverOnOpen")
        let a = try left.app(pair.a), b = try right.app(pair.b)
        defer { a.terminate(); b.terminate() }
        a.access.login.inspect = { .init(personal: true, state: .damaged) }
        a.launch()
        try await pair.connect()
        try await pair.pair()
        a.setSharing(true)
        b.setSharing(true)
        func ready() -> Bool { a.desk.session.enabled && b.desk.session.enabled && left.tap.isEnabled }
        try await eventually { ready() }
        left.grants.secure = true
        try await eventually { a.permissions.secure && !left.tap.isEnabled }
        #expect(a.desk.localReady && b.desk.session.enabled)
        #expect(a.inputRequested && a.sessionTitle.contains("安全输入"))
        left.grants.secure = false
        try await eventually { ready() }
        left.grants.post = false
        try await eventually { !a.desk.localReady && !b.desk.session.enabled }
        #expect(a.inputRequested && a.sessionTitle.contains("权限"))
        left.grants.post = true
        try await eventually { ready() }
        left.tap.stop() // no event-tap callback
        try await eventually { ready() }
        let channel = try #require(pair.a.activeMetrics)
        a.desk.updateScreens([]) // display reconfiguration without a second notification
        try await eventually { !b.desk.session.enabled }
        try #require(pair.a.activeMetrics === channel && pair.b.online != nil)
        try await eventually { ready() }
        #expect(pair.a.activeMetrics === channel)
        a.desk.session.takeOver(now: a.now)
        try await eventually { a.desk.session.role == .driving && b.desk.session.role == .receiving }
        a.desk.session.stop(now: a.now)
        try await eventually { b.desk.session.role == .local }
        b.desk.session.takeOver(now: b.now)
        try await eventually { b.desk.session.role == .driving && a.desk.session.role == .receiving }
        #expect(pair.a.activeMetrics === channel)
    }

    @Test func failedFilterBacksOffAndCanBeCancelledOffline() async throws {
        let pair = try PairFixture(), left = Desktop()
        defer { pair.stop(); left.cleanUp() }
        let app = try left.app(pair.a)
        defer { app.terminate() }
        try await pair.connect()
        try await pair.pair()
        let both = ShareOptions(clipboard: true, files: true)
        app.setExchange(both)
        left.tap.failures = 2
        app.setSharing(true)
        try #require(app.inputRequested && !app.sharing && !app.desk.localReady)
        for _ in 0..<5 { app.refreshPermissions() }
        #expect(left.tap.starts == 1 && app.filter == .failed)
        try await eventually {
            app.refreshPermissions()
            return app.sharing && app.desk.localReady
        }
        #expect(app.exchangeChoice == both && app.exchange.link.local == both)
        left.tap.interrupted(.timeout)
        #expect(app.inputRequested && !app.sharing && !app.desk.localReady)
        try await eventually {
            app.refreshPermissions()
            return app.desk.localReady && app.filter == .running
        }
        left.tap.interrupted(.disabled)
        pair.a.disconnectCurrent()
        try await eventually { pair.b.online == nil }
        app.setSharing(false)
        try await pair.connect()
        try await eventually { pair.a.online != nil }
        app.refreshPermissions()
        #expect(!app.inputRequested && !app.desk.localReady && app.exchangeChoice == both)
    }

    @Test func reconnectBeforeDisplaysReturnCanStillResumeBothDesktops() async throws {
        let pair = try PairFixture(), left = Desktop(), right = Desktop()
        defer { pair.stop(); left.cleanUp(); right.cleanUp() }
        let a = try left.app(pair.a), b = try right.app(pair.b)
        defer { a.terminate(); b.terminate() }
        try await pair.connect()
        try await pair.pair()
        a.setSharing(true)
        b.setSharing(true)
        try await eventually { a.desk.session.enabled && b.desk.session.enabled }
        a.desk.updateScreens([])
        try await eventually { !b.desk.peerReady }
        #expect(pair.a.online != nil && pair.b.online != nil)
        pair.a.disconnectCurrent() // Also cover an independent physical link loss while displays are unavailable.
        try await eventually { pair.b.online == nil }
        try await pair.connect()
        try await eventually { pair.a.online != nil && pair.b.online != nil }
        #expect(a.inputRequested && !a.desk.localReady)
        a.desk.updateScreens(SessionFixture.desk.local)
        a.refreshPermissions()
        try #require(a.desk.localReady)
        try await eventually { a.desk.session.enabled && b.desk.session.enabled }
        a.startProbe(intercept: true)
        #expect(a.inputRequested && !a.desk.localReady)
        a.stopProbe()
        try await eventually { a.desk.session.enabled && b.desk.session.enabled }
    }

    @Test func permissionReopenWhilePausedDoesNotRequireOptingOut() async throws {
        let pair = try PairFixture(), left = Desktop()
        defer { pair.stop(); left.cleanUp() }
        let app = try left.app(pair.a)
        defer { app.terminate() }
        try await pair.connect()
        try await pair.pair()
        app.setSharing(true)
        left.grants.listen = false
        app.refreshPermissions()
        try #require(app.inputRequested && !app.desk.localReady && app.reopenBlocker == nil)
        await app.reopenForPermissions(open: { _, _ in
            throw CocoaError(.executableNotLoadable)
        }, quit: { Issue.record("Unexpected exit") })
        try await eventually { pair.b.online == nil }
        left.grants.listen = true
        try await pair.connect()
        try await eventually { app.sharing && app.desk.localReady }
    }
}
