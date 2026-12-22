import SwiftUI

struct BrightnessPanel: View {
    let model: AppModel
    private var sync: BrightnessSyncController { model.brightnessSync }
    @ViewState private var editing: ColorScreen?

    private func binding<T>(_ path: WritableKeyPath<BrightnessOptions, T>) -> Binding<T> {
        Binding(get: { sync.options[keyPath: path] }, set: { value in
            var choice = sync.options
            choice[keyPath: path] = value
            sync.set(choice)
        })
    }

    private var detail: String {
        if model.links.online == nil { return "连接已配对的 Mac 后，在两端分别开启。" }
        if !model.links.supportsBrightnessSync { return "请将两台 Mac 都更新到支持 nits 同步的版本。" }
        if !sync.options.enabled { return "按 MacBook 内屏的 nits 调节外屏背光，支持亮度键和自动亮度。" }
        if !sync.running { return "同步已暂停，返回已解锁的桌面后继续。" }
        if sync.local == nil { return "正在检测内屏…" }
        if sync.peer == nil { return "等待对端开启亮度同步并解锁桌面。" }
        guard let direction = sync.direction else { return "无法读取内屏亮度，请检查屏盖和两端角色。" }
        guard let value = sync.nits else { return "等待读取内屏亮度，外接屏保持当前值。" }
        let name = model.links.online?.name ?? "对端"
        return direction == .source ? "本机内屏 \(value) nits · 正在向 \(name) 提供亮度" :
            "跟随 \(name) · 内屏 \(value) nits"
    }

    var body: some View {
        Panel {
            VStack(alignment: .leading, spacing: 14) {
                LabeledRow(icon: "sun.max", title: "亮度同步", detail: detail, tint: .orange) {
                    Toggle("亮度同步", isOn: binding(\.enabled)).labelsHidden().toggleStyle(.switch)
                        .disabled(!sync.options.enabled && !model.links.supportsBrightnessSync)
                }
                if sync.options.enabled {
                    Divider()
                    HStack {
                        Text("亮度来源").fontWeight(.medium)
                        Spacer()
                        Picker("亮度来源", selection: binding(\.role)) {
                            Text("自动").tag(ColorRole.automatic)
                            Text("提供内屏亮度").tag(ColorRole.source)
                            Text("跟随对端").tag(ColorRole.receiver)
                        }.labelsHidden().pickerStyle(.segmented).frame(width: 300)
                    }
                    if sync.direction == .receiver && sync.nits != nil {
                        if sync.panels.isEmpty {
                            Text("未找到可识别的独立外接屏，请检查连接和镜像设置。").foregroundStyle(.secondary)
                        }
                        ForEach(sync.panels) { panel in
                            Divider()
                            row(panel)
                        }
                        if sync.panels.contains(where: { $0.issue != nil && $0.issue != .extended && $0.issue != .calibration }) {
                            Button("重新检测并继续跟随") { sync.displaysChanged(retry: true) }
                        }
                        Text("滑块可偏移 ±30 nits。超过上限时使用最高背光。请避免其他软件同时调光。")
                            .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                }
                ForEach(sync.warnings.keys.sorted(), id: \.self) { id in
                    Label(sync.warnings[id] ?? "", systemImage: "exclamationmark.triangle")
                        .font(.caption).foregroundStyle(.orange)
                }
            }
        }
        .sheet(item: $editing) { screen in
            BrightnessCalibration(screen: screen, saved: sync.options.curves[screen.id]) { curve in
                guard sync.panels.contains(where: { $0.screen == screen }) else { return }
                var choice = sync.options
                choice.curves[screen.id] = curve
                sync.set(choice)
            }
        }
        .onChange(of: sync.panels.map(\.screen)) { _, current in
            if let editing, !current.contains(editing) { self.editing = nil }
        }
    }

    private func row(_ panel: BrightnessPanelState) -> some View {
        let offset = sync.options.offsets[panel.id] ?? 0
        let curve = sync.options.curves[panel.id] ?? .estimate(for: panel.screen)
        return HStack(spacing: 10) {
            Image(systemName: "rectangle").font(.title2).foregroundStyle(Theme.blue)
                .rotationEffect(.degrees(panel.screen.vertical ? 90 : 0)).frame(width: 24)
            VStack(alignment: .leading, spacing: 4) {
                Text(panel.screen.label).fontWeight(.medium).lineLimit(1).truncationMode(.middle)
                if let issue = panel.issue {
                    Text(issue.rawValue).font(.caption).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
                    if let failure = panel.failure {
                        Text(failure.detail).font(.caption).monospacedDigit().foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                    }
                } else if let curve, let reading = panel.reading {
                    let limit = panel.target > curve.high ? " · 已达上限" : panel.target < (curve.low ?? 0) ? " · 已达下限" : ""
                    Text("目标 \(panel.target) nits" + limit)
                        .font(.callout).monospacedDigit().foregroundStyle(limit.isEmpty ? Color.primary : Color.orange)
                    let basis = curve.calibrated ? "已校准" : "估算"
                    Text("\(basis)上限 \(curve.high) nits · 背光 \(reading.current)/\(reading.maximum)")
                        .font(.caption).monospacedDigit().foregroundStyle(.secondary)
                } else {
                    Text("正在读取背光…").font(.caption).foregroundStyle(.secondary)
                }
            }.layoutPriority(1)
            Spacer(minLength: 0)
            Slider(value: Binding(get: { Double(offset) }, set: { value in
                var choice = sync.options
                choice.offsets[panel.id] = Int(value.rounded())
                sync.set(choice)
            }), in: -30...30, step: 1).frame(width: 110).disabled(panel.issue != nil)
                .accessibilityLabel(panel.screen.label + "亮度偏移").accessibilityValue("\(offset) nits")
            Text(offset > 0 ? "+\(offset) nits" : "\(offset) nits")
                .monospacedDigit().frame(width: 58, alignment: .trailing)
            Button("校准…") { editing = panel.screen }.disabled(panel.issue == .extended)
                .accessibilityLabel("校准" + panel.screen.label)
        }
    }
}

struct BrightnessCalibration: View {
    let screen: ColorScreen
    let save: (BrightnessCurve?) -> Void
    @Environment(\.dismiss) private var dismiss
    @ViewState private var low: String
    @ViewState private var middle: String
    @ViewState private var high: String

