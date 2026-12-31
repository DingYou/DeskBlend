import Foundation
import IOKit.hidsystem
import Observation

enum PointerCapture { case waiting, held, failed, permissionDenied, secureInput, lostFocus }
enum PointerFocus { case current, previous, other }

/// Ignore incidental motion on the receiving Mac. Opposite deltas cancel,
/// while a single deliberate move must win even after jitter.
private struct ReceiverMotion {
    private var samples: [(time: TimeInterval, delta: CGPoint)] = []
    private var displacement = CGPoint.zero

    mutating func takesControl(_ delta: CGPoint, at time: TimeInterval) -> Bool {
        if delta.distanceSquared(to: .zero) >= 16 { return true }
        if let last = samples.last, time < last.time { self = Self() }
        while let first = samples.first, first.time + 0.05 < time || samples.count >= 512 {
            displacement = displacement - samples.removeFirst().delta
        }
        samples.append((time, delta))
        displacement = displacement + delta
        return displacement.distanceSquared(to: .zero) >= 16
    }
}

@MainActor
protocol InputDevice: AnyObject {
    func park() -> PointerCapture
    var pointerFocus: PointerFocus { get }
    func maintainAnchor() -> Bool
    var keyboard: any KeyboardDevice { get }
    /// When restoring a previous app asynchronously, report when it is frontmost.
    @discardableResult func restore(to target: CGPoint?) -> (() -> Bool)?
    func post(_ frame: InputFrame, at position: CGPoint) -> Bool
    func actual(_ predicted: CGPoint) -> CGPoint
    func locatePointer()
    func dismissPointerLocator()
    func haptic()
}

enum InputRole: String {
    case local = "本机控制"
    case requesting = "请求接管"
    case reserved = "等待交接"
    case driving = "正在控制对端"
    case receiving = "由对端控制"
}

enum InputCommand: Codable, Equatable, Sendable {
    case keyboardReady(UUID, readyDuration: TimeInterval, lockShortcut: Int? = nil)
    case keyboard(UUID, UInt64, KeyboardState)
    case lockScreen(UUID, UInt64)
    case request(UUID, CGPoint)
    case accepted(UUID)
    case start(UUID)
    case event(UUID, UInt64, InputFrame)
    case pulse(UUID)
    case feedback(UUID)
    case stop(UUID, CGPoint?, reason: String? = nil)

    var id: UUID {
        switch self {
        case .keyboardReady(let id, _, _), .keyboard(let id, _, _), .lockScreen(let id, _): id
        case .request(let id, _), .accepted(let id), .start(let id), .pulse(let id),
             .feedback(let id), .stop(let id, _, _), .event(let id, _, _): id
        }
    }
}

/// Durations are relative to the local request or reservation, never peer time.
/// Repeated marks replace one entry, including during a long control session.
struct ControlTrace: Equatable {
    enum Mark: String, CaseIterable {
        case request = "请求"
        case accepted = "确认到达"
        case reserved = "预留"
        case activationRequested = "请求激活"
        case waiting = "等待固定"
        case activated = "激活通知"
        case front = "前台就绪"
        case lost = "失焦"
        case held = "固定成功"
        case started = "开始到达"
        case receiving = "受控就绪"
        case pulseSent = "心跳发出"
        case pulseArrived = "心跳到达"
        case pulseHandled = "心跳处理"
        case expired = "超时"
    }
    let origin: TimeInterval
    private(set) var marks: [Mark: Int] = [:]
    private(set) var queueMS = 0
    private(set) var lateMS = 0
    private var previousTick: TimeInterval?
    var reason = ""

    init(origin: TimeInterval) { self.origin = origin }
    mutating func mark(_ mark: Mark, at time: TimeInterval) {
        marks[mark] = Int((max(0, time - origin) * 1000).rounded())
    }
    mutating func receipt(_ mark: Mark, at time: TimeInterval, handled: TimeInterval) {
        self.mark(mark, at: time)
        queueMS = max(queueMS, Int(((handled - time) * 1000).rounded()))
    }
    mutating func tick(at time: TimeInterval) {
        lateMS = max(lateMS, Int(((time - (previousTick ?? origin) - 0.05) * 1000).rounded()))
        previousTick = time
    }
    var description: String {
        let times = Mark.allCases.compactMap { mark in
            marks[mark].map { "\(mark.rawValue) +\($0)" }
        }.joined(separator: " · ")
        return "\(reason)（毫秒）\n\(times)\n控制消息最长排队 \(queueMS) · 定时检查最大迟到 \(lateMS)"
    }
}

