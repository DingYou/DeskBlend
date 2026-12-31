import AppKit
import Testing
@testable import DeskBlend

/// Offscreen control, no focus changes or system event posting. The adapter
/// models an application accepting an edit, or explicitly refusing delivery.
@MainActor final class TestField: NSObject {
    let box = NSSecureTextField()
    var clicked = false
    var submitted = 0
    var moved = false
    var reject = false
    var length: Int { box.stringValue.count }

    override init() {
        super.init()
        box.target = self
        box.action = #selector(submit)
    }
    @objc private func submit() {
        if length == 1 { submitted += 1 }
        box.stringValue = ""
    }
    func accept(_ frame: InputFrame) -> Bool {
        switch frame.action {
        case .move: moved = true
        case .button(0, true, _, _): clicked = true
        case .key(let code, .down, _, _):
            guard !reject else { return false }
            switch code {
            case 51: box.stringValue = String(box.stringValue.dropLast())
            case 36: return box.sendAction(box.action, to: box.target)
            default: box.stringValue += "x"
            }
        default: break
        }
        return true
    }
}

@Suite @MainActor struct SecureReceiverTests {
    @Test func secureSourceReturnsControlAndCannotForwardLocalInput() async throws {
        let pair = try PairFixture(), left = Desktop(), right = Desktop()
        defer { pair.stop(); left.cleanUp(); right.cleanUp() }
        let a = try left.app(pair.a), b = try right.app(pair.b)
        defer { a.terminate(); b.terminate() }
        try await pair.connect()
        try await pair.pair()
        a.setSharing(true)
        b.setSharing(true)
        let source = a.desk.session, target = b.desk.session
        try await eventually { source.enabled && target.enabled }
        source.takeOver(now: a.now)
        try await eventually { source.role == .driving && target.role == .receiving }
        left.grants.secure = true
        left.tap.interrupted(.secure)
        try await eventually { target.role == .local && source.role == .local }
        #expect(source.history.first?.reason == .secure)
        let before = right.keyboard.frames.count
        let handled = source.local(.init(.key(code: 0, action: .down, keyboard: 40, repeated: false)),
                                   at: .zero, now: a.now)
        #expect(!handled && !left.tap.isEnabled && !left.keyboard.parked)
        source.takeOver(now: a.now)
        #expect(source.role == .local && right.keyboard.frames.count == before)
        #expect(a.inputRequested && a.sharing && a.desk.localReady)
        left.grants.post = false
        a.refreshPermissions()
        try await eventually { !target.enabled && !source.enabled }
        #expect(a.inputRequested && !a.sharing && !a.desk.localReady)
    }

    enum Entry: CaseIterable { case beforeRequest, afterRequest, click, beforePoll }
    @Test(arguments: Entry.allCases)
    func trustedDesktopRemainsReachable(_ entry: Entry) async throws {
        let pair = try PairFixture(), left = Desktop(), right = Desktop()
        defer { pair.stop(); left.cleanUp(); right.cleanUp() }
        let a = try left.app(pair.a), b = try right.app(pair.b)
        defer { a.terminate(); b.terminate() }
        a.desk.updateScreens(SessionFixture.desk.local)
        b.desk.updateScreens(SessionFixture.desk.remote)
        try await pair.connect()
        try await pair.pair()
        let field = TestField()
        right.keyboard.receive = field.accept
        let sender = a.desk.session, target = b.desk.session
        let both = ShareOptions(clipboard: true, files: true)
        for app in [a, b] { app.setExchange(both); app.setSharing(true) }
        try await eventually { sender.enabled && target.enabled }
        func enter() async throws {
            sender.takeOver(now: a.now)
            try await eventually { sender.role == .driving && target.role == .receiving }
        }
        func send(_ frame: InputFrame) {
            let handled = sender.local(frame, at: .zero, now: a.now)
            #expect(handled)
        }
        func key(_ code: UInt16) {
            send(.init(.key(code: code, action: .down, keyboard: 40, repeated: false)))
            send(.init(.key(code: code, action: .up, keyboard: 40, repeated: false)))
        }
        func edit() async throws {
            let count = field.submitted
            key(0)
            key(0)
            try await eventually { field.length == 2 }
            key(51)
            try await eventually { field.length == 1 }
            key(36)
            try await eventually { field.submitted == count + 1 && field.length == 0 }
        }
        if entry == .afterRequest {
            let original = pair.b.onInput
            pair.b.onInput = { command in
                original?(command)
                if case .request = command { right.grants.secure = true }
            }
        } else if entry == .beforeRequest {
            right.grants.secure = true
            b.refreshPermissions()
        }
        try await enter()
        send(.init(.button(index: 0, down: true, count: 1, pressure: 0)))
        send(.init(.button(index: 0, down: false, count: 1, pressure: 0)))
        try await eventually { field.clicked && field.moved }
        right.grants.secure = true
        if entry == .click { right.tap.interrupted(.secure) }
        try await edit()
        b.refreshPermissions()
        #expect(b.inputRequested && b.exchangeChoice == both && b.desk.localReady)
        #expect(!right.tap.isEnabled && !target.keyboard.allowed())
        #expect(b.exchange.link.local == .off)
        // Move across the return seam with no local keyboard or pointer on B.
        let seam = try #require(b.desk.layout?.segments.first)
        let side = seam.edge.side
        right.keyboard.readback = side.point(axis: seam.boundary - side.sign, along: (seam.low + seam.high) / 2)
        try await Task.sleep(for: .milliseconds(400))
        send(.init(.move(delta: side.point(axis: 40 * side.sign, along: 0), drag: nil, pressure: 0)))
        try await eventually { sender.role == .local && target.role == .local }
        target.takeOver(now: b.now)
        #expect(target.role == .local)
        try await enter()
        try await edit()
        pair.a.disconnectCurrent()
        try await eventually { !target.enabled && !sender.enabled && !left.keyboard.parked }
        try await pair.connect()
        try await eventually { target.enabled && sender.enabled }
        #expect(target.role == .local && field.length == 0 && field.submitted == 2)
        try await enter()
        try await edit()
        field.reject = true
        key(0)
        try await eventually { sender.role == .local && target.role == .local }
        #expect(b.lastInputIssue != nil && !left.keyboard.parked && field.length == 0)
        #expect(b.inputRequested && b.exchangeChoice == both)
        try await enter()
        right.console = .locked
        b.updateConsole()
        try await eventually { !sender.enabled && !target.enabled }
        #expect(!b.desk.localReady && !left.keyboard.parked)
        right.console = .desktop
        b.updateConsole()
        try await eventually { target.enabled && sender.enabled }
        b.stopAllSharing()
        try await eventually { !sender.enabled && !target.enabled }
        right.grants.secure = false
        b.refreshPermissions()
        #expect(!b.inputRequested && b.exchangeChoice == .off && !b.desk.localReady)
    }
}
