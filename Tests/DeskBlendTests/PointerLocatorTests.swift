import AppKit
import Testing
@testable import DeskBlend

@Suite @MainActor struct PointerLocatorTests {
    private func move(_ dx: CGFloat, _ dy: CGFloat = 0, drag: UInt8? = nil) -> InputFrame {
        InputFrame(.move(delta: .init(x: dx, y: dy), drag: drag, pressure: 0))
    }

    private func shake(_ f: SessionFixture) {
        for dx in [12, -12, 12, -12] as [CGFloat] {
            for _ in 0..<6 {
                f.t += 0.01
                f.send(move(dx))
            }
        }
    }

    @Test func rapidShakeLocatesOnlyTheReceivingPointerWithoutExtraInput() {
        let f = SessionFixture()
        f.begin()
        let start = f.db.point
        let count = f.db.frames.count
        shake(f)
        #expect(f.db.locatingPointer)
        #expect(!f.da.locatingPointer)
        #expect(f.db.frames.count == count + 24)
        #expect(f.db.point == start)
        #expect(f.b.role == .receiving && f.a.role == .driving)
    }

    @Test func singleDirectionCorrectionsJitterAndSlowReversalsDoNotLocate() {
        let f = SessionFixture()
        f.begin()
        for dx in [110, -3, 120, -3, 90, -4, 40, -100, 80, -10, 10, -10, 10] as [CGFloat] {
            f.t += 0.01
            f.send(move(dx))
        }
        #expect(!f.db.locatingPointer)
        for dy in [90, -90, 90, -90] as [CGFloat] {
            f.t += 0.21
            f.send(move(0, dy))
        }
        #expect(!f.db.locatingPointer)
    }

    @Test func shortRapidShakeCanStartHalfwayBetweenTheTwoExtremes() {
        let f = SessionFixture()
        f.begin()
        for dx in [20, -40, 40, -40, 40] as [CGFloat] {
            f.t += 0.045
            f.send(move(dx))
        }
        #expect(f.db.locatingPointer)
    }

    @Test func verticalShakeSurvivesCoalescedMovesAndTrackpadContactFrames() {
        let f = SessionFixture()
        f.begin()
        f.b.speed = 0.5
        for dy in [60, -60, 60, -60] as [CGFloat] {
            f.t += 0.07
            f.send(.init(.gesture(.init(type: 29, subtype: 0, phase: 2))))
            f.send(move(1, dy))
        }
        #expect(f.db.locatingPointer)
    }

    @Test func clickCancelsAndDraggingDoesNotLocateOrCarryMomentum() {
        let f = SessionFixture()
        f.begin()
        shake(f)
        f.send(.init(.button(index: 0, down: true, count: 1, pressure: 1)))
        #expect(!f.db.locatingPointer)
        for dx in [60, -60, 60, -60] as [CGFloat] {
            f.t += 0.01
            f.send(move(dx, drag: 0))
        }
        shake(f) // Even a plain movement with a button still down is ineligible.
        #expect(!f.db.locatingPointer)
        f.send(.init(.button(index: 0, down: false, count: 1, pressure: 0)))
        f.send(move(60))
        #expect(!f.db.locatingPointer)
        #expect(f.b.role == .receiving)
    }

    @Test func crossingBackAndDisconnectClearTheLocatorBetweenSessions() {
        let f = SessionFixture()
        f.begin()
        f.t += 0.4
        shake(f)
        #expect(f.db.locatingPointer)
        f.send(move(-900))
        #expect(f.a.role == .local && f.b.role == .local)
        #expect(!f.db.locatingPointer)
        f.begin()
        f.send(move(60))
        #expect(!f.db.locatingPointer)
        shake(f)
        #expect(f.db.locatingPointer)
        f.b.configure(layout: nil, enabled: false, now: f.t, reason: .disconnected)
        #expect(!f.db.locatingPointer)
    }

    @Test func queuedSlowMotionDoesNotBecomeAShakeWhenTheMainThreadCatchesUp() {
        let f = SessionFixture()
        let id = UUID()
        f.b.receive(.request(id, .init(x: 700, y: 400)), now: f.t)
        f.b.receive(.start(id), now: f.t)
        for i in 1...4 {
            let input = move(i.isMultiple(of: 2) ? -70 : 70)
            f.b.receive(.event(id, UInt64(i), input), now: f.t + 0.9, arrived: f.t + Double(i) * 0.2)
        }
        #expect(!f.db.locatingPointer)
        #expect(f.b.role == .receiving && f.db.frames.count == 5)
    }

