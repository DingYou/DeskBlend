import Foundation
import Testing
@testable import DeskBlend

@MainActor
final class TestDevice: InputDevice, KeyboardDevice {
    var point: CGPoint = .init(x: 50, y: 50)
    var frames: [InputFrame] = []
    var receive: ((InputFrame) -> Bool)?
    var parked = false
    var pointerFocus: PointerFocus = .current
    var waitingForActivation = false
    var restores = 0
    var canHoldPointer = true
    var allow = true
    var haptics = 0
    var locatingPointer = false
    var canSwitchInputSource = true
    var deferSelection = false
    var restoredApplicationReady: (() -> Bool)?
    var usingLatinInput = true
    var capsLocked = false
    var keyboard: any KeyboardDevice { self }
    func readKeyboard() -> KeyboardState? {
        KeyboardState(ascii: usingLatinInput, capsLock: capsLocked)
    }
    func applyKeyboard(_ desired: KeyboardState) -> KeyboardState? {
        if let ascii = desired.ascii, canSwitchInputSource && !deferSelection { usingLatinInput = ascii }
        capsLocked = desired.capsLock
        return deferSelection ? desired : readKeyboard()
    }
    var readback: CGPoint?
    func park() -> PointerCapture {
        if waitingForActivation { return .waiting }
        parked = allow
        return allow ? .held : .failed
    }
    func maintainAnchor() -> Bool { parked && canHoldPointer }
    func restore(to target: CGPoint?) -> (() -> Bool)? {
        restores += 1
        parked = false
        if let target { point = target }
        return restoredApplicationReady
    }
    func post(_ frame: InputFrame, at position: CGPoint) -> Bool {
        if allow, let receive { point = position; return receive(frame) }
        if allow { frames.append(frame); point = position }
        return allow
    }
    func actual(_ predicted: CGPoint) -> CGPoint { readback ?? predicted }
    func haptic() { haptics += 1 }
    func locatePointer() { locatingPointer = true }
    func dismissPointerLocator() { locatingPointer = false }
}

@MainActor
final class SessionFixture {
    let da = TestDevice()
    let db = TestDevice()
    let a: InputSession
    let b: InputSession
    var fromA: [InputCommand] = []
    var fromB: [InputCommand] = []
    var t = 100.0
    static let desk = DisplayLayout.arrange(local: [Monitor("left", 0, 0, 1200, 800)],
                                            remote: [Monitor("right", 0, 0, 1400, 800)], side: .right)

    init() {
        a = InputSession(device: da)
        b = InputSession(device: db)
        a.send = { [weak self] in self?.fromA.append($0) }
        b.send = { [weak self] in self?.fromB.append($0) }
        a.configure(layout: Self.desk, enabled: true, now: 0)
        b.configure(layout: Self.desk.mirrored(), enabled: true, now: 0)
        a.resistance = 4
        b.resistance = 4
        deliver()
    }
    func deliver() {
        for _ in 0..<20 {
            if fromA.isEmpty && fromB.isEmpty { return }
            if !fromA.isEmpty { b.receive(fromA.removeFirst(), now: t) }
            if !fromB.isEmpty { a.receive(fromB.removeFirst(), now: t) }
        }
        Issue.record("Unexpected protocol loop")
    }
    func begin() {
        a.takeOver(now: t)
        deliver()
        #expect(a.role == .driving)
        #expect(b.role == .receiving)
        #expect(da.parked)
    }
    func send(_ input: InputFrame) {
        let suppress = a.local(input, at: da.point, now: t)
        #expect(suppress)
        deliver()
    }
}

@Suite @MainActor struct InputSessionTests {
    private let key = InputFrame(.key(code: 0, action: .down, keyboard: 40, repeated: false))
    private let down = InputFrame(.button(index: 0, down: true, count: 1, pressure: 1))
    private let up = InputFrame(.button(index: 0, down: false, count: 1, pressure: 0))
    private let right = InputFrame(.move(delta: .init(x: 12, y: 0), drag: nil, pressure: 0))
    private let left = InputFrame(.move(delta: .init(x: -12, y: 0), drag: nil, pressure: 0))

