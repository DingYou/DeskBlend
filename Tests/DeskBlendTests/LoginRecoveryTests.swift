import AppKit
import CryptoKit
import LoginKit
import PersonalSetupKit
import Testing
@testable import DeskBlend

@Suite(.serialized) @MainActor
struct LoginRecoveryTests {
    private let suite = "local.deskblend.recovery.\(UUID())"
    private let peer = String(repeating: "a", count: 64)
    private let manager = LoginCaller.manager(uid: 501)

    private func app(_ links: Connections, _ defaults: UserDefaults, _ board: NSPasteboard) -> AppModel {
        let model = AppModel(defaults: defaults, connections: links, board: board, readPermissions: {
            Permissions(listen: false, post: false, targets: false, secure: false)
        }, secureInput: { false })
        model.access.console = { .desktop }
        model.access.login.inspect = { .init(personal: true, state: .enabled) }
        return model
    }

    @Test func offlineModeChangeSurvivesRelaunchAndRevokesOnlyTheOwnersOldMode() async throws {
        let defaults = try #require(UserDefaults(suiteName: suite))
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally(); defaults.removePersistentDomain(forName: suite) }
        let store = ScratchLoginStore()
        let broker = LoginAuthority(store: store)
        _ = broker.handle(.grant(peer, .auto), from: manager)
        let grant = try #require(store.value?.profile)
        let vault = MemoryVault()
        vault.record = TrustedPeer(pin: peer, name: "A", access: AccessGrant(lock: true, localLoginID: grant.id))
        func launch() -> AppModel {
            app(Connections(name: "B", vault: vault, localTest: true), defaults, board)
        }
        let first = launch()
        let login = first.access.login
        login.operation = { _ in .unavailable }
        await login.refresh()
        #expect(!first.running && first.links.trusted == nil && !login.enrolled)
        first.changeMode(.direct)
        await Task.yield()
        #expect(login.checkingMode)
        #expect(store.value?.profile == grant)
        let next = launch()
        let recovered = next.access.login
        #expect(next.mode == .direct && !next.running && recovered.checkingMode)
        recovered.operation = { broker.handle($0, from: .manager(uid: 502)) }
        await recovered.refresh()
        #expect(recovered.installation == .denied && store.value?.profile == grant && recovered.checkingMode)
        recovered.operation = { broker.handle($0, from: manager) }
        for _ in 0..<3 { await recovered.refresh() }
        #expect(broker.handle(.checkout, from: .loginAgent) == .denied)
        #expect(!recovered.enrolled && !recovered.retiring && !recovered.checkingMode && recovered.issue == nil)
        #expect(vault.record?.pin == peer && vault.record?.access?.lock == true)
        #expect(vault.record?.access?.localLoginID == nil)

