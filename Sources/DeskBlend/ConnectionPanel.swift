import SwiftUI

struct ConnectionPanel: View {
    @Bindable var model: AppModel
    @ViewState private var confirmingRemoval = false
    @ViewState private var confirmingStop = false
    private var links: Connections { model.links }

    var body: some View {
        VStack(alignment: .leading, spacing: 15) {
            if let check = links.confirmation {
                ConfirmationPanel(info: check, time: model.timestamp, accept: links.approve, decline: links.decline)
            } else {
                connectionCard
            }
            if links.online != nil {
                LiveLatency(model: model)
            } else if model.running && links.confirmation == nil {
                if let peer = links.needsPairing {
                    Panel {
                        LabeledRow(icon: "lock.open", title: "需要双方重新确认",
                                   detail: "对端不再信任本机。请在对端点「添加 Mac」，再核对新的配对码。") {
                            Button("重新配对") { model.pair(peer.pin) }
                        }
                    }
                } else if !model.hasPair { discovered }
            }
            modeCard
            if links.online == nil && links.confirmation == nil && (!model.permissions.ready || (!model.running && !model.hasPair && model.mode != .lan)) {
                Panel {
                    VStack(spacing: 14) {
                        if !model.running && !model.hasPair && model.mode != .lan {
                            LabeledRow(icon: "bell.badge", title: "插线时提醒我", detail: "查找期间，检测到另一台 Mac 通过线缆直连时提醒。", tint: Theme.teal) {
                                if model.notifications == .on { Badge(title: "已允许", tint: Theme.teal) }
                                else if model.notifications == .unknown { Button("允许通知") { model.askNotifications() } }
                                else { Button("查看设置") { model.page = .permissions } }
                            }
                            if !model.permissions.ready { Divider() }
                        }
                        if !model.permissions.ready {
                            LabeledRow(icon: "lock.shield", title: "输入共享", detail: model.permissions.issue) {
                                Button("查看权限") { model.page = .permissions }
                            }
                        }
                    }
                }
            }
            if links.confirmation == nil && (model.running || links.trusted != nil) {
                HStack(spacing: 12) {
                    if model.running {
                        if model.hasPair {
                            Button("断开并停止自动连接…") { confirmingStop = true }.buttonStyle(.link)
                        } else {
                            Button("取消查找") { model.stopDiscovery() }.buttonStyle(.link)
                        }
                    }
                    if links.online == nil && links.confirmation == nil && links.needsPairing == nil && model.running &&
                        (model.hasPair || model.waitingForIdentity || links.state == .failed || links.state == .blocked) {
                        Button("立即重试") { model.retryConnection() }.buttonStyle(.link)
                    }
                    Spacer()
                    if links.trusted != nil {
                        Button("移除配对…", role: .destructive) { confirmingRemoval = true }.buttonStyle(.link)
                    }
                }.padding(.horizontal, 3)
            }
        }
        .confirmationDialog("断开并停止自动连接？", isPresented: $confirmingStop, titleVisibility: .visible) {
            Button("断开并停止自动连接", role: .destructive) { model.stopDiscovery() }
            Button("取消", role: .cancel) {}
        } message: {
            Text("将停止全部共享并关闭共享开关，保留配对。点「恢复连接」后可重新开启共享。")
        }
        .confirmationDialog("移除与 \(links.trusted?.name ?? "另一台 Mac") 的配对？",
                            isPresented: $confirmingRemoval, titleVisibility: .visible) {
            Button("移除配对", role: .destructive) { model.forget() }
            Button("取消", role: .cancel) {}
        } message: {
            Text("将停止共享，移除本机配对及唤醒信息，并申请撤销本机登录授权。若对端离线，请在对端单独撤销。")
        }
    }

    private var connectionCard: some View {
        Panel(padding: 0) {
            VStack(spacing: 0) {
                LinkArt(local: links.name, remote: links.online?.name ?? links.trusted?.name ?? "另一台 Mac",
                        route: links.online?.route, searching: model.running && (!model.hasPair || links.dialing))
                Divider()
                HStack(spacing: 14) {
                    VStack(alignment: .leading, spacing: 5) {
                        Text(heroTitle).font(.system(size: 17, weight: .semibold))
                        Text(heroNote).font(.system(size: 13)).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: 8)
                    if let _ = links.online {
                        if model.desk.session.enabled && (model.desk.session.role != .local || model.desk.session.localCapture) {
                            Button(model.desk.session.role == .local ? "控制对端" : "返回本机") {
                                if model.desk.session.role == .local { model.desk.session.takeOver(now: model.now) }
                                else { model.desk.session.stop(now: model.now) }
                            }.buttonStyle(.borderedProminent).controlSize(.large)
                        }
                    } else if !model.running {
                        Button(model.startTitle) { model.startDiscovery() }
                            .buttonStyle(.borderedProminent).controlSize(.large).tint(Theme.blue).keyboardShortcut(.defaultAction)
                    } else if links.state == .blocked {
                        Button("查看权限") { model.page = .permissions }.controlSize(.large)
                    } else if links.available.isEmpty && links.trusted == nil {
                        ProgressView().controlSize(.small).padding(.horizontal, 6)
                    }
                    if model.running && links.trusted != nil && links.needsPairing == nil {
                        Toggle("输入共享", isOn: Binding(get: { model.inputRequested }, set: model.setSharing))
                            .toggleStyle(.switch).fixedSize()
                    }
                }.padding(20)
            }
        }
    }
    private var heroTitle: String {
        if links.online != nil { return model.sessionTitle }
        if !model.running && !model.hasPair { return "连接另一台 Mac" }
        return model.connectionTitle
    }

