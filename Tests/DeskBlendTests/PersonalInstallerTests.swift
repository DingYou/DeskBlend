import AppKit
import Foundation
import LoginKit
import PersonalSetupKit
import Security
import Testing
@testable import DeskBlend

final class FakeJobs: SetupSystem {
    var active = false
    var loadDelay = 0
    private var pendingLoads = 0
    var starts = 0
    var stops = 0
    var retired = 0
    var failRetirement = false
    var failedStarts = 0
    var failStop = false
    func loaded() -> Bool {
        if !active, pendingLoads > 0 {
            pendingLoads -= 1
            if pendingLoads == 0 { active = true }
        }
        return active
    }
    func start() throws {
        starts += 1
        if failedStarts > 0 {
            failedStarts -= 1
            throw SetupError.system
        }
        pendingLoads = loadDelay
        active = loadDelay == 0
    }
    func stop() throws {
        stops += 1
        if failStop { throw SetupError.system }
        active = false
        pendingLoads = 0
    }
    func verifyRetired() throws {
        if failRetirement { throw UpgradeFailure(.verify, status: -25244) }
        retired += 1
    }
}

// Security.framework waits for work on a dispatch group while checking bundles.
// Bound fixture creation so parallel TLS tests keep an available executor.
@globalActor actor FixtureSigning {
    static let shared = FixtureSigning()
}

final class SetupFixture {
    let paths: PersonalPaths
    let jobs = FakeJobs()
    let fm = FileManager.default
    var installer: PersonalInstaller { PersonalInstaller(paths: paths, system: jobs) }

    init() throws {
        let parent = try #require(realpath(FileManager.default.temporaryDirectory.path, nil))
        defer { free(parent) }
        let root = URL(fileURLWithPath: String(cString: parent)).appendingPathComponent(UUID().uuidString)
        paths = PersonalPaths(root: root, owner: getuid())
        try #require(mkdir(root.path, 0o700) == 0)
        for folder in [paths.support, paths.agentPlist.deletingLastPathComponent(), paths.daemonPlist.deletingLastPathComponent()] {
            try fm.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o755])
        }
    }
    deinit { try? fm.removeItem(at: paths.root) }

    // clang and codesign must not block main-actor input handshakes in other tests.
    @FixtureSigning static func prepared<T: Sendable>(
        _ build: @Sendable (SetupFixture) throws -> T
    ) async throws -> sending (SetupFixture, T) {
        let fixture = try SetupFixture()
        return (fixture, try build(fixture))
    }

    private func run(_ tool: String, _ args: [String]) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: tool)
        process.arguments = args
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        try #require(process.terminationStatus == 0)
    }

    private func hash(_ url: URL) throws -> String {
        var file: SecStaticCode?
        var info: CFDictionary?
        try #require(SecStaticCodeCreateWithPath(url as CFURL, [], &file) == errSecSuccess)
        let code = try #require(file)
        try #require(SecCodeCopySigningInformation(code, [], &info) == errSecSuccess)
        let data = try #require((info as? [String: Any])?[kSecCodeInfoUnique as String] as? Data)
        return data.map { String(format: "%02x", $0) }.joined()
    }

    /// Sign inert test binaries in temporary app bundles. No job ever runs.
    func payload(_ revision: Int = 1, wrongHelper: Bool = false, wrongAgent: Bool = false,
                 claimedSigner: String? = nil, embeddedSigner: String? = nil,
                 componentSigners: [String: String] = [:], socketProbe: Bool = false) throws -> (PersonalPayload, URL) {
        let base = paths.root.appendingPathComponent("Build \(revision)")
        try fm.createDirectory(at: base, withIntermediateDirectories: false)
        let source = base.appendingPathComponent("fixture.c")
        let binary = base.appendingPathComponent("fixture")
        // The optional nonprivileged probe connects only to the fixture's private
        // socket. Keep the process alive while the test restricts the bundle path.
        let probe = """
        #include <sys/socket.h>
        #include <sys/un.h>
        #include <stdio.h>
        #include <unistd.h>
        int main(int argc, char **argv) {
            if (argc != 2) return 1;
            struct sockaddr_un address = { .sun_family = AF_UNIX, .sun_len = sizeof(address) };
            snprintf(address.sun_path, sizeof(address.sun_path), "/private/tmp/.DeskBlend-%s/control", argv[1]);
            int fd = socket(AF_UNIX, SOCK_STREAM, 0);
            if (connect(fd, (struct sockaddr *)&address, sizeof(address))) return 2;
            char byte;
            if (write(1, "1", 1) != 1) return 3;
            return read(0, &byte, 1) < 0;
        }
        """
        try Data((socketProbe ? probe : "int main(void) { return \(revision); }").utf8).write(to: source)
        try run("/usr/bin/clang", ["-target", "arm64-apple-macos27.0", source.path, "-o", binary.path])
        func component(_ role: LoginRole, _ name: String, pins: [String: String] = [:]) throws -> URL {
            let target = base.appendingPathComponent(name + (role == .daemon ? "" : ".app"))
            if role == .daemon {
                try fm.copyItem(at: binary, to: target)
            } else {
                let contents = target.appendingPathComponent("Contents")
                let macOS = contents.appendingPathComponent("MacOS")
                try fm.createDirectory(at: macOS, withIntermediateDirectories: true)
                try fm.copyItem(at: binary, to: macOS.appendingPathComponent(name))
                var info: [String: Any] = [
                    "CFBundleIdentifier": role.identifier, "CFBundleExecutable": name, "CFBundlePackageType": "APPL",
                    "CFBundleVersion": String(revision), "CFBundleShortVersionString": "1.2.1",
                    "LSMinimumSystemVersion": "27.0", "DeskBlendPersonal": true
                ]
                if role == .controller {
                    let helpers = contents.appendingPathComponent("Helpers")
                    try fm.createDirectory(at: helpers, withIntermediateDirectories: false)
                    let tool = helpers.appendingPathComponent("DeskBlendSetup")
                    try fm.copyItem(at: binary, to: tool)
                    try run("/usr/bin/codesign", ["-f", "-s", "-", "--timestamp=none", "--options", "runtime",
                                                  "--identifier", "local.deskblend.DeskBlend.Setup", tool.path])
                    info["DeskBlendSetupPin"] = wrongHelper ? String(repeating: "0", count: 40) : try hash(tool)
                    if let claimedSigner { info["DeskBlendControllerSigner"] = claimedSigner }
                    for (key, value) in componentSigners { info[key] = value }
                    for (key, value) in pins { info[key] = value }
                }
                try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
                    .write(to: contents.appendingPathComponent("Info.plist"))
            }
            try run("/usr/bin/codesign", ["-f", "-s", "-", "--timestamp=none", "--options", "runtime",
                                           "--identifier", role.identifier, target.path])
            return target
        }
        let server = try component(.daemon, "DeskBlendService")
        let agent = try component(.agent, "DeskBlendLogin")
        let app = try component(.controller, "DeskBlend", pins: [
            "DeskBlendDaemonPin": try hash(server),
            "DeskBlendAgentPin": wrongAgent ? String(repeating: "0", count: 40) : try hash(agent)
        ])
        let components = try PersonalComponents.assemble(daemon: server, agent: agent, controllerSigner: embeddedSigner)
        return (try components.bind(to: app), app)
    }
}