/// At most one active owner. No source input is suppressed between request
/// and acceptance. The receiver waits for a final start before moving its
/// cursor. Every transition back to local goes through the same release path.
@Observable @MainActor
final class InputSession {
    private(set) var role: InputRole = .local
    private(set) var enabled = false
    private(set) var localCapture = true
    func setLocalCapture(_ allowed: Bool, now: TimeInterval) {
        guard allowed != localCapture else { return }
        localCapture = allowed
        receiverMotion = ReceiverMotion()
        if role == .driving || role == .requesting { stop(now: now, reason: .secure) }
        localKeys = InputLedger()
        localBrightnessKeys.removeAll()
        router.pause(now: now)
    }
    var resistance: CGFloat = 12
    var haptics = false
    var lockAllMacs = false
    var reverseVerticalScroll = false
    var reverseHorizontalScroll = false
    var speed: Double = 1
    @ObservationIgnored var send: (InputCommand) -> Void = { _ in }
    @ObservationIgnored var onProblem: (String) -> Void = { _ in }
    @ObservationIgnored var onDelivered: (InputFrame) -> Void = { _ in }
    @ObservationIgnored var onPosted: () -> TimeInterval? = { nil }
    @ObservationIgnored private var posting = TimingMetrics.Distribution()
    @ObservationIgnored private(set) var capturedAt: TimeInterval?
    @ObservationIgnored private var router = EdgeRouter()
    private var layout: DisplayLayout? { router.layout }
    @ObservationIgnored private var localKeys = InputLedger()
    @ObservationIgnored var keepsBrightnessKeys: () -> Bool = { false }
    @ObservationIgnored private var localBrightnessKeys = Set<UInt16>()
    @ObservationIgnored private var injected = InputLedger()
    @ObservationIgnored private var receiverMotion = ReceiverMotion()
    @ObservationIgnored private var pointerShake = PointerShake()
    @ObservationIgnored private var activeID: UUID?
    // Never use a peer-supplied request ID to bind local administrator consent.
    private(set) var receptionID: UUID?
    @ObservationIgnored var allowsTakeover: () -> Bool = { true }
    // Neither endpoint may start a new handoff against a superseded layout.
    @ObservationIgnored var displayChangePending = false
    @ObservationIgnored private var retired: [UUID] = []
    @ObservationIgnored private var lastLive: TimeInterval = 0
    @ObservationIgnored private var lastPulse: TimeInterval = 0
    @ObservationIgnored private var position = CGPoint.zero
    @ObservationIgnored private var counter: UInt64 = 0
    @ObservationIgnored private var forcePressed = false
    @ObservationIgnored private var awaitingPointer = false
    @ObservationIgnored private var preparingStart = false
    @ObservationIgnored private var plainEdgeRequest = false
    @ObservationIgnored private var drivingSince: TimeInterval?
    @ObservationIgnored private var trace = ControlTrace(origin: 0)
    @ObservationIgnored private var expiredSession: (id: UUID, time: TimeInterval, record: UUID)?
    private(set) var lastTimeout: ControlTrace?
    private(set) var history: [ControlRecord] = []
    private let device: any InputDevice
    let keyboard: KeyboardSync

    init(device: any InputDevice) {
        self.device = device
        keyboard = KeyboardSync(device: device.keyboard)
        keyboard.send = { [weak self] in self?.send($0) }
    }
    func configure(layout: DisplayLayout?, enabled: Bool, now: TimeInterval, readyDuration: TimeInterval = 0,
                   reason: ControlEnd = .layout) {
        let ready = enabled && layout?.valid == true
        guard ready != self.enabled || layout != self.layout else { return }
        stop(now: now, reason: reason)
        router = EdgeRouter(layout: layout)
        let changed = self.enabled != ready
        self.enabled = ready
        if changed { keyboard.configure(enabled: ready, readyDuration: readyDuration) }
        localKeys = InputLedger()
        router.pause(now: now)
    }
    func takeOver(now: TimeInterval) {
        guard let layout else { return }
        request(layout.remote.mainCenter, now: now)
    }

    var canSendCapsPress: Bool { enabled && role == .driving }

