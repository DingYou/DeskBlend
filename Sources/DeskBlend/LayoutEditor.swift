import SwiftUI

struct LayoutEditor: View {
    @Bindable var model: AppModel
    @ViewState private var preview: DisplayLayout?
    private var demo: Bool { model.desk.layout == nil }
    private var displayed: DisplayLayout {
        if let layout = model.desk.layout { return layout }
        if let preview, preview.local == model.desk.screens { return preview }
        return .arrange(local: model.desk.screens, remote: [Monitor("preview", 0, 0, 1440, 900, name: "预览屏幕")], side: .right)
    }

    var body: some View {
        let layout = displayed
        VStack(alignment: .leading, spacing: 15) {
            Panel(padding: 0) {
                VStack(spacing: 0) {
                    HStack(spacing: 15) {
                        legend(Theme.blue, "本机")
                        legend(Theme.teal, model.links.online?.name ?? "对端预览")
                        Spacer()
                        Text("拖动任一屏幕组调整位置").foregroundStyle(.secondary).font(.callout)
                    }.padding(.horizontal, 18).padding(.top, 16)
                    DeskMap(desk: layout, commit: apply).frame(height: 256)
                        .padding(.horizontal, 12).padding(.vertical, 8)
                        .id(demo)
                    Divider()
                    HStack(spacing: 8) {
                        Text("X \(Int(layout.settings.offset.x))    Y \(Int(layout.settings.offset.y))")
                            .monospacedDigit().foregroundStyle(.secondary).font(.caption)
                        Spacer()
                        Button("复位") { apply(.arrange(local: layout.local, remote: layout.remote, side: .right)) }
                    }.padding(.horizontal, 18).padding(.vertical, 13)
                }
            }
            Text(demo ? "当前为排列预览。连接后会读取对端实际屏幕，调整结果在两端同步保存。" :
                    "绿色线段可以穿越，虚线代表已关闭。只调整跨机位置，本机显示设置保持不变。")
                .font(.callout).foregroundStyle(.secondary).padding(.horizontal, 3)
            Panel {
                VStack(alignment: .leading, spacing: 14) {
                    HStack {
                        Text("穿越边缘").font(.system(size: 14, weight: .semibold))
                        Spacer()
                        Text("\(layout.segments.count) 段共边").font(.caption).foregroundStyle(.secondary)
                    }
                    ForEach(layout.segments) { path in
                        let a = (layout.local.firstIndex(where: { $0.id == path.edge.local }) ?? 0) + 1
                        let b = (layout.remote.firstIndex(where: { $0.id == path.edge.remote }) ?? 0) + 1
                        HStack(spacing: 8) {
                            Text("本机 \(a)").foregroundStyle(Theme.blue)
                            Image(systemName: path.edge.side.icon).foregroundStyle(.secondary)
                            Text("对端 \(b)").foregroundStyle(Theme.teal)
                            Spacer()
                            Text("\(path.edge.side.rawValue) · \(path.edge.side.horizontalMove ? "Y" : "X") \(Int(path.low)) – \(Int(path.high)-1)")
                                .foregroundStyle(.secondary).font(.caption).monospacedDigit()
                            Toggle("启用通道", isOn: Binding(get: { !layout.settings.disabled.contains(path.edge) }, set: { enabled in
                                var changed = layout
                                if enabled { changed.settings.disabled.remove(path.edge) }
                                else { changed.settings.disabled.insert(path.edge) }
                                apply(changed)
                            })).labelsHidden().toggleStyle(.switch).controlSize(.small)
                        }
                    }
                    Divider()
                    HStack {
                        Text("切换推力")
                        Spacer()
                        Text("轻").foregroundStyle(.secondary).font(.caption)
                        Slider(value: $model.resistance, in: 0...60, step: 1).frame(width: 147).accessibilityLabel("切换推力")
                        Text("重").foregroundStyle(.secondary).font(.caption)
                        Text("\(Int(model.resistance)) pt").monospacedDigit().frame(width: 44, alignment: .trailing)
                    }
                }
            }
        }
    }
    private func apply(_ layout: DisplayLayout) {
        guard layout.valid else { return }
        if demo { preview = layout } else { model.desk.save(layout) }
    }
    private func legend(_ color: Color, _ title: String) -> some View {
        HStack(spacing: 6) {
            RoundedRectangle(cornerRadius: 3).fill(color).frame(width: 10, height: 10)
            Text(title).lineLimit(1).font(.system(size: 12, weight: .medium))
        }
    }
}