// Each fixture signs and validates multiple bundles. Simultaneous synchronous
// Security checks can occupy every Swift worker while waiting for dispatch work.
@Suite(.serialized) struct PersonalInstallerTests {
    @Test @MainActor func desktopSharingWorksWithoutInstallingLoginService() async throws {
        let (f, plan) = try await SetupFixture.prepared { fixture in
            try PersonalInventory(paths: fixture.paths).plan(for: fixture.payload(11).0.identity)
        }
        let pair = try PairFixture()
        let board = NSPasteboard.withUniqueName(), peerBoard = NSPasteboard.withUniqueName()
        let key = "local.deskblend.optional-service.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: key))
        defaults.set(false, forKey: "discoverOnOpen")
        let app = AppModel(defaults: defaults, connections: pair.a, board: board,
                           readPermissions: { Permissions(listen: false, post: false, targets: true, secure: false) },
                           secureInput: { false })
        let peer = Sharing(links: pair.b, board: peerBoard)
        defer {
            peer.set(.off)
            app.terminate()
            pair.stop()
            board.releaseGlobally()
            peerBoard.releaseGlobally()
            defaults.removePersistentDomain(forName: key)
        }
        app.access.console = { .desktop }
        let login = app.access.login
        login.inspect = { .personalInstallation(plan) }
        login.executeSetup = { _, _ in
            Issue.record("Opening the application must not request installation")
            throw SetupError.unauthorized
        }
        app.launch()
        try await pair.connect()
        try await pair.pair()
        app.setExchange(.init(clipboard: true, files: false))
        peer.set(.init(clipboard: true, files: false))
        try await eventually { app.exchange.link.ready && peer.link.ready }
        await login.refresh()
        #expect(login.installation == .missing && login.setupAction == .install && !login.canUninstall)
        #expect(app.exchange.link.ready && pair.a.trusted != nil)
        #expect(try f.installer.inspect() == nil)
        #expect(f.jobs.starts == 0 && f.jobs.stops == 0 && f.jobs.retired == 0)
    }

