import Foundation
import LoginKit
import Testing

@MainActor
private final class LoginRig {
    let receiver = LoginReceiver()
    let control = LoginControl()
    var surface: LoginSurface? = .locked
    var sent: [LoginMessage] = []
    var received: [LoginMessage] = []
    var posted = 0
    var allow = true
    var focused = true
    var touched = false
    var now: TimeInterval = 50
    init() {
        receiver.allowed = { self.allow ? self.surface : nil }
        receiver.localActivity = { self.touched }
        receiver.post = { _ in self.posted += 1; return true }
        receiver.send = { self.received.append($0) }
        control.send = { self.sent.append($0) }
        control.focused = { self.focused }
    }
    func pump() {
        for _ in 0..<8 {
            if received.isEmpty && sent.isEmpty { return }
            while !sent.isEmpty { receiver.receive(sent.removeFirst(), now: now) }
            while !received.isEmpty { control.receive(received.removeFirst(), now: now) }
        }
        Issue.record("控制消息不应循环")
    }
    func start() {
        receiver.refresh(now: now)
        pump()
        control.begin(now: now)
        pump()
    }
    func stop() {
        receiver.reset()
        control.reset()
        receiver.allowed = { nil }
        receiver.send = { _ in }
        receiver.post = { _ in false }
        receiver.localActivity = { true }
        control.send = { _ in }
        control.focused = { false }
    }
}

@Suite @MainActor
struct LoginSessionTests {
    @Test func ownPostsDoNotTakeBackControlButLocalHardwareDoes() throws {
        let rig = LoginRig()
        defer { rig.stop() }
        var idle = 3.0
        var hardware: UInt64 = 70
        let device = LoginDevice()
        device.activity = { .init(idle: idle, hardware: hardware) }
        device.attach(to: rig.receiver)
        rig.receiver.post = { _ in
            rig.posted += 1
            idle = 0
            return true
        }
        rig.start()
        try #require(rig.control.active)
        for index in 0..<20 {
            rig.now += 0.10
            rig.control.tick(now: rig.now)
            rig.control.perform(.key(UInt16(index), 0), now: rig.now)
            rig.pump()
            rig.receiver.refresh(now: rig.now)
            rig.pump()
            try #require(rig.control.active && rig.receiver.active)
        }
        #expect(rig.posted == 20)
        hardware += 1
        rig.control.perform(.key(0, 0), now: rig.now)
        rig.pump()
        #expect(rig.posted == 20 && !rig.control.active && !rig.receiver.active)
        #expect(rig.control.stopReason == .localActivity)
        #expect(rig.control.offer != nil)
    }

    @Test func hardwareUnavailableOrActiveCannotOpenOrKeepControl() {
        let rig = LoginRig()
        defer { rig.stop() }
        let device = LoginDevice()
        var sample: LoginDevice.Activity?
        device.activity = { sample }
        device.attach(to: rig.receiver)
        for invalid in [nil, .init(idle: 1, hardware: 0), .init(idle: 0.2, hardware: 7)] as [LoginDevice.Activity?] {
            sample = invalid
            rig.start()
            #expect(!rig.control.active && !rig.receiver.active)
        }
        sample = .init(idle: 1, hardware: 7)
        rig.start()
        #expect(rig.control.active)
        sample = nil
        rig.receiver.refresh(now: rig.now)
        rig.pump()
        #expect(!rig.control.active && !rig.receiver.active)
    }

