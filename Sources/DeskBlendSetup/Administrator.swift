import Foundation
import LoginKit
import PersonalSetupKit

/// Only the ordinary-user helper invokes AppleScript, on its own main
/// thread. The controller and the system daemon never run shell commands.
enum Administrator {
    /// App and helper are given the same code identity checks before and
    /// after the dialog. Re-read the disk state after the user has responded.
    static func validate(_ request: PersonalRequest, payload: PersonalPayload) throws -> PersonalPlan {
        let paths = PersonalPaths.system
        guard LoginCaller.resolve(uid: request.uid) == .manager(uid: request.uid),
              request.matchesController(at: paths.controller),
              PersonalRequest.runningToolMatches(payload.identity) else { throw SetupError.unauthorized }
        let plan = try PersonalInventory(paths: paths).plan(for: payload.identity)
        guard request.matches(plan) else { throw SetupError.changed }
        return plan
    }

    /// Use only the fixed installed path, an enum, canonical decimal numbers
    /// and verified lowercase digests. Keep the authorized copy private to
    /// root, and verify it before executing it to close the prompt-time race.
    @MainActor static func script(_ request: PersonalRequest, identity: PersonalIdentity) throws -> NSAppleScript {
        let source = PersonalIdentity.helper(in: PersonalPaths.system.controller).path
        let rule = "identifier \"\(LoginSigning.setupIdentifier)\" and cdhash H\"\(identity.tool)\""
        let command = """
        set -eu
        umask 077
        dir=$(/usr/bin/mktemp -d /private/var/root/.DeskBlendSetup.XXXXXXXX)
        tool="$dir/DeskBlendSetup"
        trap '/bin/rm -f "$tool"; /bin/rmdir "$dir"' EXIT
        /bin/cp -P '\(source)' "$tool"
        test -f "$tool"
        test ! -L "$tool"
        /usr/bin/codesign --verify --strict -R='\(rule)' "$tool"
        "$tool" apply \(request.arguments.joined(separator: " "))
        """
        let literal = command.replacingOccurrences(of: "\\", with: "\\\\")
                             .replacingOccurrences(of: "\"", with: "\\\"")
                             .replacingOccurrences(of: "\n", with: "\\n")
        guard let script = NSAppleScript(source: "do shell script \"\(literal)\" with administrator privileges"),
              script.compileAndReturnError(nil) else { throw SetupError.authorization }
        return script
    }

    @MainActor static func prompt(_ request: PersonalRequest, payload: PersonalPayload) throws -> PersonalReply {
        guard getuid() != 0, geteuid() == getuid(), request.uid == getuid(), request.pid == getppid(),
              ConsoleState.current() == .desktop else { throw SetupError.unauthorized }
        _ = try validate(request, payload: payload)
        let script = try script(request, identity: payload.identity)
        var error: NSDictionary?
        let reply = script.executeAndReturnError(&error)
        if let error {
            let number = error[NSAppleScript.errorNumber] as? NSNumber
            throw number?.intValue == -128 ? SetupError.cancelled : SetupError.authorization
        }
        guard let line = reply.stringValue else { throw SetupError.interrupted }
        return PersonalReply.decode(line)
    }

    static func apply(_ request: PersonalRequest, payload: PersonalPayload) throws -> PersonalReply {
        guard getuid() == 0, geteuid() == 0 else { throw SetupError.unauthorized }
        let plan = try validate(request, payload: payload)
        try payload.verifyController(PersonalPaths.system.controller)
        _ = umask(0o022)
        let jobs = SystemJobs()
        let migration: UpgradeTransaction?
        if request.action == .upgrade {
            migration = try UpgradeTransaction.authorized(request, verify: jobs.verifyStopped)
        } else if request.action == .uninstall, request.handoffID != nil {
            migration = try UpgradeTransaction.authorized(request) {
                try jobs.verifyStopped()
                try jobs.verifyRetired()
            }
        } else {
            migration = nil
        }
        let installer = PersonalInstaller(paths: .system, system: jobs, upgrade: migration)
        return try .success(installer.apply(request.action, payload: payload, confirmed: plan))
    }
}
