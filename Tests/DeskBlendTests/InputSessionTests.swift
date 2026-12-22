import Foundation
import Testing
@testable import DeskBlend

@MainActor
final class TestDevice: InputDevice, KeyboardDevice {
    var point: CGPoint = .init(x: 50, y: 50)
    var frames: [InputFrame] = []
    var receive: ((InputFrame) -> Bool)?
    var parked = false
    var waitingForActivation = false
    var restores = 0
    var canHoldPointer = true
    var allow = true
    var haptics = 0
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
        #expect(a.combined(with: .input(.event(UUID(), 2, right))) == nil)
        #expect(a.combined(with: .ping(1)) == nil)
    }
}
