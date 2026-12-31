import Foundation
import LoginKit

package enum SetupError: String, Error, LocalizedError, Codable {
    case package = "组件签名、版本或内容校验失败，请重新获取完整的 DeskBlend 压缩包。"
    case controller = "请将 DeskBlend 放到「应用程序」并从该位置重新打开。"
    case newer = "本机已装有更新的服务，请使用对应版本的 DeskBlend 管理。"
    case changed = "应用或服务已变化。请刷新后重新确认。"
    case cancelled = "已取消，后台服务保持原状。"
    case authorization = "系统未能授权或校验安装工具。请检查本机账户、应用来源和设备管理策略，再刷新。"
    case interrupted = "未能确认操作结果。请先刷新，核对后台组件状态。"
    case ownership = "安装目录所有者或写权限不安全，或路径中包含链接。请让管理员检查。"
    case conflict = "发现其他安装方式部署的服务或无法识别的文件，已停止操作。请先检查安装位置。"
    case busy = "正在安装或上次操作意外中断。请按使用说明检查登录服务的事务目录。"
    case unauthorized = "需要当前已登录的本机管理员明确确认。"
    case system = "launchd 未能完成操作，请检查「登录项与扩展」、设备管理策略和已有服务。"
    case keychain = "未能清除登录授权。请先在原来的 DeskBlend 应用中撤销登录授权，再试一次。"
    case recovery = "自动恢复未完成，已保留事务目录。请勿继续安装，按说明核对状态和备份。"

    package var errorDescription: String? {
        // Retain the old Codable wire value for replies from previous builds.
        self == .keychain ? "未能确认登录授权清理结果。请在此版本刷新并重试。" : rawValue
    }
}

/// Only a closed set of stages and a numeric system status cross the privilege boundary.
package struct UpgradeFailure: Error, LocalizedError, Equatable, Codable, Sendable {
    package enum Stage: String, Codable, Sendable {
        case open = "打开系统钥匙串"
        case delete = "清除登录授权"
        case verify = "复核授权是否已清除"
        case owner = "核对原授权管理员"
        case grant = "核对原登录授权"
        case session = "核对桌面控制会话"
        case oldService = "连接原登录服务"
        case newService = "连接新登录服务"
        case oldKeychain = "原登录服务访问系统钥匙串"
        case newKeychain = "新登录服务读取系统钥匙串授权"
        // Kept as the wire-compatible stage name for older failure replies.
        case revoke = "由原服务撤销授权"
        case handoff = "核对升级会话"
        case replacement = "替换后台组件"
        case startup = "启动服务"
    }
    package let stage: Stage
    package let status: Int32?
    package var restored: Bool
    package init(_ stage: Stage, status: Int32? = nil, restored: Bool = false) {
        self.stage = stage
        self.status = status
        self.restored = restored
    }
    package var errorDescription: String? {
        let code = status.map { "（系统错误 \($0)）" } ?? ""
        let rollback = restored ? "原组件已恢复，登录授权需重新核对。" : ""
        let hint = switch stage {
        case .owner: "请使用原授权管理员账户操作。"
        case .grant: "请核对原配对设备、连接模式和登录授权，刷新后重试。"
        case .session: "请保持桌面解锁，使用同一控制会话重新确认。"
        case .handoff: "未能与安装工具完成身份核验或通信。请重新打开「应用程序」中的 DeskBlend 后重试。"
        case .oldService, .newService, .startup: "请检查「登录项与扩展」后刷新。"
        case .oldKeychain: "请保留现有组件，核对创建授权时的服务签名。请勿手动删除钥匙串记录。"
        case .newKeychain: "请检查服务签名是否改变。若需切换签名，可由原管理员卸载旧服务后重新安装并授权。"
        default: "请在当前版本刷新并重试。"
        }
        return "\(stage.rawValue)失败\(code)。\(rollback)\(hint)"
    }
}