    @Test func installerMessagesUseOneProductName() {
        let errors: [SetupError] = [.package, .controller, .newer, .conflict, .busy, .keychain]
        let results: [SetupResult] = [.updated, .current, .removed, .absent]
        for text in errors.map(\.localizedDescription) + results.map(\.rawValue) {
            #expect(!text.contains("个人版") && !text.contains("普通版"))
        }
    }

    @Test func installerPipeCannotTreatErrorsOrPartialOutputAsSuccess() throws {
        for reply in [PersonalReply.success(.installed), .success(.updated), .success(.removed), .success(.current),
                      .success(.reloaded),
                      .failure(.cancelled), .failure(.keychain), .failure(.recovery), .failure(.authorization)] {
            #expect(PersonalReply.decode(reply.encoded) == reply)
        }
        for corrupt in ["", "OK", String(repeating: "X", count: 2049), PersonalReply.success(.removed).encoded + "!"] {
            #expect(throws: SetupError.interrupted) { try PersonalReply.decode(corrupt).value() }
        }
    }

    @Test @MainActor func applicationInstallsUpgradesAndRemovesWithoutLosingDesktopPair() async throws {
        let (f, (old, current)) = try await SetupFixture.prepared {
            (try $0.payload(7).0, try $0.payload(8).0)
        }
        let inventory = PersonalInventory(paths: f.paths)
        let pair = try PairFixture()
        defer { pair.stop() }
        let local = AccessCenter(links: pair.b)
        local.console = { .desktop }
        let login = local.login
        let broker = LoginAuthority(store: ScratchLoginStore())
        login.operation = { broker.handle($0, from: .manager(uid: 501)) }
        try await pair.connect()
        try await pair.pair()
        let peer = try #require(pair.b.trusted?.pin)
        let preview = { (build: PersonalPayload) -> LoginInstallation in
            guard let plan = try? inventory.plan(for: build.identity) else { return .init(personal: true, state: .damaged) }
            return .personalInstallation(plan)
        }
        login.inspect = { preview(old) }
        login.executeSetup = { action, plan in
            try f.installer.apply(action, payload: old, confirmed: plan)
        }
        await login.refresh()
        let install = try #require(login.setupPlan)
        #expect(login.installation == .missing && login.setupAction == .install)
        local.localControl = { false }
        await login.manage(.install, confirmed: install)
        #expect(try f.installer.inspect() == nil)
        local.localControl = { true }
        await login.manage(.uninstall, confirmed: install)
        #expect(try f.installer.inspect() == nil)
        await login.manage(.install, confirmed: install)
        #expect(login.installation == .enabled && login.setupAction == nil && f.paths.loadPins() == old.pins)
        login.inspect = { preview(current) }
        await login.refresh()
        let upgrade = try #require(login.setupPlan)
        #expect(login.setupAction == .upgrade && !login.enrolled && login.setupVersion != nil)
        login.executeSetup = { _, _ in throw SetupError.cancelled }
        await login.manage(.upgrade, confirmed: upgrade)
        #expect(login.setupAction == .upgrade && f.paths.loadPins() == old.pins && !login.busy)
        login.executeSetup = { action, confirmed in
            let outcome = try f.installer.apply(action, payload: current, confirmed: confirmed)
            _ = broker.handle(.revoke, from: .manager(uid: 501))
            return outcome
        }
        f.jobs.failedStarts = 1
        await login.manage(.upgrade, confirmed: upgrade)
        #expect(login.issue != nil && login.setupAction == .upgrade && f.paths.loadPins() == old.pins && f.jobs.active)
        await login.manage(.upgrade, confirmed: upgrade)
        #expect(login.installation == .enabled && f.paths.loadPins() == current.pins && !login.busy)
        let installed = try #require(login.setupPlan)
        try f.fm.removeItem(at: f.paths.agentPlist)
        await login.manage(.uninstall, confirmed: installed)
        #expect(login.issue != nil && login.setupAction == .repair && f.jobs.active)
        await login.manage(.repair, confirmed: try #require(login.setupPlan))
        #expect(login.installation == .enabled && f.paths.matchesJobs())
        await login.enable()
        #expect(login.enrolled && pair.b.trusted?.access?.localLoginID != nil)
        await login.manage(.uninstall, confirmed: try #require(login.setupPlan))
        #expect(!login.enrolled && !login.retiring && login.setupAction == .install)
        #expect(pair.b.trusted?.pin == peer && pair.b.trusted?.access?.localLoginID == nil)
        #expect(try f.installer.inspect() == nil)
    }

    @Test @MainActor func pendingRevocationAfterRelaunchKeepsRepairAndUninstall() async throws {
        let (f, payload) = try await SetupFixture.prepared { try $0.payload(9).0 }
        _ = try f.installer.apply(payload)
        let inventory = PersonalInventory(paths: f.paths)
        let domain = "local.deskblend.pending.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        let links = Connections(name: "offline", vault: MemoryVault(), localTest: true)
        func launch() -> LoginManagement {
            let login = LoginManagement(links: links, defaults: defaults)
            login.permitted = { true }
            login.inspect = {
                guard let plan = try? inventory.plan(for: payload.identity) else {
                    return .init(personal: true, state: .damaged)
                }
                return .personalInstallation(plan)
            }
            login.operation = { _ in .unavailable }
            return login
        }

        let previous = launch()
        await previous.refresh()
        await previous.revoke()
        let login = launch()
        for _ in 0..<3 { await login.refresh() }
        #expect(login.retiring && login.installation == .unavailable && login.canUninstall)
        #expect(login.setupAction == .repair && login.setupPlan?.installed?.build == 9)
        login.operation = { _ in .denied }
        await login.refresh()
        #expect(login.installation == .denied && login.retiring && login.setupAction == nil)
        #expect(login.canUninstall)
        login.operation = { _ in .unavailable }
        await login.refresh()
        let plan = try #require(login.setupPlan)
        login.executeSetup = { action, confirmation in
            try #require(action == .uninstall)
            return try f.installer.apply(action, payload: payload, confirmed: confirmation)
        }
        await login.manage(.uninstall, confirmed: plan)
        #expect(login.installation == .missing && login.setupAction == .install)
        #expect(!login.retiring && !launch().retiring && !f.jobs.active && !login.canUninstall)
        #expect(links.error == nil)
    }

    @Test @MainActor func recoveredServiceCompletesPendingRevocationWithoutReinstalling() async throws {
        let (f, payload) = try await SetupFixture.prepared { try $0.payload().0 }
        _ = try f.installer.apply(payload)
        let plan = try PersonalInventory(paths: f.paths).plan(for: payload.identity)
        let links = Connections(name: "retry", vault: MemoryVault(), localTest: true)
        let login = LoginManagement(links: links, defaults: nil)
        login.permitted = { true }
        login.inspect = { .personalInstallation(plan) }
        login.operation = { _ in .unavailable }
        await login.refresh()
        await login.revoke()
        #expect(login.retiring && login.canUninstall && login.setupAction == .repair)
        var revocations = 0
        login.operation = { request in
            guard case .revoke = request else { return .unavailable }
            revocations += 1
            return .status(nil)
        }
        await login.refresh()
        #expect(revocations == 1 && !login.retiring && login.issue == nil && links.error == nil)
        #expect(login.installation == .enabled && login.canUninstall && login.setupAction == nil)
        #expect(f.jobs.active && f.jobs.retired == 1)
    }

    @Test @MainActor func repairReloadsRegisteredJobAndRequiresBrokerResponseWithoutLosingGrant() async throws {
        let (f, payload) = try await SetupFixture.prepared { try $0.payload(9).0 }
        _ = try f.installer.apply(payload)
        let plan = try PersonalInventory(paths: f.paths).plan(for: payload.identity)
        let pair = try PairFixture()
        defer { pair.stop() }
        let local = AccessCenter(links: pair.b)
        local.console = { .desktop }
        let login = local.login
        let broker = LoginAuthority(store: ScratchLoginStore())
        let manager = LoginCaller.manager(uid: 501)
        login.inspect = { .personalInstallation(plan) }
        login.operation = { broker.handle($0, from: manager) }
        try await pair.connect()
        try await pair.pair()
        await login.refresh()
        await login.enable()
        let grant = try #require(login.profile)
        login.operation = { _ in .unavailable }
        await login.refresh()
        #expect(login.setupAction == .repair)
        login.executeSetup = { action, confirmation in
            try #require(action == .repair)
            return try f.installer.apply(action, payload: payload, confirmed: confirmation)
        }
        await login.manage(.repair, confirmed: plan)
        #expect(f.jobs.stops == 1 && f.jobs.starts == 2 && f.jobs.active)
        #expect(login.setupNotice == nil && login.issue != nil && login.installation == .unavailable)
        #expect(login.setupAction == .repair && pair.b.trusted?.access?.localLoginID == grant.id)

        login.operation = { broker.handle($0, from: manager) }
        await login.manage(.repair, confirmed: plan)
        #expect(f.jobs.stops == 2 && f.jobs.starts == 3 && f.jobs.retired == 1)
        #expect(login.installation == .enabled && login.issue == nil && login.setupNotice != nil)
        #expect(login.profile == grant && login.matching && !login.retiring)
        #expect(broker.handle(.status, from: manager) == .status(grant))
    }

    @Test @MainActor func cancelledUninstallDoesNotRevokeOrStartASecondTransaction() async throws {
        let (f, current) = try await SetupFixture.prepared { try $0.payload(8).0 }
        _ = try f.installer.apply(current)
        let plan = try PersonalInventory(paths: f.paths).plan(for: current.identity)
        let pair = try PairFixture()
        defer { pair.stop() }
        let local = AccessCenter(links: pair.b)
        local.console = { .desktop }
        let login = local.login
        let broker = LoginAuthority(store: ScratchLoginStore())
        login.inspect = { .personalInstallation(plan) }
        login.operation = { broker.handle($0, from: .manager(uid: 501)) }
        try await pair.connect()
        try await pair.pair()
        await login.refresh()
        await login.enable()
        let grant = try #require(login.profile)
        var attempts = 0
        login.executeSetup = { _, _ in
            attempts += 1
            #expect(login.busy && login.managing == .uninstall)
            if attempts == 1 { await login.manage(.uninstall, confirmed: plan) }
            throw SetupError.cancelled
        }
        await login.manage(.uninstall, confirmed: plan)
        #expect(login.profile == grant && !login.retiring && !login.busy && attempts == 1)
        #expect(broker.handle(.status, from: .manager(uid: 501)) == .status(grant))
        #expect(f.paths.loadPins() == current.pins && f.jobs.active)
    }

    @Test @MainActor func managementClosesDataChannelsAndInvalidatesOldFileOffers() async throws {
        let (f, payload) = try await SetupFixture.prepared { try $0.payload(9).0 }
        let plan = try PersonalInventory(paths: f.paths).plan(for: payload.identity)
        let pair = try PairFixture(), desktop = Desktop()
        let left = NSPasteboard.withUniqueName(), right = desktop.board
        let peer = Sharing(links: pair.a, board: left)
        let app = try desktop.app(pair.b)
        defer {
            peer.set(.off)
            app.terminate()
            pair.stop()
            left.releaseGlobally()
            desktop.cleanUp()
        }
        try await pair.connect()
        try await pair.pair()
        let trusted = try #require(pair.b.trusted?.pin)
        let options = ShareOptions(clipboard: true, files: true)
        right.setString("本机", forType: .string)
        peer.set(options)
        app.setExchange(options)
        try await eventually { peer.link.ready && app.exchange.link.ready }
        let input = f.paths.root.appendingPathComponent("original.txt")
        let output = f.paths.root.appendingPathComponent("received.txt")
        try Data("fixture".utf8).write(to: input)
        let selection = try #require(SelectedFiles([input]))
        let offer = try #require(app.exchange.files.publish(selection))
        let login = app.access.login
        login.inspect = { .personalInstallation(plan) }
        await login.refresh()

        // Keep a download in flight until the test releases it. An attempted
        // install must not cancel a user's active transfer.
        let receive = peer.link.receive
        var requested = false
        peer.link.receive = { _ in requested = true }
        let pending = Task { try await app.exchange.files.fetch(offer, index: 0, destination: output) }
        try await eventually { requested }
        login.executeSetup = { _, _ in
            Issue.record("Management started during an active transfer")
            throw SetupError.cancelled
        }
        await login.manage(.install, confirmed: plan)
        #expect(!app.exchange.files.active.isEmpty && app.exchange.link.ready && login.issue != nil)
        app.exchange.files.cancel(offer.id)
        _ = await pending.result
        peer.link.receive = receive
        try #require(login.managementBlocker == nil)

        let fresh = try #require(SelectedFiles([input]))
        let oldOffer = try #require(app.exchange.files.publish(fresh))
        var prompts = 0
        login.executeSetup = { _, _ in
            prompts += 1
            #expect(login.managing == .install && !app.sharing && !app.access.localControl())
            #expect(!app.exchange.link.ready && app.exchange.link.local == .off)
            #expect(!app.exchange.permitted())
            left.clearContents()
            left.setString("对端", forType: .string)
            peer.tick()
            try await eventually { !peer.link.ready || right.string(forType: .string) == "对端" }
            #expect(right.string(forType: .string) == "本机")
            await #expect(throws: (any Error).self) {
                try await peer.files.fetch(oldOffer, index: 0, destination: output)
            }
            app.setExchange(options)
            #expect(app.exchange.link.local == .off)
            throw SetupError.cancelled
        }
        await login.manage(.install, confirmed: plan)
        #expect(prompts == 1 && !login.busy && app.exchange.link.local == options)
        #expect(pair.b.trusted?.pin == trusted && login.setupNotice == SetupError.cancelled.localizedDescription)
        try await eventually { peer.link.ready && app.exchange.link.ready }
        peer.tick()
        try await Task.sleep(for: .milliseconds(100))
        #expect(right.string(forType: .string) == "本机")
        await #expect(throws: (any Error).self) {
            try await peer.files.fetch(oldOffer, index: 0, destination: output)
        }
        #expect(!f.fm.fileExists(atPath: output.path))
        left.clearContents()
        left.setString("重新开启", forType: .string)
        peer.tick()
        try await eventually { right.string(forType: .string) == "重新开启" }
    }

