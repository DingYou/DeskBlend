import SwiftUI

struct FileVaultPanel: View {
    let model: AppModel
    private var boot: BootSupport { model.boot }
    @ViewState private var confirmation: Intent?
    @ViewState private var account = ""

    private enum Intent: Identifiable {
        case restart(SetupControl)
        case connect(BootContact, String, SetupControl)
        var id: String {
            switch self {
            case .restart: "restart"
            case .connect: "ssh"
            }
        }
    }

    var body: some View {
        if !model.canUseTerminal {
            Label("请结束检测和受限输入，等传输完成后再使用终端。", systemImage: "hand.raised")
                .font(.callout).foregroundStyle(.orange)
        }
        Panel {
            VStack(alignment: .leading, spacing: 14) {
                HStack {
                    Text("本机 · FileVault").font(.headline)
                    Spacer()
                    if boot.busy { ProgressView().controlSize(.small) }
                    Badge(title: boot.status?.volume.rawValue ?? "正在检查",
                          tint: boot.status?.volume == .on ? Theme.teal : .secondary)
                    Button("刷新") { Task { await boot.refresh() } }.disabled(boot.busy)
                }
                LabeledRow(icon: "restart", title: "一次性授权重启", detail: restartStatus, tint: .orange) {
                    Button("在终端中授权…") {
                        if let source = model.desktopControl { confirmation = .restart(source) }
                    }
                        .disabled(boot.status?.canRestart != true || !model.canUseTerminal || boot.busy)
                }
                Divider()
                LabeledRow(icon: "terminal", title: "远程登录",
                           detail: "需在目标 Mac 的「系统设置 → 通用 → 共享」中事先允许指定账户。") {
                    Badge(title: boot.status?.sshLoaded == true ? "SSH 已载入" : "未确认",
                          tint: boot.status?.sshLoaded == true ? Theme.teal : .secondary)
                }
            }
        }
        Panel {
            VStack(alignment: .leading, spacing: 13) {
                Text("对端 · 重启后解锁磁盘").font(.headline)
                Text("仅适用于支持的 Apple 芯片 Mac。请在重启前通过局域网配对并记住地址。预启动环境需要可用网络，直接线缆和关机后冷启动不保证可用。")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                LabeledRow(icon: "network", title: model.links.trusted?.name ?? "请先配对",
                           detail: addressStatus) {
                    if boot.saved != nil { Button("移除") { boot.forgetAddress() } }
                    Button(boot.saved == nil ? "记住当前地址" : "更新地址") { boot.saveAddress() }
                        .disabled(boot.current == nil)
                }
                if let saved = boot.saved {
                    HStack {
                        TextField("对端账户短名称（可留空）", text: $account)
                            .textFieldStyle(.roundedBorder).frame(maxWidth: 260)
                        Spacer()
                        Button("打开 SSH 终端…") {
                            if let source = model.desktopControl { confirmation = .connect(saved, account, source) }
                        }
                            .buttonStyle(.borderedProminent)
                            .disabled(!valid(saved) || saved.url(account: account) == nil)
                    }
                }
            }.disabled(!model.canUseTerminal || boot.busy)
        }
        .alert(item: $confirmation, content: alert)
        .task { await boot.refresh() }
        if let feedback = boot.feedback {
            Label(feedback, systemImage: "info.circle").foregroundStyle(.secondary).font(.callout)
        }
    }

    private func valid(_ contact: BootContact) -> Bool {
        contact.current(peer: model.links.trusted?.pin ?? "", mode: model.mode)
    }
    private var addressStatus: String {
        if model.mode == .direct { return "仅有线直连模式不启动网络 SSH。" }
        if let saved = boot.saved { return saved.displayAddress + (valid(saved) ? " · 已保存" : " · 已过期，请重新连接并更新") }
        if let current = boot.current { return current.displayAddress + " · 来自配对连接" }
        return "当前没有可保存的局域网地址，不会扫描网络。"
    }
    private var restartStatus: String {
        guard let status = boot.status else { return "正在查询本机的磁盘加密状态。" }
        if status.volume != .on { return "需要已开启且状态正常的 FileVault。" }
        return status.supported ? "先保存工作。授权后将立即重启，本次启动期间磁盘保护会暂时降低。" :
                                  "当前系统未报告支持授权重启。"
    }
    private func alert(_ intent: Intent) -> Alert {
        switch intent {
        case .restart(let source):
            Alert(title: Text("准备在本机授权重启？"),
                  message: Text("将打开系统终端，保留当前接管的键鼠。请保存文件，在终端确认后进行本机认证。本次启动的 FileVault 保护会暂时降低，系统登录仍需认证。"),
                  primaryButton: .destructive(Text("打开终端")) { Task { await boot.restart(confirmed: true, source: source) } },
                  secondaryButton: .cancel(Text("取消")))
        case .connect(let saved, let name, let source):
            Alert(title: Text("连接到 \(saved.displayAddress)？"),
                  message: Text("地址可能因重启而变化。请先核实目标和 SSH 主机密钥，遇到未知或变化的指纹请停止。配对身份不能验证 SSH 主机。密码仅在系统终端输入。"),
                  primaryButton: .default(Text("打开终端")) {
                      Task { await boot.connect(to: saved, account: name, confirmed: true, source: source) }
                  }, secondaryButton: .cancel(Text("取消")))
        }
    }
}
