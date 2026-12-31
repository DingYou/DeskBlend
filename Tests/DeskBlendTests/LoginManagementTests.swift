import Foundation
import LoginKit
import Testing
@testable import DeskBlend

@Suite @MainActor
struct LoginManagementTests {
    @Test func uninstalledAdHocBuildCannotManageASystemService() {
        #expect(!LoginInstallation.valid())
        #expect(LoginServiceClient(role: .controller) == nil)
    }

    @Test func personalServiceMustRespondBeforeItIsShownAsUsable() async throws {
        let f = try PairFixture()
        defer { f.stop() }
        let access = AccessCenter(links: f.b)
        access.console = { .desktop }
        let login = access.login
        var statuses = 0
        login.operation = { _ in statuses += 1; return .unavailable }
        for state in [LoginManagement.Installation.missing, .damaged, .pending] {
            login.inspect = { .init(personal: true, state: state) }
            await login.refresh()
            #expect(login.personal && login.installation == state && login.profile == nil)
        }
        #expect(statuses == 0)
        login.inspect = { .init(personal: true, state: .enabled) }
        await login.refresh()
        #expect(statuses == 1 && login.installation == .unavailable && login.issue != nil)
        login.operation = { _ in .keychain(-25308) }
        await login.refresh()
        #expect(login.installation == .keychain && login.setupAction == nil && login.profile == nil)
        #expect(login.issue?.contains("钥匙串") == true && login.issue?.contains("-25308") == true)
        login.operation = { _ in .denied }
        await login.refresh()
        #expect(login.installation == .denied && login.profile == nil)
        login.operation = { _ in .status(nil) }
        await login.refresh()
        #expect(login.installation == .enabled && login.issue == nil)
        #expect(!login.enrolled && login.diagnosis == nil)
        await login.removeService()
        #expect(login.installation == .enabled && !login.retiring)
    }

    @Test func agentDenialSuspendsPublishingButCannotBlockRevocation() async throws {
        let f = try PairFixture()
        defer { f.stop() }
        let a = AccessCenter(links: f.a), b = AccessCenter(links: f.b)
        a.console = { .desktop }
        b.console = { .desktop }
        let vault = ScratchLoginStore()
        let broker = LoginAuthority(store: vault)
        let login = b.login
        login.operation = { broker.handle($0, from: .manager(uid: 501)) }
        login.inspect = { .init(personal: true, state: .enabled, agentPending: true) }
        try await f.connect()
        try await f.pair()
        await login.enable()
        #expect(login.personal && login.agentPending && vault.value == nil)
        login.inspect = { .init(personal: true, state: .enabled) }
        await login.refresh()
        await login.enable()
        let id = try #require(vault.value?.profile.id)
        try await eventually { a.login.remotePin != nil }
        #expect(broker.handle(.heartbeat(id, .controlDenied), from: .loginAgent) == .valid)
        await login.refresh()
        #expect(login.diagnosis == .controlDenied && login.enrolled)
        login.inspect = { .init(personal: true, state: .enabled, agentPending: true) }
        await login.refresh()
        try await eventually { a.login.remotePin == nil }
        #expect(login.enrolled && login.agentPending)
        await login.revoke()
        #expect(login.diagnosis == nil && !login.enrolled && !login.retiring)
        #expect(vault.value == nil)
    }

    @Test func serviceLostAfterGrantClearsRouteAndRefreshReconcilesUpgrade() async throws {
        let f = try PairFixture()
        defer { f.stop() }
        let a = AccessCenter(links: f.a), b = AccessCenter(links: f.b)
        a.console = { .desktop }
        b.console = { .desktop }
        let vault = ScratchLoginStore()
        let broker = LoginAuthority(store: vault)
        let login = b.login
        login.operation = { broker.handle($0, from: .manager(uid: 501)) }
        login.inspect = { .init(personal: true, state: .enabled) }
        try await f.connect()
        try await f.pair()
        await login.enable()
        try await eventually { a.login.remotePin != nil }
        login.operation = { _ in .unavailable }
        await login.refresh()
        #expect(login.installation == .unavailable && !login.enrolled)
        try await eventually { a.login.remotePin == nil }
        login.operation = { broker.handle($0, from: .manager(uid: 501)) }
        await login.refresh()
        try await eventually { a.login.remotePin != nil }
        try vault.write(nil)
        await login.refresh()
        try await eventually { a.login.remotePin == nil }
        #expect(f.b.trusted?.access?.localLoginID == nil && !login.enrolled)
    }

