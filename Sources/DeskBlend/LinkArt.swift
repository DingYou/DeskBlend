import SwiftUI

/// A native vector diagram, scaled to the current window and colour scheme.
struct LinkArt: View {
    let local: String
    let remote: String
    let route: Route?
    let searching: Bool
    @Environment(\.colorScheme) private var theme
    private var accent: Color { route != nil ? Theme.teal : Theme.blue }

    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width
            let left = w * 0.235, right = w - left
            let size = min(152, w * 0.245)
            ZStack {
                LinearGradient(colors: [Theme.blue.opacity(0.085), Color.cyan.opacity(0.04), Theme.teal.opacity(0.085)],
                               startPoint: .topLeading, endPoint: .bottomTrailing)
                Canvas { context, bounds in
                    let mid = bounds.width / 2
                    for n in 0...2 {
                        let r = CGFloat(43 + 22 * n)
                        let circle = CGRect(x: mid - r, y: 79 - r, width: 2*r, height: 2*r)
                        context.stroke(Path(ellipseIn: circle), with: .color(accent.opacity(0.07)), lineWidth: 1)
                    }
                    var link = Path()
                    link.move(to: .init(x: left + size * 0.55, y: 79))
                    link.addLine(to: .init(x: right - size * 0.55, y: 79))
                    context.stroke(link, with: .color(accent.opacity(0.55)),
                                   style: StrokeStyle(lineWidth: 2, lineCap: .round, dash: route == nil ? [2, 6] : []))
                }
                ComputerGlyph(laptop: true, active: true).frame(width: size, height: size * 0.73)
                    .position(x: left, y: 80)
                ComputerGlyph(laptop: false, active: route != nil).frame(width: size, height: size * 0.73)
                    .position(x: right, y: 80)
                Image(systemName: route?.kind.icon ?? (searching ? "antenna.radiowaves.left.and.right" : "arrow.left.arrow.right"))
                    .font(.system(size: 19, weight: .semibold)).foregroundStyle(accent)
                    .frame(width: 48, height: 48)
                    .background(Theme.panel, in: Circle()).overlay(Circle().strokeBorder(accent.opacity(0.15)))
                    .shadow(color: accent.opacity(0.11), radius: 8, y: 3)
                    .position(x: w / 2, y: 79)
                Text(local).lineLimit(1).truncationMode(.middle).frame(width: w * 0.36).position(x: left, y: 155)
                Text(remote).lineLimit(1).truncationMode(.middle).frame(width: w * 0.36).position(x: right, y: 155)
                    .foregroundStyle(route == nil ? .secondary : .primary)
                if let route {
                    VStack(spacing: 3) {
                        Text(route.kind.rawValue).foregroundStyle(Theme.teal)
                        Text(route.name).foregroundStyle(.secondary).font(.caption.monospaced())
                    }.font(.caption.weight(.medium)).position(x: w / 2, y: 129)
                }
            }
            .font(.system(size: 13, weight: .medium))
        }
        .frame(height: 181)
        .clipShape(UnevenRoundedRectangle(topLeadingRadius: 16, topTrailingRadius: 16))
    }
}

private struct ComputerGlyph: View {
    let laptop: Bool
    let active: Bool
    var body: some View {
        Canvas { context, size in
            let s = size.width / 160
            context.scaleBy(x: s, y: s)
            let body = CGRect(x: laptop ? 12 : 9, y: laptop ? 12 : 7, width: laptop ? 136 : 142, height: laptop ? 87 : 86)
            let screen = body.insetBy(dx: 4, dy: 4)
            let shadow = Path(ellipseIn: .init(x: 13, y: 101, width: 134, height: 6))
            context.drawLayer { layer in
                layer.addFilter(.blur(radius: 4))
                layer.fill(shadow, with: .color(Color.indigo.opacity(0.28)))
            }
            let metal: [Color] = [.init(white: 0.59), .init(white: 0.92), .init(white: 0.71)]
            if !laptop {
                var neck = Path()
                neck.move(to: .init(x: 67, y: 92)); neck.addLine(to: .init(x: 93, y: 92))
                neck.addLine(to: .init(x: 96, y: 107)); neck.addLine(to: .init(x: 64, y: 107)); neck.closeSubpath()
                context.fill(neck, with: .linearGradient(.init(colors: metal), startPoint: .init(x: 0, y: 91),
                                                        endPoint: .init(x: 0, y: 108)))
                context.fill(Path(roundedRect: .init(x: 56, y: 106, width: 48, height: 3), cornerRadius: 1.5),
                             with: .color(.init(white: 0.64)))
            }
            let shell = Path(roundedRect: body, cornerRadius: laptop ? 8 : 7)
            context.fill(shell, with: .color(Color(red: 0.10, green: 0.13, blue: 0.20)))
            context.stroke(shell, with: .color(.gray.opacity(0.7)), lineWidth: 1)
            context.drawLayer { layer in
                layer.clip(to: Path(roundedRect: screen, cornerRadius: laptop ? 5 : 3.5))
                let colors: [Color] = laptop
                    ? [Color(red: 0.32, green: 0.89, blue: 1), .blue, .indigo]
                    : [Color(red: 0.46, green: 0.97, blue: 0.84), .teal, Color(red: 0.04, green: 0.28, blue: 0.64)]
                layer.fill(Path(screen), with: .linearGradient(.init(colors: colors), startPoint: body.origin,
                                                                endPoint: CGPoint(x: body.maxX, y: body.maxY)))
                for j in 0...3 {
                    let i = CGFloat(j)
                    var wave = Path()
                    wave.move(to: CGPoint(x: 0, y: 69 + i * 8))
                    wave.addCurve(to: CGPoint(x: 172, y: 3 + i * 23),
                                  control1: CGPoint(x: laptop ? 85 : 36, y: 114 - i * 8),
                                  control2: CGPoint(x: laptop ? 85 : 98, y: -52 + i * 39))
                    wave.addLine(to: .init(x: 172, y: 110)); wave.addLine(to: .init(x: 0, y: 110)); wave.closeSubpath()
                    layer.fill(wave, with: .linearGradient(.init(colors: [colors[2], colors[0].opacity(0.76), colors[1]]),
                                                          startPoint: CGPoint(x: 8, y: 60 + i * 10),
                                                          endPoint: CGPoint(x: 125, y: i * 23)))
                }
                if laptop {
                    layer.fill(Path(roundedRect: .init(x: 67, y: 10, width: 26, height: 11), cornerRadius: 3),
                               with: .color(.init(white: 0.1)))
                }
            }
            if laptop {
                context.fill(Path(roundedRect: .init(x: 1, y: 97, width: 158, height: 7), cornerRadius: 3.5),
                             with: .linearGradient(.init(colors: metal), startPoint: .init(x: 0, y: 104),
                                                   endPoint: .init(x: 0, y: 96)))
                context.fill(Path(roundedRect: .init(x: 66, y: 97, width: 28, height: 2), cornerRadius: 1),
                             with: .color(.gray))
            }
        }
        .saturation(active ? 1 : 0.62)
        .opacity(active ? 1 : 0.78)
        .accessibilityHidden(true)
    }
}

