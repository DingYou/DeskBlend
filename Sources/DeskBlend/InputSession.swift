import Foundation
import IOKit.hidsystem
import Observation

enum PointerCapture { case waiting, held, failed }

@MainActor
protocol InputDevice: AnyObject {
    func park() -> PointerCapture
    func maintainAnchor() -> Bool
    var keyboard: any KeyboardDevice { get }
    /// When restoring a previous app asynchronously, report when it is frontmost.
    @discardableResult func restore(to target: CGPoint?) -> (() -> Bool)?
    func post(_ frame: InputFrame, at position: CGPoint) -> Bool
    func actual(_ predicted: CGPoint) -> CGPoint
    func haptic()
}

@MainActor
protocol FileDragging: AnyObject {
    var enabled: Bool { get }
    func pressed()
    func releasedButton()
    func approach(_ point: CGPoint, layout: DisplayLayout)
    func prepare() -> FileOffer?
    func releaseSource(at: CGPoint) -> Bool
    func begin(_ offer: FileOffer, at point: CGPoint) -> Bool
    func update(at point: CGPoint, ended: Bool) -> Bool
    func cancel()
    func discard(_ id: UUID)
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
    case request(UUID, CGPoint, files: FileOffer? = nil)
    case accepted(UUID)
    case start(UUID)
    case event(UUID, UInt64, InputFrame)
    case pulse(UUID)
    case feedback(UUID)
    case stop(UUID, CGPoint?, files: FileOffer? = nil)

