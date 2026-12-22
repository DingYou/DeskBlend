import Foundation
import LoginKit
import PersonalSetupKit

// Built separately with each archived installer library. No launchctl, system
// keychain or administrator code is linked into the transaction backend.
private final class OfflineJobs: SetupSystem {
    var active = false
    var changes = 0
    func loaded() -> Bool { active }
    func start() { active = true; changes += 1 }
    func stop() { active = false; changes += 1 }
    func retire() { changes += 1 }
}

@main private enum PersonalHistory {
    enum Failure: Error { case fixture, unexpectedResult }

    static func main() throws {
        let args = CommandLine.arguments
        guard getuid() != 0, args.count == 5 || (args.count == 6 && args[5] == "verify"),
              let build = Int(args[4]), build > 0 else { throw Failure.fixture }
        let root = URL(fileURLWithPath: args[1]).resolvingSymlinksInPath()
        guard root.lastPathComponent == "isolated", root.deletingLastPathComponent()
            .deletingLastPathComponent().lastPathComponent.hasPrefix("personal-history.") else { throw Failure.fixture }
        let paths = PersonalPaths(root: root, owner: getuid())
        let input = try String(contentsOfFile: args[2], encoding: .utf8).components(separatedBy: "\n")
        guard input.count == 5, let offset = Int(input[2]), let count = Int(input[3].dropFirst(2), radix: 16)
        else { throw Failure.fixture }
        let app = URL(fileURLWithPath: input[0])
        let tool = try Data(contentsOf: URL(fileURLWithPath: input[1]))
        guard count > 0, offset >= 0, offset <= tool.count - count else { throw Failure.fixture }
        let data = tool.subdata(in: offset..<(offset + count))
        let jobs = OfflineJobs()
        let installer = PersonalInstaller(paths: paths, system: jobs)
        #if LEGACY
        let payload = try PropertyListDecoder().decode(PersonalPayload.self, from: data)
        try payload.verifyController(app)
        #else
        let payload = try PropertyListDecoder().decode(PersonalComponents.self, from: data).bind(to: app)
        #endif
        #if CURRENT
        if args.count == 6 {
            guard let live = try installer.inspect(), live.complete, live.build == build,
                  live.pins == payload.pins, jobs.changes == 0 else { throw Failure.unexpectedResult }
            print("\(root.deletingLastPathComponent().lastPathComponent) · DeskBlend installation unchanged")
            return
        }
        for dir in [paths.support, paths.daemonPlist.deletingLastPathComponent(), paths.agentPlist.deletingLastPathComponent()] {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o755])
        }
        guard try installer.apply(payload) == .installed, try installer.inspect()?.build == build else {
            throw Failure.fixture
        }
        #else
        let fixtures = URL(fileURLWithPath: args[3])
        for (name, role) in [("Login", LoginRole.agent), ("Service", .daemon)] {
            let saved = try Data(contentsOf: fixtures.appendingPathComponent(name + ".plist"))
            guard try PersonalPaths.job(role) == saved else { throw Failure.fixture }
        }
        // This is a different product. Its installer must see an empty namespace
        // and leave the existing DeskBlend receipt, components and jobs intact.
        guard try installer.inspect() == nil, try installer.apply(payload) == .installed,
              try installer.inspect()?.pins == payload.pins else { throw Failure.unexpectedResult }
        #endif
    }
}