    @Test @MainActor func lockedConsoleCannotAcceptRemoteInputDuringAdministratorPrompt() async throws {
        let (f, current) = try await SetupFixture.prepared { try $0.payload(8).0 }
        let plan = try PersonalInventory(paths: f.paths).plan(for: current.identity)
        let pair = try PairFixture()
        defer { pair.stop() }
        let local = AccessCenter(links: pair.b)
        local.console = { .desktop }
        local.canPost = { true }
        local.login.inspect = { .personalInstallation(plan) }
        try await pair.connect()
        try await pair.pair()
        try #require(local.setLockGrant(true))
        await local.login.refresh()
        local.login.executeSetup = { _, _ in
            local.console = { .locked }
            local.setConsole(.locked)
            #expect(local.receiver.allowed() == nil)
            throw SetupError.cancelled
        }
        await local.login.manage(.install, confirmed: plan)
        #expect(local.receiver.allowed() == .locked)
        #expect(!local.login.busy && local.lockEnabled)
    }


    @Test func confirmingAChangeCannotAuthorizeAnotherInstallation() throws {
        let f = try SetupFixture()
        let inventory = PersonalInventory(paths: f.paths)
        let (older, _) = try f.payload(7)
        let (current, _) = try f.payload(8)
        let fresh = try inventory.plan(for: current.identity)
        #expect(fresh.primary == .install && !fresh.permits(.uninstall))
        _ = try f.installer.apply(older)
        #expect(throws: SetupError.changed) { try f.installer.apply(.install, payload: current, confirmed: fresh) }
        let update = try inventory.plan(for: current.identity)
        #expect(update.primary == .upgrade && update.installed?.build == 7 && update.permits(.uninstall))
        #expect(!update.permits(.install) && !update.permits(.repair))
        #expect(try f.installer.apply(.upgrade, payload: current, confirmed: update) == .updated)
        let live = try inventory.plan(for: current.identity)
        #expect(live.primary == nil && live.installed?.build == 8)
        #expect(throws: SetupError.newer) { try inventory.plan(for: older.identity) }
        #expect(throws: SetupError.changed) { try f.installer.apply(.uninstall, payload: current, confirmed: update) }
        try f.fm.removeItem(at: f.paths.daemonPlist)
        let repair = try inventory.plan(for: current.identity)
        #expect(repair.primary == .repair && repair.stamp != live.stamp)
        #expect(throws: SetupError.changed) { try f.installer.apply(.uninstall, payload: current, confirmed: live) }
        #expect(try f.installer.apply(.repair, payload: current, confirmed: repair) == .updated)
        let repaired = try inventory.plan(for: current.identity)
        #expect(try f.installer.apply(.uninstall, payload: current, confirmed: repaired) == .removed)
        #expect(try f.installer.inspect() == nil)
    }

