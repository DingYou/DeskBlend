import AppKit
import ApplicationServices
import SwiftUI

private struct ControlHistoryPanel: View {
    let records: [ControlRecord]

    private func handoffTime(_ ms: Int) -> String { ms == 0 ? "<1 ms" : "\(ms) ms" }

    var body: some View {
        Panel {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text("控制会话").font(.system(size: 15, weight: .semibold))
                    Spacer()
                    Text("最近 \(records.count) 次 · 仅本机内存").font(.caption).foregroundStyle(.secondary)
                }
                let handoffs = records.compactMap(\.handoffMS).sorted()
                HStack(spacing: 16) {
                    if !handoffs.isEmpty {
                        Text("交接 P95  \(handoffTime(handoffs[(95 * handoffs.count - 1) / 100]))")
                    }
                    Text("失焦  \(records.count { $0.reason == .focus })")
                    Text("固定失败  \(records.count { $0.reason == .anchor })")
                    Text("心跳超时  \(records.count { $0.reason == .heartbeatTimeout })")
                }.font(.callout)
                if let latest = records.first {
                    Divider()
                    detail(latest)
                }
                if records.count > 1 {
                    DisclosureGroup("更早的会话（\(records.count - 1)）") {
                        ForEach(records.dropFirst()) { record in
                            Divider()
                            detail(record)
                        }
                    }
                }
                Text("交接从本机请求或预留开始计时。迟到为主线程超出 50 ms 检查间隔的最长时间。")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }.monospacedDigit()
        }
    }

    private func detail(_ record: ControlRecord) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(record.ended.formatted(.dateTime.month().day().hour().minute().second()))
                Text(record.role.rawValue).foregroundStyle(.secondary)
                Spacer()
                Text(record.reason.rawValue).fontWeight(.medium)
            }.font(.callout)
            let handoff = record.handoffMS.map(handoffTime) ?? "未完成"
            Text("持续 \(String(format: "%.2f", Double(record.durationMS) / 1000)) 秒 · 交接 \(handoff) · 迟到 \(record.lateMS) ms · 控制排队 \(record.queueMS) ms")
                .font(.caption).foregroundStyle(.secondary)
            if let post = record.posting.summary {
                Text("投递 P99 \(Latency.format(post.p99)) ms · 最大 \(Latency.format(post.maximum)) ms · 超过 50 ms \(post.over50) 次 · 超过 100 ms \(post.over100) 次")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }.textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
    }
}

private struct TimingPanel: View {
    let links: Connections

