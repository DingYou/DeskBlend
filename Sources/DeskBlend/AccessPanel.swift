import LoginKit
import SwiftUI

enum AccessTab: String, CaseIterable {
    case screen = "锁屏与唤醒"
    case service = "注销后登录"
    case boot = "FileVault"
}

struct AccessPanel: View {
    @Bindable var model: AppModel
    private var access: AccessCenter { model.access }
    private var links: Connections { model.links }
    private var peer: String { links.trusted?.name ?? "已配对的 Mac" }
    @ViewState private var confirmLock = false
    @ViewState private var confirmWake = false
    @ViewState private var source: SetupControl?
    private var wake: WakeCoordinator { access.wake }

    var body: some View {
        Picker("登录场景", selection: $model.accessTab) {
            ForEach(AccessTab.allCases, id: \.self) { tab in Text(tab.rawValue).tag(tab) }
        }.labelsHidden().pickerStyle(.segmented)
        switch model.accessTab {
        case .screen: screen
        case .service: LoginServicePanel(model: model)
        case .boot: FileVaultPanel(model: model)
        }
    }

    @ViewBuilder private var screen: some View {
        if !access.settingsAllowed() {
            Label("请在已解锁的桌面上结束检测和受限输入，再授予新的访问权限。", systemImage: "hand.raised")
                .foregroundStyle(.orange).font(.callout)
        }
        Panel {
            VStack(alignment: .leading, spacing: 14) {
                HStack {
                    Label("控制对端", systemImage: "keyboard").font(.headline)
                    Spacer()
                    Badge(title: access.control.offer?.surface.title ?? (links.online == nil ? "未连接" : "等待锁屏"),
                          tint: access.control.offer == nil ? .secondary : Theme.teal)
                }
                LabeledRow(icon: "desktopcomputer", title: links.trusted?.name ?? "请先配对另一台 Mac",
                           detail: status) {
                    Button("打开控制窗口…") { model.showController() }
                        .buttonStyle(.borderedProminent).disabled(access.control.offer == nil)
                }
                Divider()
                LabeledRow(icon: "sunrise", title: "唤醒对端", detail: wakeStatus, tint: .orange) {
                    Button(wake.peerDisplaySleeping ? "点亮屏幕" : "发送唤醒包") { model.wakePeer() }.disabled(!wake.canWake)
                }
                LabeledRow(icon: "arrow.right.to.line", title: "抵达屏幕边缘时自动唤醒",
                           detail: "在可通行的接缝停留 0.7 秒。离线时只检查指针位置。") {
                    Toggle("边缘唤醒", isOn: Binding(get: { wake.automatic }, set: model.autoWake))
                        .labelsHidden().toggleStyle(.switch)
                        .disabled(!wake.automatic && (!access.settingsAllowed() || model.mode == .direct || wake.remote?.current != true ||
                                                       (model.desk.layout == nil && wake.savedLayout == nil)))
                }
                LabeledRow(icon: "power", title: "本机唤醒后联动对端", detail: resumeWakeDetail) {
                    Picker("联动唤醒", selection: Binding(get: { wake.resumeWake }, set: model.autoResumeWake)) {
                        Text("关闭").tag(ResumeWakeMode.off)
                        Text("仅直连").tag(ResumeWakeMode.direct).disabled(!wake.canEnableResumeWake)
                        Text("开启").tag(ResumeWakeMode.all).disabled(!wake.canEnableResumeWake)
                    }.labelsHidden().pickerStyle(.segmented)
                        .disabled(wake.resumeWake == .off && !wake.canEnableResumeWake)
                }
                Divider()
                LabeledRow(icon: "lock.open.display", title: "滑入对端锁屏", detail: edgeLockDetail) {
                    Picker("滑入对端锁屏", selection: Binding(get: { access.edgeLockMode }, set: model.setEdgeLock)) {
                        Text("关闭").tag(LockEntryMode.off)
                        Text("仅直连").tag(LockEntryMode.direct).disabled(!links.supportsAccess || access.busy)
                        Text("开启").tag(LockEntryMode.all).disabled(!links.supportsAccess || access.busy)
                    }.labelsHidden().pickerStyle(.segmented)
                        .disabled(!access.edgeLockEnabled && (!links.supportsAccess || access.busy))
                }
            }
        }
        Panel {
            VStack(alignment: .leading, spacing: 15) {
                Text("允许对端访问本机").font(.headline)
                LabeledRow(icon: "lock", title: "锁屏时接收输入",
                           detail: "仅限 \(peer)。锁屏时暂停普通输入共享，停用配对、剪贴板和文件。") {
                    Toggle("接收锁屏输入", isOn: Binding(get: { access.lockEnabled }, set: { on in
                        if on { source = model.desktopControl; confirmLock = true } else { access.setLockGrant(false) }
                    })).labelsHidden().toggleStyle(.switch)
                        .disabled(!access.lockEnabled && (!links.supportsAccess || !access.settingsAllowed()))
                }
                Divider()
                LabeledRow(icon: "network", title: "允许唤醒本机",
                           detail: wake.sharing && wake.advertised == 0 ? "暂无可共享的局域网网卡，请检查网络或重新连接。" :
                            "限同一本地 IPv4 子网。请在系统设置中启用「唤醒以供网络访问」。") {
                    Toggle("传送唤醒信息", isOn: Binding(get: { wake.sharing }, set: { value in
                        if value { source = model.desktopControl; confirmWake = true } else { wake.setSharing(false) }
                    })).labelsHidden().toggleStyle(.switch)
                        .disabled(!wake.sharing && (!links.supportsAccess || !access.settingsAllowed()))
                }
            }
        }
        .alert("允许 \(peer) 在本机锁屏时输入？", isPresented: $confirmLock) {
            Button("取消", role: .cancel) {}
            Button("允许锁屏输入") {
                guard model.confirmControl(source) else { return }
                if !access.setLockGrant(true) {
                    model.refreshPermissions()
                    model.notice = links.error ?? "无法授权。请核对连接、事件投递及辅助功能权限。"
                }
            }
        } message: {
            Text("仅在能看见两台 Mac 时使用。对端可手动发送按键和主键点按。本机一有操作即结束控制。macOS 可能限制登录窗口接受模拟输入。")
        }
        .alert("与 \(peer) 共享唤醒信息？", isPresented: $confirmWake) {
            Button("取消", role: .cancel) {}
            Button("允许唤醒") { if model.confirmControl(source) { wake.setSharing(true) } }
        } message: {
            Text("通过配对连接发送网卡地址及本地网段，供对端在局域网广播唤醒包。广播不加密，不含密码。此操作不会更改系统电源设置。")
        }
    }