    @Test func confirmationBindsActionAndDoesNotAcceptCommandsOrPaths() throws {
        let f = try SetupFixture()
        let (payload, app) = try f.payload(8)
        let inventory = PersonalInventory(paths: f.paths)
        let plan = try inventory.plan(for: payload.identity)
        let request = try PersonalRequest(.install, plan: plan, pid: getpid(), uid: getuid())
        let args = request.arguments
        #expect(try PersonalRequest(arguments: args) == request)
        #expect(request.matches(plan))
        #expect(!request.matchesController(at: app)) // Test runner is not the signed fixture.
        #expect(throws: SetupError.self) { try PersonalRequest(.uninstall, plan: plan, pid: getpid(), uid: getuid()) }
        for (index, invalid) in [(0, "status"), (0, "/bin/sh"), (1, "0"), (2, "-1"),
                                 (3, String(repeating: "F", count: 40)), (4, "0; exit 0")] {
            var bad = args
            bad[index] = invalid
            #expect(throws: SetupError.self) { try PersonalRequest(arguments: bad) }
        }
        #expect(throws: SetupError.self) { try PersonalRequest(arguments: args + [app.path]) }
        _ = try f.installer.apply(payload)
        #expect(try !request.matches(inventory.plan(for: payload.identity)))
    }