private struct Transform {
    let factor: CGFloat
    let origin: CGPoint
    init(for rect: CGRect, size: CGSize) {
        factor = max(0.001, min((size.width - 44) / max(1, rect.width), (size.height - 32) / max(1, rect.height)))
        origin = .init(x: size.width / 2 - rect.midX * factor, y: size.height / 2 - rect.midY * factor)
    }
    func project(_ p: CGPoint) -> CGPoint { origin + CGPoint(x: p.x * factor, y: p.y * factor) }
}

struct DeskMap: View {
    let desk: DisplayLayout
    let commit: (DisplayLayout) -> Void
    @ViewState private var draft: DisplayLayout?
    @ViewState private var movingLocal = false
    @ViewState private var held = false

    var body: some View {
        GeometryReader { proxy in
            let map = Transform(for: desk.union, size: proxy.size)
            let shown = draft ?? desk
            let shift = movingLocal && held ? desk.settings.offset - shown.settings.offset : .zero
            ZStack(alignment: .topLeading) {
                Canvas { context, size in
                    for y in stride(from: CGFloat(8), to: size.height, by: 15) {
                        for x in stride(from: CGFloat(8), to: size.width, by: 15) {
                            context.fill(Path(ellipseIn: .init(x: x, y: y, width: 1.5, height: 1.5)),
                                         with: .color(.secondary.opacity(0.25)))
                        }
                    }
                }
                forScreens(desk.local, local: true, origin: shift, map: map)
                forScreens(desk.remote, local: false, origin: shift + shown.settings.offset, map: map)
                ForEach(shown.segments) { segment in
                    let enabled = !shown.settings.disabled.contains(segment.edge)
                    Path { path in
                        path.move(to: map.project(segment.start + shift))
                        path.addLine(to: map.project(segment.end + shift))
                    }
                    .stroke(enabled ? Color.green : Color.secondary, style: .init(lineWidth: 4, lineCap: .round,
                                                                                 dash: enabled ? [] : [4, 6]))
                    .allowsHitTesting(false)
                }
            }
            .coordinateSpace(name: "deskMap")
            .frame(width: proxy.size.width, height: proxy.size.height)
            .background(Color.primary.opacity(0.022), in: RoundedRectangle(cornerRadius: 11))
            .clipShape(RoundedRectangle(cornerRadius: 11))
        }.onChange(of: desk) { draft = nil; held = false }
    }

    @ViewBuilder private func forScreens(_ screens: [Monitor], local: Bool, origin: CGPoint, map: Transform) -> some View {
        ForEach(Array(screens.enumerated()), id: \.element.id) { number, screen in
            let color = local ? Theme.blue : Theme.teal
            let width = max(4, screen.rect.width * map.factor - 3)
            let height = max(4, screen.rect.height * map.factor - 3)
            let center = map.project(origin + CGPoint(x: screen.rect.midX, y: screen.rect.midY))
            ZStack {
                RoundedRectangle(cornerRadius: 7)
                    .fill(LinearGradient(colors: [color.opacity(0.70), color], startPoint: .topLeading, endPoint: .bottomTrailing))
                RoundedRectangle(cornerRadius: 7).strokeBorder(color.opacity(0.9), lineWidth: 1)
                if screen.rect.origin == .zero && height > 22 {
                    VStack { Capsule().fill(.white.opacity(0.7)).frame(width: width * 0.52, height: 2); Spacer() }.padding(.top, 5)
                }
                if width > 24 && height > 18 {
                    VStack(spacing: 2) {
                        Text("\(number + 1)").font(.system(size: min(24, height * 0.34), weight: .semibold, design: .rounded))
                        if width > 70 && height > 52 {
                            Text("\(Int(screen.rect.width)) × \(Int(screen.rect.height))").font(.system(size: 10))
                        }
                    }.foregroundStyle(.white)
                }
            }
            .frame(width: width, height: height)
            .help("\(screen.name) · \(Int(screen.rect.width)) × \(Int(screen.rect.height)) · \(screen.rotation)°")
            .contentShape(Rectangle())
            .position(center)
            .gesture(DragGesture(minimumDistance: 2, coordinateSpace: .named("deskMap"))
                .onChanged { value in
                    movingLocal = local
                    held = true
                    let scale = (local ? -1 : 1) / map.factor
                    let delta = CGPoint(x: value.translation.width * scale, y: value.translation.height * scale)
                    var next = desk
                    next.move(near: desk.settings.offset + delta)
                    draft = next
                }.onEnded { _ in
                    if let draft { commit(draft) }
                    draft = nil
                    held = false
                })
        }
    }
}