        // A later explicit grant for the saved mode must survive a cold start with discovery off.
        _ = broker.handle(.grant(peer, .direct), from: manager)
        let replacement = try #require(store.value?.profile)
        vault.record?.access?.localLoginID = replacement.id
        let matching = launch()
        matching.access.login.operation = { broker.handle($0, from: manager) }
        await matching.access.login.refresh()
        #expect(matching.access.login.profile == replacement && store.value?.profile == replacement)
    }

    @Test func repeatedRemovalCannotForgetUnwrittenKeychainCleanup() async throws {
        let identity = try DeviceIdentity(key: .init())
        let vault = MemoryVault()
        vault.record = TrustedPeer(pin: peer, name: "A", access: AccessGrant(lock: true, localLoginID: UUID()))
        let links = Connections(name: "B", vault: vault, localTest: true)
        links.start(identity, mode: .auto)
        defer { links.stop() }
        let login = LoginManagement(links: links, defaults: nil)
        login.operation = { _ in .status(nil) }
        vault.fail = true
        await login.revoke()
        await login.revoke()
        #expect(links.trusted?.access?.localLoginID == nil && vault.pendingLoginCleanup)
        #expect(vault.record?.access?.localLoginID != nil && !login.retiring)
        vault.fail = false
        links.start(identity, mode: .auto)
        #expect(vault.record?.access?.localLoginID == nil && !vault.pendingLoginCleanup)
        #expect(links.trusted?.access?.lock == true && links.trusted?.pin == peer)
    }

    @Test func reloadDistinguishesAReadFailureFromAnEmptySelfCheck() async throws {
        let (fixture, payload) = try await SetupFixture.prepared { try $0.payload(10).0 }
        _ = try fixture.installer.apply(payload)
        let plan = try PersonalInventory(paths: fixture.paths).plan(for: payload.identity)
        let pair = try PairFixture()
        defer { pair.stop() }
        let local = AccessCenter(links: pair.b)
        local.console = { .desktop }
        let broker = LoginAuthority(store: ScratchLoginStore())
        let login = local.login
        login.inspect = { .personalInstallation(plan) }
        login.executeSetup = { action, confirmed in
            try fixture.installer.apply(action, payload: payload, confirmed: confirmed)
        }
        try await pair.connect()
        try await pair.pair()
        login.operation = { broker.handle($0, from: manager) }
        await login.enable()
        let grant = try #require(login.profile)
        for failure in [LoginReply.unavailable, .denied] {
            login.operation = { _ in .unavailable }
            await login.refresh()
            login.operation = {
                if case .diagnosis = $0 { return failure }
                return broker.handle($0, from: manager)
            }
            await login.manage(.repair, confirmed: plan)
            #expect(login.issue != nil && login.diagnosis == nil && login.diagnosisFailed)
            #expect(login.installation == .enabled && login.setupNotice != nil)
            #expect(login.enrolled && login.matching && !login.retiring)
            #expect(broker.handle(.status, from: manager) == .status(grant))
            login.operation = { broker.handle($0, from: manager) }
            await login.refresh()
            #expect(login.issue == nil && login.diagnosis == nil && !login.diagnosisFailed)
        }
        #expect(broker.handle(.heartbeat(grant.id, .listening), from: .loginAgent) == .valid)
        await login.refresh()
        #expect(login.issue == nil && login.diagnosis == .listening)
    }

    @Test func serviceManagementCannotCutOffTheNextClipboardFile() async throws {
        let (fixture, payload) = try await SetupFixture.prepared { try $0.payload(10).0 }
        let plan = try PersonalInventory(paths: fixture.paths).plan(for: payload.identity)
        let pair = try PairFixture()
        let defaults = try #require(UserDefaults(suiteName: suite))
        let left = NSPasteboard.withUniqueName(), right = NSPasteboard.withUniqueName()
        let source = app(pair.a, defaults, left), destination = app(pair.b, defaults, right)
        defer {
            source.terminate()
            destination.terminate()
            pair.stop()
            left.releaseGlobally()
            right.releaseGlobally()
            defaults.removePersistentDomain(forName: suite)
        }
        try await pair.connect()
        try await pair.pair()
        let options = ShareOptions(clipboard: true, files: true)
        source.setExchange(options)
        destination.setExchange(options)
        try await eventually { source.exchange.link.ready && destination.exchange.link.ready }
        let first = fixture.paths.root.appendingPathComponent("one.txt")
        let second = fixture.paths.root.appendingPathComponent("two.txt")
        try Data([1]).write(to: first)
        try Data([2]).write(to: second)
        let login = source.access.login
        login.inspect = { .personalInstallation(plan) }
        await login.refresh()
        var prompts = 0
        login.executeSetup = { _, _ in prompts += 1; throw SetupError.cancelled }
        let receive = source.exchange.link.receive
        defer { source.exchange.link.receive = receive }
        var receipts = 0
        source.exchange.link.receive = { packet in
            await receive(packet)
            guard case .receipt = packet else { return }
            receipts += 1
            if receipts == 1 {
                // Deliberately hold the next request behind the first acknowledgement.
                #expect(source.exchange.files.active.isEmpty && destination.exchange.clipboard.receiving)
                #expect(!login.canManage() && !destination.access.login.canManage())
                await login.manage(.install, confirmed: plan)
                #expect(login.issue != nil && prompts == 0 && source.exchange.link.ready)
            }
        }
        left.clearContents()
        try #require(left.writeObjects([first as NSURL, second as NSURL]))
        source.exchange.tick()
        try await eventually { receipts > 0 && (!source.exchange.link.ready || right.types?.contains(.fileURL) == true) }
        let delivered = try #require(SelectedFiles.read(right)?.urls)
        #expect(try delivered.map { try Data(contentsOf: $0) } == [Data([1]), Data([2])])
        try await eventually { receipts == 2 && login.canManage() && destination.access.login.canManage() }
        #expect(source.exchange.files.message == "文件已送达")
        #expect(destination.exchange.clipboard.message == "文件已就绪，可在访达粘贴")
        #expect(try Data(contentsOf: first) == Data([1]))
        #expect(try Data(contentsOf: second) == Data([2]))
        await login.manage(.install, confirmed: plan)
        #expect(prompts == 1 && source.exchange.link.local == options)
        destination.setExchange(.off)
        await destination.exchange.files.cleanup.drain()
    }

    enum BatchEnd: CaseIterable, Sendable { case complete, localCancel, remoteCancel, disconnect, changed, timeout }
    @Test(arguments: BatchEnd.allCases)
    func fileTransferBatchProtectsBothEndsUntilFinished(_ end: BatchEnd) async throws {
        let pair = try PairFixture()
        let defaults = try #require(UserDefaults(suiteName: suite))
        let left = NSPasteboard.withUniqueName(), right = NSPasteboard.withUniqueName()
        let a = app(pair.a, defaults, left), b = app(pair.b, defaults, right)
        let scratch = try ScratchSpace()
        defer {
            a.terminate()
            b.terminate()
            pair.stop()
            left.releaseGlobally()
            right.releaseGlobally()
            defaults.removePersistentDomain(forName: suite)
            scratch.remove()
        }
        try await pair.connect()
        try await pair.pair()
        let options = ShareOptions(clipboard: true, files: true)
        a.setExchange(options)
        b.setExchange(options)
        try await eventually { a.exchange.link.ready && b.exchange.link.ready }
        let first = scratch.url("1"), second = scratch.url("2")
        try Data([1]).write(to: first)
        try Data([2]).write(to: second)
        let files = try #require(SelectedFiles([first, second]))
        let sender = a.exchange.files, recipient = b.exchange.files
        if end == .complete {
            // An accepted clipboard snapshot is already in progress before its
            // asynchronous file task gets to create the first download.
            let header = ClipHeader(id: UUID(), revision: 1, formats: [], files: FileOffer(items: files.offer.items))
            try #require(b.exchange.clipboard.consume(.clipboard(header)))
            #expect(recipient.active.isEmpty && !b.access.login.canManage())
            b.exchange.clipboard.clearFiles()
            #expect(b.access.login.canManage())
        }
        let offer = try #require(sender.publish(files))
        #expect(a.access.login.canManage() && b.access.login.canManage())
        let copy = try await recipient.fetch(offer, index: 1, destination: scratch.url("copy2"))
        #expect(try Data(contentsOf: copy) == Data([2]))
        try await eventually { sender.active.isEmpty && recipient.active.isEmpty }
        #expect(!a.access.login.canManage())
        #expect(!b.access.login.canManage())
        #expect(sender.waitingOffer == offer.id && recipient.waitingOffer == offer.id)
        #expect(sender.message?.contains("1/2") == true && sender.message == recipient.message)
        let target = scratch.url("copy1")
        switch end {
        case .complete:
            _ = try await recipient.fetch(offer, index: 0, destination: target)
            #expect(try Data(contentsOf: target) == Data([1]))
        case .localCancel: sender.cancel(offer.id)
        case .remoteCancel: recipient.cancel(offer.id)
        case .disconnect: pair.b.disconnectCurrent()
        case .timeout:
            sender.tick(at: ProcessInfo.processInfo.systemUptime + 121)
            #expect(sender.message == TransferError.interrupted.localizedDescription)
        case .changed:
            try Data([9, 9]).write(to: first)
            await #expect(throws: (any Error).self) { try await recipient.fetch(offer, index: 0, destination: target) }
            #expect(!FileManager.default.fileExists(atPath: target.path))
        }
        try await eventually { a.access.login.canManage() && b.access.login.canManage() }
        #expect(sender.waitingOffer == nil && recipient.waitingOffer == nil)
        let failure: TransferError? = switch end {
        case .complete: nil
        case .localCancel, .remoteCancel: .cancelled
        case .timeout: .interrupted
        case .disconnect: .disconnected
        case .changed: .changed
        }
        if let failure {
            #expect(sender.message == failure.localizedDescription)
            #expect(recipient.message == failure.localizedDescription)
            #expect(!FileManager.default.fileExists(atPath: target.path))
        } else {
            #expect(sender.message == "文件已送达" && recipient.message == "文件已接收")
        }
        #expect(try Data(contentsOf: copy) == Data([2]))
        if end != .disconnect {
            await #expect(throws: (any Error).self) {
                try await recipient.fetch(offer, index: 0, destination: scratch.url("again"))
            }
        }
        await recipient.cleanup.drain()
    }

    enum Finish: Sendable { case reloaded, failed, cancelledWithRevocation }
    @Test(arguments: [Finish.reloaded, .failed, .cancelledWithRevocation])
    func protectionIncludesTheLastBrokerReply(_ finish: Finish) async throws {
        let (fixture, payload) = try await SetupFixture.prepared { try $0.payload(10).0 }
        _ = try fixture.installer.apply(payload)
        let plan = try PersonalInventory(paths: fixture.paths).plan(for: payload.identity)
        let pair = try PairFixture()
        let defaults = try #require(UserDefaults(suiteName: suite))
        let board = NSPasteboard.withUniqueName()
        let model = app(pair.b, defaults, board)
        defer {
            model.terminate()
            pair.stop()
            board.releaseGlobally()
            defaults.removePersistentDomain(forName: suite)
        }
        let access = model.access
        access.canPost = { true }
        let login = access.login
        login.inspect = { .personalInstallation(plan) }
        login.operation = { _ in .unavailable }
        try await pair.connect()
        try await pair.pair()
        try #require(access.setLockGrant(true))
        await login.refresh()
        if finish == .cancelledWithRevocation { await login.revoke() }
        login.executeSetup = { action, confirmed in
            switch finish {
            case .reloaded: return try fixture.installer.apply(action, payload: payload, confirmed: confirmed)
            case .failed: throw SetupError.system
            case .cancelledWithRevocation: throw SetupError.cancelled
            }
        }
        var checked = false
        login.operation = { request in
            await Task.yield()
            checked = true
            #expect(login.managing == .repair && login.busy && access.busy)
            #expect(!access.localControl() && !model.exchange.permitted())
            model.setExchange(ShareOptions(clipboard: true, files: true))
            #expect(model.exchange.link.local == .off)
            access.console = { .locked }
            access.setConsole(.locked)
            #expect(access.receiver.allowed() == nil)
            access.console = { .desktop }
            access.setConsole(.desktop)
            if finish == .cancelledWithRevocation, case .revoke = request { return .status(nil) }
            if finish != .cancelledWithRevocation, case .status = request { return .status(nil) }
            Issue.record("Unexpected final request")
            return .unavailable
        }
        await login.manage(.repair, confirmed: plan)
        #expect(checked && login.managing == nil && !login.busy && !login.retiring)
        #expect(access.localControl() && model.exchange.permitted() && model.exchange.link.local == .off)
        access.console = { .locked }
        access.setConsole(.locked)
        #expect(access.receiver.allowed() == .locked)
    }

    @Test(arguments: [false, true])
    func reloadRetriesOutstandingRevocationAndKeepsItOnFailure(_ failAgain: Bool) async throws {
        let (fixture, payload) = try await SetupFixture.prepared { try $0.payload(10).0 }
        _ = try fixture.installer.apply(payload)
        let plan = try PersonalInventory(paths: fixture.paths).plan(for: payload.identity)
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let vault = MemoryVault()
        let store = ScratchLoginStore()
        let broker = LoginAuthority(store: store)
        _ = broker.handle(.grant(peer, .auto), from: manager)
        let grant = try #require(store.value?.profile)
        vault.record = TrustedPeer(pin: peer, name: "A", access: AccessGrant(lock: true, localLoginID: grant.id))
        func launch() -> LoginManagement {
            let links = Connections(name: "B", vault: vault, localTest: true)
            let login = LoginManagement(links: links, defaults: defaults)
            login.permitted = { true }
            login.inspect = { .personalInstallation(plan) }
            login.executeSetup = { action, confirmed in
                try fixture.installer.apply(action, payload: payload, confirmed: confirmed)
            }
            login.operation = { _ in .unavailable }
            return login
        }
        await launch().revoke()
        let login = launch()
        await login.refresh()
        try #require(login.retiring && login.setupAction == .repair)
        login.operation = { request in
            guard case .revoke = request else {
                Issue.record("A pending retirement must take precedence over a status query")
                return .unavailable
            }
            return failAgain ? .unavailable : broker.handle(request, from: manager)
        }
        await login.manage(.repair, confirmed: plan)
        #expect(fixture.jobs.stops == 1 && fixture.jobs.starts == 2)
        #expect(login.retiring == failAgain && launch().retiring == failAgain)
        if failAgain {
            #expect(login.issue != nil && login.setupNotice == nil && store.value?.profile == grant)
            let last = launch()
            last.operation = { broker.handle($0, from: manager) }
            await last.refresh()
        }
        #expect(store.value == nil && !launch().retiring)
        #expect(vault.record?.access?.localLoginID == nil && vault.record?.access?.lock == true)
    }

    @Test(arguments: [false, true])
    func uninstallWhileDiscoveryIsOffDoesNotResurrectRevocation(_ failedWrite: Bool) async throws {
        let (fixture, payload) = try await SetupFixture.prepared { try $0.payload(9).0 }
        _ = try fixture.installer.apply(payload)
        let inventory = PersonalInventory(paths: fixture.paths)
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let vault = MemoryVault()
        let store = ScratchLoginStore()
        let broker = LoginAuthority(store: store)
        _ = broker.handle(.grant(peer, .auto), from: manager)
        let id = try #require(store.value?.profile.id)
        vault.record = TrustedPeer(pin: peer, name: "A", access: AccessGrant(lock: true, localLoginID: id))
        func launch() -> AccessCenter {
            let local = AccessCenter(links: Connections(name: "B", vault: vault, localTest: true), defaults: defaults)
            local.console = { .desktop }
            local.login.inspect = {
                guard let plan = try? inventory.plan(for: payload.identity) else { return .init(personal: true, state: .damaged) }
                return .personalInstallation(plan)
            }
            local.login.operation = { fixture.jobs.active ? broker.handle($0, from: manager) : .unavailable }
            return local
        }
        let local = launch()
        let login = local.login
        await login.refresh()
        let plan = try #require(login.setupPlan)
        #expect(local.links.trusted == nil && login.enrolled)
        login.executeSetup = { action, confirmed in
            let result = try fixture.installer.apply(action, payload: payload, confirmed: confirmed)
            if result == .removed { try store.write(nil) }
            return result
        }
        vault.fail = failedWrite
        await login.manage(.uninstall, confirmed: plan)
        #expect(store.value == nil && !login.retiring && login.installation == .missing)
        #expect(vault.pendingLoginCleanup == failedWrite)
        if !failedWrite { #expect(vault.record?.access?.localLoginID == nil) }
        vault.fail = false
        let reopened = launch()
        defer { reopened.links.stop() }
        await reopened.login.refresh()
        reopened.links.start(try DeviceIdentity(key: P256.Signing.PrivateKey()), mode: .auto)
        #expect(reopened.lockEnabled && reopened.links.trusted?.pin == peer && !vault.pendingLoginCleanup)
        #expect(reopened.links.trusted?.access?.localLoginID == nil && vault.record?.access?.localLoginID == nil)
        reopened.links.forget()
        await Task.yield()
        let final = launch()
        for _ in 0..<3 { await final.login.refresh() }
        #expect(vault.record == nil && !reopened.login.retiring)
        #expect(!final.login.retiring && final.login.issue == nil && final.login.installation == .missing)
    }
}