    func sendCapsPress(_ action: CapsLockPress.Result = .tap, now: TimeInterval) {
        expireIfNeeded(now)
        guard canSendCapsPress, holdPointer(now: now) else { return }
        plainEdgeRequest = false
        keyboard.press(action, now: now)
    }
    private func request(_ point: CGPoint, now: TimeInterval, fromEdge: Bool = false) {
        guard enabled, !displayChangePending, localCapture, allowsTakeover(), role == .local, localKeys.neutral,
              layout?.remote.contains(point) == true else { return }
        plainEdgeRequest = fromEdge
        let id = UUID()
        activeID = id
        role = .requesting
        trace = ControlTrace(origin: now)
        trace.mark(.request, at: now)
        lastLive = now
        send(.request(id, point))
    }

    /// Return true to suppress the physical event on this Mac.
    func local(_ frame: InputFrame, at point: CGPoint, now: TimeInterval, captured: TimeInterval? = nil) -> Bool {
        guard localCapture else { return false }
        // A remote lock can return control before the user releases Q.
        if frame.isLockPress(repeated: true) { return true }
        if case .media(let code, let down, let repeated) = frame.action,
           code == UInt16(NX_KEYTYPE_BRIGHTNESS_UP) || code == UInt16(NX_KEYTYPE_BRIGHTNESS_DOWN) {
            if !down, localBrightnessKeys.remove(code) != nil { return false }
            if down && !repeated {
                if role == .driving && keepsBrightnessKeys() { localBrightnessKeys.insert(code) }
                else { localBrightnessKeys.remove(code) }
            }
            if localBrightnessKeys.contains(code) { return false }
        }
        guard enabled, frame.valid else { return false }
        expireIfNeeded(now)
        if lockAllMacs && frame.isLockPress(repeated: false) {
            // Release any forwarded modifiers, then let macOS handle the physical shortcut locally.
            if role != .local { stop(now: now, reason: .locked) }
            if !keyboard.requestLock() { onProblem("对端暂不支持联动锁屏或输入共享未就绪，本次仅锁本机。") }
            return false
        }
        if role == .driving, let activeID {
            switch frame.action {
            case .move(_, nil, _): break
            default: plainEdgeRequest = false
            }
            // The event tap can run before applicationDidResignActive. No
            // physical input may slip through once the pointer is unbound.
            guard holdPointer(now: now) else { return true }
            let current = keyboard.state ?? KeyboardState(ascii: true, capsLock: false)
            guard var frame = current.forwarding(frame) else { return true }
            if case .wheel(var wheel) = frame.action, reverseVerticalScroll || reverseHorizontalScroll {
                wheel.reverseMouseScroll(vertical: reverseVerticalScroll, horizontal: reverseHorizontalScroll)
                frame = InputFrame(.wheel(wheel), flags: frame.flags)
            }
            counter &+= 1
            capturedAt = captured ?? now
            defer { capturedAt = nil }
            send(.event(activeID, counter, frame))
            return true
        }
        if role == .requesting {
            if case .move(_, nil, _) = frame.action { return false }
            if frame.isIntentional { stop(now: now, reason: .localInput) }
        } else if role == .receiving, case .move(let delta, nil, _) = frame.action, delta != .zero {
            guard receiverMotion.takesControl(delta, at: captured ?? now) else { return true }
            stop(now: now, reason: .localInput)
        } else if (role == .receiving || role == .reserved) && frame.isIntentional {
            stop(now: now, reason: .localInput)
        }
        guard role == .local else { return false }
        switch frame.action {
        case .key, .media, .button: keyboard.resumeInput(now: now)
        default: break
        }
        localKeys.apply(frame, now: now)
        if case .move(let delta, nil, _) = frame.action, localKeys.neutral,
           frame.flags & 0x9e0000 == 0,
           let crossing = router.push(at: point, by: delta, resistance: resistance, now: now, captured: captured) {
            request(crossing.target, now: now, fromEdge: true)
        }
        return false
    }