    @Test func desktopBindingRequiresTrustedLinkAndExplicitTargetGrant() async throws {
        let f = try PairFixture()
        let a = AccessCenter(links: f.a), b = AccessCenter(links: f.b)
        defer { f.stop() }
        a.console = { .desktop }
        b.console = { .desktop }
        let vault = ScratchLoginStore()
        let system = LoginAuthority(store: vault)
        b.login.inspect = { LoginInstallation(personal: false, state: .enabled) }
        b.login.operation = { task in system.handle(task, from: .manager(uid: 501)) }
        try await f.connect()
        await b.login.enable()
        #expect(vault.value == nil)
        try await f.pair()
        #expect(!a.login.enrolled && !b.login.enrolled && a.login.remotePin == nil)
        await b.login.enable()
        let enrolled = try #require(vault.value?.profile)
        try await eventually { a.login.remotePin == enrolled.server }
        #expect(enrolled.peer == f.a.localPin && enrolled.server != f.b.localPin)
        #expect(!a.login.enrolled && b.login.enrolled)
        #expect(f.vaultA.record?.access?.serverPin == enrolled.server)
        b.setConsole(.locked)
        await b.login.enable()
        #expect(vault.value?.profile == enrolled)
        b.setConsole(.desktop)
        await b.login.revoke()
        try await eventually { a.login.remotePin == nil && !b.login.enrolled }
        #expect(vault.value == nil)
        await b.login.enable()
        try await eventually { a.login.remotePin != nil }
        #expect(a.login.remotePin != enrolled.server)
        #expect(f.b.trusted?.access?.localLoginID != nil)
        f.b.forget()
        try await eventually { vault.value == nil && f.a.trusted == nil }
        #expect(!b.login.enrolled && a.login.remotePin == nil)
    }

    @Test func failedLocalEnrollmentRollsBackSystemIdentity() async throws {
        let f = try PairFixture()
        let a = AccessCenter(links: f.a), b = AccessCenter(links: f.b)
        defer { f.stop() }
        a.console = { .desktop }
        b.console = { .desktop }
        let vault = ScratchLoginStore()
        let system = LoginAuthority(store: vault)
        b.login.inspect = { LoginInstallation(personal: false, state: .enabled) }
        b.login.operation = { system.handle($0, from: .manager(uid: 501)) }
        try await f.connect()
        try await f.pair()
        b.localControl = { false }
        await b.login.enable()
        #expect(vault.value == nil)
        b.localControl = { true }
        f.vaultB.fail = true
        await b.login.enable()
        #expect(vault.value == nil && !b.login.enrolled && a.login.remotePin == nil)
        f.vaultB.fail = false
        await b.login.enable()
        try await eventually { a.login.remotePin != nil }
        vault.failed = true
        await b.login.revoke()
        #expect(b.login.retiring && b.login.issue != nil)
        try await eventually { a.login.remotePin == nil }
        vault.failed = false
        await b.login.revoke()
        #expect(!b.login.retiring && !b.login.enrolled && vault.value == nil)
    }

    @Test func authenticatedHandoffFromDesktopToAgentAndBack() async throws {
        let f = try PairFixture()
        let a = AccessCenter(links: f.a), b = AccessCenter(links: f.b)
        a.console = { .desktop }
        b.console = { .desktop }
        a.inForeground = { true }
        let vault = ScratchLoginStore()
        let system = LoginAuthority(store: vault)
        b.login.inspect = { LoginInstallation(personal: false, state: .enabled) }
        b.login.operation = { system.handle($0, from: .manager(uid: 501)) }
        defer { a.stopLoginSearch(); f.stop() }
        try await f.connect()
        try await f.pair()
        await b.login.enable()
        let material = try #require(vault.value)
        try await eventually { a.login.remotePin == material.profile.server }
        let agent = LoginTransport(identity: try material.identity(), pin: material.profile.peer, mode: .auto,
                                   server: true, localTest: true)
        defer { agent.stop() }
        let receiver = LoginReceiver()
        receiver.allowed = { .loginWindow }
        receiver.localActivity = { false }
        receiver.send = { [weak agent] in agent?.send($0) }
        var delivered = 0
        receiver.post = { _ in delivered += 1; return true }
        agent.changed = { ready in
            if ready { receiver.announce(now: a.now) } else { receiver.reset() }
        }
        agent.message = { receiver.receive($0, now: a.now) }
        agent.start()
        try await eventually { agent.port != nil }
        a.loopbackPort = agent.port
        a.tick()
        #expect(!a.loginConnected)
        f.b.disconnectCurrent()
        try await eventually { f.a.online == nil }
        a.tick()
        try await eventually { a.loginConnected && a.control.offer?.surface == .loginWindow }
        a.control.begin(now: a.now)
        try await eventually { a.control.active && receiver.active }
        a.control.perform(.key(48, 0), now: a.now)
        try await eventually { delivered == 1 }
        try await f.connect()
        try await eventually { f.a.online != nil && !a.loginConnected && !receiver.active }
        #expect(!a.control.engaged && a.control.offer == nil)
    }

    @Test func denyingOrLosingAuthorizationDoesNotPublishCredentials() async throws {
        let f = try PairFixture()
        let a = AccessCenter(links: f.a), b = AccessCenter(links: f.b)
        defer { f.stop() }
        a.console = { .desktop }
        b.console = { .desktop }
        b.login.inspect = { LoginInstallation(personal: false, state: .enabled) }
        b.login.operation = { _ in .denied }
        try await f.connect()
        try await f.pair()
        await b.login.enable()
        #expect(!b.login.enrolled && b.login.issue != nil && a.login.remotePin == nil)
        f.b.publish(.access(.machine("malformed")))
        try await Task.sleep(for: .milliseconds(30))
        #expect(a.login.remotePin == nil)
        f.b.publish(.access(.machine(f.a.localPin)))
        try await Task.sleep(for: .milliseconds(30))
        #expect(a.login.remotePin == nil)
    }
}