    private let lockKey = InputFrame(.key(code: 12, action: .down, keyboard: 40, repeated: false), flags: 0x140000)

    @Test func mouseWheelReversesEveryDeltaForOnlyTheSelectedAxes() {
        let f = SessionFixture()
        let wheel = InputFrame(.wheel(.init(fields: [
            11: 2, 12: -1, 13: 3, 93: 1.5, 94: -0.25, 95: 3, 96: 15, 97: -2, 98: 30,
            137: 1, 175: -3, 176: 4, 177: -5, 178: 6
        ])), flags: 0x80000)
        f.a.reverseVerticalScroll = true
        #expect(!f.a.local(wheel, at: f.da.point, now: f.t))
        #expect(f.fromA.isEmpty)
        f.begin()
        for y in [1.0, -1.0] {
            for x in [1.0, -1.0] {
                f.a.reverseVerticalScroll = y < 0
                f.a.reverseHorizontalScroll = x < 0
                f.send(wheel)
                let expected: [UInt32: Double] = [
                    11: 2 * y, 12: -x, 13: 3, 93: 1.5 * y, 94: -0.25 * x, 95: 3, 96: 15 * y, 97: -2 * x,
                    98: 30, 137: 1, 175: -3 * x, 176: 4 * y, 177: -5 * x, 178: 6 * y
                ]
                #expect(f.db.frames.last == InputFrame(.wheel(.init(fields: expected)), flags: wheel.flags))
            }
        }
    }

    @Test func wheelReversalLeavesGesturesAndZoomIntact() {
        let f = SessionFixture()
        f.a.reverseVerticalScroll = true
        f.a.reverseHorizontalScroll = true
        f.begin()
        for scroll in [
            ScrollFrame(fields: [88: 1, 96: 10, 97: -20]),
            ScrollFrame(fields: [11: 1, 99: 2]),
            ScrollFrame(fields: [12: 1, 100: 1]),
            ScrollFrame(fields: [96: 10, 123: 2]),
            ScrollFrame(fields: [97: 10, 173: 4]),
            ScrollFrame(fields: [88: 1, 99: 4]),
            ScrollFrame(fields: [11: 1, 96: 10], zoom: true)
        ] {
            let frame = InputFrame(.wheel(scroll))
            f.send(frame)
            #expect(f.db.frames.last == frame)
        }
    }

    @Test func localLockSendsOneFixedShortcutOnlyWhenBothAreReady() throws {
        let f = SessionFixture()
        #expect(!f.a.local(lockKey, at: .zero, now: f.t))
        #expect(f.fromA.isEmpty)
        f.a.lockAllMacs = true
        f.b.lockAllMacs = true
        let physical = InputFrame(lockKey.action, flags: 0x150009) // Caps Lock and left modifier bits
        #expect(!f.a.local(physical, at: .zero, now: f.t))
        let repeated = InputFrame(.key(code: 12, action: .down, keyboard: 40, repeated: true), flags: 0x140000)
        _ = f.a.local(repeated, at: .zero, now: f.t)
        _ = f.a.local(.init(.key(code: 12, action: .up, keyboard: 40, repeated: false)), at: .zero, now: f.t)
        try #require(f.fromA.count == 1)
        let request = try #require(f.fromA.first)
        f.deliver()
        f.b.receive(request, now: f.t)
        #expect(f.fromB.isEmpty && f.da.frames.isEmpty)
        #expect(f.db.frames.map(\.flags) == [0x140000, 0x140000])
        for (i, frame) in f.db.frames.enumerated() {
            let event = try #require(EventDelivery.build(frame, at: .zero, marker: 183))
            #expect(event.type == (i == 0 ? .keyDown : .keyUp))
            #expect(event.getIntegerValueField(.keyboardEventKeycode) == 12)
            #expect(EventTap.isInjected(event, marker: 183))
        }
        f.a.configure(layout: SessionFixture.desk, enabled: false, now: f.t)
        #expect(!f.a.local(lockKey, at: .zero, now: f.t))
        #expect(f.fromA.isEmpty)
    }