    func receive(_ command: InputCommand, now: TimeInterval, arrived: TimeInterval? = nil,
                 originalMoves: [InputCommand] = []) {
        let arrival = min(now, arrived ?? now)
        let receipt: ControlTrace.Mark? = switch command {
        case .accepted: .accepted
        case .start: .started
        case .pulse: .pulseArrived
        default: nil
        }
        if let receipt {
            if activeID == command.id {
                trace.receipt(receipt, at: arrival, handled: now)
            } else if let expiredSession, expiredSession.id == command.id, now - expiredSession.time <= 4 {
                // The watchdog may win the race with an already buffered batch.
                // Complete the diagnostic without advancing an expired session.
                lastTimeout?.receipt(receipt, at: arrival, handled: now)
                if let lastTimeout, let index = history.firstIndex(where: { $0.id == expiredSession.record }),
                   history[index].queueMS < lastTimeout.queueMS {
                    history[index].queueMS = lastTimeout.queueMS
                }
                return
            }
        }
        expireIfNeeded(now)
        if case .keyboardReady(let peer, let duration, let lockShortcut) = command {
            if enabled { keyboard.connect(peer, readyDuration: duration, lockShortcut: lockShortcut) }
            return
        }
        if case .keyboard(let id, let version, let state) = command {
            if enabled { keyboard.receive(id, version: version, state: state, now: now) }
            return
        }
        if case .lockScreen(let id, let sequence) = command {
            guard enabled, now - arrival <= 0.85, keyboard.acceptLock(id, sequence: sequence) else { return }
            if role != .local { stop(now: now, reason: .locked) }
            let point = device.actual(position)
            guard device.post(.lockShortcut(.down), at: point), device.post(.lockShortcut(.up), at: point)
            else { onProblem("未能向本机投递锁屏快捷键。"); return }
            return
        }
        let id = command.id
        if case .request(let pointID, let at) = command {
            guard now - arrival <= 0.85, enabled, !displayChangePending, role == .local,
                  localKeys.neutral, !retired.contains(pointID),
                  at.bounded, layout?.local.contains(at) == true else {
                send(.stop(pointID, nil, reason: ControlEnd.unavailable.wireValue))
                return
            }
            role = .reserved
            trace = ControlTrace(origin: arrival)
            trace.receipt(.reserved, at: arrival, handled: now)
            activeID = pointID
            lastLive = arrival
            position = at
            send(.accepted(pointID))
            return
        }
        guard enabled, let layout, activeID == id else { return }
        switch command {
        case .request, .keyboardReady, .keyboard, .lockScreen: break
        case .accepted:
            guard role == .requesting, !awaitingPointer else { return }
            beginAcceptedControl(id, now: now)
        case .start:
            guard role == .reserved else { return }
            receptionID = UUID()
            role = .receiving
            lastLive = arrival
            lastPulse = now
            counter = 0
            router.pause(now: now)
            let move = InputFrame(.move(delta: .zero, drag: nil, pressure: 0))
            guard device.post(move, at: position) else { deliveryFailed(now); return }
            trace.mark(.receiving, at: now)
        case .event(_, let index, let input):
            guard role == .receiving, index > counter else { return }
            guard input.valid else { deliveryFailed(now); return }
            let actual = device.actual(position)
            if layout.local.contains(actual) { position = actual }
            if let first = originalMoves.first, !safeToCombine(input, first: first, layout: layout) {
                for move in originalMoves { receive(move, now: now, arrived: arrival) }
                return
            }
            counter = index
            deliver(input, layout: layout, now: now, arrived: arrival)
        case .pulse:
            if role == .driving || role == .receiving {
                trace.mark(.pulseHandled, at: now)
                lastLive = max(lastLive, arrival)
            }
        case .feedback:
            if role == .driving && haptics { device.haptic() }
        case .stop(_, let point, let wireReason):
            let validPoint = point.flatMap { layout.local.contains($0) ? $0 : nil }
            let reason = validPoint == nil ? (wireReason.flatMap(ControlEnd.init(wireValue:)) ?? .peer) : .edge
            stop(now: now, reason: reason, notify: false, destination: validPoint)
        }
    }

    // Combined moves are monotone on each axis. Both endpoints must stay
    // inside the same display, clear of the seam's 1.5-point capture zone.
    // At an edge, count only the original pushes that actually reached it.
    private func safeToCombine(_ input: InputFrame, first: InputCommand, layout: DisplayLayout) -> Bool {
        guard injected.neutral, case .event(_, let index, _) = first, index > counter,
              case .move(let delta, nil, _) = input.action else { return false }
        let end = position + CGPoint(x: delta.x * speed, y: delta.y * speed)
        return layout.local.contains { monitor in
            let interior = monitor.rect.insetBy(dx: 2, dy: 2)
            return interior.hasPoint(position) && interior.hasPoint(end)
        }
    }

