import AppKit
import Observation
import SwiftUI

/// An independent AppKit responder check. Only events actually delivered to
/// this view update its values. It never installs a monitor or an event tap.
@Observable @MainActor
final class WindowProbe {
    private(set) var seconds = 0
    private(set) var scale = 1.0
    private(set) var angle = 0.0
    private(set) var stage = 0
    private(set) var peakStage = 0
    private(set) var pressure = 0.0
    private(set) var transition = 0.0
    private(set) var touches = 0
    private(set) var peakTouches = 0
    private(set) var lookupRequests = 0
    private(set) var last: GestureKind?
    @ObservationIgnored private var deadline: TimeInterval?
    private var paused = false
    var active: Bool { seconds > 0 }

    func start(now: TimeInterval) {
        guard !paused else { return }
        scale = 1
        angle = 0
        stage = 0
        peakStage = 0
        pressure = 0
        transition = 0
        touches = 0
        peakTouches = 0
        lookupRequests = 0
        last = nil
        deadline = now + 20
        seconds = 20
    }
    func stop() {
        paused = false
        deadline = nil
        seconds = 0
    }
    func pause() {
        paused = true
        seconds = 0
    }
    func resume(now: TimeInterval) {
        paused = false
        advance(now: now)
    }
    func advance(now: TimeInterval) {
        guard !paused, let deadline else { return }
        if now >= deadline { stop(); return }
        let left = Int(ceil(deadline - now))
        if seconds != left { seconds = left }
    }
    func contacts(_ count: Int, now: TimeInterval) {
        advance(now: now)
        guard active else { return }
        if count != touches { touches = count }
        if count > peakTouches { peakTouches = count }
    }
    func lookup(now: TimeInterval) {
        advance(now: now)
        if active { lookupRequests += 1 }
    }
    func receive(_ event: NSEvent, now: TimeInterval) {
        advance(now: now)
        guard active else { return }
        switch event.type {
        case .magnify:
            scale = min(2, max(0.4, scale * (1 + event.magnification)))
            last = .magnify
        case .rotate:
            angle += Double(event.rotation)
            last = .rotate
        case .smartMagnify:
            scale = scale > 1.01 ? 1 : 1.6
            last = .smartZoom
        case .swipe: last = .navigation
        case .scrollWheel: last = .scroll
        case .leftMouseDown, .rightMouseDown: last = .click
        case .leftMouseDragged: last = .drag
        case .pressure:
            stage = event.stage
            peakStage = max(peakStage, event.stage)
            pressure = Double(event.pressure)
            transition = Double(event.stageTransition)
            last = .pressure
        default: break
        }
    }
}

@MainActor
final class GesturePad: NSView {
    weak var check: WindowProbe?
    override init(frame: CGRect) {
        super.init(frame: frame)
        allowedTouchTypes = .indirect
        wantsRestingTouches = true
        pressureConfiguration = NSPressureConfiguration(pressureBehavior: .primaryDeepClick)
    }
    @available(*, unavailable) required init?(coder: NSCoder) { nil }

    private func read(_ event: NSEvent) {
        check?.receive(event, now: ProcessInfo.processInfo.systemUptime)
    }
    private func count(_ event: NSEvent) {
        guard check?.active == true else { return }
        check?.contacts(event.touches(matching: .touching, in: self).count, now: ProcessInfo.processInfo.systemUptime)
    }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func touchesBegan(with event: NSEvent) { count(event) }
    override func touchesMoved(with event: NSEvent) { count(event) }
    override func touchesEnded(with event: NSEvent) { count(event) }
    override func touchesCancelled(with event: NSEvent) { count(event) }
    override func pressureChange(with event: NSEvent) { read(event) }
    override func quickLook(with event: NSEvent) {
        check?.lookup(now: ProcessInfo.processInfo.systemUptime)
    }
    override func magnify(with event: NSEvent) { read(event) }
    override func rotate(with event: NSEvent) { read(event) }
    override func smartMagnify(with event: NSEvent) { read(event) }
    override func swipe(with event: NSEvent) { read(event) }
    override func scrollWheel(with event: NSEvent) { read(event) }
    override func mouseDown(with event: NSEvent) { read(event) }
    override func rightMouseDown(with event: NSEvent) { read(event) }
    override func mouseDragged(with event: NSEvent) { read(event) }
}

private struct PadSurface: NSViewRepresentable {
    let check: WindowProbe
    func makeNSView(context: Context) -> GesturePad { GesturePad(frame: .zero) }
    func updateNSView(_ pad: GesturePad, context: Context) { pad.check = check }
}

struct WindowProbePanel: View {
    let check: WindowProbe
    @Environment(\.dismiss) private var dismiss
    private var now: TimeInterval { ProcessInfo.processInfo.systemUptime }

    var body: some View {
        VStack(alignment: .leading, spacing: 15) {
            HStack {
                Text("窗口手势测试").font(.title2.bold())
                Spacer()
                Badge(title: check.active ? "还剩 \(check.seconds) 秒" : "检测结束",
                      tint: check.active ? Theme.teal : .secondary)
            }
            Text("将指针移入蓝色区域，再缩放、旋转或用力点按。这里仅显示该窗口实际收到的事件，无需开启全局监听。")
                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            ZStack {
                RoundedRectangle(cornerRadius: 14).fill(Theme.blue.opacity(0.08))
                Circle().stroke(Theme.blue.opacity(0.14), lineWidth: 2).frame(width: 120, height: 120)
                Image(systemName: "paperplane.fill").font(.system(size: 42, weight: .medium))
                    .rotationEffect(.degrees(-check.angle))
                    .scaleEffect(check.scale)
                    .foregroundStyle(Theme.blue)
                if check.active { PadSurface(check: check) }
            }
            .frame(height: 188)
            .overlay(alignment: .bottomTrailing) {
                Text(check.last?.rawValue ?? "等待操作").font(.callout)
                    .foregroundStyle(.secondary).padding(12).allowsHitTesting(false)
            }
            HStack {
                Label(String(format: "缩放 %.2f×", check.scale), systemImage: "plus.magnifyingglass")
                Spacer()
                Label(String(format: "旋转 %.1f°", check.angle), systemImage: "rotate.left")
                Spacer()
                Label("触点 \(check.touches) · 最多 \(check.peakTouches)", systemImage: "hand.point.up.left")
            }.monospacedDigit()
            Divider()
            HStack {
                Text("压力 \(check.stage) 段 · 最高 \(check.peakStage) 段")
                Spacer()
                Text(String(format: "压力值 %.2f    过渡 %.2f", check.pressure, check.transition)).monospacedDigit()
            }
            ProgressView(value: min(1, max(0, check.pressure))).tint(Theme.teal)
            HStack {
                Text("收到 \(check.lookupRequests) 次查询请求").font(.callout).foregroundStyle(.secondary)
                Spacer()
                Button("重新测试") { check.start(now: now) }
                Button("完成") { dismiss() }.keyboardShortcut(.cancelAction).buttonStyle(.borderedProminent)
            }
        }
        .padding(24).frame(width: 520)
        .background(Theme.background)
        .onAppear { check.start(now: now) }
        .onDisappear { check.stop() }
    }
}
