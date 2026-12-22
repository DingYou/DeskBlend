import Foundation

/// Only read-only, fixed system queries are run by the app. Interactive
/// authorization always stays in macOS Terminal, outside this process.
struct BootStatus: Equatable, Sendable {
    enum Volume: String { case on = "已开启", off = "已关闭", unknown = "无法确认" }
    let volume: Volume
    let supported: Bool
    let sshLoaded: Bool
    var canRestart: Bool { volume == .on && supported }

    static func parse(fileVault: String?, authRestart: String?, sshLoaded: Bool) -> Self {
        let state: Volume
        switch fileVault?.trimmingCharacters(in: .whitespacesAndNewlines) {
        case "FileVault is On.": state = .on
        case "FileVault is Off.": state = .off
        default: state = .unknown
        }
        return Self(volume: state, supported: authRestart?.trimmingCharacters(in: .whitespacesAndNewlines) == "true",
                    sshLoaded: sshLoaded)
    }
    private enum Query { case status, restartSupport, remoteLogin }
    private static func output(_ query: Query) -> String? {
        let process = Process()
        let pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: query == .remoteLogin ? "/bin/launchctl" : "/usr/bin/fdesetup")
        switch query {
        case .status: process.arguments = ["status"]
        case .restartSupport: process.arguments = ["supportsauthrestart"]
        case .remoteLogin: process.arguments = ["print", "system/com.openssh.sshd"]
        }
        process.environment = ["LC_ALL": "C", "LANG": "C", "PATH": "/usr/bin:/bin:/usr/sbin:/sbin"]
        process.standardInput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        if query == .remoteLogin { process.standardOutput = FileHandle.nullDevice }
        else { process.standardOutput = pipe }
        let done = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in done.signal() }
        do { try process.run() } catch { return nil }
        guard done.wait(timeout: .now() + 4) == .success else {
            if process.isRunning { process.terminate() }
            return nil
        }
        guard process.terminationReason == .exit && process.terminationStatus == 0 else { return nil }
        if query == .remoteLogin { return "loaded" }
        let bytes = pipe.fileHandleForReading.readDataToEndOfFile()
        return String(data: bytes, encoding: .utf8)
    }
    static func read() async -> Self {
        await Task.detached(priority: .utility) {
            parse(fileVault: output(.status), authRestart: output(.restartSupport),
                  sshLoaded: output(.remoteLogin) == "loaded")
        }.value
    }
}
