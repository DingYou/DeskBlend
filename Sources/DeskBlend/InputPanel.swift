import SwiftUI

struct InputPanel: View {
    @Bindable var model: AppModel
    @ViewState private var confirmProbe = false
    @ViewState private var showWindowProbe = false
    private var session: InputSession { model.desk.session }

    var body: some View {
        VStack(alignment: .leading, spacing: 15) {
            Panel {
                VStack(alignment: .leading, spacing: 14) {
                    LabeledRow(icon: "keyboard", title: "共享键盘、鼠标和触控板", detail: model.sessionTitle) {
                        Toggle("共享输入", isOn: Binding(get: { model.inputRequested }, set: model.setSharing))
                            .labelsHidden().toggleStyle(.switch)
                    }
                    Divider()
                    HStack(spacing: 6) {
                        Text("紧急停止").fontWeight(.medium)
                        Spacer()
                        ForEach(["⌃ Control", "⌥ Option", "Esc"], id: \.self) { name in
                            Text(name).font(.system(size: 12, weight: .medium, design: .rounded))
                                .padding(.horizontal, 7).frame(height: 24)
                                .background(Color.secondary.opacity(0.09), in: RoundedRectangle(cornerRadius: 5))
                                .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(Theme.line))
                        }
                    }
                    Text("重开应用或断线重连后会按原开关恢复。紧急停止会关闭共享，需手动重新开启。返回本机可保留开关。")
                        .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    if model.permissions.secure {
                        Text("安全输入期间，本机暂停捕获和键盘状态同步。已解锁的桌面仍可接收对端输入。请在控制端按紧急停止快捷键，或从菜单栏停止共享。")
                            .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    } else {
                        Text("两端开启输入共享后，中英文和大写锁定会双向同步。跨屏后短按 Caps Lock 切换中英文，按住半秒再松开切换大写。在被控 Mac 上操作即可收回控制权。")
                            .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            shortcuts
            Panel {
                VStack(spacing: 15) {
                    LabeledRow(icon: "computermouse", title: "跨屏鼠标滚轮",
                               detail: "仅在控制对端时生效，不影响触控板。") {
                        HStack(spacing: 20) {
                            Toggle("反转垂直滚动", isOn: $model.reverseVerticalScroll)
                            Toggle("反转水平滚动", isOn: $model.reverseHorizontalScroll)
                        }.toggleStyle(.switch)
                    }
                    Divider()
                    HStack(spacing: 12) {
                        Image(systemName: "cursorarrow.motionlines").font(.title3).foregroundStyle(Theme.blue)
                            .frame(width: 32)
                        Text("远端指针速度").fontWeight(.medium)
                        Spacer()
                        Slider(value: $model.speed, in: 0.5...2.0, step: 0.05)
                            .frame(width: 166).accessibilityLabel("远端指针速度")
                        Text(String(format: "%.2f×", model.speed)).monospacedDigit().frame(width: 50)
                        Button("复位") { model.speed = 1 }
                    }
                    Divider()
                    LabeledRow(icon: "waveform.path", title: "用力点按反馈",
                               detail: "收到对端的二段按压确认后，在本机额外触发一次触感。") {
                        Toggle("用力点按反馈", isOn: $model.haptics).labelsHidden().toggleStyle(.switch)
                    }
                }
            }
            Panel {
                VStack(alignment: .leading, spacing: 13) {
                    HStack {
                        Text("手势检查").font(.system(size: 14, weight: .semibold))
                        Spacer()
                        if !model.probeIntercept {
                            Button("窗口测试…") { showWindowProbe = true }
                        }
                        if model.probe.isActive {
                            Badge(title: "\(model.probeIntercept ? "拦截中" : "检测中") · \(model.probeSeconds) 秒", tint: model.probeIntercept ? .orange : Theme.teal)
                            Button("结束") { model.stopProbe() }
                        } else {
                            Button("拦截测试…") { confirmProbe = true }
                            Button("检测 20 秒") { model.startProbe(intercept: false) }.buttonStyle(.borderedProminent)
                        }
                    }
                    .disabled(model.access.login.managing != nil)
                    Text(probeDescription).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 125), spacing: 7)], alignment: .leading, spacing: 7) {
                        ForEach(GestureKind.allCases.filter { $0 != .series }, id: \.rawValue) { kind in
                            let done = model.probe.seen.contains(kind)
                            HStack(spacing: 5) {
                                Image(systemName: done ? "checkmark.circle.fill" : "circle")
                                    .foregroundStyle(done ? Theme.teal : Color.secondary.opacity(0.4))
                                Text(kind.rawValue).font(.system(size: 11)).lineLimit(1).minimumScaleFactor(0.8)
                                Spacer(minLength: 0)
                            }.padding(7)
                                .background((done ? Theme.teal : Color.secondary).opacity(0.065), in: RoundedRectangle(cornerRadius: 7))
                        }
                    }
                    if let latest = model.probe.latest {
                        Text("最近识别到\(latest.rawValue) · 取消 \(model.probe.cancelled) 次").font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
        }
        .sheet(isPresented: $showWindowProbe) { WindowProbePanel(check: model.windowProbe) }
        .confirmationDialog("在本机拦截手势 20 秒？", isPresented: $confirmProbe, titleVisibility: .visible) {
            Button("开始拦截测试") { model.startProbe(intercept: true) }
            Button("取消", role: .cancel) {}
        } message: {
            Text("将暂停输入共享，只拦截手势和滚动。请尝试轻扫两次，结束后再次操作确认恢复。测试结束会恢复原开关，按 ⌃⌥Esc 会停止全部共享。")
        }
    }

    private var shortcuts: some View {
        Panel {
            VStack(alignment: .leading, spacing: 14) {
                Text("快捷键").font(.headline)
                LabeledRow(icon: "macwindow", title: "⌘Q · DeskBlend",
                           detail: model.quitOnCommandQ
                               ? "退出会断开连接并停止共享。只想关闭窗口可按 ⌘W。"
                               : "与 ⌘W 一样保留共享。可从菜单栏选择「退出 DeskBlend」。") {
                    Picker("⌘Q", selection: $model.quitOnCommandQ) {
                        Text("关闭窗口").tag(false)
                        Text("完全退出").tag(true)
                    }.labelsHidden().pickerStyle(.segmented)
                }
                Divider()
                LabeledRow(icon: "lock", title: "⌃⌘Q · 锁屏",
                           detail: model.lockAllMacs
                               ? "两端输入共享就绪时一起锁屏。对端离线或版本不支持时只锁本机。"
                               : "在本机操作时只锁本机，跨屏控制时只锁对端。") {
                    Picker("⌃⌘Q 锁屏范围", selection: $model.lockAllMacs) {
                        Text("当前控制的 Mac").tag(false)
                        Text("所有 Mac").tag(true)
                    }.labelsHidden().pickerStyle(.segmented)
                }
            }
        }
    }

    private var probeDescription: String {
        if model.probeIntercept { return "仅拦截手势和滚动。用 ⌃⌥Esc 立即结束。测试后请复测第一次轻扫。" }
        if model.probe.isActive { return "请操作触控板。勾选代表识别到事件，仍需对照目标窗口的实际响应。" }
        return "只在检测期间标记事件种类和取消次数，不保存按键、坐标或触点轨迹。"
    }
}