    var id: UUID {
        switch self {
        case .keyboardReady(let id, _, _), .keyboard(let id, _, _), .lockScreen(let id, _): id
        case .request(let id, _, _), .accepted(let id), .start(let id), .pulse(let id),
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
        if role == .driving || role == .requesting { stop(now: now) }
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
    @ObservationIgnored var onPosted: () -> Void = {}
    @ObservationIgnored private(set) var capturedAt: TimeInterval?
    @ObservationIgnored weak var dragging: (any FileDragging)?
    @ObservationIgnored private var outgoing: FileOffer?
    @ObservationIgnored private var incoming: FileOffer?
    @ObservationIgnored private var primaryHeld = false
    @ObservationIgnored private var layout: DisplayLayout?
    @ObservationIgnored private var router = EdgeRouter()
    @ObservationIgnored private var localKeys = InputLedger()
    @ObservationIgnored var keepsBrightnessKeys: () -> Bool = { false }
    @ObservationIgnored private var localBrightnessKeys = Set<UInt16>()
    @ObservationIgnored private var injected = InputLedger()
    @ObservationIgnored private var activeID: UUID?
    // Never use a peer-supplied request ID to bind local administrator consent.
    private(set) var receptionID: UUID?
    @ObservationIgnored var allowsTakeover: () -> Bool = { true }
    @ObservationIgnored private var retired: [UUID] = []
    @ObservationIgnored private var lastLive: TimeInterval = 0
    @ObservationIgnored private var lastPulse: TimeInterval = 0
    @ObservationIgnored private var position = CGPoint.zero
    @ObservationIgnored private var counter: UInt64 = 0
    @ObservationIgnored private var forcePressed = false
    @ObservationIgnored private var awaitingPointer = false
    @ObservationIgnored private var trace = ControlTrace(origin: 0)
    @ObservationIgnored private var expiredSession: (id: UUID, time: TimeInterval)?
    private(set) var lastTimeout: ControlTrace?
    private let device: any InputDevice
    let keyboard: KeyboardSync

    init(device: any InputDevice) {
        self.device = device
        keyboard = KeyboardSync(device: device.keyboard)
        keyboard.send = { [weak self] in self?.send($0) }
    }
    func configure(layout: DisplayLayout?, enabled: Bool, now: TimeInterval, readyDuration: TimeInterval = 0) {
        let ready = enabled && layout?.valid == true
        guard ready != self.enabled || layout != self.layout else { return }
        stop(now: now)
        self.layout = layout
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

    var canSendCapsPress: Bool { enabled && role == .driving && outgoing == nil }

    func sendCapsPress(_ action: CapsLockPress.Result = .tap, now: TimeInterval) {
        expireIfNeeded(now)
        guard canSendCapsPress else { return }
        keyboard.press(action, now: now)
    }
    private func request(_ point: CGPoint, now: TimeInterval, files: FileOffer? = nil) {
        guard enabled, localCapture, allowsTakeover(), role == .local, incoming == nil, layout?.remote.contains(point) == true,
              files == nil ? localKeys.neutral : localKeys.primaryOnly else { return }
        outgoing = files
        let id = UUID()
        activeID = id
        role = .requesting
        trace = ControlTrace(origin: now)
        trace.mark(.request, at: now)
        lastLive = now
        send(.request(id, point, files: files))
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
        guard enabled, let layout, frame.valid else { return false }
        expireIfNeeded(now)
        if lockAllMacs && frame.isLockPress(repeated: false) {
            // Release any forwarded modifiers, then let macOS handle the physical shortcut locally.
            if role != .local || incoming != nil { stop(now: now) }
            if !keyboard.requestLock() { onProblem("对端暂不支持联动锁屏或输入共享未就绪，本次仅锁本机。") }
            return false
        }
        if incoming != nil, role == .local {
            if case .move = frame.action { position = point }
            if case .button = frame.action { position = point }
            handleFile(frame, now: now)
            return true
        }
        if role == .driving, let activeID {
            let current = keyboard.state ?? KeyboardState(ascii: true, capsLock: false)
            guard var frame = current.forwarding(frame) else { return true }
            if case .move = frame.action, !holdPointer(now: now) { return true }
            if case .button(0, let down, _, _) = frame.action { primaryHeld = down }
            if outgoing != nil {
                switch frame.action {
                case .button(0, false, _, _): outgoing = nil
                case .move: break
                case .key(53, .down, _, _): stop(now: now); return true
                default: return true
                }
            }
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
            if outgoing != nil {
                if case .move = frame.action {
                    // Finder still owns the drag while the request is in
                    // flight. A retreat from the seam withdraws that request.
                    if point.distanceSquared(to: position) > 16 * 16 { stop(now: now) }
                    return false
                }
                if case .gesture(let g) = frame.action, g.kind == .contacts { return false }
                stop(now: now)
            } else if case .move(_, nil, _) = frame.action { return false }
            else if frame.isIntentional { stop(now: now) }
        } else if (role == .receiving || role == .reserved) && frame.isIntentional {
            stop(now: now)
        }
        guard role == .local else { return false }
        switch frame.action {
        case .key, .media, .button: keyboard.resumeInput(now: now)
        default: break
        }
        observePress(frame)
        localKeys.apply(frame, now: now)
        if localKeys.primaryOnly, case .move(let delta, 0, _) = frame.action,
           let (offer, edge) = fileCrossing(point, delta, layout, now) {
            position = point
            request(edge.target, now: now, files: offer)
            return false
        }
        if case .move(let delta, nil, _) = frame.action, localKeys.neutral,
           frame.flags & 0x9e0000 == 0,
           let crossing = router.push(at: point, by: delta, layout: layout, resistance: resistance, now: now) {
            request(crossing.target, now: now)
        }
        return false
    }

    func receive(_ command: InputCommand, now: TimeInterval, arrived: TimeInterval? = nil) {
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
            if role != .local || incoming != nil { stop(now: now) }
            let point = device.actual(position)
            guard device.post(.lockShortcut(.down), at: point), device.post(.lockShortcut(.up), at: point)
            else { onProblem("未能向本机投递锁屏快捷键。"); return }
            return
        }
        let id = command.id
        if case .request(let pointID, let at, let offer) = command {
            guard now - arrival <= 0.85, enabled, role == .local, incoming == nil,
                  localKeys.neutral, !retired.contains(pointID),
                  offer == nil || (dragging?.enabled == true && offer?.valid == true),
                  at.bounded, layout?.local.contains(at) == true else {
                send(.stop(pointID, nil))
                return
            }
            incoming = offer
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
            if outgoing != nil {
                guard localKeys.primaryOnly, dragging?.releaseSource(at: position) == true else {
                    stop(now: now)
                    return
                }
                localKeys.endFileDrag()
                primaryHeld = true
            }
            guard localKeys.neutral else { stop(now: now); return }
            // park() may activate DeskBlend and change the current input source.
            let before = ProcessInfo.processInfo.systemUptime
            keyboard.poll(now: now, driving: false, force: true)
            let ready = now + (ProcessInfo.processInfo.systemUptime - before)
            expireIfNeeded(ready)
            guard activeID == id, role == .requesting else { return }
            awaitingPointer = true
            startDriving(id, now: ready)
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
            if let incoming, dragging?.begin(incoming, at: position) != true { stop(now: now) }
        case .event(_, let index, let input):
            guard role == .receiving, index > counter else { return }
            guard input.valid else { deliveryFailed(now); return }
            counter = index
            deliver(input, layout: layout, now: now)
        case .pulse:
            if role == .driving || role == .receiving {
                trace.mark(.pulseHandled, at: now)
                lastLive = max(lastLive, arrival)
            }
        case .feedback:
            if role == .driving && haptics { device.haptic() }
        case .stop(_, let point, let offer):
            let validPoint = point.flatMap { layout.local.contains($0) ? $0 : nil }
            let canReturn = role == .driving && primaryHeld && outgoing == nil
            stop(now: now, notify: false, destination: validPoint)
            if let offer {
                guard canReturn, let validPoint, offer.valid, dragging?.enabled == true,
                      dragging?.begin(offer, at: validPoint) == true else { dragging?.discard(offer.id); return }
                incoming = offer
                position = validPoint
            }
        }
    }

    private func deliver(_ input: InputFrame, layout: DisplayLayout, now: TimeInterval) {
        if incoming == nil {
            let actual = device.actual(position)
            if layout.local.contains(actual) { position = actual }
        }
        if case .move(let delta, let drag, _) = input.action {
            let diff = CGPoint(x: delta.x * speed, y: delta.y * speed)
            let next = layout.local.constrained(position + diff, from: position)
            if incoming == nil, drag == 0, injected.primaryOnly,
               let (offer, edge) = fileCrossing(next, diff, layout, now) {
                if dragging?.releaseSource(at: next) == true {
                    injected.endFileDrag()
                    stop(now: now, destination: edge.target, returning: offer)
                    return
                }
                dragging?.discard(offer.id)
            }
            if incoming == nil, drag == nil, injected.neutral,
               let edge = router.push(at: next, by: diff, layout: layout, resistance: resistance, now: now) {
                stop(now: now, destination: edge.target)
                return
            }
            position = next
        }
        if incoming != nil { handleFile(input, now: now); return }
        observePress(input)
        guard device.post(input, at: position) else { deliveryFailed(now); return }
        onPosted()
        injected.apply(input, now: now)
        onDelivered(input)
        if case .gesture(let g) = input.action, g.kind == .pressure, let activeID {
            let pressed = (g.fields[143] ?? 0) >= 2 && !g.isTerminal
            if pressed && !forcePressed { send(.feedback(activeID)) }
            forcePressed = pressed
        }
    }
    private func observePress(_ frame: InputFrame) {
        guard let dragging, dragging.enabled else { return }
        switch frame.action {
        case .button(0, true, _, _): dragging.pressed()
        case .button(0, false, _, _), .key(53, .down, _, _): dragging.releasedButton()
        default: break
        }
    }
    private func fileCrossing(_ point: CGPoint, _ delta: CGPoint, _ layout: DisplayLayout,
                              _ now: TimeInterval) -> (FileOffer, Crossing)? {
        guard let dragging, dragging.enabled else { return nil }
        dragging.approach(point, layout: layout)
        guard let edge = router.push(at: point, by: delta, layout: layout, resistance: resistance, now: now),
              let offer = dragging.prepare(), offer.valid else { return nil }
        return (offer, edge)
    }
    private func handleFile(_ frame: InputFrame, now: TimeInterval) {
        switch frame.action {
        case .move:
            if dragging?.update(at: position, ended: false) != true { stop(now: now) }
        case .button(0, false, _, _):
            if dragging?.update(at: position, ended: true) == true { incoming = nil }
            else { stop(now: now) }
        case .key(53, .down, _, _): stop(now: now)
        default: break
        }
    }
    func cancelFileDrag(now: TimeInterval) {
        if incoming != nil || outgoing != nil { stop(now: now) }
    }
    private func deliveryFailed(_ now: TimeInterval) {
        stop(now: now)
        onProblem("目标端未能重建输入，请检查事件权限和手势接口。")
    }

    func activationRequested(now: TimeInterval) {
        if role == .requesting && awaitingPointer { trace.mark(.activationRequested, at: now) }
    }

    func activationChanged(active: Bool, frontmost: Bool, now: TimeInterval) {
        guard activeID != nil else { return }
        if !active {
            trace.mark(.lost, at: now)
            if role == .driving { stop(now: now) }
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
    private func startDriving(_ id: UUID, now: TimeInterval) {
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
        guard capture == .held, device.maintainAnchor() else {
            stop(now: now)
            onProblem("未能隐藏并固定本机指针，已取消交接。")
            return
        }
        trace.mark(.held, at: finished)
        awaitingPointer = false
        role = .driving
        lastLive = now
        lastPulse = now
        counter = 0
        keyboard.beginDriving(now: now)
        send(.start(id))
    }

    private func holdPointer(now: TimeInterval) -> Bool {
        guard device.maintainAnchor() else {
            stop(now: now)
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
        if enabled { keyboard.poll(now: now, driving: role == .driving) }
        guard let activeID, role == .driving || role == .receiving else { return }
        if role == .driving && !holdPointer(now: now) { return }
        if role == .receiving {
            for release in injected.expireGestures(now: now) { _ = device.post(release, at: position) }
        }
        if now - lastPulse >= 0.25 {
            lastPulse = now
            trace.mark(.pulseSent, at: now)
            send(.pulse(activeID))
        }
    }
    private func expireIfNeeded(_ now: TimeInterval) {
        guard let activeID else { return }
        let limit: TimeInterval = (role == .reserved || role == .requesting) ? 0.85 : 1.4
        if now - lastLive > limit {
            let reason = switch role {
            case .requesting where awaitingPointer: "等待固定本机指针超时"
            case .requesting: "等待对端确认接管超时"
            case .reserved: "等待对端开始控制超时"
            default: "控制心跳超时"
            }
            trace.reason = reason
            trace.mark(.expired, at: now)
            expiredSession = (activeID, now)
            lastTimeout = trace
            stop(now: now)
            onProblem(reason + "，已返回本机。可再次跨屏。")
        }
    }

    func stop(now: TimeInterval, notify: Bool = true, destination: CGPoint? = nil, returning: FileOffer? = nil) {
        if let outgoing { dragging?.discard(outgoing.id) }
        if incoming != nil { dragging?.cancel() }
        incoming = nil
        outgoing = nil
        primaryHeld = false
        dragging?.releasedButton()
        let previous = role
        let id = activeID
        activeID = nil
        receptionID = nil
        role = .local
        forcePressed = false
        counter = 0
        router.pause(now: now)
        if let id {
            retired.append(id)
            if retired.count > 64 { retired.removeFirst() }
        }
        if previous == .receiving {
            if destination != nil { keyboard.poll(now: now, driving: false, force: true) }
            for release in injected.releaseAll() { _ = device.post(release, at: position) }
        } else if previous == .driving || awaitingPointer {
            awaitingPointer = false
            let active = device.restore(to: destination)
            if destination != nil { keyboard.returnToLocal(now: now, afterActivation: active) }
        }
        if let id, notify { send(.stop(id, destination, files: returning)) }
    }
}
