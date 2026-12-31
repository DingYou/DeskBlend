import CryptoKit
import Foundation
import LoginKit
import PersonalSetupKit
import Security
import Testing
@testable import DeskBlend

/// Read the real signed bytes, never execute an archived installer or access a system job.
private enum Archive {
    static let legacy = ["1.2.1", "1.2.2", "1.2.3", "1.2.4", "1.2.5", "1.2.6"]

    static func unpack(_ name: String, folder: String, scratch: URL) throws -> URL {
        let zip = URL(fileURLWithPath: folder).appendingPathComponent(name + ".zip")
        let checksum = try String(contentsOf: zip.appendingPathExtension("sha256"), encoding: .utf8)
        let digest = try SHA256.hash(data: Data(contentsOf: zip)).map { String(format: "%02x", $0) }.joined()
        try #require(checksum.split(whereSeparator: \.isWhitespace).first == Substring(digest))
        _ = try output("/usr/bin/ditto", ["-x", "-k", zip.path, scratch.path])
        return scratch.appendingPathComponent(name)
    }

    static func release(_ version: String, build: Int, folder: String, scratch: URL,
                        suffix: String = "") throws -> PersonalPayload {
        let name = "DeskBlend-\(version)-macOS-27.0"
        _ = try unpack("DeskBlend-\(version)\(suffix)-macOS-27.0", folder: folder, scratch: scratch)
        let directory = scratch.appendingPathComponent(name)
        let entries = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        try #require(Set(entries) == ["DeskBlend.app", "使用说明.md"])
        let app = directory.appendingPathComponent("DeskBlend.app")
        try #require(!FileManager.default.fileExists(atPath: app.appendingPathComponent("Contents/Library/LaunchDaemons").path))
        let payload = try readPayload(app)
        try #require(payload.identity.version == version && payload.identity.build == build)
        return payload
    }

    static func readPayload(_ app: URL) throws -> PersonalPayload {
        let tool = PersonalIdentity.helper(in: app)
        _ = try PersonalIdentity.read(app)
        let bytes = try section(in: tool)
        return try PropertyListDecoder().decode(PersonalComponents.self, from: bytes).bind(to: app)
    }

    private static func output(_ executable: String, _ arguments: [String]) throws -> String {
        let process = Process(), pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.standardOutput = pipe
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        try #require(process.terminationReason == .exit && process.terminationStatus == 0)
        return String(decoding: data, as: UTF8.self)
    }

    private static func section(in tool: URL) throws -> Data {
        let tokens = try output("/usr/bin/xcrun", ["otool", "-l", tool.path]).split(whereSeparator: \.isWhitespace)
        let start = try #require(tokens.firstIndex(of: "__dblogin"))
        let fields = Array(tokens[start...].prefix(9))
        try #require(fields.count == 9 && fields[2] == "__TEXT" && fields[5] == "size" && fields[7] == "offset")
        let length = try #require(Int(fields[6].dropFirst(2), radix: 16))
        let offset = try #require(Int(fields[8]))
        let data = try Data(contentsOf: tool)
        try #require(length > 0 && offset >= 0 && offset <= data.count - length)
        return data.subdata(in: offset..<(offset + length))
    }
}

