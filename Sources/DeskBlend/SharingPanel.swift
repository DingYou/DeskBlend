import SwiftUI

extension TransferJob {
    var fraction: Double {
        guard let total, total > 0 else { return 0 }
        return min(1, Double(received) / Double(total))
    }
    var summary: String {
        let direction = sending ? "正在发送" : "正在接收"
        let part = offer.items.count > 1 ? " · \(index + 1)/\(offer.items.count)" : ""
        let percent = total == nil ? "" : " · \(Int(fraction * 100))%"
        return direction + part + percent
    }
    var detail: String {
        guard let total else { return "正在准备文件…" }
        func size(_ value: Int64) -> String { ByteCountFormatter.string(fromByteCount: value, countStyle: .file) }
        if total == 0 { return "正在创建空文件或文件夹…" }
        return "\(size(received)) / \(size(total))  ·  \(size(Int64(speed)))/秒"
    }
}

struct SharingPanel: View {
    let model: AppModel
    private var link: ShareLink { model.exchange.link }
    private var files: FileTransfers { model.exchange.files }
    private var available: Bool { model.links.online != nil && model.links.supportsExchange }

    var body: some View {
        Panel {
            VStack(alignment: .leading, spacing: 16) {
                HStack {
                    Label(model.links.online?.name ?? "另一台 Mac", systemImage: "laptopcomputer")
                        .font(.system(size: 15, weight: .semibold)).lineLimit(1)
                    Spacer()
                    if link.ready {
                        Badge(title: "已加密 · \(model.links.online?.route.kind.rawValue ?? "")", tint: Theme.teal)
                    } else if !available {
                        Button("设备连接…") { model.page = .connection }
                    } else if model.exchangeChoice == .off {
                        Badge(title: "共享已关闭", tint: .secondary)
                    } else {
                        Badge(title: link.local == .off ? "已暂停" : "等待对端", tint: .secondary)
                    }
                }
                if let note {
                    Text(note).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                Divider()
                option(\.clipboard, icon: "doc.on.clipboard", title: "共享剪贴板",
                       detail: "同步文字、富文本、链接和图片。截图时按住 Control 可直接复制。",
                       tint: Theme.blue)
                option(\.files, icon: "folder", title: "文件传输",
                       detail: "从访达拖到对端的文件夹或桌面。原件保留，重名时自动编号。",
                       tint: Theme.teal)
            }
        }
        Panel {
            VStack(alignment: .leading, spacing: 14) {
                HStack {
                    Text("传输状态").font(.system(size: 14, weight: .semibold))
                    Spacer()
                    if model.exchange.clipboard.receiving {
                        Badge(title: "正在同步剪贴板", tint: Theme.blue)
                    } else if let message = model.exchange.clipboard.message {
                        Text(message).font(.callout).foregroundStyle(.secondary)
                    }
                }
                if files.active.isEmpty {
                    HStack(spacing: 9) {
                        Image(systemName: "arrow.up.arrow.down").foregroundStyle(Theme.teal)
                        if let waiting = files.waitingOffer {
                            Text("正在传输多项文件，等待下一项…").foregroundStyle(.secondary)
                            Spacer()
                            Button("取消传输") { files.cancel(waiting) }
                        } else {
                            Text(files.message ?? "暂无文件传输").foregroundStyle(.secondary)
                        }
                    }
                } else {
                    ForEach(files.active.filter { $0.worker != nil }) { job in
                        TransferRow(job: job) { files.cancel(job.offer.id) }
                    }
                }
            }
        }
        VStack(alignment: .leading, spacing: 11) {
            hint("command", "两端同时开启上面两项后，在访达按 ⌘C 会传输所选文件。等文件就绪后，在另一台 Mac 按 ⌘V。")
            hint("cursorarrow.motionlines", "跨屏拖动还需两端开启输入共享。把文件推过已连通的屏幕边缘，移到目标位置后松手。")
            hint("lock.shield", "本机记住这台 Mac 的两个开关。重启或解锁后仅恢复双方允许的项目，只同步新复制的内容。普通文字仍可能含密码。")
        }
        .padding(.horizontal, 6).padding(.top, 1)
    }

    private var note: String? {
        if model.access.login.managing != nil { return "管理登录服务期间暂停传输。核对结束后按原设置恢复，只同步新内容。关闭开关可取消恢复。" }
        if model.links.online == nil {
            return model.exchangeChoice == .off ? "先连接已配对的 Mac，再在两端开启所需功能。" :
                "重新连接原设备后自动恢复。现在也可以关闭开关取消共享。"
        }
        if !available { return "对端需要更新到新版 DeskBlend。" }
        if let problem = link.problem { return problem }
        if model.exchangeChoice != .off && link.local == .off { return "等待恢复到桌面并结束安全输入后再共享。" }
        if link.local == .off { return "在两台 Mac 上开启相同功能，即可双向共享。" }
        if link.local.clipboard { return "系统询问剪贴板权限时，请允许访问以同步新复制的内容。" }
        return nil
    }

    private func option(_ key: WritableKeyPath<ShareOptions, Bool>, icon: String, title: String,
                        detail: String, tint: Color) -> some View {
        let enabled = model.exchangeChoice[keyPath: key]
        let working = link.effective[keyPath: key]
        return LabeledRow(icon: icon, title: title, detail: detail, tint: tint) {
            HStack(spacing: 11) {
                if enabled {
                    Text(working ? "已开启" : !link.local[keyPath: key] ? "已暂停" :
                            link.remote?[keyPath: key] == true ? "连接中" : "等待对端")
                        .font(.caption).foregroundStyle(working ? Theme.teal : Color.secondary)
                }
                Toggle(title, isOn: Binding(get: { model.exchangeChoice[keyPath: key] }, set: { new in
                    var options = model.exchangeChoice
                    options[keyPath: key] = new
                    model.setExchange(options)
                }))
                .toggleStyle(.switch).labelsHidden()
                .disabled(!enabled && (model.access.login.managing != nil || !available))
            }
        }
    }
    private func hint(_ icon: String, _ text: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: icon).font(.system(size: 13, weight: .medium)).frame(width: 18, height: 17)
            Text(text).font(.system(size: 12)).lineSpacing(2).fixedSize(horizontal: false, vertical: true)
        }.foregroundStyle(.secondary)
    }
}

private struct TransferRow: View {
    let job: TransferJob
    let cancel: () -> Void
    var body: some View {
        HStack(spacing: 14) {
            Image(systemName: job.label.directory ? "folder.fill" : "doc.fill")
                .font(.system(size: 26)).foregroundStyle(Theme.blue)
            VStack(alignment: .leading, spacing: 7) {
                HStack {
                    Text(job.label.name).fontWeight(.medium).lineLimit(1).truncationMode(.middle)
                    Spacer()
                    Text(job.summary).monospacedDigit().foregroundStyle(.secondary)
                }
                if let total = job.total, total > 0 {
                    GeometryReader { bounds in
                        ZStack(alignment: .leading) {
                            Capsule().fill(Color.secondary.opacity(0.16))
                            Capsule().fill(Theme.blue).frame(width: bounds.size.width * job.fraction)
                        }
                    }
                    .frame(height: 6)
                    .accessibilityElement()
                    .accessibilityLabel("传输进度")
                    .accessibilityValue(job.fraction.formatted(.percent.precision(.fractionLength(0))))
                } else { ProgressView().progressViewStyle(.linear) }
                Text(job.detail).font(.caption).monospacedDigit().foregroundStyle(.secondary)
            }
            Button("取消", action: cancel)
        }
    }
}
