import Foundation

enum GestureKind: String, CaseIterable, Codable {
    case spaces = "切换桌面"
    case vertical = "调度中心 / App 窗口"
    case pinch = "显示桌面 / App"
    case magnify = "双指缩放"
    case rotate = "旋转"
    case smartZoom = "智能缩放"
    case edge = "边缘手势"
    case pressure = "用力点按"
    case navigation = "翻页轻扫"
    case scroll = "滚动与惯性"
    case contacts = "触点"
    case series = "手势序列"
    case drag = "拖移"
    case click = "点按"
}

/// A diagnostic stores counts and categories only, never coordinates or keystrokes.
struct GestureProbe {
    private(set) var until: TimeInterval?
    private(set) var latest: GestureKind?
    private(set) var cancelled = 0
    private(set) var seen: Set<GestureKind> = []
    var isActive: Bool { until != nil }

    mutating func start(now: TimeInterval) {
        self = Self()
        until = now + 20
    }
    mutating func stop() { until = nil }
    mutating func advance(now: TimeInterval, allowed: Bool) {
        if !allowed || now >= (until ?? 0) { stop() }
    }
    mutating func record(_ gesture: GestureFrame) {
        guard isActive else { return }
        if gesture.phase & 8 != 0 { cancelled += 1 }
        mark(gesture.kind)
    }
    mutating func mark(_ kind: GestureKind) {
        guard isActive else { return }
        seen.insert(kind)
        if kind != .series && kind != .contacts { latest = kind }
    }
}
