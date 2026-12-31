import AppKit
import LoginKit
import PersonalSetupKit

/// The app never runs as root. Its embedded tool presents the system dialog
/// in a separate process so the menu bar and network callbacks stay responsive.
enum PersonalAdministration {
    /// Exercise the same parent/child code checks on a movable copy, with
    /// a temporary install root and no administrator authentication.
    static func verifyEmbedded() throws {
        let app = Bundle.main.bundleURL
        _ = try PersonalIdentity.read(app)
        let process = Process()
        process.executableURL = PersonalIdentity.helper(in: app)
        process.arguments = ["verify-parent"]
        process.standardInput = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        guard process.terminationReason == .exit, process.terminationStatus == 0 else { throw SetupError.package }
    }

    static func plan() throws -> PersonalPlan {
        let paths = PersonalPaths.system
        guard Bundle.main.bundleURL.standardizedFileURL.path == paths.controller.path else { throw SetupError.controller }
        let identity = try PersonalIdentity.read(paths.controller)
        let plan = try PersonalInventory(paths: paths).plan(for: identity)
        let request = try PersonalRequest(plan.primary ?? .repair, plan: plan, pid: getpid(), uid: getuid())
        guard request.matchesController(at: paths.controller) else { throw SetupError.changed }
        return plan
    }

    @MainActor static func perform(_ action: PersonalAction, confirmed: PersonalPlan,
                                   upgrade: ServiceUpgrade? = nil) async throws -> SetupResult {
        guard NSApp.isActive, ConsoleState.current() == .desktop, getuid() == geteuid(),
              LoginCaller.resolve(uid: getuid()) == .manager(uid: getuid()) else { throw SetupError.unauthorized }
        let request = try PersonalRequest(action, plan: confirmed, pid: getpid(), uid: getuid())
        var listenerTask: Task<Void, Error>?
        if let id = request.handoffID {
            guard let transition = confirmed.transitionPins else { throw UpgradeFailure(.oldService) }
            if action == .upgrade, upgrade == nil { throw UpgradeFailure(.session) }
            let listener = try UpgradeListener(id: id)
            listenerTask = Task {
                try await listener.run(identity: confirmed.identity, upgrading: action == .upgrade) { step in
                    guard ConsoleState.current() == .desktop, !Task.isCancelled else { return .cancelled }
                    if step == .prepare {
                        if action == .upgrade {
                            return await upgrade?.handle(step, using: nil) ?? .cancelled
                        }
                        return .ready
                    }
                    let paths = PersonalPaths.system
                    let expected = step == .readBack ? confirmed.identity.pins : transition
                    guard paths.loadPins() == expected, paths.matchesJobs(), paths.matchesComponents(expected),
                          let client = LoginServiceClient(role: .controller) else { return .unavailable }
                    if action == .uninstall {
                        let result = await client.send(.revoke)
                        return result == .status(nil) ? .cleared : .failure(result)
                    }
                    guard let upgrade else { return .cancelled }
                    return await upgrade.handle(step) { await client.send($0) }
                }
            }
        }
        defer { listenerTask?.cancel() }
        return try await Task.detached(priority: .userInitiated) {
            guard try plan() == confirmed else { throw SetupError.changed }
            let process = Process()
            process.executableURL = PersonalIdentity.helper(in: PersonalPaths.system.controller)
            process.arguments = ["request"] + request.arguments
            let response = Pipe()
            process.standardInput = FileHandle.nullDevice
            process.standardOutput = response
            process.standardError = FileHandle.nullDevice
            try process.run()
            let bytes = response.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            guard process.terminationReason == .exit, process.terminationStatus == 0, bytes.count <= 2049,
                  let line = String(data: bytes, encoding: .utf8) else { throw SetupError.interrupted }
            return try PersonalReply.decode(line.trimmingCharacters(in: .newlines)).value()
        }.value
    }
}
