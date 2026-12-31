import AppKit
import Testing
@testable import DeskBlend

@Suite struct DeliveryTests {
    private func roundTrip(_ frame: InputFrame) throws -> InputFrame {
        let point = CGPoint(x: 51, y: -17)
        let event = try #require(EventDelivery.build(frame, at: point, marker: 606))
        #expect(event.integer(42) == 606)
        #expect(event.location == point)
        let converted = try #require(InputFrame.capture(event))
        #expect(converted.valid)
        #expect(InputFrame.capture(event, type: event.type) == converted)
        return converted
    }

    @Test @MainActor func topEdgeActivationUsesAnInteriorSafePoint() {
        let screens = [Monitor("main", 0, 0, 1200, 800)]
        #expect(NativeInputDevice.activationSafePoint(for: .init(x: 400, y: 3), in: screens) == .init(x: 400, y: 32))
        #expect(NativeInputDevice.activationSafePoint(for: .init(x: 400, y: 8), in: screens) == .init(x: 400, y: 32))
        #expect(NativeInputDevice.activationSafePoint(for: .init(x: 400, y: 17), in: screens) == nil)
    }

    @Test func keyboardAndMedia() throws {
        for input in [
            InputFrame(.key(code: 0, action: .down, keyboard: 41, repeated: true), flags: 0x100008),
            InputFrame(.key(code: 0, action: .up, keyboard: 41, repeated: false)),
            InputFrame(.key(code: 61, action: .flags, keyboard: 41, repeated: false), flags: 0x080040),
            InputFrame(.key(code: 63, action: .flags, keyboard: 41, repeated: false), flags: 0x800000),
            InputFrame(.media(code: 16, down: true, repeated: false), flags: 0x00000a00),
            InputFrame(.media(code: 7, down: false, repeated: false), flags: 0x00000b00)
        ] { #expect(try roundTrip(input) == input) }
    }

    @MainActor private final class ShortcutMenu: NSObject {
        let device = NativeInputDevice()
        let bar = NSMenu()
        let apple = NSMenu()
        let panel: NSMenuItem
        var actions: [NSMenuItem] = []
        var posted: [InputFrame] = []

        override init() {
            _ = NSApplication.shared
            bar.addItem(withTitle: "", action: nil, keyEquivalent: "").submenu = apple
            apple.autoenablesItems = false
            panel = apple.addItem(withTitle: "List", action: #selector(record(_:)), keyEquivalent: "⎋")
            super.init()
            panel.target = self
            panel.keyEquivalentModifierMask = [.command, .option]
            let alternate = apple.addItem(withTitle: "Alternate", action: #selector(record(_:)), keyEquivalent: "⎋")
            alternate.target = self
            alternate.keyEquivalentModifierMask = [.command, .option, .shift]
            alternate.isAlternate = true
            device.mainMenu = { [bar] in bar }
            device.checkPermissions = { Permissions(listen: true, post: true, targets: true, secure: false) }
            device.postKeyEvent = { [weak self] event in
                if let frame = InputFrame.capture(event) { self?.posted.append(frame) }
            }
        }

        @objc func record(_ sender: NSMenuItem) { actions.append(sender) }
    }

    private func escape(_ action: KeyAction = .down, flags: UInt64 = 0x180028, repeated: Bool = false) -> InputFrame {
        InputFrame(.key(code: 53, action: action, keyboard: 41, repeated: repeated), flags: flags)
    }

    @Test @MainActor func forceQuitShowsOnlyTheListOncePerPressAndResetsOnDisconnect() {
        let menu = ShortcutMenu()
        let session = SessionFixture()
        session.begin()
        session.db.receive = { frame in
            guard case .key = frame.action else { return false }
            return menu.device.post(frame, at: .zero)
        }
        session.send(escape())
        session.send(escape(repeated: true))
        let modifierUp = InputFrame(.key(code: 55, action: .flags, keyboard: 41, repeated: false), flags: 0x80020)
        session.send(modifierUp)
        session.send(escape(flags: 0, repeated: true))
        session.send(escape(.up, flags: 0))
        #expect(menu.actions == [menu.panel])
        #expect(menu.posted == [modifierUp])

        session.send(escape(flags: 0x180050)) // Right-side modifiers.
        session.b.stop(now: session.t)
        #expect(menu.actions == [menu.panel, menu.panel])
        #expect(menu.posted == [modifierUp])
        let plain = escape(flags: 0)
        #expect(menu.device.post(plain, at: .zero))
        #expect(menu.posted == [modifierUp, plain])
    }

    @Test @MainActor func forceQuitIgnoresCapsLockAndRequiresAnUnambiguousAppleMenuItem() {
        let menu = ShortcutMenu()
        let down = escape(flags: 0x190050)
        let up = escape(.up, flags: 0x10000)
        #expect(menu.device.post(down, at: .zero))
        #expect(menu.device.post(up, at: .zero))
        #expect(menu.actions == [menu.panel])
        #expect(menu.posted.isEmpty)

        let duplicate = menu.apple.addItem(withTitle: "Other", action: #selector(ShortcutMenu.record(_:)), keyEquivalent: "⎋")
        duplicate.target = menu
        duplicate.keyEquivalentModifierMask = [.command, .option]
        #expect(menu.device.post(down, at: .zero))
        #expect(menu.device.post(up, at: .zero))
        #expect(menu.actions == [menu.panel])
        #expect(menu.posted == [down, up])
    }

    @Test @MainActor func forceQuitLeavesOtherKeysAndUnmatchedReleasesToQuartz() {
        let menu = ShortcutMenu()
        let frames = [escape(flags: 0), escape(flags: 0x80000), escape(flags: 0x100000), escape(flags: 0xc0000),
                      escape(flags: 0x1a0000), escape(flags: 0x1c0000), escape(flags: 0x980000),
                      escape(repeated: true), escape(.up),
                      InputFrame(.key(code: 12, action: .down, keyboard: 41, repeated: false), flags: 0x180028)]
        for frame in frames { #expect(menu.device.post(frame, at: .zero)) }
        #expect(menu.actions.isEmpty)
        #expect(menu.posted == frames)
    }

    @Test @MainActor func forceQuitFallsBackWhenTheListIsUnavailable() {
        let menu = ShortcutMenu()
        func expectFallback() {
            menu.posted.removeAll()
            let frames = [escape(), escape(repeated: true), escape(.up)]
            for frame in frames { #expect(menu.device.post(frame, at: .zero)) }
            #expect(menu.actions.isEmpty)
            #expect(menu.posted == frames)
        }
        menu.panel.isEnabled = false
        expectFallback()
        menu.panel.isEnabled = true
        menu.panel.isHidden = true
        expectFallback()
        menu.panel.isHidden = false
        menu.device.checkPermissions = { Permissions(listen: true, post: true, targets: true, secure: true) }
        expectFallback()
        menu.device.checkPermissions = { Permissions(listen: true, post: true, targets: true, secure: false) }
        menu.bar.items.first?.title = "Other"
        expectFallback()
        menu.bar.items.first?.title = ""
        menu.apple.removeItem(menu.panel)
        expectFallback()
        menu.device.mainMenu = { nil }
        expectFallback()
    }

    @Test func plainMotionKeepsPressureAndDeltasWithoutAButton() throws {
        let move = InputFrame(.move(delta: .init(x: -4, y: 9), drag: nil, pressure: 153.0/255.0), flags: 0x20000)
        let event = try #require(EventDelivery.build(move, at: .zero, marker: 0))
        event.setInteger(3, 7)
        #expect(InputFrame.capture(event) == move)
        #expect(InputFrame.capture(event, type: .mouseMoved) == move)
    }

    @Test func mouseSideButtonsClicksAndDrag() throws {
        for button: UInt8 in [0, 1, 2, 3, 4, 7] {
            // Quartz mouse pressure has 8-bit precision. 153/255 is exact.
            let click = InputFrame(.button(index: button, down: true, count: 2, pressure: 153.0/255.0))
            #expect(try roundTrip(click) == click)
            let drag = InputFrame(.move(delta: .init(x: -6, y: 7), drag: button, pressure: 153.0/255.0))
            #expect(try roundTrip(drag) == drag)
        }
    }

    @Test func preciseScroll() throws {
        let slide = InputFrame(.wheel(.init(fields: [11: -1, 12: 2, 88: 1, 93: -0.5, 94: 0.25,
                                                        96: -6, 97: 3, 99: 2, 137: 1, 177: 6, 178: -7])))
        let parsed = try roundTrip(slide)
        #expect(parsed == slide)
        let inertia = InputFrame(.wheel(.init(fields: [88: 1, 96: -3, 123: 2])))
        #expect(try roundTrip(inertia) == inertia)
    }

    @Test(arguments: [-3, 1])
    func lineWheelRetainsNativePointAndFixedDeltas(lines: Int32) throws {
        let input = InputFrame(.wheel(.init(fields: [11: Double(lines)])))
        let event = try #require(EventDelivery.build(input, at: .zero, marker: 41))
        let native = try #require(CGEvent(scrollWheelEvent2Source: nil, units: .line, wheelCount: 1,
                                          wheel1: lines, wheel2: 0, wheel3: 0))
        #expect(event.integer(11) == Int64(lines))
        #expect(event.number(93) == native.number(93))
        #expect(event.integer(96) == native.integer(96))
        #expect(event.integer(88) == 0)
    }

    @Test(arguments: [[11: -1], [96: 10], [11: -1, 88: 1], [176: 2], [178: -1]] as [[UInt32: Double]])
    @MainActor func wheelMovesAnOffscreenScrollViewInBothDirections(fields: [UInt32: Double]) throws {
        // Use a fresh view per example so that the previous animation cannot
        // continue scrolling through a new, opposite-direction assertion.
        _ = NSApplication.shared
        let scroll = NSScrollView(frame: CGRect(x: 0, y: 0, width: 200, height: 160))
        let window = NSWindow(contentRect: scroll.frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.contentView = scroll
        defer { window.contentView = nil }
        scroll.documentView = NSView(frame: CGRect(x: 0, y: 0, width: 200, height: 2600))
        scroll.verticalScrollElasticity = .none
        scroll.hasVerticalScroller = true
        scroll.layoutSubtreeIfNeeded()
        let target = CGPoint(x: 50, y: 70)
        let delta = fields[11] ?? fields[96] ?? fields[176] ?? fields[178] ?? 0
        let input = InputFrame(.wheel(.init(fields: fields)))
        let cg = try #require(EventDelivery.build(input, at: target, marker: 1024))
        let event = try #require(NSEvent(cgEvent: cg))
        #expect(cg.location == target && EventTap.isInjected(cg, marker: 1024))
        try #require(event.scrollingDeltaY * delta > 0)
        scroll.contentView.scroll(to: .init(x: 0, y: 1000))
        let start = scroll.documentVisibleRect.origin.y
        scroll.scrollWheel(with: event)
        let deadline = ContinuousClock.now + .seconds(1)
        while scroll.documentVisibleRect.origin.y == start && ContinuousClock.now < deadline {
            RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.005))
        }
        #expect((scroll.documentVisibleRect.origin.y - start) * delta > 0)
    }

    @Test func horizontalWheelAndPreciseGestureBoundaries() throws {
        let sideways = InputFrame(.wheel(.init(fields: [12: 2, 94: 1.5, 97: 17])))
        #expect(try roundTrip(sideways) == sideways)
        for phase in [1.0, 4, 8] {
            let boundary = InputFrame(.wheel(.init(fields: [88: 1, 99: phase, 178: 1])))
            #expect(try roundTrip(boundary) == boundary)
        }
    }

    @Test func forbiddenFieldNumbersAndOutOfRange() {
        #expect(!InputFrame(.wheel(.init(fields: [42: 12]))).valid)
        #expect(!InputFrame(.move(delta: .init(x: 2_000_000, y: 0), drag: nil, pressure: 0)).valid)
        #expect(!InputFrame(.key(code: 400, action: .up, keyboard: 1, repeated: false)).valid)
        #expect(!InputFrame(.media(code: 6, down: true, repeated: false)).valid)
        #expect(!InputFrame(.button(index: 255, down: true, count: 1, pressure: 1)).valid)
    }

    @Test func releasesHeldStateAndDoesNotReplayClicks() {
        var state = InputLedger()
        let down = InputFrame(.button(index: 1, down: true, count: 1, pressure: 1))
        state.apply(down)
        state.apply(InputFrame(.key(code: 55, action: .flags, keyboard: 41, repeated: false), flags: 0x100008))
        state.apply(InputFrame(.key(code: 20, action: .down, keyboard: 41, repeated: false)))
        state.apply(InputFrame(.gesture(.init(type: 30, subtype: 23, phase: 1, fields: [123: 1]))))
        state.apply(InputFrame(.wheel(.init(fields: [88: 1, 123: 1]))))
        #expect(!state.neutral)
        let releases = state.releaseAll()
        #expect(releases.count == 5)
        #expect(releases.contains(.init(.button(index: 1, down: false, count: 1, pressure: 0))))
        #expect(releases.contains { if case .gesture(let g) = $0.action { return g.phase == 8 }; return false })
        #expect(releases.contains { if case .wheel(let w) = $0.action { return w.fields[123] == 3 }; return false })
        #expect(state.neutral)
        let next = state.releaseAll()
        #expect(next.isEmpty)
    }

    @Test func handlesLeftAndRightModifiersSeparately() {
        var state = InputLedger()
        for (key, mask): (UInt16, UInt64) in [(56, 0x20002), (60, 0x20006), (56, 0x20004)] {
            state.apply(.init(.key(code: key, action: .flags, keyboard: 40, repeated: false), flags: mask))
        }
        let releases = state.releaseAll()
        #expect(releases == [.init(.key(code: 60, action: .flags, keyboard: 40, repeated: false))])
    }
}
