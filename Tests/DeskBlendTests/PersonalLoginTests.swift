import Foundation
import LoginKit
import Security
import Testing

@Suite struct PersonalLoginTests {
    private let pins = PersonalPins(controller: String(repeating: "a", count: 40),
                                    daemon: String(repeating: "b", count: 40),
                                    agent: String(repeating: "c", count: 40))

    @Test func legacyReceiptsRemainAdHocAndSignerCannotChangeTheXPCRule() throws {
        let bytes = try JSONEncoder().encode(pins)
        let legacy = try #require(JSONSerialization.jsonObject(with: bytes) as? [String: String])
        #expect(Set(legacy.keys) == ["controller", "daemon", "agent"])
        #expect(try JSONDecoder().decode(PersonalPins.self, from: bytes).daemonSigner == nil)
        for signer in ["", String(repeating: "g", count: 64), String(repeating: "0", count: 63), "\" or true"] {
            let invalid = PersonalPins(controller: pins.controller, daemon: pins.daemon, agent: pins.agent,
                                       daemonSigner: signer)
            #expect(!invalid.valid && LoginPolicy.personal(invalid).requirement(for: .daemon) == nil)
        }
        let signed = PersonalPins(controller: pins.controller, daemon: pins.daemon, agent: pins.agent,
                                  daemonSigner: String(repeating: "b", count: 64))
        #expect(signed.valid && signed != pins)
        #expect(LoginPolicy.personal(signed).requirement(for: .daemon) == LoginPolicy.personal(pins).requirement(for: .daemon))
    }

    @Test func agentCertificateMustMatchServiceAndSurviveReceiptRoundTrip() throws {
        let signer = String(repeating: "d", count: 64)
        func receipt(daemon: String?, agent: String) throws -> PersonalPins {
            var fields = ["controller": pins.controller, "daemon": pins.daemon, "agent": pins.agent,
                          "agentSigner": agent]
            fields["daemonSigner"] = daemon
            return try JSONDecoder().decode(PersonalPins.self, from: JSONEncoder().encode(fields))
        }
        let signed = try receipt(daemon: signer, agent: signer)
        #expect(signed.valid)
        let stored = try JSONDecoder().decode([String: String].self, from: JSONEncoder().encode(signed))
        #expect(stored["agentSigner"] == signer)
        #expect(LoginPolicy.personal(signed).requirement(for: .agent) == LoginPolicy.personal(pins).requirement(for: .agent))
        for invalid in [try receipt(daemon: nil, agent: signer), try receipt(daemon: signer, agent: ""),
                        try receipt(daemon: signer, agent: String(repeating: "e", count: 64))] {
            #expect(!invalid.valid)
            #expect(LoginPolicy.personal(invalid).requirement(for: .agent) == nil)
        }
    }

    @Test func exactRolePinsAreDistinctAndCannotChangeTheRule() throws {
        #expect(pins.valid)
        for role in LoginRole.allCases {
            let rule = try #require(LoginPolicy.personal(pins).requirement(for: role))
            #expect(rule.contains(role.identifier))
            #expect(rule.contains("cdhash H\"\(pins[role])\""))
            #expect(rule.contains("get-task-allow"))
            var parsed: SecRequirement?
            #expect(SecRequirementCreateWithString(rule as CFString, [], &parsed) == errSecSuccess)
        }
        for bad in ["", pins.agent, "0", String(repeating: "a", count: 41),
                    String(repeating: "Ｆ", count: 40), String(repeating: "G", count: 40), "\" or true"] {
            let invalid = PersonalPins(controller: bad, daemon: pins.daemon, agent: pins.agent)
            #expect(!invalid.valid)
            #expect(LoginPolicy.personal(invalid).requirement(for: .daemon) == nil)
        }
        #expect(LoginPolicy.developer("ABCD123456").serviceName == LoginRPC.name)
        #expect(LoginPolicy.personal(pins).serviceName != LoginRPC.name)
        #expect(LoginSigning.policy(for: .controller) == nil)
        #expect(LoginSigning.policy(for: .daemon) == nil)
        #expect(LoginSigning.policy(for: .agent) == nil)
    }

    @Test func personalJobsRequireFixedPathsAndLoginWindowOnly() throws {
        for role in [LoginRole.agent, .daemon] {
            let data = try PersonalPaths.job(role)
            let dict = try #require(PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
            #expect(dict["BundleProgram"] == nil)
            #expect(dict["ProgramArguments"] as? [String] == [PersonalPaths.system.executable(role).path])
            #expect(dict["KeepAlive"] == nil)
            if role == .agent {
                #expect(dict["LimitLoadToSessionType"] as? String == "LoginWindow")
                #expect(dict["MachServices"] == nil)
            } else {
                #expect(dict["MachServices"] as? [String: Bool] == [PersonalPaths.serviceName: true])
                #expect(dict["LimitLoadToSessionType"] == nil)
            }
        }
    }

    @Test func receiptRejectsWritableFilesLinksAndUntrustedAncestors() throws {
        let fm = FileManager.default
        let path = try #require(realpath(fm.temporaryDirectory.path, nil))
        defer { free(path) }
        let root = URL(fileURLWithPath: String(cString: path)).appendingPathComponent(UUID().uuidString)
        let paths = PersonalPaths(root: root, owner: getuid())
        try fm.createDirectory(at: paths.directory, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        let bytes = try JSONEncoder().encode(pins)
        try bytes.write(to: paths.receipt)
        #expect(paths.loadPins() == pins)
        #expect(PersonalPaths(root: root, owner: getuid() + 1).loadPins() == nil)
        try fm.setAttributes([.posixPermissions: 0o666], ofItemAtPath: paths.receipt.path)
        #expect(paths.loadPins() == nil)
        try fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: paths.receipt.path)
        try fm.setAttributes([.posixPermissions: 0o775], ofItemAtPath: paths.directory.path)
        #expect(paths.loadPins() == nil)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: paths.directory.path)
        let editACL = Process()
        editACL.executableURL = URL(fileURLWithPath: "/bin/chmod")
        editACL.arguments = ["+a", "everyone allow write", paths.receipt.path]
        try editACL.run()
        editACL.waitUntilExit()
        try #require(editACL.terminationStatus == 0)
        #expect(paths.loadPins() == nil)
        try fm.removeItem(at: paths.receipt)
        try bytes.write(to: paths.receipt)
        #expect(paths.loadPins() == pins)
        let second = root.appendingPathComponent("copy")
        try fm.linkItem(at: paths.receipt, to: second)
        #expect(paths.loadPins() == nil)
        try fm.removeItem(at: paths.receipt)
        try fm.createSymbolicLink(at: paths.receipt, withDestinationURL: second)
        #expect(paths.loadPins() == nil)
        try fm.removeItem(at: paths.receipt)
        try (bytes + Data(repeating: 32, count: 4096)).write(to: paths.receipt)
        #expect(paths.loadPins() == nil)
        try Data("{}".utf8).write(to: paths.receipt)
        #expect(paths.loadPins() == nil)
    }
}