/// Observe the clocked snapshot here, outside the route illustration and controls.
struct LiveLatency: View {
    @Bindable var model: AppModel
    var body: some View {
        if model.windowVisible {
            LatencyPanel(meter: model.links.latency, time: model.now, pinned: $model.showLatency)
        } else {
            Color.clear.frame(height: 130)
        }
    }
}

struct LatencyPanel: View {
    let meter: Latency
    let time: TimeInterval
    @Binding var pinned: Bool
    var body: some View {
        Panel {
            VStack(alignment: .leading, spacing: 13) {
                HStack(alignment: .center) {
                    Text("往返延迟").fontWeight(.semibold)
                    if let reading = meter.current(now: time) {
                        Text(Latency.format(reading)).font(.system(size: 22, weight: .semibold, design: .rounded)).monospacedDigit()
                        Text("ms").foregroundStyle(.secondary)
                    } else {
                        Text(meter.samples.isEmpty ? "测量中" : "—").foregroundStyle(.secondary).frame(height: 26)
                    }
                    Spacer()
                    Toggle("菜单栏常驻", isOn: $pinned).toggleStyle(.switch).controlSize(.small)
                }
                HStack(spacing: 20) {
                    graph.frame(maxWidth: .infinity).frame(height: 61)
                    stat("中位数", Latency.format(meter.median), unit: "ms")
                    stat("P95", Latency.format(meter.p95), unit: "ms")
                    stat("超时", "\(meter.timeouts)", unit: "次")
                }
            }
        }
        .help("最近 60 秒，每秒通过当前加密连接测量一次。包含应用处理和传输时间。")
    }
    private func stat(_ title: String, _ value: String, unit: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            HStack(alignment: .firstTextBaseline, spacing: 3) {
                Text(value).font(.system(size: 15, weight: .semibold, design: .rounded)).monospacedDigit()
                Text(unit).font(.caption2).foregroundStyle(.secondary)
            }
        }.frame(minWidth: 54, alignment: .leading)
    }
    private var graph: some View {
        VStack(spacing: 3) {
            Canvas { context, size in
                let cap = max(1, (meter.samples.compactMap(\.ms).max() ?? 1) * 1.15)
                let h = size.height - 4
                for y in [2, h / 2 + 2, h + 2] {
                    var line = Path()
                    line.move(to: .init(x: 0, y: y)); line.addLine(to: .init(x: size.width, y: y))
                    context.stroke(line, with: .color(Theme.line), style: .init(lineWidth: 1, dash: [2, 3]))
                }
                var last: CGPoint?
                for sample in meter.samples {
                    let x = max(2, min(size.width - 2, (sample.sent - time + 60) * size.width / 60))
                    if let ms = sample.ms {
                        let point = CGPoint(x: x, y: 2 + h * (1 - ms / cap))
                        if let last {
                            var line = Path()
                            line.move(to: last); line.addLine(to: point)
                            context.stroke(line, with: .color(Theme.blue), style: .init(lineWidth: 1.7, lineCap: .round))
                        }
                        context.fill(Path(ellipseIn: .init(x: point.x-1.6, y: point.y-1.6, width: 3.2, height: 3.2)),
                                     with: .color(Theme.blue))
                        last = point
                    } else {
                        context.fill(Path(ellipseIn: .init(x: x-2, y: h-2, width: 4, height: 4)), with: .color(.orange))
                        last = nil
                    }
                }
            }
            HStack { Text("60 秒前"); Spacer(); Text("现在") }.font(.caption2).foregroundStyle(.secondary)
        }
    }
}
