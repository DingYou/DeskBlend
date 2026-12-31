import LoginKit
import PersonalSetupKit
import ServiceManagement
import SwiftUI

private extension PersonalAction {
    var title: String {
        switch self {
        case .install: "安装服务"
        case .upgrade: "升级服务"
        case .repair: "修复服务"
        case .uninstall: "卸载服务"
        }
    }
}

struct LoginServicePanel: View {
    let model: AppModel
    private var login: LoginManagement { model.access.login }
    private var peer: String { model.links.trusted?.name ?? "已配对的 Mac" }
    @ViewState private var confirm: Intent?

    private enum Intent: Identifiable {
        case register(SetupControl), grant(SetupControl), revoke(SetupControl), remove(SetupControl)
        case manage(PersonalAction, PersonalPlan, SetupControl)
        var source: SetupControl {
            switch self {
            case .register(let value), .grant(let value), .revoke(let value), .remove(let value),
                 .manage(_, _, let value): value
            }
        }
        var id: String {
            switch self {
            case .register: "注册本机登录服务"
            case .grant: "允许注销后输入"
            case .revoke: "撤销登录授权"
            case .remove: "注销后台服务"
            case .manage(let action, _, _): action.title
            }
        }
    }
    var body: some View {
        Panel {
            LabeledRow(icon: "person.crop.circle", title: "在对端登录", detail: remoteStatus) {
                Button("打开控制窗口…") { model.showController() }
                    .buttonStyle(.borderedProminent).disabled(model.access.control.offer?.surface != .loginWindow || login.managing != nil)
            }
        }
        Panel {
            VStack(alignment: .leading, spacing: 15) {
                HStack {
                    Text("本机登录服务").font(.headline)
                    Spacer()
                    if login.busy { ProgressView().controlSize(.small) }
                    Badge(title: badgeText, tint: badgeColor)
                    Button("刷新") { Task { await login.refresh() } }
                }
                Divider()
                if login.personal {
                    personalRow
                } else if login.installation == .missing || login.installation == .damaged {
                    LabeledRow(icon: "shippingbox", title: login.installation == .missing ? "只控制对端无需安装" : "登录组件未通过检查",
                               detail: "如需在本机注销后接收输入，请核对应用位置和登录组件是否完整。", tint: .orange) { EmptyView() }
                } else {
                    LabeledRow(icon: "gearshape.2", title: "系统后台项目", detail: jobGuide) {
                        if login.installation == .pending || login.agentPending {
                            Button("前往批准") { SMAppService.openSystemSettingsLoginItems() }
                        } else if login.installation == .unavailable || login.installation == .denied {
                            Button("后台项目…") { SMAppService.openSystemSettingsLoginItems() }
                        } else if login.installation == .off {
                            Button("注册服务…") { confirm = model.desktopControl.map(Intent.register) }
                        } else if login.installation == .enabled {
                            Button("注销服务…") { confirm = model.desktopControl.map(Intent.remove) }
                        }
                    }.disabled(login.busy || !model.access.settingsAllowed())
                }
                if login.installation == .enabled {
                    LabeledRow(icon: "checkmark.shield", title: "登录接收端",
                               detail: "检查当前桌面的投递和控制权限。注销后系统会重新检查。") {
                        Button("检查权限…") { Task { await login.checkPermissions() } }
                            .disabled(login.agentPending)
                    }.disabled(login.busy || !login.canCheckPermissions)
                    LabeledRow(icon: "person.badge.key", title: login.enrolled ? "已授权 1 台 Mac" : "尚未授权设备",
                               detail: enrollmentStatus) {
                        if login.enrolled || login.retiring {
                            Button("撤销授权…") { confirm = model.desktopControl.map(Intent.revoke) }
                                .disabled(!model.access.settingsAllowed())
                        } else {
                            Button(login.canRenew ? "重新授权这台 Mac…" : "授权对端…") {
                                if let source = login.setupControl() { confirm = .grant(source) }
                            }.disabled(!model.links.supportsAccess || login.agentPending || !login.canCheckPermissions)
                        }
                    }.disabled(login.busy)
                    if !login.canCheckPermissions && login.managing == nil && !login.agentPending {
                        Text("请在已解锁的桌面上结束检测和受限输入，再确认授权。")
                            .font(.callout).foregroundStyle(.secondary)
                    }
                    if login.enrolled {
                        LabeledRow(icon: "stethoscope", title: "最近一次登录窗口自检",
                                   detail: checkDetail, tint: checkTint) {
                            EmptyView()
                        }
                    }
                }
                if let note = login.setupNotice {
                    Text(note).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                if let issue = login.issue {
                    Text(issue).font(.callout).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .task { await login.refresh() }
        .alert(item: $confirm) { intent in
            let button: Alert.Button
            if case .manage(.uninstall, _, _) = intent {
                button = .destructive(Text("卸载服务")) { Task { await perform(intent) } }
            } else {
                button = .default(Text("继续")) { Task { await perform(intent) } }
            }
            return Alert(title: Text(intent.id + "？"), message: Text(detail(intent)),
                         primaryButton: button, secondaryButton: .cancel(Text("取消")))
        }
        Panel {
            LabeledRow(icon: "lock.shield", title: "仅在 macOS 登录窗口可用",
                       detail: "注销后仅接受已授权设备的手动输入。登录成功即断开。开启 FileVault 的 Mac 在磁盘解锁前无法运行登录接收端。",
                       tint: Theme.teal) { EmptyView() }
        }
    }

    @ViewBuilder private var personalRow: some View {
        if login.installation == .damaged || login.installation == .misplaced {
            LabeledRow(icon: "exclamationmark.shield", title: "暂时无法管理服务",
                       detail: "请核对应用位置和组件完整性，修复后刷新。", tint: .orange) { EmptyView() }
        } else {
            LabeledRow(icon: login.setupAction == nil ? "gearshape.2" : "shippingbox",
                       title: componentTitle, detail: componentGuide, tint: Theme.teal) {
                HStack(spacing: 8) {
                    if login.canUninstall {
                        Button("卸载服务…", role: .destructive) { choose(.uninstall) }
                            .disabled(!login.canManage(.uninstall))
                    }
                    if let action = login.setupAction {
                        Button(action.title + "…") { choose(action) }
                            .buttonStyle(.borderedProminent).disabled(!login.canManage(action))
                    } else {
                        Button(login.installation == .pending || login.agentPending ? "前往批准" : "后台项目…") {
                            SMAppService.openSystemSettingsLoginItems()
                        }
                    }
                }
            }.disabled(login.busy)
            if !login.busy, login.setupAction != nil, let blocker = login.managementBlocker {
                Label(blocker, systemImage: "hand.raised").foregroundStyle(.orange).font(.callout)
            }
        }
    }

    private func choose(_ action: PersonalAction) {
        guard login.canManage(action), let plan = login.setupPlan, let source = login.setupControl() else { return }
        confirm = .manage(action, plan, source)
    }
    private var componentTitle: String {
        if login.installation == .missing { return "在本机注销后接收输入" }
        if let version = login.setupVersion { return "后台组件 \(version)" }
        return "系统后台组件"
    }
    private var componentGuide: String {
        if login.keepsSetupInput { return "保留当前键鼠控制，暂停文件、剪贴板和检测。请在 macOS 窗口确认，等待服务核对完成。" }
        if login.managing != nil { return "共享和检测已暂停。请在本机完成认证并等待核对结果，结束后将按原设置恢复共享。" }
        switch login.installation {
        case .missing: return "日常共享、锁屏和唤醒无需安装。安装后还需单独授权对端。"
        case .upgrade:
            let target = login.setupPlan?.identity.version ?? Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String
            return "可升级至 \(target ?? "当前版本")。新服务须读回相同的登录授权，否则会尝试恢复旧组件。"
        case .repair: return "组件与当前版本不一致。修复后需要重新授权对端。"
        case .unavailable: return "可尝试重新加载服务。若仍无响应，请检查系统后台项目。"
        case .keychain: return "服务已响应，但无法核对登录授权。重新加载不会更改钥匙串访问权限。"
        default: return jobGuide
        }
    }
    private var badgeText: String {
        if let action = login.managing { return "正在" + action.title }
        if login.busy { return "正在核对" }
        if login.installation == .enabled && login.agentPending { return "接收端待批准" }
        return login.installation.rawValue
    }
    private var badgeColor: Color {
        if login.busy || login.installation == .missing || login.installation == .off { return .secondary }
        return login.installation == .enabled && !login.agentPending ? Theme.teal : .orange
    }
    private var checkTint: Color {
        if login.diagnosisFailed { return .orange }
        guard let status = login.diagnosis, status != .starting else { return .secondary }
        return status.permitted ? Theme.teal : .orange
    }
    private var jobGuide: String {
        if login.installation == .pending { return "请核实并批准 DeskBlend 后台项目，然后刷新。" }
        if login.agentPending { return "登录接收端尚未获准在后台运行。批准前暂停对端授权。" }
        if login.personal { return "服务仅在本机使用。卸载会一并撤销登录授权。" }
        return "由本机管理员注册并在「登录项与扩展」中批准。"
    }
    private var checkDetail: String {
        if login.diagnosisFailed { return "本次未能读取自检结果。" }
        return switch login.diagnosis {
        case nil: "本次服务启动后尚无记录。请在注销后测试，重新登录再刷新。"
        case .starting: "接收端已启动，尚未报告权限和网络结果。"
        case .bothDenied: "登录窗口未允许事件投递和控制。请检查接收端权限及设备策略。"
        case .controlDenied: "登录窗口未允许控制。请检查接收端的「\(ControlAccess.current.rawValue)」权限。"
        case .postDenied: "登录窗口未允许事件投递，请检查接收端权限。"
        case .listening: "权限预检通过，等待对端连接。请核对网络模式和本地网络权限。"
        case .connected: "权限预检和对端连接通过。输入结果以登录窗口的实际响应为准。"
        case .networkFailed: "无法启动网络监听。请检查本地网络权限和连接，恢复后重试。"
        }
    }
    private var remoteStatus: String {
        if model.access.control.offer?.surface == .loginWindow { return "\(peer) 已准备好接收输入，请看对端屏幕。" }
        if model.access.loginConnected { return "已连接接收端，等待系统允许输入。若一直无响应，请检查接收端权限。" }
        if login.remotePin == nil { return "先在对端安装登录服务，连接后再授权本机。" }
        if !model.running { return "请先在设备连接页添加 Mac 或恢复连接。" }
        return model.links.online == nil ? "正在查找已授权的登录窗口…" : "已核对登录身份，等待对端注销。"
    }
    private var enrollmentStatus: String {
        if login.retiring { return "撤销尚未获系统确认，请重试。" }
        if login.canRenew { return "请先检查接收端权限，再确认是否继续允许 \(peer) 在注销后输入。" }
        guard let profile = login.profile else { return "仅限当前已连接且已配对的 Mac。" }
        let name = login.matching ? peer : String(profile.peer.prefix(10)).uppercased()
        return "\(name) · \(profile.mode.rawValue)。移除配对或更改连接模式时会申请撤销。"
    }
    private func detail(_ intent: Intent) -> String {
        let message = switch intent {
        case .manage(let action, let plan, _):
            switch action {
            case .install: "系统将验证管理员身份，为本机安装登录服务和接收端。安装后仍需单独授权设备。"
            case .upgrade: "将后台组件从 \(plan.installed?.version ?? "原版本") 升级至 \(plan.identity.version)。原服务会核对管理员、设备和连接模式。新服务确认原授权后才完成升级，失败时会尝试恢复旧组件。"
            case .repair where plan.primary != nil:
                "将重新安装已核对的组件，旧登录授权会撤销。普通配对和锁屏偏好保留。"
            case .repair where login.retiring:
                "将重新加载后台服务，连接恢复后继续之前的撤销授权请求。"
            case .repair:
                "将重新加载已验证的后台服务，保留现有登录授权。完成后会检查连接。"
            case .uninstall: "将停止并移除本机的登录服务和接收端，撤销登录授权。主应用、普通配对和锁屏偏好保留。"
            }
        case .register: "系统将请求管理员批准。注册后还需为已配对的 Mac 单独授权。"
        case .grant: "注销后允许 \(peer) 通过「\(model.mode.rawValue)」发送有限按键和点按。退出主应用不会撤销授权。请仅授权自己控制的 Mac。"
        case .revoke: "本机将删除登录服务的独立身份，普通配对和锁屏设置保留。"
        case .remove: "先撤销登录授权，再注销系统后台项目。已安装的组件仍保留在磁盘上。"
        }
        if case .manage(_, _, .remote) = intent {
            return message + "\n\n保留来自 \(peer) 的桌面键鼠，暂停文件、剪贴板和检测。请在这台 Mac 的系统窗口认证。若系统不接受输入，请取消，不要切换用户。"
        }
        if case .manage = intent {
            return message + "\n\n继续后会暂停共享和检测。完成或取消认证并核对结束后，将按原设置恢复与原配对设备的共享。请先粘贴保存收到的临时文件。"
        }
        return message
    }
    private func perform(_ intent: Intent) async {
        guard NSApp.isActive, model.confirmControl(intent.source) else { return }
        switch intent {
        case .manage(let action, let plan, let source):
            await login.manage(action, confirmed: plan, source: source)
        case .register: await login.register()
        case .grant(let source):
            await login.enable(source: source)
        case .revoke:
            guard model.access.settingsAllowed() else { return }
            await login.revoke()
        case .remove: await login.removeService()
        }
    }
}