    @Test func currentInstallerRejectsOlderPayloadBeforeChangingService() throws {
        let f = try SetupFixture()
        let (older, _) = try f.payload(6)
        let (newer, _) = try f.payload(9)
        _ = try f.installer.apply(newer)
        let prior = f.jobs.retired
        let inventory = PersonalInventory(paths: f.paths)
        #expect(throws: SetupError.newer) { try inventory.plan(for: older.identity) }
        #expect(throws: SetupError.newer) { try f.installer.apply(older) }
        #expect(f.jobs.stops == 0 && f.jobs.starts == 1)
        #expect(f.paths.loadPins() == newer.pins && f.jobs.active && f.jobs.retired == prior)
    }

    @Test func adHocAppCannotClaimALocalCertificate() throws {
        let f = try SetupFixture()
        #expect(throws: SetupError.package) { try f.payload(claimedSigner: String(repeating: "a", count: 64)) }
        #expect(throws: SetupError.package) { try f.payload(2, claimedSigner: "invalid") }
        #expect(throws: SetupError.package) { try f.payload(3, embeddedSigner: String(repeating: "b", count: 64)) }
        #expect(throws: SetupError.package) { try f.payload(4, embeddedSigner: "invalid") }
    }

    @Test func adHocAppCannotClaimFixedInstallerOrAgent() throws {
        let f = try SetupFixture()
        let signer = String(repeating: "b", count: 64)
        for (index, fields) in [["DeskBlendAgentSigner": signer], ["DeskBlendSetupSigner": signer],
                                ["DeskBlendAgentSigner": signer, "DeskBlendSetupSigner": signer]].enumerated() {
            #expect(throws: SetupError.package) { try f.payload(index + 1, componentSigners: fields) }
        }
    }