    private func deliver(_ input: InputFrame, layout: DisplayLayout, now: TimeInterval, arrived: TimeInterval) {
        if case .move(let delta, let drag, _) = input.action {
            let diff = CGPoint(x: delta.x * speed, y: delta.y * speed)
            let next = layout.local.constrained(position + diff, from: position)
            if drag == nil, injected.neutral,
               let edge = router.push(at: next, by: diff, resistance: resistance, now: now) {
                stop(now: now, reason: .edge, destination: edge.target)
                return
            }
            position = next
        }
        guard device.post(input, at: position) else { deliveryFailed(now); return }
        if let elapsed = onPosted() { posting.record(seconds: elapsed) }
        injected.apply(input, now: now)
        switch input.action {
        case .move(let delta, nil, _) where injected.neutral:
            // A busy main thread can dispatch several slow moves back-to-back.
            if pointerShake.push(delta, at: arrived) { device.locatePointer() }
        case .gesture(let g) where g.kind == .contacts && injected.neutral:
            break // Single-finger tracking can send contacts between mouse moves.
        default:
            resetPointerLocator()
        }
        onDelivered(input)
        if case .gesture(let g) = input.action, g.kind == .pressure, let activeID {
            let pressed = (g.fields[143] ?? 0) >= 2 && !g.isTerminal
            if pressed && !forcePressed { send(.feedback(activeID)) }
            forcePressed = pressed
        }
    }

    private func resetPointerLocator() {
        pointerShake = PointerShake()
        device.dismissPointerLocator()
    }

    private func deliveryFailed(_ now: TimeInterval) {
        stop(now: now, reason: .delivery)
        onProblem("目标端未能重建输入，请检查事件权限和手势接口。")
    }

    func activationRequested(now: TimeInterval) {
        if role == .requesting && awaitingPointer { trace.mark(.activationRequested, at: now) }
    }

    func activationChanged(active: Bool, frontmost: Bool, now: TimeInterval) {
        guard activeID != nil else { return }
        if !active {
            trace.mark(.lost, at: now)
            if role == .driving || (role == .requesting && awaitingPointer) { stop(now: now, reason: .focus) }
            return
        }
        guard role == .requesting, awaitingPointer, let id = activeID else { return }
        trace.mark(.activated, at: now)
        if frontmost { trace.mark(.front, at: now) }
        expireIfNeeded(now)
        guard enabled, activeID == id, frontmost else { return }
        startDriving(id, now: now)
    }

    // AppKit activation can complete on a later run loop turn. The original
    // request deadline still applies and input stays local until capture.
    private func beginAcceptedControl(_ id: UUID, now: TimeInterval) {
        guard localKeys.neutral else { stop(now: now, reason: .localInput); return }
        // park() may activate DeskBlend and change the current input source.
        let before = ProcessInfo.processInfo.systemUptime
        keyboard.poll(now: now, driving: false, force: true)
        let ready = now + (ProcessInfo.processInfo.systemUptime - before)
        expireIfNeeded(ready)
        guard activeID == id, role == .requesting else { return }
        awaitingPointer = true
        startDriving(id, now: ready)
    }

    private func startDriving(_ id: UUID, now: TimeInterval) {
        guard !preparingStart else { return }
        let before = ProcessInfo.processInfo.systemUptime
        let capture = device.park()
        // Activation may run callbacks synchronously, or finish after the deadline.
        let finished = now + (ProcessInfo.processInfo.systemUptime - before)
        expireIfNeeded(finished)
        guard activeID == id, role == .requesting, awaitingPointer else { return }
        if capture == .waiting {
            if trace.marks[.waiting] == nil { trace.mark(.waiting, at: now) }
            return
        }
        if capture == .secureInput { stop(now: finished, reason: .secure); return }
        if capture == .permissionDenied {
            stop(now: finished, reason: .permission)
            onProblem("输入权限暂不可用，已取消交接。")
            return
        }
        guard capture != .lostFocus, device.pointerFocus == .current else {
            stop(now: finished, reason: .focus)
            return
        }
        guard capture == .held, device.maintainAnchor() else {
            stop(now: finished, reason: .anchor)
            onProblem("未能隐藏并固定本机指针，已取消交接。")
            return
        }
        preparingStart = true
        defer { preparingStart = false }
        keyboard.beginDriving(now: finished)
        let ready = now + (ProcessInfo.processInfo.systemUptime - before)
        expireIfNeeded(ready)
        guard activeID == id, role == .requesting else { return }
        guard device.pointerFocus == .current else { stop(now: ready, reason: .focus); return }
        guard holdPointer(now: ready) else { return }
        trace.mark(.held, at: ready)
        awaitingPointer = false
        drivingSince = ready
        role = .driving
        lastLive = ready
        lastPulse = ready
        counter = 0
        send(.start(id))
    }