    var body: some View {
        let rows = links.timings
        Panel {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Text("分段耗时").font(.system(size: 15, weight: .semibold))
                    Spacer()
                    Text("最近 60 秒 · 毫秒").font(.caption).foregroundStyle(.secondary)
                }
                Grid(alignment: .trailing, horizontalSpacing: 14, verticalSpacing: 7) {
                    GridRow {
                        Text("阶段").gridColumnAlignment(.leading)
                        Text("样本")
                        Text("中位数")
                        Text("P95")
                        Text("P99")
                        Text("最大")
                    }.font(.caption).foregroundStyle(.secondary)
                    ForEach(TimingMetrics.Stage.allCases, id: \.self) { stage in
                        let row = rows[stage]
                        GridRow {
                            Text(stage.rawValue).frame(maxWidth: .infinity, alignment: .leading)
                            Text(String(row?.count ?? 0))
                            Text(Latency.format(row?.median))
                            Text(Latency.format(row?.p95))
                            Text(Latency.format(row?.p99))
                            Text(Latency.format(row?.maximum))
                        }
                    }
                }.font(.callout).monospacedDigit()
                if let post = rows[.post] {
                    Text("投递超过 50 ms 共 \(post.over50) 次，其中超过 100 ms 共 \(post.over100) 次。")
                        .font(.callout).monospacedDigit()
                }
                Text("前五项来自连接探测。提交至回包包含对端处理。投递完成后仍需系统显示。后台权限检查耗时不计入主线程阻塞。")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

struct PermissionsPanel: View {
    @Bindable var model: AppModel
    @ViewState private var confirmReopen = false
    @ViewState private var reopenSource: SetupControl?
    private var p: Permissions { model.permissions }
    private var needsReopen: Bool {
        [\Permissions.listen, \.post, \.targets].contains { model.permissionState($0) == .needsReopen }
    }
    private var systemVersion: String {
        let version = ProcessInfo.processInfo.operatingSystemVersion
        let patch = version.patchVersion > 0 ? ".\(version.patchVersion)" : ""
        return "macOS \(version.majorVersion).\(version.minorVersion)\(patch)"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 15) {
            Panel {
                VStack(alignment: .leading, spacing: 13) {
                    HStack {
                        Text("本机授权").font(.system(size: 15, weight: .semibold))
                        Spacer()
                        Button(model.reopening ? "正在重开…" : "退出并重新打开…") {
                            reopenSource = model.desktopControl
                            confirmReopen = true
                        }
                            .disabled(model.reopening)
                        Button { model.refreshDiagnostics() } label: { Label("刷新", systemImage: "arrow.clockwise") }
                    }
                    if needsReopen {
                        LabeledRow(icon: "arrow.clockwise", title: "新授权将在重开后生效",
                                   detail: "标有「待重开」的权限已获允许，无需再次请求。请点「退出并重新打开」。",
                                   tint: Theme.blue) { EmptyView() }
                    }
                    if let issue = p.issue, p.secure || !needsReopen {
                        LabeledRow(icon: p.secure ? "lock.fill" : "exclamationmark.circle", title: issue,
                                   detail: p.secure ? "桌面已解锁且权限齐全时，仍可接收已配对 Mac 的输入。剪贴板与文件暂停。"
                                   : "若已在系统设置中允许，请点「退出并重新打开」。只关闭窗口或刷新可能无效。",
                                   tint: .orange) {
                            EmptyView()
                        }
                    }
                    Divider()
                    permission("keyboard", "输入监听", "通过「输入监控」读取共享时的键盘、鼠标和触控板事件。", \.listen, "Privacy_ListenEvent") {
                        _ = CGRequestListenEventAccess()
                    }
                    Divider()
                    permission("cursorarrow.click", "事件投递", "允许将已配对设备的输入发送到本机。", \.post, "Privacy_Accessibility") {
                        _ = CGRequestPostEventAccess()
                    }
                    Divider()
                    permission("accessibility", ControlAccess.current.rawValue, ControlAccess.current.detail,
                               \.targets, "Privacy_Accessibility") {
                        ControlAccess.check(prompt: true)
                    }
                    Divider()
                    LabeledRow(icon: "network", title: "本地网络", detail: "用于查找设备及已配对 Mac 的自动连接。") {
                        HStack {
                            Badge(title: model.networkTitle, tint: model.links.state == .browsing ? Theme.teal : .secondary)
                            if model.running {
                                Button("设置") { openPrivacy("Privacy_LocalNetwork") }
                            } else { Button(model.startTitle) { model.startDiscovery() } }
                        }
                    }
                    Divider()
                    LabeledRow(icon: "bell", title: "插线与配对通知", detail: "关闭后仍可从菜单栏查看请求。") {
                        HStack {
                            Badge(title: model.notifications.rawValue, tint: model.notifications == .on ? Theme.teal : .secondary)
                            if model.notifications == .unknown {
                                Button("请求") { model.askNotifications() }
                            } else {
                                Button("设置") {
                                    open("x-apple.systempreferences:com.apple.Notifications-Settings.extension?id=local.deskblend.DeskBlend")
                                }
                            }
                        }
                    }
                }
            }
            Panel {
                VStack(alignment: .leading, spacing: 12) {
                    HStack {
                        Text("本机检查").font(.system(size: 15, weight: .semibold))
                        Spacer()
                        Text(systemVersion).font(.caption).foregroundStyle(.secondary)
                    }
                    diagnostic("设备连接", model.connectionTitle, model.links.online != nil ? Theme.teal : .secondary)
                    diagnostic("输入共享", model.sessionTitle, model.desk.session.enabled ? Theme.teal : .secondary)
                    if let issue = model.lastInputIssue {
                        Text("最近中断  \(issue.time.formatted(date: .omitted, time: .standard))  \(issue.reason)")
                            .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                    diagnostic("主动事件过滤", model.filter.rawValue, model.filter == .running ? Theme.teal : .secondary)
                    diagnostic("Dock 手势重建", model.nativeCheck ? "读回成功" : "接口不可用", model.nativeCheck ? Theme.teal : .orange)
                    diagnostic("安全输入", p.secure ? "生效中，本机捕获暂停" : "未启用", p.secure ? .orange : .secondary)
                    ForEach([LinkKind.thunderbolt, .usb], id: \.self) { kind in
                        let names = model.interfaces.direct.filter { $0.value == kind }.keys.sorted()
                        let active = names.filter { model.interfaces.addresses.values.contains($0) }
                        diagnostic(kind.rawValue, active.isEmpty ? (names.isEmpty ? "未识别" : "已识别 · 暂无 IP") : active.joined(separator: "、"),
                                   active.isEmpty ? .secondary : Theme.teal)
                    }
                    if let pin = model.links.localPin {
                        Text("本机公钥指纹").font(.caption).foregroundStyle(.secondary)
                        Text(pin).font(.system(size: 10, design: .monospaced)).textSelection(.enabled)
                    }
                }
            }
            if model.windowVisible {
                if !model.desk.session.history.isEmpty {
                    ControlHistoryPanel(records: model.desk.session.history)
                }
                if let trace = model.desk.session.lastTimeout {
                    Panel {
                        VStack(alignment: .leading, spacing: 8) {
                            Text("最近一次控制超时").font(.headline)
                            Text(trace.description).font(.callout).monospacedDigit()
                                .fixedSize(horizontal: false, vertical: true)
                        }.frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                if model.links.online != nil { TimingPanel(links: model.links) }
            }
            Text("手势重建检查只验证本机事件结构，实际反应请在两台 Mac 上对照。")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
        .alert(model.reopenBlocker == nil ? "退出并重新打开 DeskBlend？" : "暂时无法重开",
               isPresented: $confirmReopen) {
            if model.reopenBlocker == nil {
                Button("退出并重新打开") {
                    Task { if model.confirmControl(reopenSource) { await model.reopenForPermissions() } }
                }
                Button("取消", role: .cancel) {}
            } else {
                Button("好", role: .cancel) {}
            }
        } message: {
            Text(model.reopenBlocker ?? "连接会短暂中断，请先粘贴保存收到的临时文件。重连原配对设备后，输入、剪贴板和文件共享会按原设置恢复，只同步新内容。")
        }
        .onAppear { model.refreshDiagnostics() }
        .onDisappear { model.clearPermissionReview() }
    }

    private func diagnostic(_ title: String, _ value: String, _ color: Color) -> some View {
        HStack { Text(title); Spacer(); Text(value).foregroundStyle(color).font(.callout) }
    }
    private func permission(_ icon: String, _ title: String, _ description: String, _ key: KeyPath<Permissions, Bool>,
                            _ pane: String, request: @escaping () -> Void) -> some View {
        LabeledRow(icon: icon, title: title, detail: description) {
            HStack {
                switch model.permissionState(key) {
                case .allowed: Badge(title: "已允许", tint: Theme.teal)
                case .needsReopen: Badge(title: "已授权 · 待重开", tint: Theme.blue)
                case .missing:
                    Button("请求") {
                        request()
                        model.refreshPermissions()
                        model.reviewPermissions()
                    }
                }
                Button("设置") { openPrivacy(pane) }
            }
        }
    }
    private func openPrivacy(_ pane: String) { open("x-apple.systempreferences:com.apple.preference.security?\(pane)") }
    private func open(_ raw: String) {
        if let url = URL(string: raw) { NSWorkspace.shared.open(url) }
    }
}