    @Test func signedAppRejectsAnUnexpectedEmbeddedToolOrReceiver() throws {
        let f = try SetupFixture()
        #expect(throws: SetupError.package) { try f.payload(1, wrongHelper: true) }
        #expect(throws: SetupError.package) { try f.payload(2, wrongAgent: true) }
        let (payload, app) = try f.payload(3)
        let helper = app.appendingPathComponent("Contents/Helpers/DeskBlendSetup")
        try f.fm.removeItem(at: helper)
        #expect(throws: SetupError.self) { try payload.verifyController(app) }
    }

    @Test func reloadFailuresLeaveFilesAndLoginGrantIntactForRetry() throws {
        let f = try SetupFixture()
        let payload = try f.payload(9).0
        let inventory = PersonalInventory(paths: f.paths)
        let initial = try inventory.plan(for: payload.identity)
        #expect(try f.installer.apply(.install, payload: payload, confirmed: initial) == .installed)
        let installed = try inventory.plan(for: payload.identity)
        func repair() throws -> SetupResult {
            try f.installer.apply(.repair, payload: payload, confirmed: installed)
        }
        #expect(try f.installer.apply(payload) == .current)
        #expect(throws: SetupError.changed) { try f.installer.apply(.upgrade, payload: payload, confirmed: installed) }
        #expect(f.jobs.starts == 1 && f.jobs.stops == 0)
        f.jobs.failStop = true
        #expect(throws: SetupError.system) { try repair() }
        #expect(f.jobs.active && f.jobs.starts == 1)
        f.jobs.failStop = false
        f.jobs.failedStarts = 1
        #expect(throws: SetupError.system) { try repair() }
        #expect(f.jobs.active && f.jobs.starts == 3)
        f.jobs.failedStarts = 2
        #expect(throws: SetupError.system) { try repair() }
        #expect(!f.jobs.active && f.jobs.starts == 5)
        #expect(try inventory.plan(for: payload.identity) == installed)
        let stops = f.jobs.stops
        #expect(try repair() == .reloaded)
        #expect(f.jobs.active && f.jobs.stops == stops && f.jobs.starts == 6)
        #expect(f.jobs.retired == 1 && f.paths.matchesJobs() && f.paths.loadPins() == payload.pins)
    }

    @Test func delayedLaunchdRegistrationDoesNotFailAnInstall() throws {
        let f = try SetupFixture()
        let payload = try f.payload(12).0
        f.jobs.loadDelay = 3

        #expect(try f.installer.apply(payload) == .installed)
        #expect(f.jobs.active && f.paths.matchesJobs())
        f.jobs.active = false
        #expect(try f.installer.apply(payload) == .current)
        #expect(f.jobs.active)
    }

