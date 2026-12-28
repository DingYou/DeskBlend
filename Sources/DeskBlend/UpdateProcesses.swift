import AppKit
import Security

/// Only operates on the installed copy. The updater, the running app, and
/// microphone helpers can all have the same identifier and executable name.
@MainActor final class UpdateProcesses {
    private let target: URL
    private var launchPending = false

    init(target: URL) {
        self.target = target.resolvingSymlinksInPath()
    }

    private func atTarget(_ app: NSRunningApplication) -> Bool {
        app.processIdentifier != getpid() && app.bundleURL?.path == target.path &&
            app.executableURL?.path == executable.path
    }

    private var executable: URL { target.appendingPathComponent("Contents/MacOS/DeskBlend") }

    private func matches(_ app: NSRunningApplication, _ build: UpdateBuild) -> Bool {
        let attributes = [kSecGuestAttributePid as String: NSNumber(value: app.processIdentifier)]
        var guest: SecCode?
        var requirement: SecRequirement?
        let rule = "cdhash H\"\(build.code)\""
        guard !app.isTerminated, atTarget(app),
              SecCodeCopyGuestWithAttributes(nil, attributes as CFDictionary, [], &guest) == errSecSuccess,
              let guest, SecRequirementCreateWithString(rule as CFString, [], &requirement) == errSecSuccess,
              let requirement else { return false }
        return SecCodeCheckValidity(guest, [], requirement) == errSecSuccess
    }

    // A microphone subprocess isn't registered with Launch Services. Wait for the
    // app to stop its children instead of signalling anything by name.
    func idle() -> Bool {
        var pid: pid_t = 0
        return !launchPending && proc_listpidspath(UInt32(PROC_ALL_PIDS), 0, executable.path,
            UInt32(PROC_LISTPIDSPATH_EXCLUDE_EVTONLY), &pid, Int32(MemoryLayout.size(ofValue: pid))) == 0
    }

    func quit(_ old: UpdateBuild, progress: (String) -> Void) async throws {
        let instances = NSWorkspace.shared.runningApplications.filter { atTarget($0) && !$0.isTerminated }
        guard instances.count <= 1 else { throw UpdateIssue.running }
        if let app = instances.first {
            let request = UpdateRequest(directory: LocalUpdate.workDirectory(for: target), pid: app.processIdentifier)
            let deadline = ContinuousClock.now + .seconds(300)
            while !app.isTerminated {
                guard matches(app, old), app.isFinishedLaunching else { throw UpdateIssue.running }
                try Data().write(to: request.request, options: .withoutOverwriting)
                guard app.terminate() else { throw UpdateIssue.running }
                let replyDeadline = ContinuousClock.now + .seconds(20)
                while !app.isTerminated {
                    if FileManager.default.fileExists(atPath: request.blocked.path) { throw UpdateIssue.blocked }
                    if unlink(request.waiting.path) == 0 {
                        guard .now < deadline else { throw UpdateIssue.transfer }
                        progress("正在等待文件或剪贴板传输完成…")
                        try await Task.sleep(for: .seconds(1))
                        break
                    }
                    guard .now < replyDeadline else { throw UpdateIssue.running }
                    try await Task.sleep(for: .milliseconds(100))
                }
            }
        }
        let deadline = ContinuousClock.now + .seconds(5)
        while !idle() {
            guard .now < deadline else { throw UpdateIssue.running }
            try await Task.sleep(for: .milliseconds(100))
        }
    }

    func open(_ build: UpdateBuild) async throws {
        let config = NSWorkspace.OpenConfiguration()
        config.createsNewApplicationInstance = true
        config.allowsRunningApplicationSubstitution = false
        let deadline = ContinuousClock.now + .seconds(25)
        var instance: NSRunningApplication?
        launchPending = true
        Task { @MainActor in
            instance = try? await NSWorkspace.shared.openApplication(at: target, configuration: config)
            launchPending = false
        }
        while launchPending || instance?.isFinishedLaunching == false {
            guard .now < deadline, instance?.isTerminated != true else { throw UpdateIssue.running }
            try await Task.sleep(for: .milliseconds(100))
        }
        guard let instance, matches(instance, build) else { throw UpdateIssue.running }
        try await Task.sleep(for: .milliseconds(750))
        guard matches(instance, build) else { throw UpdateIssue.running }
    }
}