@Suite(.serialized) struct PersonalArchiveTests {
    /// Supply a signed service under previous/ and an all-signed build under next/.
    /// Only read the apps. Service transitions use a temporary root and fake jobs.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["DESKBLEND_SIGNED_SERVICES"] != nil))
    @MainActor func signedServiceBuildsShareOneIdentityButHaveDifferentPins() async throws {
        let folder = URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment["DESKBLEND_SIGNED_SERVICES"]))
        let previous = folder.appendingPathComponent("previous/DeskBlend.app")
        let current = folder.appendingPathComponent("next/DeskBlend.app")
        let update = try LocalUpdate(source: current, target: previous).plan()
        #expect(update.new.build > update.old.build)
        let (fixture, next) = try await SetupFixture.prepared { f in
            let old = try Archive.readPayload(previous)
            let next = try Archive.readPayload(current)
            let signer = try #require(old.pins.daemonSigner)
            try #require(old.identity.controllerSigner == signer && next.identity.controllerSigner == signer)
            try #require(next.pins.daemonSigner == signer && old.pins.daemon != next.pins.daemon)
            try #require(next.pins.agentSigner == signer && old.pins.agent != next.pins.agent)
            let helper = PersonalIdentity.helper(in: current)
            #expect(LoginSigning.setupPin(helper, controllerSigner: signer) == next.identity.tool)
            #expect(LoginSigning.setupPin(helper) == nil)
            #expect(LoginSigning.personalPin(helper, role: .agent, controllerSigner: signer) == nil)
            try #require(try f.installer.apply(old) == .installed)
            let plan = try PersonalInventory(paths: f.paths).plan(for: next.identity)
            try #require(plan.transitionPins?.daemonSigner == signer)
            #expect(plan.transitionPins?.agentSigner == old.pins.agentSigner)
            let failure = UpgradeTransaction(exchange: { step in
                switch step {
                case .prepare: return .ready
                case .retire:
                    try #require(f.paths.loadPins() == plan.transitionPins && f.paths.matchesComponents(old.pins))
                    return .cleared
                case .readBack:
                    try #require(f.paths.loadPins() == next.pins && f.paths.matchesComponents(next.pins))
                    return .keychain
                }
            }, verify: {})
            let installer = PersonalInstaller(paths: f.paths, system: f.jobs, upgrade: failure)
            #expect(throws: UpgradeFailure(.newKeychain, restored: true)) {
                try installer.apply(.upgrade, payload: next, confirmed: plan)
            }
            try #require(f.jobs.active && f.paths.loadPins() == old.pins && f.paths.matchesComponents(old.pins))
            return next
        }
        func daemonCode() throws -> SecStaticCode {
            var file: SecStaticCode?
            try #require(SecStaticCodeCreateWithPath(fixture.paths.daemon as CFURL, [], &file) == errSecSuccess)
            return try #require(file)
        }
        var oldRule: SecRequirement?
        try #require(SecCodeCopyDesignatedRequirement(try daemonCode(), [], &oldRule) == errSecSuccess)
        let requirement = try #require(oldRule)
        try await ServiceUpgradeTests.verifyPairedUpgrade(fixture, next: next)
        #expect(try SecStaticCodeCheckValidity(daemonCode(), [], requirement) == errSecSuccess)
        #expect(LoginSigning.personalPin(fixture.paths.daemon, role: .daemon) == nil)
        #expect(LoginSigning.personalPin(fixture.paths.daemon, role: .daemon,
                                         controllerSigner: String(repeating: "0", count: 64)) == nil)
        #expect(LoginSigning.personalPin(fixture.paths.agent, role: .agent) == nil)
        #expect(LoginSigning.personalPin(fixture.paths.agent, role: .agent,
                                         controllerSigner: String(repeating: "0", count: 64)) == nil)
        #expect(LoginSigning.setupPin(fixture.paths.agent, controllerSigner: next.pins.agentSigner) == nil)
    }

    @Test(.serialized, .enabled(if: ProcessInfo.processInfo.environment["DESKBLEND_LOGIN_UPGRADE_ARCHIVES"] != nil),
          arguments: ["1.2.18", "1.3.6"])
    @MainActor func upgradesPairedServiceTo137(_ version: String) async throws {
        let folder = try #require(ProcessInfo.processInfo.environment["DESKBLEND_LOGIN_UPGRADE_ARCHIVES"])
        let (f, next) = try await SetupFixture.prepared { f in
            let old = try Archive.release(version, build: version == "1.2.18" ? 23 : 31,
                                          folder: folder, scratch: f.paths.root)
            let next = try Archive.release("1.3.7", build: 32, folder: folder, scratch: f.paths.root)
            try #require(old.identity.controllerSigner != nil && old.identity.controllerSigner == next.identity.controllerSigner)
            try #require(try f.installer.apply(old) == .installed)
            return next
        }
        try await ServiceUpgradeTests.verifyPairedUpgrade(f, next: next)
    }

    @Test(.serialized, .enabled(if: ProcessInfo.processInfo.environment["DESKBLEND_UPGRADE_ARCHIVES"] != nil),
          arguments: ["1.2.11", "1.2.12", "1.2.12-InputRecovery", "1.2.13", "1.2.14"])
    func upgradesWithVerifiedOriginalService(_ release: String) throws {
        let folder = try #require(ProcessInfo.processInfo.environment["DESKBLEND_UPGRADE_ARCHIVES"])
        let f = try SetupFixture()
        let version = String(release.prefix(6))
        let build = try #require(["1.2.11": 16, "1.2.12": 17, "1.2.13": 18, "1.2.14": 19][version])
        let old = try Archive.release(version, build: build, folder: folder, scratch: f.paths.root,
                                      suffix: String(release.dropFirst(6)))
        let next = try Archive.release("1.2.15", build: 20, folder: folder, scratch: f.paths.root)
        try #require(try f.installer.apply(old) == .installed)
        let inventory = PersonalInventory(paths: f.paths)
        let plan = try inventory.plan(for: next.identity)
        try #require(plan.primary == .upgrade && old.pins.controller != next.pins.controller)
        let original = LoginPolicy.personal(old.pins)
        let transition = LoginPolicy.personal(try #require(plan.transitionPins))
        let current = LoginPolicy.personal(next.pins)
        #expect(original.requirement(for: .controller) != current.requirement(for: .controller))
        #expect(transition.requirement(for: .controller) == current.requirement(for: .controller))
        for role: LoginRole in [.daemon, .agent] {
            #expect(transition.requirement(for: role) == original.requirement(for: role))
        }
        let store = ScratchLoginStore(), broker = LoginAuthority(store: store)
        let admin = LoginCaller.manager(uid: getuid())
        guard case .status(.some) = broker.handle(.grant(String(repeating: "d", count: 64), .auto), from: admin)
        else { Issue.record("Missing original grant"); return }
        let initial = store.value
        var failOnce = true
        let migration = UpgradeTransaction(exchange: { step in
            if step == .prepare { return .ready }
            if step == .readBack {
                try #require(f.paths.loadPins() == next.pins && f.paths.matchesComponents(next.pins))
                return broker.handle(.status, from: admin) == .status(initial?.profile) ? .cleared : .failed
            }
            try #require(f.paths.loadPins() == plan.transitionPins && f.paths.matchesComponents(old.pins))
            try #require(f.jobs.active && f.paths.matchesJobs())
            try #require(broker.handle(.status, from: admin) == .status(initial?.profile))
            if failOnce { f.jobs.failedStarts = 1; failOnce = false }
            return .cleared
        }, verify: {
            try #require(!f.jobs.active && store.value == initial)
        })
        let installer = PersonalInstaller(paths: f.paths, system: f.jobs, upgrade: migration)
        #expect(throws: UpgradeFailure(.startup, restored: true)) {
            try installer.apply(.upgrade, payload: next, confirmed: plan)
        }
        try #require(try inventory.plan(for: next.identity) == plan)
        #expect(f.jobs.active && store.value == initial && f.paths.matchesComponents(old.pins))
        #expect(try installer.apply(.upgrade, payload: next, confirmed: plan) == .updated)
        #expect(f.paths.loadPins() == next.pins && f.paths.matchesComponents(next.pins) && f.jobs.active)
        #expect(try inventory.plan(for: next.identity).primary == nil)
        #expect(throws: SetupError.newer) { try inventory.plan(for: old.identity) }
        #expect(throws: SetupError.changed) { try installer.apply(.upgrade, payload: next, confirmed: plan) }
    }

    @Test func legacyJobsAreIsolatedAndCannotReplaceCurrentJobs() async throws {
        let (f, payload) = try await SetupFixture.prepared { try $0.payload(9).0 }
        let previous = try [("Service", f.paths.daemonPlist), ("Login", f.paths.agentPlist)].map { name, current in
            let file = try #require(Bundle.module.url(forResource: name, withExtension: "plist",
                                                     subdirectory: "PersonalJobs-121-124"))
            let bytes = try Data(contentsOf: file)
            let label = "local.mycontinuo.MyContinuo.Personal.\(name).plist"
            let old = current.deletingLastPathComponent().appendingPathComponent(label)
            try bytes.write(to: old)
            return (old: old, bytes: bytes, current: current)
        }
        #expect(try f.installer.inspect() == nil)
        try #require(try f.installer.apply(payload) == .installed)
        #expect(f.paths.matchesJobs())
        try #require(try f.installer.apply(nil) == .removed)
        for job in previous { #expect(try Data(contentsOf: job.old) == job.bytes) }
        _ = try f.installer.apply(payload)
        for (_, foreign, url) in previous {
            let current = try Data(contentsOf: url)
            try foreign.write(to: url)
            #expect(!f.paths.matchesJobs())
            #expect(throws: SetupError.conflict) { try f.installer.inspect() }
            try current.write(to: url)
        }
        #expect(try f.installer.inspect()?.complete == true)
    }

    @Test(.serialized, .enabled(if: ProcessInfo.processInfo.environment["DESKBLEND_LEGACY_ARCHIVES"] != nil),
          arguments: Archive.legacy)
    func rejectsLegacyRelease(_ version: String) throws {
        let folder = try #require(ProcessInfo.processInfo.environment["DESKBLEND_LEGACY_ARCHIVES"])
        let f = try SetupFixture()
        let suffix = version == "1.2.6" ? "" : "-Personal"
        let directory = try Archive.unpack("MyContinuo-\(version)\(suffix)-macOS-27.0", folder: folder, scratch: f.paths.root)
        let app = directory.appendingPathComponent("MyContinuo.app")
        let tool = version == "1.2.1" || version == "1.2.2" ?
            directory.appendingPathComponent("Support/MyContinuoSetup") :
            app.appendingPathComponent("Contents/Helpers/MyContinuoSetup")
        try #require(f.fm.isExecutableFile(atPath: tool.path))
        #expect(LoginSigning.personalPin(app, role: .controller) == nil)
        #expect(LoginSigning.setupPin(tool) == nil)
        #expect(throws: SetupError.package) { try PersonalIdentity.read(app) }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["DESKBLEND_PERSONAL_ARCHIVES"] != nil))
    func upgradesWithinDeskBlendOnly() async throws {
        let folder = try #require(ProcessInfo.processInfo.environment["DESKBLEND_PERSONAL_ARCHIVES"])
        let (f, old) = try await SetupFixture.prepared { try $0.payload(11).0 }
        let current = try Archive.release("1.2.15", build: 20, folder: folder, scratch: f.paths.root)
        try #require(try f.installer.apply(old) == .installed)
        let inventory = PersonalInventory(paths: f.paths)
        let plan = try inventory.plan(for: current.identity)
        try #require(plan.primary == .upgrade && plan.installed?.pins == old.pins)
        f.jobs.failedStarts = 1
        #expect(throws: SetupError.system) { try f.installer.apply(.upgrade, payload: current, confirmed: plan) }
        #expect(try inventory.plan(for: current.identity) == plan)
        #expect(f.jobs.active && f.jobs.retired == 2)
        #expect(try f.installer.apply(.upgrade, payload: current, confirmed: plan) == .updated)
        let live = try inventory.plan(for: current.identity)
        try #require(live.primary == nil && live.installed?.build == 20 && live.installed?.pins == current.pins)
        #expect(throws: SetupError.newer) { try f.installer.apply(old) }
        #expect(throws: SetupError.changed) { try f.installer.apply(.uninstall, payload: current, confirmed: plan) }
        #expect(try f.installer.apply(.repair, payload: current, confirmed: live) == .reloaded)
        #expect(f.jobs.active && f.jobs.retired == 3)
        #expect(try f.installer.apply(.uninstall, payload: current, confirmed: live) == .removed)
        #expect(try f.installer.inspect() == nil)
        #expect(!f.jobs.active && f.jobs.retired == 4)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["DESKBLEND_PERSONAL_ARCHIVES"] != nil &&
                       ProcessInfo.processInfo.environment["DESKBLEND_PREVIOUS_ARCHIVES"] != nil))
    func upgradesPreviousSignedArchive() throws {
        let current = try #require(ProcessInfo.processInfo.environment["DESKBLEND_PERSONAL_ARCHIVES"])
        let previous = try #require(ProcessInfo.processInfo.environment["DESKBLEND_PREVIOUS_ARCHIVES"])
        let f = try SetupFixture()
        let old = try Archive.release("1.2.14", build: 19, folder: previous, scratch: f.paths.root)
        let next = try Archive.release("1.2.15", build: 20, folder: current, scratch: f.paths.root)
        try #require(try f.installer.apply(old) == .installed)
        let inventory = PersonalInventory(paths: f.paths)
        let plan = try inventory.plan(for: next.identity)
        try #require(plan.primary == .upgrade && plan.installed?.build == 19)
        try #require(try f.installer.apply(.upgrade, payload: next, confirmed: plan) == .updated)
        let live = try inventory.plan(for: next.identity)
        #expect(live.primary == nil && live.installed?.build == 20 && live.installed?.pins == next.pins)
        #expect(throws: SetupError.newer) { try f.installer.apply(old) }
        #expect(try f.installer.apply(.uninstall, payload: next, confirmed: live) == .removed)
    }
}
