import Foundation

/// Local observations with optional peer-provided stop reasons. Legacy stop
/// messages without a reason remain represented as an unknown peer stop.
enum ControlEnd: String {
    case manual = "手动返回"
    case stopped = "停止共享"
    case emergency = "紧急停止"
    case edge = "推边返回"
    case peer = "对端结束（原因未知）"
    case localInput = "本机输入"
    case focus = "主控失焦"
    case anchor = "指针固定失败"
    case permission = "输入权限不可用"
    case secure = "安全输入"
    case filter = "输入过滤器失效"
    case filterTimeout = "输入过滤器超时"
    case gesture = "手势解析失败"
    case delivery = "输入投递失败"
    case layout = "显示器或布局变化"
    case disconnected = "连接中断"
    case unavailable = "输入共享未就绪"
    case locked = "锁定或桌面不可用"
    case restricted = "切换输入模式"
    case captureTimeout = "等待固定本机指针超时"
    case acceptanceTimeout = "等待对端确认接管超时"
    case startTimeout = "等待对端开始控制超时"
    case heartbeatTimeout = "控制心跳超时"

    /// Stable protocol values. The display text above may change independently.
    var wireValue: String {
        switch self {
        case .manual: "manual"
        case .stopped: "stopped"
        case .emergency: "emergency"
        case .edge: "edge"
        case .peer: "peer"
        case .localInput: "localInput"
        case .focus: "focus"
        case .anchor: "anchor"
        case .permission: "permission"
        case .secure: "secure"
        case .filter: "filter"
        case .filterTimeout: "filterTimeout"
        case .gesture: "gesture"
        case .delivery: "delivery"
        case .layout: "layout"
        case .disconnected: "disconnected"
        case .unavailable: "unavailable"
        case .locked: "locked"
        case .restricted: "restricted"
        case .captureTimeout: "captureTimeout"
        case .acceptanceTimeout: "acceptanceTimeout"
        case .startTimeout: "startTimeout"
        case .heartbeatTimeout: "heartbeatTimeout"
        }
    }

    init?(wireValue: String) {
        switch wireValue {
        case "manual": self = .manual
        case "stopped": self = .stopped
        case "emergency": self = .emergency
        case "edge": self = .edge
        case "peer": self = .peer
        case "localInput": self = .localInput
        case "focus": self = .focus
        case "anchor": self = .anchor
        case "permission": self = .permission
        case "secure": self = .secure
        case "filter": self = .filter
        case "filterTimeout": self = .filterTimeout
        case "gesture": self = .gesture
        case "delivery": self = .delivery
        case "layout": self = .layout
        case "disconnected": self = .disconnected
        case "unavailable": self = .unavailable
        case "locked": self = .locked
        case "restricted": self = .restricted
        case "captureTimeout": self = .captureTimeout
        case "acceptanceTimeout": self = .acceptanceTimeout
        case "startTimeout": self = .startTimeout
        case "heartbeatTimeout": self = .heartbeatTimeout
        default: return nil
        }
    }
}

struct ControlRecord: Identifiable {
    let id = UUID()
    let ended = Date()
    let role: InputRole
    let reason: ControlEnd
    let durationMS: Int
    let handoffMS: Int?
    let lateMS: Int
    var queueMS: Int
    let posting: TimingMetrics.Distribution

    init(role: InputRole, reason: ControlEnd, trace: ControlTrace, now: TimeInterval,
         posting: TimingMetrics.Distribution) {
        self.role = role
        self.reason = reason
        durationMS = Int((max(0, now - trace.origin) * 1000).rounded())
        handoffMS = trace.marks[.held] ?? trace.marks[.receiving]
        lateMS = trace.lateMS
        queueMS = trace.queueMS
        self.posting = posting
    }
}