    private func holdPointer(now: TimeInterval) -> Bool {
        guard device.maintainAnchor() else {
            guard device.pointerFocus == .current else { stop(now: now, reason: .focus); return false }
            stop(now: now, reason: .anchor)
            onProblem("本机指针固定已失效，控制权已返回。可再次跨屏。")
            return false
        }
        return true
    }

    func tick(now: TimeInterval) {
        if activeID != nil { trace.tick(at: now) }
        expireIfNeeded(now)
        _ = localKeys.expireGestures(now: now)
        if awaitingPointer, let activeID { startDriving(activeID, now: now); return }
        if role == .driving && !holdPointer(now: now) { return }
        if let activeID, role == .driving || role == .receiving, now - lastPulse >= 0.25 {
            lastPulse = now
            trace.mark(.pulseSent, at: now)
            send(.pulse(activeID))
        }
        if role == .receiving {
            for release in injected.expireGestures(now: now) { _ = device.post(release, at: position) }
        }
        if enabled { keyboard.poll(now: now, driving: role == .driving) }
    }
    private func expireIfNeeded(_ now: TimeInterval) {
        guard activeID != nil else { return }
        let limit: TimeInterval = (role == .reserved || role == .requesting) ? 0.85 : 1.4
        if now - lastLive > limit {
            let reason: ControlEnd = switch role {
            case .requesting where awaitingPointer: .captureTimeout
            case .requesting: .acceptanceTimeout
            case .reserved: .startTimeout
            default: .heartbeatTimeout
            }
            trace.reason = reason.rawValue
            trace.mark(.expired, at: now)
            stop(now: now, reason: reason)
            onProblem(reason.rawValue + "，已返回本机。可再次跨屏。")
        }
    }

    private func retryDelay(after reason: ControlEnd, now: TimeInterval) -> TimeInterval {
        // Shorten only the gate for a new edge push. Never recapture or
        // reactivate on a timer, a manual takeover or ambiguous focus.
        guard plainEdgeRequest else { return 0.32 }
        if reason == .anchor { return 0.15 }
        if reason == .focus, let drivingSince, now <= drivingSince + 0.15,
           trace.marks[.activationRequested] != nil, device.pointerFocus == .previous { return 0.08 }
        return 0.32
    }

    func stop(now: TimeInterval, reason: ControlEnd = .manual, notify: Bool = true,
              destination: CGPoint? = nil) {
        let delay = retryDelay(after: reason, now: now)
        plainEdgeRequest = false
        drivingSince = nil
        let previous = role
        let id = activeID
        activeID = nil
        receptionID = nil
        role = .local
        receiverMotion = ReceiverMotion()
        forcePressed = false
        counter = 0
        router.pause(now: now, duration: delay)
        if let id {
            trace.tick(at: now)
            let record = ControlRecord(role: previous, reason: reason, trace: trace, now: now, posting: posting)
            if trace.marks[.expired] != nil {
                expiredSession = (id, now, record.id)
                lastTimeout = trace
            }
            history.insert(record, at: 0)
            posting = TimingMetrics.Distribution()
            if history.count > 30 { history.removeLast() }
            retired.append(id)
            if retired.count > 64 { retired.removeFirst() }
        }
        if previous == .receiving {
            resetPointerLocator()
            if destination != nil { keyboard.poll(now: now, driving: false, force: true) }
            for release in injected.releaseAll() { _ = device.post(release, at: position) }
        } else if previous == .driving || awaitingPointer {
            awaitingPointer = false
            let active = device.restore(to: destination)
            if destination != nil { keyboard.returnToLocal(now: now, afterActivation: active) }
        }
        if let id, notify { send(.stop(id, destination, reason: reason.wireValue)) }
    }
}