    private var edgeLockDetail: String {
        switch access.edgeLockMode {
        case .off: return "仅手动控制。需对端开启「锁屏时接收输入」。"
        case .direct where links.online?.route.kind.isDirect == false:
            return "当前为非直连，请手动控制。仅雷雳或 USB 直连时可滑入。"
        case .direct: return "雷雳或 USB 直连时可滑入已授权的锁屏。沿原接缝滑回或按 Esc 返回。"
        case .all: return "所有连接均可滑入已授权的锁屏。沿原接缝滑回或按 Esc 返回。"
        }
    }

    private var resumeWakeDetail: String {
        if wake.remote?.current != true { return "请先在对端打开「允许唤醒本机」并连接一次。" }
        switch wake.resumeWake {
        case .off: return "「仅直连」限雷雳或 USB 直连。「开启」适用于所有连接方式。"
        case .direct where model.mode == .lan: return "当前仅使用局域网。请在「设备连接」中允许直连。"
        case .direct: return "需保持雷雳或 USB 直连。整机睡眠时用局域网唤醒。"
        case .all: return "不限连接方式。整机睡眠时用局域网唤醒。"
        }
    }

    private var wakeStatus: String {
        if wake.status == .waiting { return "已发出请求，等待对端恢复…" }
        if links.supportsAccess && wake.peerDisplaySleeping { return "对端显示器正在休眠。可通过当前加密连接请求点亮。" }
        if wake.status != .idle { return wake.status.rawValue }
        if model.mode == .direct { return "仅有线直连模式下，手动唤醒只可点亮在线设备的屏幕。" }
        if wake.remote?.current == true {
            return links.online == nil ? "已保存唤醒信息。发送后会等待 30 秒。" : "对端在线。离线后可尝试网络唤醒。"
        }
        return "先在对端允许唤醒并建立连接。唤醒信息有效期为 14 天。"
    }

    private var status: String {
        if let offer = access.control.offer {
            if offer.surface == .locked {
                return "对端已允许锁屏输入。打开窗口会暂停普通共享，并取消未完成的文件传输。"
            }
            return "对端已开放\(offer.surface.title)输入。打开窗口会停止本机普通共享。"
        }
        if access.loginConnected { return "已连接登录接收端，正在等待系统允许输入。" }
        if links.trusted == nil { return "在两台 Mac 上核对配对码后，分别选择允许的功能。" }
        if links.online != nil && !links.supportsAccess { return "请将两台 Mac 都升级到新版 DeskBlend。" }
        return "需在对端单独允许锁屏输入。请看对端屏幕确认输入位置。"
    }
}
