import SwiftUI

struct ColorSyncPanel: View {
    let model: AppModel
    private var sync: ColorSyncController { model.colorSync }
    private var peerName: String { model.links.online?.name ?? model.links.trusted?.name ?? "另一台 Mac" }

    private func option<T>(_ key: WritableKeyPath<ColorOptions, T>) -> Binding<T> {
        Binding(get: { sync.options[keyPath: key] }, set: { value in
            var options = sync.options
            options[keyPath: key] = value
            sync.set(options)
        })
    }

    var body: some View {
        Panel {
            VStack(alignment: .leading, spacing: 14) {
                LabeledRow(icon: "sun.max.fill", title: title, detail: detail, tint: .orange) {
                    HStack(spacing: 12) {
                        if model.links.online == nil {
                            Button("设备连接…") { model.page = .connection }
                        }
                        Toggle("原彩色温同步", isOn: option(\.enabled)).toggleStyle(.switch).labelsHidden()
                            .disabled(!sync.options.enabled && !model.links.supportsColorSync)
                    }
                }
                Divider()
                HStack(spacing: 10) {
                    Text("色温来源").fontWeight(.medium)
                    Spacer()
                    Picker("色温来源", selection: option(\.role)) {
                        ForEach(ColorRole.allCases, id: \.self) { Text($0.title).tag($0) }
                    }.pickerStyle(.segmented).labelsHidden().frame(width: 286)
                        .disabled(!sync.options.enabled)
                }
                if let warning = sync.restoreWarning {
                    HStack {
                        Label(warning, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                        Spacer()
                        Button("重试") { sync.displaysChanged(retry: true) }
                    }
                }
            }
        }
        BrightnessPanel(model: model)
        if sync.direction == .receiver {
            adjustments
            screens
        } else {
            sourceInfo
        }
        VStack(alignment: .leading, spacing: 7) {
            if sync.direction == .receiver {
                Label("负值偏暖，正值偏冷。请关闭同一屏幕上的其他软件调色，避免与夜览叠加。",
                      systemImage: "slider.horizontal.3")
            }
            Label("色温同步只模拟白点，保留 Mac 原彩设置。关闭系统原彩后，可单独关闭色温同步。",
                  systemImage: "info.circle")
        }
        .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        .padding(.horizontal, 5)
    }

    private var title: String {
        guard sync.options.enabled else { return "原彩色温同步" }
        if sync.direction == .receiver { return "色温同步 · 跟随 \(peerName)" }
        if sync.direction == .source { return "色温同步 · 向 \(peerName) 提供环境光" }
        if !sync.running { return "色温同步已暂停" }
        if sync.local == nil { return "正在检查传感器" }
        if sync.peer?.role == nil { return "色温同步 · 等待对端开启" }
        return "暂时没有可用的色温来源"
    }

    private var detail: String {
        if model.links.online == nil {
            return sync.options.enabled ? "重新连接原配对的 Mac 后自动恢复。" : "先连接已配对的 Mac，再在两端开启同步。"
        }
        if !model.links.desktopAllowed { return "回到已解锁的桌面后自动恢复。" }
        if !model.links.supportsColorSync { return "对端不支持此功能，请在两台 Mac 上使用新版 DeskBlend。" }
        if !sync.options.enabled { return "在两台 Mac 上分别开启。仅调整接收端的外接显示器。" }
        if !sync.running { return "请返回普通桌面并结束受限输入。" }
        if sync.local == nil { return "正在查找可提供照度和色温的内置传感器。" }
        if sync.peer?.role == nil { return "请在另一台 Mac 上开启同步并保持桌面解锁。" }
        if let local = sync.local, let role = local.role, role != .automatic, role == sync.peer?.role {
            return "两台 Mac 选了相同角色。请将其中一台改为自动。"
        }
        if sync.direction == .receiver, sync.options.strength == 0 { return "强度为 0%，已暂停调色，保留偏移设置。" }
        if sync.direction == nil, sync.peer?.role == .source, sync.peer?.hasSensor == false {
            return "对端尚未读到有效色温，请检查来源 Mac 的屏盖和环境光。"
        }
        switch sync.sample {
        case .dark: return "环境过暗或传感器被遮挡，已暂停提供色温。"
        case .lidClosed: return "来源 Mac 已合盖，开盖后会重新采样。"
        case .unavailable: return "传感器读数不可用，正在重试。"
        case .reading(let light):
            return "环境色温 \(Int(light.cct.rounded())) K　·　照度 \(Int(light.lux.rounded())) lx"
        case nil:
            if sync.direction == .receiver { return "等待新的环境光读数，暂无有效数据时恢复原色。" }
            return "请检查来源 Mac 的内置传感器或调整两端角色。"
        }
    }

    private var sourceInfo: some View {
        Panel {
            VStack(alignment: .leading, spacing: 17) {
                if let light = sync.sample?.light {
                    HStack {
                        Text("本机环境光").font(.headline)
                        Spacer()
                        Badge(title: sync.direction == .source ? "正在提供" : "仅本机", tint: Theme.teal)
                    }
                    GeometryReader { proxy in
                        let t = min(1, max(0, (light.cct - 2500) / 5000))
                        ZStack(alignment: .leading) {
                            Capsule().fill(LinearGradient(colors: [.orange.opacity(0.85), .yellow.opacity(0.35),
                                Color(nsColor: .lightGray).opacity(0.45), .cyan.opacity(0.55)],
                                startPoint: .leading, endPoint: .trailing)).frame(height: 8)
                            Circle().fill(.white).overlay(Circle().stroke(Theme.blue, lineWidth: 3))
                                .frame(width: 14, height: 14).offset(x: (proxy.size.width - 14) * t)
                        }
                    }.frame(height: 14).accessibilityHidden(true)
                    HStack {
                        Text("偏暖 · 2500 K")
                        Spacer()
                        Text("7500 K · 偏冷")
                    }.font(.caption).foregroundStyle(.secondary)
                }
                LabeledRow(icon: "laptopcomputer", title: "提供环境光",
                           detail: "自动选择有可用传感器的 Mac。约每 3 秒读取一次环境色温和照度。") { EmptyView() }
                Divider()
                LabeledRow(icon: "display.2", title: "跟随对端",
                           detail: "在接收端调节强度和每块屏幕的偏移。屏幕白点会随环境光缓慢变化。",
                           tint: Theme.teal) { EmptyView() }
            }
        }
    }

    private var adjustments: some View {
        Panel {
            VStack(spacing: 13) {
                HStack {
                    Text("色温同步强度").fontWeight(.medium)
                    Spacer()
                    slider("色温同步强度", value: option(\.strength), percent: true)
                }
                Divider()
                HStack {
                    Text("全局色温偏移").fontWeight(.medium)
                    Spacer()
                    slider("全局色温偏移", value: option(\.offset))
                }
            }
        }
    }

    private func offset(_ id: String) -> Binding<Int> {
        Binding(get: { sync.options.offsets[id] ?? 0 }, set: { value in
            var options = sync.options
            options.offsets[id] = value
            sync.set(options)
        })
    }

    private var screens: some View {
        Panel {
            VStack(alignment: .leading, spacing: 13) {
                HStack {
                    Text("外接屏色温").font(.headline)
                    Spacer()
                    Button("恢复默认") { sync.set(.init(enabled: true, role: sync.options.role)) }
                        .help("强度恢复为 100%，清除全局和所有显示器的偏移")
                }
                if sync.panels.isEmpty {
                    Text("未找到可单独调节的外接屏，请检查连接、镜像和显示模式。").foregroundStyle(.secondary)
                }
                ForEach(sync.panels) { panel in
                    Divider()
                    HStack(spacing: 12) {
                        Image(systemName: "rectangle").font(.title2).rotationEffect(.degrees(panel.screen.vertical ? 90 : 0))
                            .foregroundStyle(Theme.blue).frame(width: 24)
                        VStack(alignment: .leading, spacing: 4) {
                            Text(panel.screen.label)
                                .fontWeight(.medium).lineLimit(1).truncationMode(.middle)
                            if let issue = panel.issue {
                                Text(issue.rawValue).font(.caption).foregroundStyle(.orange)
                            } else {
                                let white = panel.kelvin.map { "约 \($0) K" } ?? "原色"
                                Text(white + (panel.estimated ? " · sRGB 估算" : " · EDID"))
                                    .font(.caption).foregroundStyle(.secondary).monospacedDigit()
                            }
                        }
                        Spacer(minLength: 0)
                        slider(panel.screen.label + "色温偏移", value: offset(panel.id))
                            .disabled(panel.issue != nil)
                    }
                }
                if sync.panels.contains(where: { $0.issue != nil && $0.issue != .extendedRange }) {
                    Button("重新检测显示器") { sync.displaysChanged(retry: true) }
                }
            }
        }
    }

    private func slider(_ label: String, value: Binding<Int>, percent: Bool = false) -> some View {
        let current = value.wrappedValue
        let text = percent ? "\(current)%" : (current > 0 ? "+" : "") + "\(current) K"
        return HStack(spacing: 12) {
            Slider(value: Binding(get: { Double(value.wrappedValue) }, set: { value.wrappedValue = Int($0.rounded()) }),
                   in: percent ? 0...100 : -1000...1000, step: percent ? 1 : 25)
                .frame(width: 200).accessibilityLabel(label).accessibilityValue(text)
            Text(text).monospacedDigit().frame(width: 67, alignment: .trailing)
        }
    }
}
