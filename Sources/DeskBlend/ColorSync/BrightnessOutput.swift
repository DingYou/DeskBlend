import Foundation
import Synchronization

enum BrightnessIssue: String, Error, Sendable {
    case unavailable = "未找到可用的 DDC/CI 接口"
    case identity = "无法唯一匹配显示器和端口，已暂停"
    case noResponse = "DDC/CI 亮度查询无响应"
    case invalidResponse = "DDC/CI 返回的亮度数据无效"
    case calibration = "请先填写这块屏的最高亮度"
    case extended = "已跳过 HDR / EDR 屏幕"
    case manual = "亮度已被手动或其他软件调整"
    case writeFailed = "背光写入失败，已暂停"
    case unchanged = "补写后背光仍未变化，已暂停"
    case mismatch = "背光与目标不符，已暂停"
    case readbackTimeout = "写入后查询无响应，已暂停"
    case readbackInvalid = "写入后返回数据无效，已暂停"
    case restoreFailed = "未能安全恢复原亮度"
}

struct BrightnessPanelState: Identifiable, Equatable, Sendable {
    let screen: ColorScreen
    var id: String { screen.id }
    var target: Int
    var reading: Backlight?
    var current: Int? { reading?.current }
    var issue: BrightnessIssue?
    var failure: BrightnessWriteFailure?
}

/// Freeze the values from the failed operation, even if the source keeps changing.
struct BrightnessWriteFailure: Equatable, Sendable {
    let issue: BrightnessIssue
    let before: Backlight
    let expected: Backlight
    let actual: Backlight?
    let status: Int32?

    var detail: String {
        let readback = actual.map { "\($0.current)/\($0.maximum)" } ?? "无有效值"
        let code = status.map { String(format: " · 0x%08X", UInt32(bitPattern: $0)) } ?? ""
        return "原值 \(before.current) · 目标 \(expected.current)/\(expected.maximum) · 回读 \(readback)" + code
    }
}

private extension BrightnessPort {
    enum Verification {
        case verified
        case cancelled
        case failed(BrightnessWriteFailure)
    }

    func set(_ expected: Backlight, from before: Backlight, allowed: () -> Bool) -> Verification {
        var status: Int32?
        for _ in 1...2 {
            guard allowed() else { return .cancelled }
            switch write(expected.current, allowed) {
            case .sent: status = nil
            case .failed(let code): status = code
            case .cancelled: return .cancelled
            case .identity:
                return .failed(.init(issue: .identity, before: before, expected: expected, actual: nil, status: nil))
            }
            func fail(_ issue: BrightnessIssue, _ actual: Backlight? = nil) -> Verification {
                .failed(.init(issue: issue, before: before, expected: expected, actual: actual, status: status))
            }
            // A transport error doesn't prove the display ignored the command.
            // Retry the whole write (one Set or a pair) only after two
            // consecutive, valid readings still show the original level.
            for sample in 1...2 {
                if sample == 2 { Thread.sleep(forTimeInterval: 0.10) }
                switch read() {
                case .failure(.identity): return fail(.identity)
                case .failure(.noResponse): return fail(.readbackTimeout)
                case .failure: return fail(.readbackInvalid)
                case .success(let actual):
                    guard actual.valid else { return fail(.readbackInvalid) }
                    if actual == expected { return .verified }
                    guard actual == before else { return fail(.mismatch, actual) }
                }
            }
        }
        return .failed(.init(issue: status == nil ? .unchanged : .writeFailed,
                             before: before, expected: expected, actual: before, status: status))
    }
}

struct BrightnessDriver {
    private let access: BrightnessAccess
    private var attached: [ColorScreen] = []
    private var panel: ColorScreen?
    private var port: BrightnessPort?
    private var path: UInt64?
    private var original: Backlight?
    private var last: Backlight?
    private var issue: BrightnessIssue?
    private var failure: BrightnessWriteFailure?

    init(access: BrightnessAccess) { self.access = access }

    mutating func apply(_ screen: ColorScreen, attached: [ColorScreen], target: Int, curve: BrightnessCurve? = nil,
                        refresh: Bool = false, retry: Bool = false, nextLevel: ((Backlight, BrightnessCurve) -> Int)? = nil,
                        allowed: () -> Bool = { true }) -> BrightnessPanelState {
        var result = BrightnessPanelState(screen: screen, target: target)
        guard allowed() else { return result }
        if screen.extendedRange { result.issue = .extended; return result }
        guard let curve = curve ?? .estimate(for: screen), curve.valid else {
            result.issue = .calibration
            return result
        }
        if !retry, panel?.hardware == screen.hardware, issue == .manual || failure != nil {
            result.issue = issue
            result.failure = failure
            return result
        }
        if panel != screen || self.attached != attached || refresh || retry {
            let opened = access.open(screen, attached)
            let fresh = try? opened.get()
            // A sleeping port is not evidence of a different display. Drop
            // its handle but keep the last verified level for the same path.
            if panel?.hardware != screen.hardware || (fresh != nil && path != fresh?.path) || issue == .manual {
                original = nil
                last = nil
            }
            if let fresh { path = fresh.path }
            panel = screen
            self.attached = attached
            port = fresh
            issue = nil
            failure = nil
            if case .failure(let reason) = opened { issue = reason }
        }
        if let issue {
            result.issue = issue
            result.failure = failure
            return result
        }
        guard let port else { result.issue = .unavailable; return result }
        let reply = port.read()
        guard case .success(let reading) = reply, reading.valid else {
            if case .failure(let reason) = reply { issue = reason } else { issue = .invalidResponse }
            result.issue = issue
            return result
        }
        result.reading = reading
        if let last, last != reading {
            issue = .manual
            original = nil
            self.last = nil
            result.issue = issue
            return result
        }
        let units = nextLevel?(reading, curve) ?? curve.units(forNits: target, maximum: reading.maximum)
        guard allowed() else { return result }
        if units == reading.current {
            last = reading
            return result
        }
        if original == nil { original = reading }
        let expected = Backlight(current: units, maximum: reading.maximum)
        switch port.set(expected, from: reading, allowed: allowed) {
        case .verified:
            last = expected
            result.reading = expected
        case .cancelled:
            break
        case .failed(let error):
            // A newer target cannot make an unverified write safe. Only
            // explicit cancellation above may continue without a diagnostic.
            failure = error
            issue = error.issue
            result.issue = issue
            result.failure = error
            result.reading = nil
        }
        return result
    }

