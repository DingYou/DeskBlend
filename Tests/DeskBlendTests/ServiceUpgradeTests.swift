import Foundation
import LoginKit
@testable import PersonalSetupKit
import Testing
@testable import DeskBlend

@Suite(.serialized) struct ServiceUpgradeTests {
    @Test func oldAuthorizationErrorsNeverSendUsersBackToAnOldApplication() throws {
        let old = PersonalReply.decode(PersonalReply.failure(.keychain).encoded)
        do {
            _ = try old.value()
            Issue.record("A failed cleanup was reported as success")
        } catch {
            #expect(!error.localizedDescription.contains("原来的 DeskBlend"))
        }
    }

    @Test func failureReportsAreBoundedAndDistinguishKeychainStages() throws {
        for stage: UpgradeFailure.Stage in [.open, .delete, .verify, .oldService, .revoke, .replacement, .startup] {
            let failure = UpgradeFailure(stage, status: -25308, restored: true)
            let reply = PersonalReply.diagnostic(failure)
            #expect(PersonalReply.decode(reply.encoded) == reply)
            #expect(throws: failure) { try PersonalReply.decode(reply.encoded).value() }
            #expect(failure.localizedDescription.contains("-25308"))
            #expect(reply.encoded.count < 2048)
        }
        #expect(UpgradeFailure(.delete).localizedDescription != UpgradeFailure(.open).localizedDescription)
    }

    @Test func aNewControllerCannotUseTheUnchangedReceipt() throws {
        let f = try SetupFixture()
        let old = try f.payload(16).0
        let next = try f.payload(19).0
        _ = try f.installer.apply(old)
        #expect(f.paths.loadPins()?.controller != next.pins.controller)
        let plan = try PersonalInventory(paths: f.paths).plan(for: next.identity)
        f.jobs.failRetirement = true
        #expect(throws: SetupError.keychain) { try f.installer.apply(.upgrade, payload: next, confirmed: plan) }
        #expect(f.paths.loadPins() == old.pins && f.jobs.active)
    }

    @Test func upgradeChannelIsPrivateAndBoundToOneOperation() throws {
        let f = try SetupFixture()
        let first = try f.payload(16).0, next = try f.payload(19).0
        _ = try f.installer.apply(first)
        let plan = try PersonalInventory(paths: f.paths).plan(for: next.identity)
        let request = try PersonalRequest(.upgrade, plan: plan, pid: getpid(), uid: getuid())
        let id = try #require(request.upgradeID)
        #expect(try PersonalRequest(arguments: request.arguments) == request)
        #expect(throws: SetupError.self) { try PersonalRequest(arguments: Array(request.arguments.dropLast())) }
        #expect(throws: SetupError.self) { try PersonalRequest(arguments: request.arguments.dropLast() + ["../invalid"]) }
        let listener = try UpgradeSocket.listen(id: id)
        #expect(throws: UpgradeFailure.self) { try UpgradeSocket.listen(id: id) }
        let client = try UpgradeSocket.connect(id: id)
        let server = try #require(try listener.acceptClient())
        #expect(try client.peer().pid == getpid() && server.peer().uid == getuid())
        #expect(throws: UpgradeFailure.self) { try server.verifyInstaller(next.identity) }
        #expect(throws: UpgradeFailure.self) { try client.verifyController(request) }
        try client.send(UpgradeStep.prepare.rawValue)
        let received = try server.readByte()
        #expect(UpgradeStep(rawValue: received) == .prepare)
        try server.send(UpgradeResponse.cancelled.rawValue)
        #expect(try client.readByte() == UpgradeResponse.cancelled.rawValue)
        #expect(throws: UpgradeFailure.self) { try UpgradeSocket.connect(id: UUID()) }
    }

    @Test func confirmsTheRunningSignedToolWithoutAccessToItsPrivateDirectory() throws {
        let f = try SetupFixture()
        let (payload, app) = try f.payload(19, socketProbe: true)
        let other = try f.payload(20).0
        let id = UUID(), listener = try UpgradeSocket.listen(id: id)
        let child = Process(), ready = Pipe(), hold = Pipe()
        child.executableURL = PersonalIdentity.helper(in: app)
        child.arguments = [id.uuidString]
        child.standardOutput = ready
        child.standardInput = hold
        try child.run()
        defer { try? hold.fileHandleForWriting.close(); child.waitUntilExit() }
        try #require(ready.fileHandleForReading.readData(ofLength: 1).count == 1)
        let peer = try #require(try listener.acceptClient())
        try #require(chmod(app.path, 0) == 0)
        defer { chmod(app.path, 0o755) }
        #expect(peer.matchesInstaller(payload.identity))
        #expect(!peer.matchesInstaller(other.identity))
        #expect(throws: UpgradeFailure.self) { try peer.verifyInstaller(payload.identity) }
    }

