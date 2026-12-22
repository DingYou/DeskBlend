import CoreGraphics
import Foundation
import Testing
@testable import DeskBlend

@Suite @MainActor struct CapsLockTests {
    private let abc = KeyboardSource(id: "ABC", ascii: true, languages: ["en"])
    private let pinyin = KeyboardSource(id: "Pinyin", ascii: false, languages: ["zh-Hans"])

    // On the built-in keyboard a single press produced both flagsChanged
    // and an auxiliary-control pair (type 14, subtype 8) in the session tap.
    private func systemKey(_ data: Int64) throws -> InputFrame {
        let event = try #require(CGEvent(source: nil))
        event.setInteger(55, 14)
        event.setInteger(83, 8)
        event.setInteger(149, data)
        event.flags = .maskAlphaShift
        return try #require(InputFrame.capture(event))
    }

    @Test func switchUsesAnEnabledSourceOnTheReceiver() {
        let other = KeyboardSource(id: "Other", ascii: false, languages: ["zh_Hant"])
        let kana = KeyboardSource(id: "Kana", ascii: false, languages: ["ja"])
        #expect(KeyboardSource.match(ascii: false, in: [other, abc, pinyin], preferred: pinyin) == pinyin)
        #expect(KeyboardSource.match(ascii: false, in: [abc, kana, other], preferred: pinyin) == other)
        #expect(KeyboardSource.match(ascii: true, in: [other, abc], preferred: other) == abc)
        #expect(KeyboardSource.match(ascii: false, in: [abc, kana], preferred: kana) == nil)
        #expect(kana.ascii == nil)
    }

    @Test(arguments: [0.064, 0.116, 0.076, 0.5, 0.756])
    func onePhysicalPressHasOnlyOneRemoteAction(duration: Double) throws {
        let f = SessionFixture()
        f.begin()
        let before = f.db.frames.count
        var press = CapsLockPress()
        #expect(press.key(down: true, now: 0) == nil)
        f.send(try systemKey(0x40a00))
        f.send(.init(.key(code: 57, action: .flags, keyboard: 41, repeated: false), flags: 0x10000))
        #expect(f.db.frames.count == before && f.db.usingLatinInput && !f.db.capsLocked)
        // The physical keyboard can already have latched before key-up.
        f.da.capsLocked = true
        let released = press.key(down: false, now: duration)
        let result = try #require(released)
        f.a.sendCapsPress(result, now: f.t)
        try #require(f.fromA.count == 1)
        f.send(try systemKey(0x40b00))
        #expect(f.db.frames.count == before)
        #expect(f.da.readKeyboard() == f.db.readKeyboard())
        let letter = InputFrame(.key(code: 0, action: .down, keyboard: 41, repeated: false), flags: 0x30000)
        f.send(letter)
        if duration < 0.5 {
            #expect(!f.db.usingLatinInput && !f.db.capsLocked)
            #expect(f.db.frames.last?.flags == 0x20000)
        } else {
            #expect(f.db.usingLatinInput && f.db.capsLocked)
            #expect(f.db.frames.last == letter)
        }
        f.send(try systemKey(0x70a00))
        #expect(f.db.frames.last?.action == .media(code: 7, down: true, repeated: false))
    }

    @Test func duplicateCallbacksAndUnpairedReleaseCannotRepeatAPress() {
        var press = CapsLockPress()
        #expect(press.key(down: false, now: 0) == nil)
        #expect(press.key(down: true, now: 1) == nil)
        #expect(press.key(down: true, now: 1.45) == nil)
        #expect(press.key(down: false, now: 1.6) == .hold)
        #expect(press.key(down: false, now: 1.61) == nil)
    }

    @Test func consecutiveTapsAndHoldsUseIndependentState() {
        let f = SessionFixture()
        f.begin()
        for action in [CapsLockPress.Result.hold, .tap, .tap, .hold] {
            f.a.sendCapsPress(action, now: f.t)
            f.deliver()
            #expect(f.da.readKeyboard() == f.db.readKeyboard())
        }
        #expect(f.db.usingLatinInput && !f.db.capsLocked)
        let before = f.db.frames.count
        f.send(.init(.key(code: 57, action: .down, keyboard: 0, repeated: true)))
        f.send(.init(.key(code: 57, action: .up, keyboard: 0, repeated: false)))
        #expect(f.db.usingLatinInput && !f.db.capsLocked && f.db.frames.count == before)
    }