    mutating func restore(allowed: () -> Bool = { true }) -> BrightnessIssue? {
        let reading = original != nil && last != nil ? try? port?.read().get() : nil
        // A display read may have blocked while the desktop locked or a
        // new target superseded the restore. Keep ownership for that target.
        guard allowed() else { return nil }
        var reset = true
        defer { if reset { self = Self(access: access) } }
        guard let original, let last else {
            guard let failure else { return nil }
            return failure.actual == self.original ? nil : .restoreFailed
        }
        guard let port, let reading else { return .restoreFailed }
        guard reading == last else { return .manual }
        if reading == original { return nil }
        switch port.set(original, from: reading, allowed: allowed) {
        case .verified: return nil
        case .cancelled: reset = false; return nil
        case .failed: return .restoreFailed
        }
    }
}

/// One in-flight operation per screen. Samples replace the goal without
/// starving slow reads. Only a route/configuration change or pause cancels it.
final class BrightnessOutput: @unchecked Sendable {
    /// Decide in the panel's own units, after calibration and clipping.
    /// Keep a queued step if the new goal is farther along the same path.
    private struct Step {
        let from: Backlight
        let curve: BrightnessCurve
        let level: Int

        init(from: Backlight, curve: BrightnessCurve, target: Int) {
            self.from = from
            self.curve = curve
            let goal = curve.units(forNits: target, maximum: from.maximum)
            let limit = (from.maximum + 7) / 8
            level = min(from.current + limit, max(from.current - limit, goal))
        }

        func advances(toward target: Int) -> Bool {
            let goal = curve.units(forNits: target, maximum: from.maximum)
            return level > from.current ? goal >= level : goal <= level
        }
    }

    private struct Request: Sendable {
        let screen: ColorScreen
        let attached: [ColorScreen]
        let target: Int
        let curve: BrightnessCurve?
        let done: @MainActor @Sendable (BrightnessPanelState) -> Void

        func needsStep(after state: BrightnessPanelState) -> Bool {
            guard state.issue == nil, let reading = state.reading,
                  let curve = curve ?? .estimate(for: screen) else { return false }
            return curve.units(forNits: target, maximum: reading.maximum) != reading.current
        }
    }
    private let queue = DispatchQueue(label: "local.deskblend.backlight", qos: .utility)
    private let work = Mutex((id: UUID(), request: Request?.none))
    private var driver: BrightnessDriver

    init(access: BrightnessAccess) { driver = .init(access: access) }

    func pause() { work.withLock { $0 = (UUID(), nil) } }

    func apply(screen: ColorScreen, attached: [ColorScreen], target: Int, curve: BrightnessCurve? = nil,
               refresh: Bool = false, retry: Bool,
               done: @escaping @MainActor @Sendable (BrightnessPanelState) -> Void) {
        let request = Request(screen: screen, attached: attached, target: target, curve: curve, done: done)
        let id = work.withLock { pending -> UUID? in
            if !retry, !refresh, let prior = pending.request, prior.screen == screen,
               prior.attached == attached, prior.curve == curve {
                pending.request = request
                return nil
            }
            pending = (UUID(), request)
            return pending.id
        }
        if let id { queue.async { self.advance(id, refresh: refresh, retry: retry) } }
    }

    private func advance(_ id: UUID, refresh: Bool = false, retry: Bool = false) {
        guard let request = work.withLock({ $0.id == id ? $0.request : nil }) else { return }
        let next = DispatchTime.now() + .milliseconds(100)
        // Sample the goal after the DDC read and check it again on the bus.
        var step: Step?
        let state = driver.apply(request.screen, attached: request.attached, target: request.target,
                                 curve: request.curve, refresh: refresh, retry: retry, nextLevel: { reading, curve in
            let target = self.work.withLock { $0.request?.target ?? request.target }
            let next = Step(from: reading, curve: curve, target: target)
            step = next
            return next.level
        }, allowed: {
            self.work.withLock {
                guard $0.id == id, let latest = $0.request else { return false }
                return step?.advances(toward: latest.target) ?? true
            }
        })
        DispatchQueue.main.async { [self] in
            let progress = work.withLock { pending -> (Request, Bool)? in
                guard pending.id == id, let latest = pending.request else { return nil }
                let more = latest.needsStep(after: state)
                if !more { pending.request = nil }
                return (latest, more)
            }
            guard let (latest, more) = progress else { return }
            var visible = state
            visible.target = latest.target
            latest.done(visible)
            if more { queue.asyncAfter(deadline: next) { self.advance(id) } }
        }
    }

    func restore(done: @escaping @MainActor @Sendable (BrightnessIssue?) -> Void) {
        let id = UUID()
        work.withLock { $0 = (id, nil) }
        queue.async { [self] in
            guard work.withLock({ $0.id == id }) else { return }
            let issue = driver.restore(allowed: { self.work.withLock { $0.id == id } })
            DispatchQueue.main.async { [self] in
                guard work.withLock({ $0.id == id }) else { return }
                done(issue)
            }
        }
    }

    func finish() { queue.sync {} }
}
