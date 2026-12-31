import AppKit
@preconcurrency import ApplicationServices
import GestureBridge

import LoginKit

typealias ControlAccess = LoginKit.ControlAccess

struct Permissions: Equatable {
    var listen: Bool
    var post: Bool
    var targets: Bool
    var secure: Bool

    var canReceive: Bool { listen && post && targets }
    var ready: Bool { canReceive && !secure }

    // Preflight reports what this process can do. A false result after a
    // settings change does not necessarily mean the user denied the request.
    var missing: [String] {
        var names: [String] = []
        if !listen { names.append("输入监听") }
        if !post { names.append("事件投递") }
        if !targets { names.append(ControlAccess.current.rawValue) }
        return names
    }

    var issue: String? {
        if secure { return "安全输入生效，本机暂停捕获" }
        let names = missing
        return names.isEmpty ? nil : names.joined(separator: "、") + "尚未生效"
    }

    static func current() -> Self {
        Self(listen: CGPreflightListenEventAccess(), post: CGPreflightPostEventAccess(),
             targets: ControlAccess.check(prompt: false), secure: DBIsSecureInput())
    }

    /// Scheduled preflights only. Secure input is sampled again on MainActor
    /// when applying the result. Explicit grants and handoffs use current().
    @concurrent static func preflight(_ metrics: TimingMetrics?) async -> Self {
        let start = ProcessInfo.processInfo.systemUptime
        let value = Self(listen: CGPreflightListenEventAccess(), post: CGPreflightPostEventAccess(),
                         targets: ControlAccess.check(prompt: false), secure: false)
        metrics?.record(.backgroundPermissions, from: start, to: ProcessInfo.processInfo.systemUptime)
        return value
    }
}

enum PermissionState { case allowed, needsReopen, missing }

/// A fresh process can see grants that the running process cannot use yet.
/// Return only the three preflight bits. Never use this result to enable input.
enum PermissionProbe {
    static let argument = "--permission-probe"
    // Reserve a range distinct from normal success and generic launch failures.
    private static let base: Int32 = 80

    static func encode(_ p: Permissions) -> Int32 {
        base + (p.listen ? 1 : 0) + (p.post ? 2 : 0) + (p.targets ? 4 : 0)
    }

    static func decode(_ code: Int32) -> Permissions? {
        guard (base...base + 7).contains(code) else { return nil }
        let bits = code - base
        return Permissions(listen: bits & 1 != 0, post: bits & 2 != 0, targets: bits & 4 != 0, secure: false)
    }

    @concurrent static func read() async -> Permissions? {
        guard Bundle.main.bundleIdentifier == "local.deskblend.DeskBlend",
              let executable = Bundle.main.executableURL, !Task.isCancelled else { return nil }
        let process = Process()
        process.executableURL = executable
        process.arguments = [argument]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
            let deadline = ContinuousClock.now + .seconds(3)
            while process.isRunning {
                guard ContinuousClock.now < deadline else { throw CancellationError() }
                try await Task.sleep(for: .milliseconds(40))
            }
            guard process.terminationReason == .exit else { return nil }
            return decode(process.terminationStatus)
        } catch {
            if process.isRunning { process.terminate() }
            return nil
        }
    }
}

enum FilterStatus: String {
    case idle = "待启用"
    case running = "正在过滤"
    case failed = "无法启用"
}

enum NetworkStatus: String {
    case idle = "未开启"
    case starting = "启动中"
    case browsing = "正在发现"
    case blocked = "访问受限"
    case failed = "暂不可用"
}