    @Test func wireCarriesAbsoluteStateWithoutSourceIDsAndRejectsReplays() throws {
        let f = SessionFixture()
        f.a.sendCapsPress(now: f.t)
        #expect(f.fromA.isEmpty)
        f.begin()
        f.a.sendCapsPress(now: f.t)
        let first = try #require(f.fromA.first)
        guard case .keyboard(_, _, let target) = first else { Issue.record("Expected keyboard state"); return }
        #expect(target == KeyboardState(ascii: false, capsLock: false))
        let data = try WireCodec.encode(.input(first))
        var codec = WireCodec()
        #expect(try codec.append(data) == [.input(first)])
        let payload = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(target)) as? [String: Bool])
        #expect(payload == ["ascii": false, "capsLock": false])
        f.deliver()
        f.b.receive(first, now: f.t)
        #expect(!f.db.usingLatinInput)
        f.a.sendCapsPress(now: f.t)
        f.deliver()
        f.b.receive(first, now: f.t)
        #expect(f.db.usingLatinInput)
        f.a.stop(now: f.t)
        f.deliver()
        f.a.sendCapsPress(now: f.t)
        #expect(f.fromA.isEmpty)
    }

    @Test func missingLayoutDoesNotUndoTheOtherDesktopsStateOrBlockCapsLock() {
        let f = SessionFixture()
        f.db.canSwitchInputSource = false
        f.begin()
        f.a.sendCapsPress(now: f.t)
        f.deliver()
        #expect(!f.da.usingLatinInput && f.db.usingLatinInput)
        f.db.capsLocked = true
        f.b.tick(now: f.t + 0.3)
        f.deliver()
        #expect(!f.da.usingLatinInput && f.da.capsLocked)
    }

    @Test func sequentialChangesFollowTheKeyboardWithoutEchoes() {
        let f = SessionFixture()
        f.da.usingLatinInput = false
        f.a.tick(now: f.t + 1)
        #expect(f.fromA.count == 1)
        f.deliver()
        f.db.capsLocked = true
        f.b.tick(now: f.t + 1.2)
        #expect(f.fromB.count == 1)
        f.deliver()
        #expect(f.da.readKeyboard() == f.db.readKeyboard())
        #expect(!f.da.usingLatinInput && f.da.capsLocked)
        f.a.tick(now: f.t + 1.4)
        f.b.tick(now: f.t + 1.4)
        #expect(f.fromA.isEmpty && f.fromB.isEmpty)
    }

    @Test func delayedSelectionCannotEchoThePreviousLanguage() {
        let f = SessionFixture()
        f.db.deferSelection = true
        f.da.usingLatinInput = false
        f.a.tick(now: f.t)
        f.deliver()
        f.b.tick(now: f.t + 0.1)
        f.b.tick(now: f.t + 0.2)
        #expect(f.fromB.isEmpty)
        f.db.usingLatinInput = false
        f.b.tick(now: f.t + 0.3)
        #expect(f.fromB.isEmpty)
        f.db.capsLocked = true
        f.b.tick(now: f.t + 0.4)
        f.deliver()
        #expect(f.da.capsLocked && !f.da.usingLatinInput)
    }

    @Test func lateSystemToggleOnTheDrivingMacDoesNotChangeTheSelection() {
        let f = SessionFixture()
        f.begin()
        f.a.sendCapsPress(.tap, now: f.t)
        f.deliver()
        f.da.capsLocked = true
        f.da.usingLatinInput = true
        f.a.tick(now: f.t + 0.12)
        #expect(f.da.readKeyboard() == f.db.readKeyboard())
        #expect(!f.da.capsLocked && !f.da.usingLatinInput && f.fromA.isEmpty)
    }

    @Test func returnRechecksTheReactivatedWindowOnce() {
        let f = SessionFixture()
        f.begin()
        var active = false
        f.da.restoredApplicationReady = { active }
        f.db.usingLatinInput = false
        f.b.stop(now: f.t, destination: f.da.point)
        f.deliver()
        #expect(!f.da.usingLatinInput)
        f.a.tick(now: f.t + 0.1)
        // The app restores its own old per-document selection on activation.
        active = true
        f.da.usingLatinInput = true
        f.a.tick(now: f.t + 0.2)
        #expect(!f.da.usingLatinInput && f.fromA.isEmpty)
        f.da.usingLatinInput = true
        f.a.tick(now: f.t + 0.3)
        f.deliver()
        #expect(f.db.usingLatinInput)
    }

    @Test func aReturnDoesNotEchoOverTheNextSelection() {
        let f = SessionFixture()
        f.begin()
        f.db.usingLatinInput = false
        f.b.stop(now: f.t, destination: f.da.point)
        while !f.fromB.isEmpty { f.a.receive(f.fromB.removeFirst(), now: f.t) }
        #expect(!f.da.usingLatinInput && f.fromA.isEmpty)
        // The user makes the next choice before the next sampling tick.
        f.db.usingLatinInput = true
        f.deliver()
        f.b.tick(now: f.t + 0.11)
        f.deliver()
        #expect(f.da.usingLatinInput && f.db.usingLatinInput)
    }

    @Test func tickingBeforeReadinessCannotOverrideTheLastMacToEnableSharing() {
        let f = SessionFixture()
        for session in [f.a, f.b] { session.configure(layout: nil, enabled: false, now: f.t) }
        f.db.usingLatinInput = false
        f.a.configure(layout: SessionFixture.desk, enabled: true, now: f.t, readyDuration: 5)
        f.b.configure(layout: SessionFixture.desk.mirrored(), enabled: true, now: f.t, readyDuration: 0.1)
        f.a.tick(now: f.t)
        f.b.tick(now: f.t)
        f.deliver()
        #expect(!f.da.usingLatinInput && !f.db.usingLatinInput)
    }

    @Test func noKeyboardUpdateDuringSecureInputOrAfterRestart() throws {
        let f = SessionFixture()
        f.begin()
        f.a.sendCapsPress(now: f.t)
        let stale = try #require(f.fromA.first)
        f.b.keyboard.allowed = { false }
        f.deliver()
        #expect(f.db.usingLatinInput)
        f.a.configure(layout: nil, enabled: false, now: f.t)
        f.b.configure(layout: nil, enabled: false, now: f.t)
        f.deliver()
        f.b.keyboard.allowed = { true }
        f.da.usingLatinInput = true
        f.a.configure(layout: SessionFixture.desk, enabled: true, now: f.t)
        f.b.configure(layout: SessionFixture.desk.mirrored(), enabled: true, now: f.t)
        f.deliver()
        f.b.receive(stale, now: f.t)
        #expect(f.db.usingLatinInput)
    }

    @Test func keyboardFollowsBothDirectionsOverTLS() async throws {
        let pair = try PairFixture()
        let domain = "local.deskblend.keyboard.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: domain))
        defer { pair.stop(); defaults.removePersistentDomain(forName: domain) }
        let da = TestDevice(), db = TestDevice()
        let a = DeskController(links: pair.a, device: da, screens: SessionFixture.desk.local, defaults: defaults)
        let b = DeskController(links: pair.b, device: db, screens: SessionFixture.desk.remote, defaults: defaults)
        try await pair.connect()
        try await pair.pair()
        a.setReady(true)
        try await eventually { b.peerReady }
        db.usingLatinInput = false
        #expect(!a.session.enabled && da.usingLatinInput)
        b.setReady(true)
        try await eventually { a.session.enabled && b.session.enabled && !da.usingLatinInput }
        let now = { ProcessInfo.processInfo.systemUptime }
        for (source, receiver, local, remote) in [(a, b, da, db), (b, a, db, da)] {
            local.usingLatinInput.toggle()
            let latin = local.usingLatinInput
            try await eventually {
                source.tick(now: now())
                return remote.usingLatinInput == latin
            }
            source.session.takeOver(now: now())
            try await eventually { source.session.role == .driving && receiver.session.role == .receiving }
            let before = remote.frames.count
            let locked = local.capsLocked
            for packet in [0x40a00, 0x40b00] {
                let frame = try systemKey(Int64(packet))
                #expect(source.session.local(frame, at: .zero, now: now()))
            }
            source.session.sendCapsPress(.tap, now: now())
            source.session.sendCapsPress(.hold, now: now())
            let letter = InputFrame(.key(code: 0, action: .down, keyboard: 41, repeated: false))
            #expect(source.session.local(letter, at: .zero, now: now()))
            try await eventually { remote.frames.last?.action == letter.action }
            #expect(remote.frames.count == before + 1)
            #expect(remote.frames.last?.flags == (locked ? 0 : 0x10000))
            #expect(remote.usingLatinInput != latin && remote.capsLocked != locked)
            #expect(remote.readKeyboard() == local.readKeyboard())
            // A menu change on the controlled desktop just before crossing back.
            remote.usingLatinInput = latin
            receiver.session.stop(now: now(), destination: local.point)
            try await eventually { source.session.role == .local && local.usingLatinInput == latin }
            #expect(local.capsLocked != locked && remote.readKeyboard() == local.readKeyboard())
        }
    }
}
