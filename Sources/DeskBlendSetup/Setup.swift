import Foundation
import LoginKit
import MachO
import PersonalSetupKit
import ServiceManagement

/// Runs the installer in a temporary directory, with no access to real jobs
/// or keychain records. There is no command-line override of a privileged path.
private final class OfflineJobs: SetupSystem {
    private var active = false
    func loaded() -> Bool { active }
    func start() { active = true }
    func stop() { active = false }
    func verifyRetired() {}
}

@main private enum Setup {
    private static func components() throws -> PersonalComponents {
        let header = #dsohandle.assumingMemoryBound(to: mach_header_64.self)
        var count: UInt = 0
        guard let bytes = getsectiondata(header, "__TEXT", "__dblogin", &count), count > 0, count <= 32 << 20 else {
            throw SetupError.package
        }
        return try PropertyListDecoder().decode(PersonalComponents.self, from: Data(bytes: bytes, count: Int(count)))
    }

    private static func prepare(_ arguments: [String]) throws {
        guard getuid() != 0, arguments.count == 4 || arguments.count == 5 else { throw SetupError.unauthorized }
        let files = arguments.dropFirst().prefix(3).map { URL(fileURLWithPath: $0) }
        let content = try PersonalComponents.assemble(daemon: files[0], agent: files[1],
                                                      controllerSigner: arguments.count == 5 ? arguments[4] : nil)
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        try encoder.encode(content).write(to: files[2], options: .withoutOverwriting)
    }

    @MainActor private static func verify(_ content: PersonalPayload, parent: URL?) throws {
        let fm = FileManager.default
        guard getuid() != 0, let location = realpath(fm.temporaryDirectory.path, nil) else { throw SetupError.unauthorized }
        defer { free(location) }
        let root = URL(fileURLWithPath: String(cString: location)).appendingPathComponent(UUID().uuidString)
        guard mkdir(root.path, 0o700) == 0 else { throw SetupError.ownership }
        defer { try? fm.removeItem(at: root) }
        let paths = PersonalPaths(root: root, owner: getuid())
        for directory in [paths.support, paths.agentPlist.deletingLastPathComponent(), paths.daemonPlist.deletingLastPathComponent()] {
            try fm.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o755])
        }
        let installer = PersonalInstaller(paths: paths, system: OfflineJobs())
        let plan = try PersonalInventory(paths: paths).plan(for: content.identity)
        let request = try PersonalRequest(.install, plan: plan, pid: parent == nil ? getpid() : getppid(), uid: getuid())
        if let parent {
            // Only this offline check accepts a movable app. proc_pidpath keeps
            // the physical /private/tmp prefix that standardizedFileURL drops.
            guard let path = realpath(parent.path, nil) else { throw SetupError.unauthorized }
            defer { free(path) }
            let physical = URL(fileURLWithFileSystemRepresentation: path, isDirectory: true, relativeTo: nil)
            guard request.matchesController(at: physical) else { throw SetupError.unauthorized }
        }
        _ = try Administrator.script(request, identity: content.identity) // Compile only, never execute.
        guard try installer.apply(.install, payload: content, confirmed: plan) == .installed,
              paths.matchesJobs(), try installer.apply(content) == .current else { throw SetupError.package }
        let installed = try PersonalInventory(paths: paths).plan(for: content.identity)
        guard installed.installed?.pins == content.pins,
              try installer.apply(.repair, payload: content, confirmed: installed) == .reloaded,
              try installer.apply(.uninstall, payload: content, confirmed: installed) == .removed,
              try installer.inspect() == nil else { throw SetupError.package }
        print("已通过离线预检。三项代码身份、安装、重复安装、模拟重载及卸载均通过，未更改系统。")
    }

    private static func status() throws {
        let jobs = SystemJobs()
        let paths = PersonalPaths.system
        let installer = PersonalInstaller(paths: paths, system: jobs)
        guard let state = try installer.inspect() else {
            guard try !jobs.loaded() else { throw SetupError.conflict }
            print(SetupResult.absent.rawValue)
            return
        }
        let main = (try? PersonalIdentity.read(paths.controller).pins.controller) == state.pins.controller
        print("主应用与服务版本\(main ? "一致" : "不匹配，请在 DeskBlend 的「注销后登录」中检查服务")")
        print("后台组件签名通过，清单\(state.complete ? "完整" : "缺失，请重新安装")")
        print(try jobs.loaded() ? "系统守护进程已注册，按需启动。" : "系统守护进程尚未加载。")
        for (name, url) in [("守护进程", paths.daemonPlist), ("接收端", paths.agentPlist)] {
            let status = SMAppService.statusForLegacyPlist(at: url)
            if status == .requiresApproval { print("\(name)需要在「登录项与扩展」中批准。") }
        }
        print("在「登录与唤醒 → 注销后登录」检查实际连接和接收权限。")
    }

    @MainActor private static func run() throws {
        let args = Array(CommandLine.arguments.dropFirst())
        if args.first == "prepare" { try prepare(args); return }
        if args.first == "request" || args.first == "apply" {
            let request = try PersonalRequest(arguments: Array(args.dropFirst()))
            let elevated = args.first == "apply"
            guard elevated == (getuid() == 0), getuid() == geteuid() else { throw SetupError.unauthorized }
            let reply: PersonalReply
            do {
                let payload = try components().bind(to: PersonalPaths.system.controller)
                reply = try elevated ? Administrator.apply(request, payload: payload) : Administrator.prompt(request, payload: payload)
            } catch let failure as UpgradeFailure {
                reply = .diagnostic(failure)
            } catch {
                reply = .failure(error as? SetupError ?? .interrupted)
            }
            print(reply.encoded)
            return
        }
        guard getuid() != 0, geteuid() != 0 else { throw SetupError.unauthorized }
        switch args {
        case ["verify"], ["verify-parent"]:
            let tool = URL(fileURLWithPath: CommandLine.arguments[0]).standardizedFileURL
            let app = tool.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            guard tool.path == PersonalIdentity.helper(in: app).path else { throw SetupError.package }
            let payload = try components().bind(to: app)
            guard PersonalRequest.runningToolMatches(payload.identity) else { throw SetupError.package }
            try verify(payload, parent: args.first == "verify-parent" ? app : nil)
        case ["status"]:
            try status()
        default: throw SetupError.unauthorized
        }
    }

    @MainActor static func main() {
        do { try run() }
        catch {
            FileHandle.standardError.write(Data(("操作停止。" + error.localizedDescription + "\n").utf8))
            exit(EXIT_FAILURE)
        }
    }
}