    @Test func lockRequestsExpireAndCannotSurviveAChangeOfReadiness() throws {
        let f = SessionFixture()
        f.a.lockAllMacs = true
        func request() throws -> InputCommand {
            #expect(!f.a.local(lockKey, at: .zero, now: f.t))
            try #require(f.fromA.count == 1)
            return f.fromA.removeFirst()
        }
        f.b.receive(try request(), now: f.t, arrived: f.t - 2)
        f.b.keyboard.allowed = { false }
        f.b.receive(try request(), now: f.t)
        f.b.keyboard.allowed = { true }
        let stale = try request()
        for ready in [false, true] {
            f.a.configure(layout: SessionFixture.desk, enabled: ready, now: f.t)
            f.b.configure(layout: SessionFixture.desk.mirrored(), enabled: ready, now: f.t)
            f.deliver()
        }
        f.b.receive(stale, now: f.t)
        #expect(f.db.frames.isEmpty)
        f.b.receive(try request(), now: f.t)
        #expect(f.db.frames.count == 2)
    }

    @Test func holdingSingleLockCannotAlsoLockTheSourceAfterThePeerLocks() {
        let f = SessionFixture()
        f.begin()
        f.send(lockKey)
        #expect(f.db.frames.last == lockKey)
        f.b.configure(layout: SessionFixture.desk.mirrored(), enabled: false, now: f.t)
        f.deliver()
        f.a.configure(layout: SessionFixture.desk, enabled: false, now: f.t)
        let repeated = InputFrame(.key(code: 12, action: .down, keyboard: 40, repeated: true), flags: 0x140000)
        #expect(f.a.local(repeated, at: .zero, now: f.t))
        #expect(!f.a.local(lockKey, at: .zero, now: f.t))
    }

    @Test func oldKeyboardHandshakeKeepsOrdinaryInputButFallsBackToLocalLock() throws {
        enum LegacyCommand: Codable, Equatable {
            case keyboardReady(UUID, readyDuration: TimeInterval)
        }
        let f = SessionFixture()
        f.a.configure(layout: SessionFixture.desk, enabled: false, now: f.t)
        f.a.configure(layout: SessionFixture.desk, enabled: true, now: f.t)
        let hello = try #require(f.fromA.first)
        let decoder = JSONDecoder(), encoder = JSONEncoder()
        let legacy = try decoder.decode(LegacyCommand.self, from: encoder.encode(hello))
        guard case .keyboardReady(let local, _, _) = hello else { Issue.record("Missing keyboard session"); return }
        #expect(legacy == .keyboardReady(local, readyDuration: 0))
        f.fromA.removeAll()
        let old = LegacyCommand.keyboardReady(UUID(), readyDuration: 0)
        f.a.receive(try decoder.decode(InputCommand.self, from: encoder.encode(old)), now: f.t)
        f.a.lockAllMacs = true
        f.begin()
        f.send(key)
        #expect(f.db.frames.last == key)
        #expect(!f.a.local(lockKey, at: .zero, now: f.t))
        #expect(f.a.role == .local)
        #expect(f.fromA.allSatisfy { if case .stop = $0 { true } else { false } })
        f.a.receive(.lockScreen(local, 1), now: f.t)
        #expect(f.da.frames.isEmpty)
    }