    @Test func localTakeoverAndFailedDeliveryDismissImmediately() {
        for local in [true, false] {
            let f = SessionFixture()
            f.begin()
            shake(f)
            #expect(f.db.locatingPointer)
            if local {
                #expect(!f.b.local(move(10), at: f.db.point, now: f.t))
            } else {
                f.db.allow = false
                f.send(move(10))
            }
            #expect(f.b.role == .local && !f.db.locatingPointer)
        }
    }

    @Test func shakeFollowsControlInBothDirectionsOverTLS() async throws {
        let pair = try PairFixture(), left = Desktop(), right = Desktop()
        defer { pair.stop(); left.cleanUp(); right.cleanUp() }
        let a = try left.app(pair.a), b = try right.app(pair.b)
        defer { a.terminate(); b.terminate() }
        a.desk.updateScreens(SessionFixture.desk.local)
        b.desk.updateScreens(SessionFixture.desk.remote)
        try await pair.connect()
        try await pair.pair()
        a.setSharing(true)
        b.setSharing(true)
        try await eventually { a.desk.session.enabled && b.desk.session.enabled }
        for (app, receiver, source, target) in [(a, b, left, right), (b, a, right, left)] {
            app.desk.session.takeOver(now: app.now)
            try await eventually { app.desk.session.role == .driving && receiver.desk.session.role == .receiving }
            let start = target.keyboard.point
            for dx in [10, -10, 10, -10] as [CGFloat] {
                for _ in 0..<8 { #expect(source.tap.consume(move(dx), .zero)) }
            }
            try await eventually { target.keyboard.locatingPointer && target.keyboard.point == start }
            #expect(!source.keyboard.locatingPointer && source.keyboard.parked)
            app.desk.session.stop(now: app.now)
            try await eventually { a.desk.session.role == .local && b.desk.session.role == .local }
            #expect(!target.keyboard.locatingPointer)
        }
    }

    @Test func enlargementPreservesTheOriginalCursorColorsAndTransparency() throws {
        _ = NSApplication.shared
        let panel = LocatorPanel()
        let image = NSImage(size: .init(width: 24, height: 24), flipped: false) { rect in
            NSColor.systemRed.setFill()
            rect.insetBy(dx: 3, dy: 3).fill()
            NSColor.black.setFill()
            rect.insetBy(dx: 6, dy: 6).fill()
            return true
        }
        for cursor in [NSCursor.arrow, .iBeam, NSCursor(image: image, hotSpot: .zero)] {
            panel.prepare(cursor)
            let view = try #require(panel.contentView?.subviews.compactMap { $0 as? NSImageView }.first)
            let original = try #require(cursor.image.tiffRepresentation)
            let displayed = try #require(view.image?.tiffRepresentation)
            #expect(displayed == original)
        }
    }

    @Test func nativeLocatorIsTemporaryClickThroughAndNeverBecomesKey() async throws {
        _ = NSApplication.shared
        let device = NativeInputDevice()
        let before = NSApp.windows
        let key = NSApp.keyWindow
        defer { device.dismissPointerLocator() }
        device.locatePointer()
        let panels = { NSApp.windows.filter { !before.contains($0) && $0 is NSPanel && $0.isVisible } }
        try await eventually(seconds: 1) { !panels().isEmpty }
        let panel = try #require(panels().first)
        #expect(panel.styleMask.contains(.nonactivatingPanel))
        #expect(!panel.canBecomeKey && !panel.canBecomeMain && panel.ignoresMouseEvents)
        #expect(panel.level == NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.cursorWindow))))
        #expect(NSApp.keyWindow === key)
        #expect(panel.collectionBehavior.contains([.canJoinAllSpaces, .fullScreenAuxiliary]))
        let image = try #require(panel.contentView?.subviews.compactMap { $0 as? NSImageView }.first)
        let size = try #require(image.image?.size)
        #expect(size.width > 0 && size.height > 0)
        try await eventually(seconds: 1) { image.frame.width == size.width * 3 && image.frame.height == size.height * 3 }
        device.locatePointer()
        #expect(panels() == [panel])
        try await eventually(seconds: 1) { !panel.isVisible }
        device.locatePointer()
        try await eventually(seconds: 1) { panel.isVisible }
        device.dismissPointerLocator()
        #expect(!panel.isVisible)
    }
}
