import Foundation

package enum LoginSurface: String, Codable, Sendable {
    case locked, loginWindow

    package var title: String { self == .locked ? "锁屏" : "登录窗口" }
}

package struct LoginOffer: Codable, Equatable, Sendable {
    package let id: UUID
    package let surface: LoginSurface

    package init(surface: LoginSurface) {
        id = UUID()
        self.surface = surface
    }
}

/// No strings, held keys, shortcuts, paste, synthetic gestures or global commands.
package enum LoginAction: Codable, Equatable, Sendable {
    case key(UInt16, UInt8)
    case pointer(Double, Double, click: Bool)

    package var valid: Bool {
        switch self {
        case .key(let key, let flags):
            guard flags <= 7 else { return false } // Shift, Option and Caps Lock only.
            switch key {
            case 0...51, 65, 67, 69, 75, 76, 78, 81...89, 91, 92, 93...95, 117, 123...126:
                return true
            default: return false
            }
        case .pointer(let x, let y, _): return (0...1).contains(x) && (0...1).contains(y)
        }
    }
    package var submits: Bool {
        if case .key(let code, _) = self { return code == 36 || code == 76 }
        return false
    }
    var isMove: Bool {
        if case .pointer(_, _, false) = self { return true }
        return false
    }
}

/// Optional on the existing stop record. No input values or free-form text.
package enum LoginStopReason: String, Codable, Sendable {
    case localActivity, unavailable, expired, timeout, rejected, posting, focus, submitted
}

package enum LoginMessage: Codable, Equatable, Sendable {
    case offer(LoginOffer?)
    case open(UUID, UUID)
    case ready(UUID)
    case action(UUID, UInt64, LoginAction)
    case ping(UUID)
    case pong(UUID)
    case stop(UUID, reason: LoginStopReason? = nil)

    package var toReceiver: Bool {
        switch self {
        case .open, .action, .ping, .stop: true
        default: false
        }
    }
}

package enum LoginTiming {
    package static let timeout: TimeInterval = 2
    package static let idle: TimeInterval = 30
    package static let maximum: TimeInterval = 90
    static let interval: TimeInterval = 0.45
    static let cooldown: TimeInterval = 5
}
