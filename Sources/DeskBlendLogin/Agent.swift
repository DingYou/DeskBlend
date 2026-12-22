import AppKit
import LoginKit

@main private enum Agent {
    @MainActor static func main() {
        guard LoginSigning.policy(for: .agent) != nil else { exit(EX_NOPERM) }
        if CommandLine.arguments.dropFirst().first == "--permissions" {
            guard getuid() != 0, ConsoleState.current() == .desktop else { exit(EX_NOPERM) }
            let app = NSApplication.shared
            app.setActivationPolicy(.accessory)
            _ = ControlAccess.check(prompt: true)
            _ = CGRequestPostEventAccess()
            let approved = ControlAccess.check(prompt: false)
            let posted = CGPreflightPostEventAccess()
            let alert = NSAlert()
            alert.messageText = approved && posted ? "当前用户会话已允许投递" : "请检查登录接收端权限"
            let hint = ControlAccess.current.detail.replacingOccurrences(of: "DeskBlend", with: "DeskBlend 登录接收端")
            alert.informativeText = [
                "事件投递　\(posted ? "已允许" : "未生效")",
                "\(ControlAccess.current.rawValue)　\(approved ? "已允许" : "未生效")",
                approved && posted ? "" : "请确认授权对象是「DeskBlend 登录接收端」。\(hint)完成后关闭此窗口，再点「检查权限」。",
                "这里只检查当前桌面。注销后的权限和系统登录窗口能否接收按键需单独验证。"
            ].filter { !$0.isEmpty }.joined(separator: "\n\n")
            alert.runModal()
            return
        }
        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)
        guard getuid() == 0, geteuid() == 0, let service = LoginServiceClient(role: .agent) else { exit(EX_NOPERM) }
        let session = AgentSession(service)
        Task {
            await session.run()
            app.terminate(nil)
        }
        withExtendedLifetime(session) { app.run() }
    }
}