/// Only the two already signed background components are embedded in the
/// installer. The final app's signature also covers the installer, so its
/// own CDHash can only be bound *after* signing the app.
package struct PersonalComponents: Codable, Sendable {
    let daemonPin: String
    let agentPin: String
    // Absent in legacy ad hoc ZIPs. A replaced outer signature must not be
    // able to choose a different controller certificate for this installer.
    let controllerSigner: String?
    let service: Data
    let agent: Data
    let metadata: Data
    let seal: Data

    package static func assemble(daemon: URL, agent: URL, controllerSigner: String? = nil) throws -> Self {
        if let controllerSigner {
            guard controllerSigner.utf8.count == 64,
                  controllerSigner.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else {
                throw SetupError.package
            }
        }
        guard let daemonPin = LoginSigning.personalPin(daemon, role: .daemon, controllerSigner: controllerSigner),
              let agentPin = LoginSigning.personalPin(agent, role: .agent, controllerSigner: controllerSigner) else {
            throw SetupError.package
        }
        let contents = agent.appendingPathComponent("Contents")
        return try Self(daemonPin: daemonPin, agentPin: agentPin, controllerSigner: controllerSigner,
                        service: Data(contentsOf: daemon),
                        agent: Data(contentsOf: contents.appendingPathComponent("MacOS/DeskBlendLogin")),
                        metadata: Data(contentsOf: contents.appendingPathComponent("Info.plist")),
                        seal: Data(contentsOf: contents.appendingPathComponent("_CodeSignature/CodeResources")))
    }

    package func bind(to app: URL) throws -> PersonalPayload {
        let identity = try PersonalIdentity.read(app)
        guard identity.controllerSigner == controllerSigner,
              identity.pins.daemon == daemonPin, identity.pins.agent == agentPin,
              let other = try PropertyListSerialization.propertyList(from: metadata, format: nil) as? [String: Any],
              other["CFBundleIdentifier"] as? String == LoginRole.agent.identifier,
              other["CFBundleExecutable"] as? String == "DeskBlendLogin",
              other["CFBundleVersion"] as? String == String(identity.build),
              other["CFBundleShortVersionString"] as? String == identity.version,
              other["LSMinimumSystemVersion"] as? String == identity.minimum else { throw SetupError.package }
        return PersonalPayload(identity: identity, components: self)
    }
}

package struct PersonalPayload: Sendable {
    package let identity: PersonalIdentity
    fileprivate let components: PersonalComponents
    package var pins: PersonalPins { identity.pins }

    package func verifyController(_ app: URL) throws {
        guard try PersonalIdentity.read(app) == identity else { throw SetupError.controller }
    }

    static let directories = ["DeskBlendLogin.app", "DeskBlendLogin.app/Contents",
                              "DeskBlendLogin.app/Contents/MacOS", "DeskBlendLogin.app/Contents/_CodeSignature"]
    static let files = ["Identity.json", "DeskBlendService", "DeskBlendLogin.app/Contents/MacOS/DeskBlendLogin",
                        "DeskBlendLogin.app/Contents/Info.plist", "DeskBlendLogin.app/Contents/_CodeSignature/CodeResources"]

    func stage(at url: URL) throws {
        guard pins.valid else { throw SetupError.package }
        for folder in [""] + Self.directories {
            let path = url.appendingPathComponent(folder).path
            guard mkdir(path, 0o755) == 0, chmod(path, 0o755) == 0 else { throw SetupError.ownership }
        }
        let data = try [JSONEncoder().encode(pins), components.service, components.agent,
                        components.metadata, components.seal]
        for (file, bytes) in zip(Self.files, data) {
            let binary = file == Self.files[1] || file == Self.files[2]
            try Self.write(bytes, to: url.appendingPathComponent(file), mode: binary ? 0o755 : 0o644)
        }
        let daemonURL = url.appendingPathComponent("DeskBlendService")
        let agentURL = url.appendingPathComponent("DeskBlendLogin.app")
        guard LoginSigning.personalPin(daemonURL, role: .daemon, controllerSigner: pins.daemonSigner) == pins.daemon,
              LoginSigning.personalPin(agentURL, role: .agent, controllerSigner: pins.agentSigner) == pins.agent else {
            throw SetupError.package
        }
    }

    static func write(_ bytes: Data, to url: URL, mode: mode_t) throws {
        guard !bytes.isEmpty, bytes.count <= 16 << 20 else { throw SetupError.package }
        try bytes.write(to: url, options: .withoutOverwriting)
        guard chmod(url.path, mode) == 0 else { throw SetupError.ownership }
    }
}