    private var heroNote: String {
        if let peer = links.online {
            if model.permissions.secure && model.sharing { return "本机暂停捕获，仍可接收已配对 Mac 的输入。" }
            if model.desk.session.enabled { return "推向屏幕接缝即可切换 · ⌃⌥Esc 停止共享" }
            if model.inputRequested {
                if let issue = model.permissions.issue { return "\(issue)。请查看「权限与诊断」，权限生效后将自动恢复。" }
                if model.filter == .failed { return "开关保持开启，过滤器恢复后即可重新跨屏。" }
                if model.sharing { return "本机已就绪。\(peer.name) 恢复输入共享后即可跨屏。" }
                return "当前暂停，条件恢复后自动继续。关闭开关可取消恢复。"
            }
            if let issue = model.permissions.issue { return "\(issue)。请查看「权限与诊断」。" }
            return "在两台 Mac 上开启输入共享，键盘会跟随指针。"
        }
        if links.state == .blocked { return "允许后可通过数据线或局域网发现设备。" }
        if model.waitingForIdentity || links.state == .failed { return "正在自动重试，也可以手动重试。" }
        if !model.running {
            return model.hasPair ? "已保留配对。恢复连接后，可重新开启共享。" : "两台 Mac 都点「添加 Mac」，用数据线直连或加入同一局域网。"
        }
        if links.needsPairing != nil { return "设备身份匹配，需要重新核对配对码。" }
        if model.inputRequested { return "连回原配对设备后自动恢复输入共享。" }
        if links.trusted != nil { return "只连接原设备。若已更换设备或身份，请先移除配对。" }
        return "首次配对需要在两端核对同一组 8 位数字。"
    }

    @ViewBuilder private var discovered: some View {
        if !links.available.isEmpty {
            Panel {
                VStack(spacing: 14) {
                    ForEach(links.available) { peer in
                        let direct = peer.route.kind.isDirect
                        LabeledRow(icon: peer.route.kind.icon, title: peer.name,
                                   detail: "\(peer.route.kind.rawValue) · \(peer.route.name) · \(peer.shortID)", tint: direct ? Theme.teal : Theme.blue) {
                            HStack {
                                if model.cable == peer { Button("忽略") { model.cable = nil } }
                                Button("配对") { model.pair(peer.pin) }.buttonStyle(.borderedProminent)
                            }
                        }
                    }
                }
            }
        } else if model.mode != .lan && model.notifications != .on && links.trusted == nil {
            Panel {
                LabeledRow(icon: "bell.badge", title: "插线时提醒我", detail: "探测到可用的直连设备后通知。") {
                    Button(model.notifications == .off ? "查看权限" : "允许通知") {
                        if model.notifications == .off { model.page = .permissions }
                        else { model.askNotifications() }
                    }
                }
            }
        }
    }

    private var modeCard: some View {
        Panel {
            VStack(alignment: .leading, spacing: 13) {
                Text("连接方式").font(.system(size: 14, weight: .semibold))
                Picker("连接方式", selection: Binding(get: { model.mode }, set: model.changeMode)) {
                    ForEach(LinkMode.allCases, id: \.self) { mode in Text(mode.rawValue).tag(mode) }
                }.labelsHidden().pickerStyle(.segmented).controlSize(.large)
                Text(modeNote).font(.system(size: 12)).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if model.access.login.checkingMode || model.access.login.retiring {
                    Text("旧登录授权可能仍按原连接方式生效。请在「注销后登录」恢复服务并刷新，确认撤销后再重新授权。")
                        .font(.callout).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }
    private var modeNote: String {
        switch model.mode {
        case .auto: "优先雷雳或 USB 直连，拔线后可通过局域网重连。切换链路会先归还控制权。"
        case .direct: "仅使用雷雳网桥或 USB 网络接口。线缆须支持数据传输，拔线即断开。"
        case .lan: "仅使用以太网或 Wi-Fi，忽略直连线缆。两台 Mac 需要在网络中互相可见。"
        }
    }
}

struct ConfirmationPanel: View {
    let info: Confirmation
    let time: TimeInterval
    let accept: () -> Void
    let decline: () -> Void
    var body: some View {
        Panel(padding: 23) {
            VStack(spacing: 14) {
                Image(systemName: "lock.shield.fill").font(.system(size: 28)).foregroundStyle(Theme.blue)
                Text("与 \(info.device.name) 核对配对码").font(.title2.bold())
                Text("确认两台 Mac 上的数字完全一致。不同或未发起配对时，请拒绝。")
                    .font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center)
                if let code = info.code {
                    Text(String(code.prefix(4)) + "  " + String(code.suffix(4)))
                        .font(.system(size: 36, weight: .semibold, design: .monospaced)).tracking(3)
                        .frame(maxWidth: .infinity).padding(.vertical, 13)
                        .background(Theme.blue.opacity(0.075), in: RoundedRectangle(cornerRadius: 12))
                } else { ProgressView().controlSize(.small) }
                HStack {
                    Text("\(info.device.route.kind.rawValue) · \(min(60, max(0, Int(ceil(info.deadline - time))))) 秒后失效")
                        .foregroundStyle(.secondary).font(.callout)
                    Spacer()
                    Button("拒绝", role: .destructive, action: decline)
                    if info.approved { Text("等待对端确认").fontWeight(.medium).foregroundStyle(Theme.blue) }
                    else {
                        Button("数字一致，确认配对", action: accept).buttonStyle(.borderedProminent).disabled(info.code == nil)
                    }
                }
            }.controlSize(.large)
        }
    }
}