    init(screen: ColorScreen, saved: BrightnessCurve?, save: @escaping (BrightnessCurve?) -> Void) {
        self.screen = screen
        self.save = save
        let curve = saved ?? .estimate(for: screen)
        _low = ViewState(initialValue: curve?.low.map(String.init) ?? "")
        _middle = ViewState(initialValue: curve?.middle.map(String.init) ?? "")
        _high = ViewState(initialValue: curve.map { String($0.high) } ?? "")
    }

    private var curve: BrightnessCurve? {
        guard let maximum = Int(high), low.isEmpty == middle.isEmpty else { return nil }
        let value = BrightnessCurve(low: Int(low), middle: Int(middle), high: maximum)
        guard value.valid, low.isEmpty || value.calibrated else { return nil }
        return value
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("校准外屏亮度").font(.title2.bold())
            Text(screen.label).fontWeight(.medium)
            Text("只填最高亮度时，按该值估算。已有白场测量结果时，可填入三个背光档位对应的亮度。")
                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 10) {
                field("最低档", "选填", $low)
                field("中间档", "选填", $middle)
                field("最高档", "必填", $high)
            }
            if curve == nil {
                Text("请填写递增的整数，范围为 0 到 10,000 nits。最低档和中间档需一起填写或留空。")
                    .font(.callout).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Button("恢复默认") { save(nil); dismiss() }
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("保存") {
                    if let curve { save(curve); dismiss() }
                }.keyboardShortcut(.defaultAction).disabled(curve == nil)
            }
        }
        .padding(24).frame(width: 410).background(Theme.background)
    }

    private func field(_ label: String, _ prompt: String, _ text: Binding<String>) -> some View {
        GridRow {
            Text(label)
            TextField(prompt, text: text).frame(width: 112).monospacedDigit().accessibilityLabel(label)
            Text("nits").foregroundStyle(.secondary)
        }
    }
}