    @Test func legacyStopWithoutReasonStillDecodesAsUnknown() throws {
        enum LegacyCommand: Codable, Equatable {
            case stop(UUID, CGPoint?)
        }
        let id = UUID()
        let legacy = Data("{\"stop\":{\"_0\":\"\(id)\",\"_1\":null}}".utf8)
        let command = try JSONDecoder().decode(InputCommand.self, from: legacy)
        #expect(command == .stop(id, nil))
        let modern = try JSONEncoder().encode(InputCommand.stop(id, nil, reason: ControlEnd.focus.wireValue))
        #expect(try JSONDecoder().decode(LegacyCommand.self, from: modern) == .stop(id, nil))
    }

    @Test func onlyControlCommandQStopsDrivingAndReleasesForwardedModifiers() {
        let f = SessionFixture()
        f.a.lockAllMacs = true
        f.begin()
        for flags: UInt64 in [0x100000, 0x40000, 0x160000, 0x1c0000, 0x940000] {
            let other = InputFrame(lockKey.action, flags: flags)
            f.send(other)
            #expect(f.db.frames.last == other)
            f.send(.init(.key(code: 12, action: .up, keyboard: 40, repeated: false), flags: flags))
        }
        f.send(.init(.key(code: 59, action: .flags, keyboard: 40, repeated: false), flags: 0x40001))
        f.send(.init(.key(code: 55, action: .flags, keyboard: 40, repeated: false), flags: 0x140009))
        let before = f.db.frames.count
        #expect(!f.a.local(lockKey, at: .zero, now: f.t))
        f.deliver()
        #expect(f.a.role == .local && f.b.role == .local && !f.da.parked)
        let sent = f.db.frames.dropFirst(before)
        #expect(sent.map(\.flags) == [0, 0, 0x140000, 0x140000])
        var ledger = InputLedger()
        for frame in f.db.frames { ledger.apply(frame) }
        #expect(ledger.neutral)
    }

    @Test func localUntilTakeoverAcknowledged() {
        let f = SessionFixture()
        f.a.takeOver(now: f.t)
        #expect(!f.da.parked)
        #expect(f.a.role == .requesting)
        let blocked = f.a.local(key, at: f.da.point, now: f.t)
        #expect(!blocked)
        f.deliver()
        #expect(f.a.role == .local && f.b.role == .local)
        #expect(f.db.frames.isEmpty)
    }

    @Test func switchAtEdgeAndReturn() {
        let f = SessionFixture()
        _ = f.a.local(right, at: .init(x: 1199, y: 422), now: f.t)
        f.deliver()
        #expect(f.db.point == CGPoint(x: 4, y: 422))
        f.t += 0.5
        f.send(left)
        #expect(f.a.role == .local && f.b.role == .local)
        #expect(!f.da.parked)
        #expect(f.da.point == CGPoint(x: 1196, y: 422))
    }