    @Test @MainActor func transitionOnlyRevokesForOriginalAdministratorAndLiveSession() async throws {
        let owner = LoginCaller.manager(uid: getuid())
        let pin = String(repeating: "a", count: 64)
        let store = ScratchLoginStore(), broker = LoginAuthority(store: store)
        guard case .status(.some) = broker.handle(.grant(pin, .auto), from: owner) else {
            Issue.record("Missing initial grant"); return
        }
        let origin = SetupControl.remote(UUID(), pin, .auto)
        var current: SetupControl? = origin
        func session() -> ServiceUpgrade {
            ServiceUpgrade(origin: origin, valid: { current == origin })
        }
        var clock: TimeInterval = 1
        let expired = ServiceUpgrade(origin: origin, now: { clock }, valid: { true })
        #expect(await expired.handle(.prepare, using: nil) == .ready)
        #expect(await expired.handle(.retire) { request in
            clock += 20
            return broker.handle(request, from: owner)
        } == .cancelled)
        try #require(store.value != nil)
        let wrongOwner = session()
        #expect(await wrongOwner.handle(.prepare, using: nil) == .ready)
        #expect(await wrongOwner.handle(.retire) { broker.handle($0, from: .manager(uid: getuid() + 1)) } == .denied)
        try #require(store.value != nil)
        let lost = session()
        #expect(await lost.handle(.prepare, using: nil) == .ready)
        #expect(await lost.handle(.retire) { request in
            current = .remote(UUID(), pin, .auto)
            return broker.handle(request, from: owner)
        } == .cancelled)
        try #require(store.value != nil)
        current = origin
        let good = session()
        #expect(await good.handle(.prepare, using: nil) == .ready)
        #expect(await good.handle(.retire) { broker.handle($0, from: owner) } == .cleared)
        #expect(store.value == nil && good.previous?.peer == pin)
        #expect(await good.handle(.retire) { broker.handle($0, from: owner) } == .cancelled)
        let empty = session()
        #expect(await empty.handle(.prepare, using: nil) == .ready)
        #expect(await empty.handle(.retire) { broker.handle($0, from: owner) } == .cleared)
        #expect(empty.previous == nil)
    }

    enum Outcome: CaseIterable { case authorized, empty, denied, disconnected, stillPresent, startFails }

    @Test(.serialized, arguments: Outcome.allCases)
    func verifiedServiceRetiresBeforeReplacement(_ outcome: Outcome) throws {
        let f = try SetupFixture()
        let old = try f.payload(16).0, next = try f.payload(19).0
        _ = try f.installer.apply(old)
        let plan = try PersonalInventory(paths: f.paths).plan(for: next.identity)
        let store = ScratchLoginStore(), original = LoginAuthority(store: store)
        let owner = LoginCaller.manager(uid: getuid())
        if outcome != .empty {
            guard case .status(.some) = original.handle(.grant(String(repeating: "e", count: 64), .auto), from: owner)
            else { Issue.record("Missing initial enrollment"); return }
        }
        f.jobs.failRetirement = true  // The setup process may not delete a service-owned item.
        var steps = [UpgradeStep]()
        let migration = UpgradeTransaction(exchange: { step in
            steps.append(step)
            if step == .prepare {
                #expect(f.paths.loadPins() == old.pins && f.jobs.active)
                return outcome == .disconnected ? .cancelled : .ready
            }
            try #require(f.paths.loadPins() == plan.transitionPins && f.jobs.active)
            #expect(f.paths.matchesComponents(old.pins) && f.paths.matchesJobs())
            if outcome == .denied { return .denied }
            if outcome != .stillPresent && outcome != .empty {
                guard case .status(nil) = original.handle(.revoke, from: owner) else { return .failed }
            }
            if outcome == .startFails { f.jobs.failedStarts = 1 }
            return .cleared
        }, verify: {
            #expect(!f.jobs.active)
            if store.value != nil { throw UpgradeFailure(.verify) }
        })
        let installer = PersonalInstaller(paths: f.paths, system: f.jobs, upgrade: migration)
        if outcome == .authorized || outcome == .empty {
            #expect(try installer.apply(.upgrade, payload: next, confirmed: plan) == .updated)
            #expect(f.paths.loadPins() == next.pins && store.value == nil)
        } else {
            #expect(throws: UpgradeFailure.self) { try installer.apply(.upgrade, payload: next, confirmed: plan) }
            #expect(f.paths.loadPins() == old.pins && f.paths.matchesComponents(old.pins))
            #expect((store.value == nil) == (outcome == .startFails))
        }
        #expect(steps == (outcome == .disconnected ? [.prepare] : [.prepare, .retire]))
        #expect(f.jobs.active && f.paths.matchesJobs())
    }

    @Test(.serialized, arguments: PersonalAction.allCases)
    @MainActor func managementKeepsTheOnlyKeyboardThroughSecureInputAndCancellation(_ action: PersonalAction) async throws {
        let (f, next) = try await SetupFixture.prepared { f in
            let current = try f.payload(19).0
            if action == .upgrade { _ = try f.installer.apply(f.payload(16).0) }
            if action == .repair || action == .uninstall { _ = try f.installer.apply(current) }
            return current
        }
        let plan = try PersonalInventory(paths: f.paths).plan(for: next.identity)
        let pair = try PairFixture(), left = Desktop(), right = Desktop()
        defer { pair.stop(); left.cleanUp(); right.cleanUp() }
        let a = try left.app(pair.a), b = try right.app(pair.b)
        defer { a.terminate(); b.terminate() }
        a.desk.updateScreens(SessionFixture.desk.local)
        b.desk.updateScreens(SessionFixture.desk.remote)
        try await pair.connect()
        try await pair.pair()
        let both = ShareOptions(clipboard: true, files: true)
        a.setSharing(true)
        b.setSharing(true)
        b.setExchange(both)
        let sender = a.desk.session, receiver = b.desk.session
        try await eventually { sender.enabled && receiver.enabled }
        sender.takeOver(now: a.now)
        try await eventually { sender.role == .driving && receiver.role == .receiving }
        let login = b.access.login
        login.inspect = { .personalInstallation(plan) }
        login.operation = { _ in action == .repair ? .unavailable : .status(nil) }
        await login.refresh()
        try #require(login.canManage(action) && plan.permits(action))
        let field = TestField()
        right.keyboard.receive = field.accept
        login.executeSetup = { _, _ in
            try #require(receiver.role == .receiving && b.sharing && b.desk.localReady)
            #expect(b.exchange.link.local == .off && b.exchangeChoice == both)
            right.grants.secure = true
            b.refreshPermissions()
            try #require(!receiver.localCapture && receiver.role == .receiving && b.desk.localReady)
            _ = sender.local(.init(.move(delta: CGPoint(x: 2, y: 3), drag: nil, pressure: 0)), at: .zero, now: a.now)
            for down in [true, false] {
                _ = sender.local(.init(.button(index: 0, down: down, count: 1, pressure: 0)), at: .zero, now: a.now)
            }
            for code: UInt16 in [0, 0, 51, 36] {
                for action: KeyAction in [.down, .up] {
                    _ = sender.local(.init(.key(code: code, action: action, keyboard: 40, repeated: false)),
                                     at: .zero, now: a.now)
                }
            }
            try await eventually { field.clicked && field.moved && field.submitted == 1 && field.length == 0 }
            right.grants.secure = false
            b.refreshPermissions()
            throw SetupError.cancelled
        }
        await login.manage(action, confirmed: plan, source: login.setupControl())
        #expect(login.setupNotice == SetupError.cancelled.localizedDescription)
        #expect(b.sharing && b.inputRequested && receiver.role == .receiving && b.exchangeChoice == both)
        #expect(b.exchange.link.local == both && pair.b.trusted != nil)
    }
    enum Completion: CaseIterable { case renew, none, stale, stop, lock, disconnect, pending, offline, changed, lateGrant }

    @Test(.serialized, arguments: Completion.allCases)
    @MainActor func upgradeRequiresFreshConsentForBothFirstGrantAndRenewal(_ end: Completion) async throws {
        let (f, next) = try await SetupFixture.prepared { f in
            _ = try f.installer.apply(f.payload(16).0)
            return try f.payload(19).0
        }
        let inventory = PersonalInventory(paths: f.paths)
        let plan = try inventory.plan(for: next.identity)
        let pair = try PairFixture(), left = Desktop(), right = Desktop()
        defer { pair.stop(); left.cleanUp(); right.cleanUp() }
        let a = try left.app(pair.a), b = try right.app(pair.b)
        defer { a.terminate(); b.terminate() }
        a.desk.updateScreens(SessionFixture.desk.local)
        b.desk.updateScreens(SessionFixture.desk.remote)
        try await pair.connect()
        try await pair.pair()
        let sender = a.desk.session, receiver = b.desk.session, login = b.access.login
        a.setSharing(true)
        b.setSharing(true)
        func enter() async throws {
            try await eventually { sender.enabled && receiver.enabled }
            sender.takeOver(now: a.now)
            try await eventually { sender.role == .driving && receiver.role == .receiving }
        }
        try await enter()
        let pin = try #require(pair.b.trusted?.pin)
        let store = ScratchLoginStore(), broker = LoginAuthority(store: store)
        let admin = LoginCaller.manager(uid: getuid())
        if end != .none {
            guard case .status(let grant?) = broker.handle(.grant(pin, .auto), from: admin)
            else { Issue.record("Missing old enrollment"); return }
            try #require(pair.b.updateAccess { $0.localLoginID = grant.id })
        }
        var pending = end == .pending, offline = end == .offline
        var grants = 0, checks = 0
        login.inspect = {
            guard let state = try? inventory.plan(for: next.identity) else { return .init(personal: true, state: .damaged) }
            return .personalInstallation(state, pending: pending)
        }
        login.openPermissions = { _ in checks += 1 }
        login.operation = { request in
            if offline { return .unavailable }
            if case .grant = request {
                grants += 1
                if end == .lateGrant { receiver.stop(now: b.now) }
            }
            return broker.handle(request, from: admin)
        }
        await login.refresh()
        let source = try #require(login.setupControl())
        try #require(login.canManage(.upgrade))
        var prompts = 0
        login.executeSetup = { action, confirmed in
            prompts += 1
            let transfer = try #require(login.upgrade)
            try #require(await transfer.handle(.prepare, using: nil) == .ready)
            switch end {
            case .stop: b.setSharing(false)
            case .lock: right.console = .locked; b.updateConsole()
            case .disconnect:
                pair.a.disconnectCurrent()
                try await eventually { !sender.enabled && !receiver.enabled }
                try await pair.connect()
                try await enter()
                #expect(login.setupControl() != source)
            default: break
            }
            let result = await transfer.handle(.retire) { broker.handle($0, from: admin) }
            if result == .cancelled { throw UpgradeFailure(.handoff) }
            try #require(result == .cleared && store.value == nil)
            return try f.installer.apply(action, payload: next, confirmed: confirmed)
        }
        await login.manage(.uninstall, confirmed: plan)
        await login.manage(.upgrade, confirmed: plan)
        #expect(prompts == 0)
        if end == .stale {
            sender.stop(now: a.now)
            try await eventually { receiver.role == .local }
            try await enter()
        }
        await login.manage(.upgrade, confirmed: plan, source: source)
        #expect(prompts == (end == .stale ? 0 : 1))
        #expect(grants == 0 && pair.b.trusted?.pin == pin)
        if [.stale, .stop, .lock, .disconnect].contains(end) {
            #expect(store.value != nil && f.paths.loadPins() == plan.installed?.pins && !login.canRenew)
            if end == .stop { #expect(!b.sharing && !b.inputRequested) }
            if end == .lock { #expect(!b.sharing && receiver.role == .local && !b.access.receiver.active) }
            return
        }
        #expect(store.value == nil && b.sharing && receiver.role == .receiving && !login.enrolled)
        if pending || offline {
            #expect(login.issue != nil && !login.canRenew && login.setupNotice != SetupResult.updated.rawValue)
            pending = false
            offline = false
            await login.refresh()
        }
        await login.checkPermissions()
        #expect(checks == 1)
        await login.enable()
        #expect(grants == 0)
        if end == .changed {
            b.changeMode(.lan)
            await login.enable(source: source)
            #expect(grants == 0 && !login.canRenew && store.value == nil)
            return
        }
        #expect(login.canRenew == (end != .none))
        sender.stop(now: a.now)
        try await eventually { receiver.role == .local }
        try await enter()
        await login.enable(source: source)
        #expect(grants == 0 && store.value == nil)
        await login.enable(source: login.setupControl())
        #expect(grants == 1 && !login.canRenew)
        if end == .lateGrant { #expect(store.value == nil && !login.enrolled) }
        else { #expect(login.matching && login.profile?.peer == pin) }
    }
}

extension ServiceUpgradeTests {
    @Test @MainActor func oneKeyboardCanInstallGrantRevokeAndUninstall() async throws {
        let (fixture, payload) = try await SetupFixture.prepared { try $0.payload(20).0 }
        let inventory = PersonalInventory(paths: fixture.paths)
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
        try await eventually { b.desk.session.role == .receiving }
        let source = try #require(b.desktopControl)
        let login = b.access.login, store = ScratchLoginStore(), broker = LoginAuthority(store: store)
        login.inspect = {
            guard let plan = try? inventory.plan(for: payload.identity) else { return .init(personal: true, state: .damaged) }
            return .personalInstallation(plan)
        }
        login.operation = { broker.handle($0, from: .manager(uid: getuid())) }
        login.executeSetup = { action, plan in
            try #require(login.keepsSetupInput && b.desktopControl == source)
            return try fixture.installer.apply(action, payload: payload, confirmed: plan)
        }
        var checked = false
        login.openPermissions = { _ in checked = true }
        await login.refresh()
        let install = try #require(login.setupPlan)
        await login.manage(.install, confirmed: install, source: source)
        try #require(login.installation == .enabled && !login.enrolled && login.canCheckPermissions)
        await login.checkPermissions()
        #expect(checked && !login.canRenew)
        await login.enable(source: source)
        try #require(login.matching && store.value != nil)
        #expect(b.access.settingsAllowed() && !b.access.localControl())
        await login.revoke()
        #expect(store.value == nil && !login.enrolled)
        let installed = try #require(login.setupPlan)
        await login.manage(.uninstall, confirmed: installed, source: source)
        #expect(login.installation == .missing && b.desktopControl == source && b.sharing)
    }

    @Test @MainActor func pairedReceiverCanConfigureWakeLockTerminalAndReopen() async throws {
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
        try await eventually { b.desk.session.role == .receiving }
        let source = try #require(b.desktopControl)
        #expect(a.desktopControl == nil && !a.access.settingsAllowed())
        b.access.canPost = { true }
        #expect(b.access.setLockGrant(true) && b.access.lockEnabled)
        #expect(b.access.wake.setSharing(true) && b.access.wake.sharing)
        let card = WakeCard(ip: 0xc0a80103, mask: 0xffffff00, mac: Data([2, 3, 4, 5, 6, 7]))
        b.access.wake.receive([card])
        #expect(b.access.wake.setAutomatic(true))
        #expect(b.access.wake.setAutomatic(false) && b.access.wake.setSharing(false) && b.access.setLockGrant(false))
        let boot = b.boot
        boot.allowed = { b.canUseTerminal }
        defer { boot.allowed = { false } }
        let script = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Resources/AuthorizedRestart.command")
        boot.script = { script }
        let status = BootStatus(volume: .on, supported: true, sshLoaded: false)
        boot.inspect = { status }
        var launches = 0
        boot.openTerminal = { url in
            launches += 1
            #expect(url == script)
            right.grants.secure = true
            b.refreshPermissions()
            #expect(b.sharing && b.desktopControl == source && !b.desk.session.localCapture)
            right.grants.secure = false
            b.refreshPermissions()
        }
        defer { boot.openTerminal = { _ in } }
        await boot.restart(confirmed: true, source: source)
        #expect(launches == 1 && b.desktopControl == source)
        boot.inspect = { b.desk.session.stop(now: b.now); return status }
        defer { boot.inspect = { status } }
        await boot.restart(confirmed: true, source: source)
        #expect(launches == 1 && !b.confirmControl(source))
        try await eventually { a.desk.session.role == .local }
        a.desk.session.takeOver(now: a.now)
        try await eventually { b.desk.session.role == .receiving }
        try #require(b.reopenBlocker == nil && !b.confirmControl(source))
        let pin = pair.b.trusted?.pin
        var relaunched = false
        await b.reopenForPermissions(open: { _, config in
            #expect(config.arguments == ["--show-permissions"])
            return 42
        }, quit: { relaunched = true })
        #expect(relaunched && pair.vaultB.record?.pin == pin && b.inputRequested)
    }
}