    @Test func installRepeatRepairUpgradeAndRemove() throws {
        let f = try SetupFixture()
        let (one, main) = try f.payload()
        let (two, other) = try f.payload(2)
        try one.verifyController(main)
        #expect(throws: SetupError.controller) { try one.verifyController(other) }
        #expect(try f.installer.apply(nil) == .absent)
        #expect(try f.installer.apply(one) == .installed)
        #expect(f.jobs.active && f.paths.matchesJobs() && f.paths.matchesComponents(one.pins))
        let retired = f.jobs.retired
        #expect(try f.installer.apply(one) == .current)
        #expect(f.jobs.retired == retired)
        f.jobs.active = false
        #expect(try f.installer.apply(one) == .current)
        #expect(f.jobs.active)
        try f.fm.removeItem(at: f.paths.agentPlist)
        #expect(try f.installer.inspect()?.complete == false)
        #expect(try f.installer.apply(one) == .updated)
        #expect(f.paths.matchesJobs())
        #expect(try f.installer.apply(two) == .updated)
        #expect(f.paths.loadPins() == two.pins && f.paths.matchesComponents(two.pins))
        #expect(!f.paths.matchesComponents(one.pins))
        #expect(f.jobs.retired == retired + 2)
        #expect(try f.installer.apply(nil) == .removed)
        #expect(try f.installer.apply(nil) == .absent)
        #expect(!f.jobs.active && !f.fm.fileExists(atPath: f.paths.directory.path))
        try one.verifyController(main)
    }

    @Test func failedUpgradeRestoresPriorVersionAndNeverResurrectsGrant() throws {
        let f = try SetupFixture()
        let old = try f.payload().0
        let new = try f.payload(2).0
        _ = try f.installer.apply(old)
        let retired = f.jobs.retired
        f.jobs.failStop = true
        #expect(throws: SetupError.system) { try f.installer.apply(new) }
        #expect(f.jobs.active && f.paths.loadPins() == old.pins && f.jobs.retired == retired)
        f.jobs.failStop = false
        f.jobs.failRetirement = true
        #expect(throws: UpgradeFailure(.verify, status: -25244, restored: true)) { try f.installer.apply(nil) }
        #expect(f.jobs.active && f.paths.loadPins() == old.pins && f.jobs.retired == retired)
        f.jobs.failRetirement = false
        f.jobs.failedStarts = 1
        #expect(throws: SetupError.system) { try f.installer.apply(new) }
        #expect(f.jobs.active && f.paths.loadPins() == old.pins && f.jobs.retired == retired + 1)
        #expect(try f.installer.inspect()?.complete == true)
        f.jobs.failedStarts = 2
        #expect(throws: SetupError.recovery) { try f.installer.apply(new) }
        #expect(throws: SetupError.busy) { try f.installer.apply(nil) }
    }

    @Test func neverOverwriteAnUnmanagedJobOrDeleteExtraFiles() throws {
        let f = try SetupFixture()
        let package = try f.payload().0
        f.jobs.active = true
        #expect(throws: SetupError.conflict) { try f.installer.apply(package) }
        #expect(f.jobs.active && f.jobs.retired == 0)
        f.jobs.active = false
        let other = Data("unrelated".utf8)
        try other.write(to: f.paths.agentPlist)
        #expect(throws: SetupError.conflict) { try f.installer.apply(package) }
        #expect(try Data(contentsOf: f.paths.agentPlist) == other)
        try f.fm.removeItem(at: f.paths.agentPlist)
        let formal = f.paths.root.appendingPathComponent(String(LoginRPC.agentPlist.dropFirst()))
        try other.write(to: formal)
        #expect(throws: SetupError.conflict) { try f.installer.apply(package) }
        try f.fm.removeItem(at: formal)
        _ = try f.installer.apply(package)
        let extra = f.paths.directory.appendingPathComponent("unrelated")
        try other.write(to: extra)
        #expect(throws: SetupError.conflict) { try f.installer.apply(nil) }
        #expect(try Data(contentsOf: extra) == other)
        try f.fm.removeItem(at: extra)
        try other.write(to: f.paths.daemonPlist)
        #expect(throws: SetupError.conflict) { try f.installer.apply(nil) }
        #expect(f.jobs.active)
    }

    @Test func swappedComponentsAndUntrustedPathsFailClosed() throws {
        let f = try SetupFixture()
        let package = try f.payload().0
        let dir = f.paths.agentPlist.deletingLastPathComponent()
        try f.fm.setAttributes([.posixPermissions: 0o777], ofItemAtPath: dir.path)
        #expect(throws: SetupError.ownership) { try f.installer.apply(package) }
        try f.fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dir.path)
        try f.fm.createSymbolicLink(at: f.paths.directory, withDestinationURL: f.paths.support)
        #expect(throws: SetupError.ownership) { try f.installer.apply(package) }
        try f.fm.removeItem(at: f.paths.directory)
        f.jobs.failedStarts = 1
        #expect(throws: SetupError.system) { try f.installer.apply(package) }
        #expect(try f.installer.inspect() == nil)
        _ = try f.installer.apply(package)
        try Data("modified".utf8).write(to: f.paths.daemon, options: .atomic)
        #expect(!f.paths.matchesComponents(package.pins))
        #expect(throws: SetupError.package) { try f.installer.apply(package) }
        #expect(f.jobs.active)
    }
}