    @Test func takeoverStopIncludesAReasonReadableByLegacyPeers() throws {
        enum Legacy: Codable { case stop(UUID) }
        let rig = LoginRig()
        defer { rig.stop() }
        rig.start()
        rig.touched = true
        rig.receiver.refresh(now: rig.now)
        let data = try JSONEncoder().encode(#require(rig.received.first))
        let old = try JSONDecoder().decode(Legacy.self, from: data)
        let id: UUID
        switch old { case .stop(let token): id = token }
        #expect(try JSONDecoder().decode(LoginMessage.self, from: data) == .stop(id, reason: .localActivity))
        let legacy = try JSONEncoder().encode(Legacy.stop(id))
        #expect(try JSONDecoder().decode(LoginMessage.self, from: legacy) == .stop(id))
    }

    @Test func noImplicitStartOrInput() {
        let rig = LoginRig()
        defer { rig.stop() }
        rig.allow = false
        rig.start()
        #expect(!rig.control.active && !rig.receiver.active)
        rig.allow = true
        rig.receiver.refresh(now: rig.now)
        rig.pump()
        #expect(rig.control.offer?.surface == .locked && !rig.control.active)
        rig.focused = false
        rig.control.begin(now: rig.now)
        rig.pump()
        #expect(!rig.control.active && rig.sent.isEmpty)
        rig.focused = true
        rig.control.begin(now: rig.now)
        rig.control.perform(.key(0, 0), now: rig.now)
        rig.pump()
        #expect(rig.posted == 0 && rig.control.active && rig.receiver.active)
        rig.control.perform(.key(0, 1), now: rig.now)
        rig.control.perform(.pointer(0.25, 0.45, click: true), now: rig.now)
        rig.pump()
        #expect(rig.posted == 2)
        rig.focused = false
        rig.control.perform(.key(3, 0), now: rig.now)
        rig.pump()
        #expect(rig.posted == 2 && !rig.control.active && !rig.receiver.active)
    }

    @Test func recheckEveryAction() {
        for cause in 0..<5 {
            let rig = LoginRig()
            defer { rig.stop() }
            rig.start()
            rig.control.perform(.key(9, 0), now: rig.now)
            switch cause {
            case 0: rig.allow = false
            case 1: rig.touched = true
            case 2: rig.surface = .loginWindow
            case 3: rig.now += 2.5
            default: rig.receiver.post = { _ in false }
            }
            rig.pump()
            #expect(!rig.receiver.active && !rig.control.active && rig.posted == 0)
        }
    }

    @Test func rejectReplayAndStaleOffer() throws {
        let rig = LoginRig()
        defer { rig.stop() }
        rig.start()
        let offer = try #require(rig.control.offer)
        rig.control.perform(.key(49, 0), now: rig.now)
        let packet = try #require(rig.sent.first)
        rig.sent.append(packet)
        rig.pump()
        #expect(!rig.receiver.active && rig.posted == 1)
        rig.receiver.receive(.open(offer.id, UUID()), now: rig.now)
        rig.pump()
        #expect(!rig.receiver.active)
        rig.start()
        #expect(rig.receiver.active)
        rig.receiver.receive(packet, now: rig.now)
        rig.pump()
        #expect(rig.posted == 1)
        rig.receiver.reset()
        rig.receiver.receive(packet, now: rig.now)
        #expect(!rig.receiver.active && rig.posted == 1)
    }

    @Test func singleSubmissionAndCooldown() {
        let rig = LoginRig()
        defer { rig.stop() }
        rig.surface = .loginWindow
        rig.start()
        rig.control.perform(.key(36, 0), now: rig.now)
        rig.control.perform(.key(36, 0), now: rig.now)
        rig.pump()
        #expect(rig.posted == 1 && !rig.receiver.active && !rig.control.active)
        #expect(rig.control.stopReason == .submitted)
        rig.start()
        #expect(!rig.receiver.active)
        rig.now += 6
        rig.start()
        #expect(rig.receiver.active)
        rig.receiver.refresh(now: rig.now + 3)
        rig.pump()
        #expect(!rig.receiver.active && !rig.control.active)
    }

    @Test func heartbeatMeasuresThisSessionAndResetsOnStop() throws {
        let rig = LoginRig()
        defer { rig.stop() }
        rig.start()
        rig.control.tick(now: 50.5)
        rig.now = 50.506
        rig.pump()
        let ms = try #require(rig.control.roundTripMS)
        #expect(abs(ms - 6) < 0.001)
        rig.control.cancel()
        #expect(rig.control.roundTripMS == nil)
    }

    @Test func heartbeatCannotKeepAnIdleSessionAlive() {
        let rig = LoginRig()
        defer { rig.stop() }
        rig.start()
        for _ in 1...62 {
            rig.now += 0.5
            rig.control.tick(now: rig.now)
            rig.pump()
            rig.receiver.refresh(now: rig.now)
            rig.pump()
        }
        #expect(!rig.control.active && !rig.receiver.active)
    }

    @Test func rejectInvalidOrExcessiveActions() {
        for action in [LoginAction.key(55, 0), .key(0, 8), .key(53, 0), .key(122, 0),
                       .pointer(.nan, 0, click: false), .pointer(1.1, 0, click: true)] {
            #expect(!action.valid)
        }
        let rig = LoginRig()
        defer { rig.stop() }
        rig.start()
        for _ in 0...100 { rig.control.perform(.key(6, 0), now: rig.now) }
        rig.pump()
        #expect((1...32).contains(rig.posted) && !rig.receiver.active)
    }
}