    @Test func reconfiguringTheDeskImmediatelyReplacesActiveSeams() throws {
        let f = SessionFixture()
        let point = CGPoint(x: 1199, y: 422)
        var layout = SessionFixture.desk
        layout.settings.disabled = Set(layout.segments.map(\.edge))
        f.a.configure(layout: layout, enabled: true, now: f.t)
        f.t += 0.5
        _ = f.a.local(right, at: point, now: f.t)
        #expect(f.a.role == .local && f.fromA.isEmpty)

        layout.settings.disabled.removeAll()
        layout.settings.offset.y = 120
        f.a.configure(layout: layout, enabled: true, now: f.t)
        f.t += 0.5
        _ = f.a.local(right, at: .init(x: 1199, y: 119), now: f.t)
        #expect(f.a.role == .local && f.fromA.isEmpty)
        _ = f.a.local(right, at: point, now: f.t)
        guard case .request(_, let entry) = try #require(f.fromA.first) else {
            Issue.record("Expected a request across the new seam")
            return
        }
        #expect(entry == CGPoint(x: 4, y: 302))
        f.a.configure(layout: nil, enabled: false, now: f.t)
        f.fromA.removeAll()
        f.t += 0.5
        _ = f.a.local(right, at: point, now: f.t)
        #expect(!f.a.enabled && f.a.role == .local && f.fromA.isEmpty)
    }

    @Test func heldButtonKeepsDragOnItsOriginalDeskUntilRelease() {
        let f = SessionFixture()
        let edge = CGPoint(x: 1199, y: 400)
        let outward = InputFrame(.move(delta: .init(x: 24, y: 0), drag: 0, pressure: 1))
        #expect(!f.a.local(down, at: edge, now: f.t))
        #expect(!f.a.local(outward, at: edge, now: f.t))
        #expect(f.a.role == .local && f.fromA.isEmpty)
        #expect(!f.a.local(up, at: edge, now: f.t))
        _ = f.a.local(right, at: edge, now: f.t)
        f.deliver()
        #expect(f.a.role == .driving && f.b.role == .receiving)

        f.t += 0.5
        let inward = InputFrame(.move(delta: .init(x: -24, y: 0), drag: 0, pressure: 1))
        f.send(down)
        f.send(inward)
        #expect(f.b.role == .receiving && f.db.frames.last == inward)
        f.send(up)
        #expect(f.db.frames.last == up)
        f.send(left)
        #expect(f.a.role == .local && f.b.role == .local)
    }

    @Test func dragOrGestureDoesNotSplitAcrossDesks() {
        let f = SessionFixture()
        let edge = CGPoint(x: 1199, y: 400)
        _ = f.a.local(down, at: edge, now: f.t)
        _ = f.a.local(right, at: edge, now: f.t)
        #expect(f.fromA.isEmpty)
        _ = f.a.local(up, at: edge, now: f.t)
        _ = f.a.local(.init(.gesture(.init(type: 29, subtype: 8, phase: 1))), at: edge, now: f.t)
        _ = f.a.local(right, at: edge, now: f.t)
        #expect(f.fromA.isEmpty)
        _ = f.a.local(.init(.gesture(.init(type: 29, subtype: 8, phase: 8))), at: edge, now: f.t)
        _ = f.a.local(right, at: edge, now: f.t)
        f.deliver()
        f.t += 0.5
        f.send(down)
        f.send(.init(.move(delta: .init(x: -25, y: 0), drag: 0, pressure: 0.5)))
        #expect(f.a.role == .driving && f.b.role == .receiving)
        f.send(up)
        f.send(left)
        #expect(f.b.role == .local)
    }

    @Test func releaseOnDisconnectAndIgnoreOldData() {
        let f = SessionFixture()
        f.begin()
        f.send(down)
        f.send(key)
        f.send(.init(.gesture(.init(type: 30, subtype: 23, phase: 2, fields: [123: 2]))))
        _ = f.a.local(right, at: .zero, now: f.t)
        let old = f.fromA.removeFirst()
        f.a.configure(layout: nil, enabled: false, now: f.t)
        f.b.configure(layout: nil, enabled: false, now: f.t)
        #expect(!f.da.parked)
        #expect(f.db.frames.suffix(3).contains(up))
        #expect(f.db.frames.suffix(3).contains(.init(.key(code: 0, action: .up, keyboard: 40, repeated: false))))
        #expect(f.db.frames.suffix(3).contains { if case .gesture(let g) = $0.action { return g.phase == 8 }; return false })
        let count = f.db.frames.count
        f.b.receive(old, now: f.t)
        #expect(f.db.frames.count == count)
    }

    @Test func localInputWinsOnRecipientAndReverseControlWorks() {
        let f = SessionFixture()
        f.begin()
        f.send(down)
        let swallowed = f.b.local(key, at: f.db.point, now: f.t)
        #expect(!swallowed)
        f.deliver()
        #expect(f.db.frames.last == up)
        #expect(!f.da.parked)
        _ = f.b.local(.init(.key(code: 0, action: .up, keyboard: 40, repeated: false)), at: .zero, now: f.t)
        f.t += 1
        f.b.takeOver(now: f.t)
        f.deliver()
        #expect(f.b.role == .driving && f.a.role == .receiving)
    }

    @Test func independentWatchdogAndLateInput() {
        let f = SessionFixture()
        f.begin()
        f.send(down)
        _ = f.a.local(key, at: .zero, now: f.t)
        f.t += 2.5
        f.deliver()
        f.a.tick(now: f.t)
        f.b.tick(now: f.t)
        #expect(f.a.role == .local && f.b.role == .local)
        #expect(!f.da.parked && f.db.frames.last == up)
        #expect(!f.db.frames.contains(key))
    }

    @Test func lostAuthorityAndConcurrentRequests() {
        let f = SessionFixture()
        f.a.takeOver(now: f.t)
        f.b.takeOver(now: f.t)
        f.deliver()
        #expect(f.a.role == .local && f.b.role == .local)
        f.t += 1
        f.begin()
        f.db.allow = false
        f.send(key)
        #expect(f.a.role == .local && f.b.role == .local)
        #expect(!f.da.parked)
    }

    @Test func cursorCorrectionMustActuallyMoveThePointerBack() {
        let anchor = CGPoint(x: 100, y: 70)
        var point = CGPoint(x: 300, y: 170)
        #expect(!NativeInputDevice.hold(anchor, read: { point }, warp: { _ in true }))
        #expect(!NativeInputDevice.hold(anchor, read: { point }, warp: { _ in false }))
        #expect(!NativeInputDevice.hold(anchor, read: { nil }, warp: { _ in true }))
        #expect(NativeInputDevice.hold(anchor, read: { point }, warp: { point = $0; return true }))
        #expect(point == anchor)
        #expect(NativeInputDevice.hold(anchor, read: { point }, warp: { _ in false }))
    }

    @Test func noHandoffIfPointerCannotBeHeldAtAcceptance() {
        let f = SessionFixture()
        f.da.canHoldPointer = false
        f.a.takeOver(now: f.t)
        f.deliver()
        #expect(f.a.role == .local && f.b.role == .local && !f.da.parked)
        #expect(f.db.frames.isEmpty)
        #expect(f.da.restores == 1)
    }

    @Test(arguments: [21, 27, 29, 33])
    func foregroundShorterThanATickIsUsable(_ milliseconds: Int) {
        let f = SessionFixture()
        f.da.waitingForActivation = true
        f.a.takeOver(now: f.t)
        f.deliver()
        f.t += 0.006
        f.da.waitingForActivation = false
        f.a.activationChanged(active: true, frontmost: true, now: f.t)
        f.t += Double(milliseconds) / 1000
        f.deliver()
        #expect(f.a.role == .driving && f.da.parked && f.b.role == .receiving)
        f.a.activationChanged(active: false, frontmost: false, now: f.t)
        f.deliver()
        #expect(!f.da.parked && f.a.role == .local && f.b.role == .local)
    }

    @Test(arguments: ["late", "cancelled", "lost", "offline", "notAccepted"])
    func staleActivationCannotAcquire(_ cause: String) {
        let f = SessionFixture()
        f.da.waitingForActivation = true
        f.a.takeOver(now: f.t)
        if cause != "notAccepted" { f.deliver() }
        if cause == "cancelled" { _ = f.a.local(key, at: .zero, now: f.t) }
        if cause == "late" { f.t += 0.851 }
        if cause == "offline" { f.a.configure(layout: nil, enabled: false, now: f.t) }
        f.da.waitingForActivation = false
        f.a.activationChanged(active: true, frontmost: cause != "lost", now: f.t)
        #expect(!f.da.parked)
        #expect(!f.fromA.contains(where: { if case .start = $0 { true } else { false } }))
        if cause == "late" {
            #expect(f.a.lastTimeout?.marks[.waiting] != nil)
            #expect(f.a.lastTimeout?.marks[.held] == nil)
        }
    }

    @Test func queuedHeartbeatCannotResurrectAnExpiredSession() throws {
        let f = SessionFixture()
        f.begin()
        f.a.tick(now: f.t + 0.26)
        let pulse = try #require(f.fromA.first)
        f.b.receive(pulse, now: f.t + 1.41, arrived: f.t + 0.27)
        #expect(f.b.role == .local)
        let trace = try #require(f.b.lastTimeout)
        #expect(trace.marks[.pulseArrived] == 270)
        #expect(trace.queueMS == 1140)
        #expect(trace.marks[.pulseHandled] == nil)
        f.deliver()
        #expect(!f.da.parked)
    }

    @Test func watchdogMayRunBeforeAnAlreadyBufferedConfirmation() throws {
        let f = SessionFixture()
        f.a.takeOver(now: f.t)
        let request = try #require(f.fromA.first)
        f.a.tick(now: f.t + 0.9)
        f.a.receive(.accepted(request.id), now: f.t + 0.95, arrived: f.t + 0.13)
        let trace = try #require(f.a.lastTimeout)
        #expect(trace.marks[.accepted] == 130 && trace.queueMS == 820)
        #expect(trace.lateMS == 850 && trace.marks[.held] == nil)
        #expect(f.a.history.first?.reason == .acceptanceTimeout && f.a.history.first?.queueMS == 820)
        #expect(f.a.role == .local && !f.da.parked)
    }

    @Test func expiredRequestCannotReserveAfterUIStall() {
        let f = SessionFixture()
        f.a.takeOver(now: f.t)
        f.b.receive(f.fromA.removeFirst(), now: f.t + 0.86, arrived: f.t)
        #expect(f.b.role == .local)
        f.deliver()
        #expect(f.a.role == .local && !f.da.parked)
    }

    @Test func waitForForegroundBeforeStartingRemoteControl() {
        let f = SessionFixture()
        f.da.waitingForActivation = true
        f.a.takeOver(now: f.t)
        f.deliver()
        #expect(f.a.role == .requesting && f.b.role == .reserved)
        #expect(!f.a.local(right, at: f.da.point, now: f.t))
        #expect(!f.da.parked && f.db.frames.isEmpty)
        f.da.waitingForActivation = false
        f.t += 0.05
        f.a.tick(now: f.t)
        f.deliver()
        #expect(f.a.role == .driving && f.b.role == .receiving)
        #expect(f.da.parked && f.db.frames.count == 1)
        f.a.stop(now: f.t)
        f.a.stop(now: f.t)
        #expect(!f.da.parked && f.da.restores == 1)
    }

    @Test(arguments: [true, false])
    func pendingForegroundTimesOutOrCancelsWithoutLateTakeover(timeout: Bool) {
        let f = SessionFixture()
        f.da.waitingForActivation = true
        f.a.takeOver(now: f.t)
        f.deliver()
        if timeout { f.t += 1 }
        else { #expect(!f.a.local(key, at: f.da.point, now: f.t)) }
        f.da.waitingForActivation = false
        f.a.tick(now: f.t)
        f.deliver()
        #expect(f.a.role == .local && f.b.role == .local && f.da.restores == 1)
        #expect(!f.da.parked && f.db.frames.isEmpty)
    }

    @Test(arguments: [true, false])
    func losingPointerAnchorStopsBeforeAnotherRemoteMove(duringMotion: Bool) {
        let f = SessionFixture()
        f.begin()
        f.send(right)
        let remote = f.db.point
        f.da.canHoldPointer = false
        if duringMotion {
            #expect(f.a.local(right, at: f.da.point, now: f.t))
        } else {
            f.a.tick(now: f.t)
        }
        f.deliver()
        #expect(f.db.point == remote)
        #expect(!f.da.parked && f.a.role == .local && f.b.role == .local)
        #expect(!f.a.local(right, at: f.da.point, now: f.t))
    }

    @Test func localChangesReachBothDesktopsWithoutTakingControl() {
        let f = SessionFixture()
        f.da.usingLatinInput = false
        f.a.tick(now: f.t)
        f.deliver()
        #expect(!f.db.usingLatinInput)
        f.db.capsLocked = true
        f.b.tick(now: f.t + 0.3)
        f.deliver()
        #expect(f.da.capsLocked && !f.da.usingLatinInput)
        #expect(f.a.role == .local && f.b.role == .local)
        #expect(f.da.frames.isEmpty && f.db.frames.isEmpty)
    }

    @Test func crossAndReturnCarryTheMostRecentSelection() {
        let f = SessionFixture()
        f.da.usingLatinInput = false
        f.da.capsLocked = true
        f.begin()
        #expect(!f.db.usingLatinInput && f.db.capsLocked)
        f.db.usingLatinInput = true
        f.db.capsLocked = false
        f.b.tick(now: f.t + 0.3)
        f.deliver()
        #expect(f.da.usingLatinInput && !f.da.capsLocked)
        f.b.stop(now: f.t + 0.4)
        f.deliver()
        #expect(f.da.usingLatinInput && !f.da.capsLocked)
    }

    @Test func shortCapsLockSwitchesBothDesktopsOnce() {
        let f = SessionFixture()
        f.begin()
        let before = f.db.frames.count
        f.a.sendCapsPress(now: f.t)
        f.deliver()
        #expect(!f.da.usingLatinInput && !f.db.usingLatinInput)
        #expect(f.db.frames.count == before)
        let caps = InputFrame(.key(code: 57, action: .flags, keyboard: 41, repeated: false), flags: 0x10000)
        f.send(caps)
        #expect(!f.db.usingLatinInput && f.db.frames.count == before)
        f.a.sendCapsPress(now: f.t)
        f.deliver()
        f.a.stop(now: f.t)
        f.deliver()
        #expect(f.db.usingLatinInput && f.db.frames.count == before)
        #expect(!f.a.local(caps, at: f.da.point, now: f.t))
        #expect(f.da.usingLatinInput && f.db.usingLatinInput)
    }

    @Test func missingInputSourceDoesNotSendALiteralCapsLockOrStopControl() {
        let f = SessionFixture()
        f.begin()
        f.db.canSwitchInputSource = false
        let before = f.db.frames.count
        f.a.sendCapsPress(now: f.t)
        f.deliver()
        #expect(f.db.usingLatinInput && f.db.frames.count == before)
        f.b.tick(now: f.t + 0.3)
        f.deliver()
        #expect(!f.da.usingLatinInput)
        f.db.canSwitchInputSource = true
        f.a.sendCapsPress(now: f.t)
        f.deliver()
        #expect(f.da.usingLatinInput && f.db.usingLatinInput)
        f.a.sendCapsPress(now: f.t)
        f.deliver()
        #expect(!f.db.usingLatinInput && f.b.role == .receiving)
    }

    @Test func movementMergingHonorsBarriers() throws {
        let id = UUID()
        let a = Packet.input(.event(id, 1, right))
        let b = Packet.input(.event(id, 2, right))
        let expected = InputFrame(.move(delta: CGPoint(x: 24, y: 0), drag: nil, pressure: 0))
        #expect(a.combined(with: b) == .input(.event(id, 2, expected)))
        #expect(a.combined(with: .input(.event(id, 2, down))) == nil)
        #expect(a.combined(with: .input(.event(id, 2, left))) == nil)
        #expect(a.combined(with: .input(.event(id, 1, right))) == nil)
        #expect(a.combined(with: .input(.event(id, 2, InputFrame(right.action, flags: 0x20000)))) == nil)
        #expect(a.combined(with: .input(.pulse(id))) == nil)
        let invalid = InputFrame(.move(delta: .init(x: 32769, y: 0), drag: nil, pressure: 0))
        #expect(Packet.input(.event(id, 1, invalid)).combined(with: .input(.event(id, 2, left))) == nil)
        #expect(a.combined(with: .input(.event(UUID(), 2, right))) == nil)
        #expect(a.combined(with: .ping(1)) == nil)
    }
}
