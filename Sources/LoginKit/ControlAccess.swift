@preconcurrency import ApplicationServices

package enum ControlAccess: String, Sendable {
    case deviceControl = "设备控制"
    case allApplications = "所有目标应用"

    package static var current: Self {
        if #available(macOS 27.3, *) { return .allApplications }
        return .deviceControl
    }

    package var detail: String {
        switch self {
        case .deviceControl: "在「设备控制和数据访问」中允许 DeskBlend 控制这台 Mac。"
        case .allApplications: "检查「系统与App保护覆盖」中是否已允许「控制整台Mac和所有App」。"
        }
    }

    package func options(prompt: Bool) -> [String: Any] {
        var options: [String: Any] = [
            kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: prompt
        ]
        // On 27.3 a prompt-only check may succeed for just one application.
        // Earlier systems only have the process-wide permission.
        if #available(macOS 27.3, *), self == .allApplications {
            options[kAXTrustedCheckOptionTargetBundleIdentifier as String] = kAXTrustedCheckTargetAllApplications
        }
        return options
    }

    @discardableResult
    package static func check(prompt: Bool) -> Bool {
        AXIsProcessTrustedWithOptions(current.options(prompt: prompt) as CFDictionary)
    }
}
