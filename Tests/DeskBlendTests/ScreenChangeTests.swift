import AppKit
import Testing
@testable import DeskBlend

@Suite @MainActor struct ScreenChangeTests {
    @MainActor private final class Displays {
        var sample = DisplaySnapshot(screens: SessionFixture.desk.local,
                                     modes: [1: .init(pixels: CGSize(width: 2400, height: 1600), mirrors: 0)])
        var next: DisplaySnapshot?
        var reads = 0
        func read() -> DisplaySnapshot {
            reads += 1
            defer { next = nil }
            return next ?? sample
        }
    }

    private func startControl(_ app: AppModel) throws {
        let session = app.desk.session
        var request: UUID?
        session.configure(layout: SessionFixture.desk, enabled: true, now: app.now - 1)
        session.send = { if case .request = $0 { request = $0.id } }
        session.takeOver(now: app.now)
        session.receive(.accepted(try #require(request)), now: app.now)
        try #require(session.role == .driving)
    }

    @Test func unchangedDisplayParametersKeepSharingOnBothEnds() async throws {
        let pair = try PairFixture(), left = Desktop(), right = Desktop()
        defer { pair.stop(); left.cleanUp(); right.cleanUp() }
        let a = try left.app(pair.a), b = try right.app(pair.b)
        defer { a.terminate(); b.terminate() }
        let displays = Displays()
        displays.sample = .current()
        try #require(displays.sample.modes != nil && Monitor.validGroup(displays.sample.screens))
        let source = AppDelegate(model: a, readDisplays: displays.read)
        let target = AppDelegate(model: b, readDisplays: displays.read)
        try await pair.connect()
        try await pair.pair()
        a.setSharing(true)
        b.setSharing(true)
        let sender = a.desk.session, receiver = b.desk.session
        try await eventually { sender.enabled && receiver.enabled }
        sender.takeOver(now: a.now)
        try await eventually { sender.role == .driving && receiver.role == .receiving }
        let reception = try #require(receiver.receptionID)
        let channel = try #require(pair.a.activeMetrics)

        let center = NotificationCenter()
        defer { center.removeObserver(source); center.removeObserver(target) }
        let name = NSApplication.didChangeScreenParametersNotification
        for delegate in [source, target] {
            center.addObserver(delegate, selector: #selector(AppDelegate.screenChange), name: name, object: nil)
        }
        let down = InputFrame(.button(index: 0, down: true, count: 1, pressure: 1))
        let drag = InputFrame(.move(delta: .init(x: 7, y: 3), drag: 0, pressure: 1))
        let up = InputFrame(.button(index: 0, down: false, count: 1, pressure: 0))
        #expect(sender.local(down, at: .zero, now: a.now))
        try await eventually { right.keyboard.frames.last == down }
        displays.next = .init(screens: [], modes: nil)
        source.screenChange()
        displays.next = .init(screens: displays.sample.screens, modes: nil)
        target.screenChange()
        let relabeled = a.desk.screens.reversed().map {
            Monitor($0.id, $0.rect.minX, $0.rect.minY, $0.rect.width, $0.rect.height,
                    rotation: $0.rotation, name: "New name")
        }
        // Deliver a harmless reannouncement in order with the next input.
        pair.a.publish(.site(relabeled, ready: true))
        #expect(sender.local(drag, at: .zero, now: a.now))
        try await eventually { right.keyboard.frames.last == drag || receiver.role == .local }
        try #require(sender.role == .driving && receiver.receptionID == reception)
        #expect(Array(right.keyboard.frames.suffix(2)) == [down, drag])
        let before = displays.reads
        // Extend the ramp past a single 300 ms refresh interval.
        for i in 0..<405 {
            if i == 100 || i == 200 || i == 300 { try await Task.sleep(for: .milliseconds(120)) }
            center.post(name: name, object: nil)
        }
        #expect(displays.reads == before + 2 * 405)
        #expect(sender.local(drag, at: .zero, now: a.now))
        try await eventually { right.keyboard.frames.last == drag }
        // Every delivery needs a safety check, with one deferred rescan per endpoint.
        let rescanned = before + 2 * (405 + 1)
        try await eventually { displays.reads >= rescanned }
        #expect(sender.local(up, at: .zero, now: a.now))
        try await eventually { right.keyboard.frames.last == up }
        #expect(Array(right.keyboard.frames.suffix(4)) == [down, drag, drag, up])
        #expect(sender.role == .driving && left.keyboard.parked)
        #expect(receiver.role == .receiving && receiver.receptionID == reception)
        #expect(sender.history.isEmpty && receiver.history.isEmpty)
        #expect(displays.reads == rescanned)

        // A real reconfiguration on the receiving Mac must still release a held button.
        #expect(sender.local(down, at: .zero, now: a.now))
        try await eventually { right.keyboard.frames.last == down }
        let previous = displays.sample
        displays.sample.screens = []
        target.screenChange()
        #expect(receiver.role == .local && receiver.history.first?.reason == .layout)
        #expect(right.keyboard.frames.last == up)
        try await eventually { sender.role == .local && !left.keyboard.parked }
        #expect(sender.history.first?.reason == .layout && left.keyboard.restores == 1)

        let reads = displays.reads
        try await eventually { displays.reads > reads }
        #expect(receiver.displayChangePending && pair.a.activeMetrics === channel)
        displays.sample = previous // No further system notification.
        try await eventually { !receiver.displayChangePending }
        #expect(receiver.role == .local && sender.role == .local)
        receiver.takeOver(now: b.now)
        try await eventually { receiver.role == .driving && sender.role == .receiving }
        #expect(pair.a.activeMetrics === channel)
    }

    @Test func onlyConfirmedEDRStepsCanSkipFullDisplayReads() async throws {
        let desktop = Desktop(), displays = Displays()
        defer { desktop.cleanUp() }
        let app = try desktop.app(Connections(name: "EDR", localTest: true))
        defer { app.terminate() }
        app.desk.updateScreens(displays.sample.screens)
        let delegate = AppDelegate(model: app, readDisplays: displays.read)
        defer { withExtendedLifetime(delegate) {} }
        let panel = DisplayParameters.Panel(id: 1, frame: CGRect(x: 0, y: 0, width: 1200, height: 800), scale: 2)
        var sample: DisplayParameters? = .init(panels: [panel], headroom: [1], generation: 1)
        delegate.readParameters = { sample }
        try startControl(app)
        let session = app.desk.session
        let initial = displays.reads
        delegate.screenChange()
        for step in 1...400 {
            sample?.headroom = [1 + CGFloat(step) / 1000]
            delegate.screenChange()
        }
        #expect(displays.reads == initial + 1)
        #expect(session.role == .driving && session.history.isEmpty)
        try await eventually { displays.reads >= initial + 2 }
        #expect(displays.reads == initial + 2)
        sample?.headroom = [1.5]
        delegate.screenChange() // New burst always takes a full reading.
        delegate.screenChange() // No EDR delta.
        sample = nil
        delegate.screenChange() // No reliable observation.
        sample = .init(panels: [panel], headroom: [1.4], generation: 1)
        delegate.screenChange()
        sample?.headroom = [1.3]
        sample?.panels[0].scale = 1
        delegate.screenChange()
        #expect(displays.reads == initial + 7)
        try #require(session.role == .driving)
        // Pixel-only mode change coincides with the next EDR step.
        displays.sample.modes?[1] = .init(pixels: CGSize(width: 1200, height: 800), mirrors: 0)
        sample?.generation = 2
        sample?.headroom = [1.2]
        delegate.screenChange()
        #expect(session.role == .local && session.history.map(\.reason) == [.layout])
        #expect(desktop.keyboard.restores == 1)
    }

    @Test func displayLabelsDoNotInvalidateRouting() async throws {
        let desktop = Desktop()
        defer { desktop.cleanUp() }
        let app = try desktop.app(Connections(name: "Displays", localTest: true))
        defer { app.terminate() }
        let displays = Displays()
        displays.sample.screens.append(Monitor("second", -900, 0, 900, 800))
        app.desk.updateScreens(displays.sample.screens)
        let delegate = AppDelegate(model: app, readDisplays: displays.read)
        defer { withExtendedLifetime(delegate) {} }
        displays.sample.screens = displays.sample.screens.reversed().map {
            Monitor($0.id, $0.rect.minX, $0.rect.minY, $0.rect.width, $0.rect.height,
                    rotation: $0.rotation, name: "Renamed")
        }
        let session = app.desk.session
        session.configure(layout: SessionFixture.desk, enabled: true, now: app.now - 1)
        session.resistance = 12
        let edge = CGPoint(x: 1199, y: 420)
        let push = InputFrame(.move(delta: CGPoint(x: 7, y: 0), drag: nil, pressure: 0))
        _ = session.local(push, at: edge, now: app.now)
        #expect(session.role == .local)
        delegate.screenChange()
        _ = session.local(push, at: edge, now: app.now)
        #expect(session.role == .requesting)
        try await eventually { displays.reads >= 3 }
        #expect(session.role == .requesting && session.history.isEmpty)
    }

    @Test(arguments: [true, false])
    func transientModeReadFailureKeepsOnlyAReconfirmedLayout(emptyScreens: Bool) throws {
        let desktop = Desktop(), displays = Displays()
        defer { desktop.cleanUp() }
        let app = try desktop.app(Connections(name: "Transient", localTest: true))
        defer { app.terminate() }
        app.desk.updateScreens(displays.sample.screens)
        let delegate = AppDelegate(model: app, readDisplays: displays.read)
        try startControl(app)
        let session = app.desk.session
        let unreadable = DisplaySnapshot(screens: emptyScreens ? [] : displays.sample.screens, modes: nil)
        displays.next = unreadable
        delegate.screenChange()
        #expect(displays.reads == 3)
        #expect(session.role == .driving && desktop.keyboard.parked && session.history.isEmpty)

        displays.next = unreadable
        displays.sample.modes?[1] = .init(pixels: CGSize(width: 1200, height: 800), mirrors: 0)
        delegate.screenChange()
        #expect(session.role == .local && session.displayChangePending)
        #expect(session.history.map(\.reason) == [.layout] && desktop.keyboard.restores == 1)
    }

    @Test func unreadableLayoutStaysBlockedUntilItCanBeVerifiedWithoutANewNotification() async throws {
        let desktop = Desktop(), displays = Displays()
        defer { desktop.cleanUp() }
        let app = try desktop.app(Connections(name: "Unavailable", localTest: true))
        defer { app.terminate() }
        let valid = displays.sample
        app.desk.updateScreens(valid.screens)
        let delegate = AppDelegate(model: app, readDisplays: displays.read)
        defer { withExtendedLifetime(delegate) {} }
        try startControl(app)
        let session = app.desk.session
        displays.sample.modes = nil
        delegate.screenChange()
        try #require(session.role == .local && session.displayChangePending)
        let initial = displays.reads
        try await eventually { displays.reads > initial }
        #expect(session.displayChangePending)
        session.takeOver(now: app.now)
        #expect(session.role == .local)
        displays.sample = valid
        try await eventually(seconds: 2) { !session.displayChangePending }
        #expect(session.history.map(\.reason) == [.layout] && desktop.keyboard.restores == 1)
        session.takeOver(now: app.now)
        #expect(session.role == .requesting)
    }

    enum Change: CaseIterable {
        case unplug, attach, replace, move, rotate, resize, pixels, mirror, unreadable, missingMode, invalid
    }

    @Test(arguments: Change.allCases)
    func realOrUnknownChangeStopsImmediatelyDuringABurst(_ change: Change) throws {
        let desktop = Desktop(), displays = Displays()
        defer { desktop.cleanUp() }
        let app = try desktop.app(Connections(name: "Displays", localTest: true))
        defer { app.terminate() }
        let other = Monitor("second", -900, 0, 900, 800)
        if change == .unplug || change == .move { displays.sample.screens.append(other) }
        app.desk.updateScreens(displays.sample.screens)
        let delegate = AppDelegate(model: app, readDisplays: displays.read)
        try startControl(app)
        delegate.screenChange()
        try #require(desktop.keyboard.parked)
        switch change {
        case .unplug: displays.sample.screens.removeLast()
        case .attach: displays.sample.screens.append(other)
        case .replace: displays.sample.screens = [Monitor("new", 0, 0, 1200, 800)]
        case .move: displays.sample.screens[1] = Monitor("second", -900, 50, 900, 800)
        case .rotate: displays.sample.screens = [Monitor("left", 0, 0, 1200, 800, rotation: 180)]
        case .resize: displays.sample.screens = [Monitor("left", 0, 0, 1440, 900)]
        case .pixels: displays.sample.modes?[1] = .init(pixels: CGSize(width: 1200, height: 800), mirrors: 0)
        case .mirror: displays.sample.modes?[2] = .init(pixels: CGSize(width: 1200, height: 800), mirrors: 1)
        case .unreadable: displays.sample.screens = []
        case .missingMode: displays.sample.modes = nil
        case .invalid: displays.sample.screens.append(displays.sample.screens[0])
        }
        delegate.screenChange()
        let session = app.desk.session
        #expect(session.role == .local && !desktop.keyboard.parked)
        #expect(session.history.map(\.reason) == [.layout])
        #expect(desktop.keyboard.restores == 1)
    }

    @Test func layoutRecheckRunsDuringANestedAppKitLoop() throws {
        let desktop = Desktop(), displays = Displays()
        defer { desktop.cleanUp() }
        let app = try desktop.app(Connections(name: "Displays", localTest: true))
        defer { app.terminate() }
        app.desk.updateScreens(displays.sample.screens)
        let delegate = AppDelegate(model: app, readDisplays: displays.read)
        defer { withExtendedLifetime(delegate) {} }
        try startControl(app)
        delegate.screenChange()
        displays.sample.screens = [Monitor("left", 0, 0, 800, 1200, rotation: 90)]
        let deadline = Date(timeIntervalSinceNow: 1)
        while Date() < deadline && app.desk.session.role == .driving {
            _ = RunLoop.main.run(mode: .default, before: Date(timeIntervalSinceNow: 0.02))
        }
        #expect(app.desk.session.history.map(\.reason) == [.layout])
        #expect(app.desk.screens == displays.sample.screens)
    }

    @Test func settledSnapshotCatchesChangesThatArriveAfterTheNotification() async throws {
        let desktop = Desktop(), displays = Displays()
        defer { desktop.cleanUp() }
        let app = try desktop.app(Connections(name: "Displays", localTest: true))
        defer { app.terminate() }
        app.desk.updateScreens(displays.sample.screens)
        let delegate = AppDelegate(model: app, readDisplays: displays.read)
        defer { withExtendedLifetime(delegate) {} }
        try startControl(app)
        delegate.screenChange()
        try #require(desktop.keyboard.parked)
        displays.sample.screens = [Monitor("left", 0, 0, 800, 1200, rotation: 90)]
        try await eventually { app.desk.screens == displays.sample.screens }
        #expect(!desktop.keyboard.parked && desktop.keyboard.restores == 1)
        #expect(app.desk.session.history.map(\.reason) == [.layout])
    }

    @Test func noTakeoverUsesStaleCoordinatesWhileARealChangeSettles() async throws {
        let desktop = Desktop(), displays = Displays()
        defer { desktop.cleanUp() }
        let app = try desktop.app(Connections(name: "Displays", localTest: true))
        defer { app.terminate() }
        app.desk.updateScreens(displays.sample.screens)
        let delegate = AppDelegate(model: app, readDisplays: displays.read)
        defer { withExtendedLifetime(delegate) {} }
        try startControl(app)
        displays.sample.screens = [Monitor("left", 0, 0, 800, 1200, rotation: 90)]
        delegate.screenChange()
        let session = app.desk.session
        try #require(session.role == .local && !desktop.keyboard.parked)
        session.takeOver(now: app.now)
        #expect(session.role == .local)
        let id = UUID()
        var rejection: UUID?
        session.send = { if case .stop = $0 { rejection = $0.id } }
        session.receive(.request(id, CGPoint(x: 900, y: 220)), now: app.now)
        #expect(session.role == .local && rejection == id)
        // A transient reconfiguration may return to the original layout.
        displays.sample.screens = SessionFixture.desk.local
        delegate.screenChange()
        try await eventually { displays.reads >= 4 }
        #expect(session.history.map(\.reason) == [.layout])
        #expect(session.role == .local && desktop.keyboard.restores == 1)
        session.takeOver(now: app.now)
        #expect(session.role == .requesting)
    }

    @Test func pendingDisplayRefreshDoesNotOverrideFocusLossOrReclaimControl() async throws {
        let desktop = Desktop(), displays = Displays()
        defer { desktop.cleanUp() }
        let app = try desktop.app(Connections(name: "Displays", localTest: true))
        defer { app.terminate() }
        app.desk.updateScreens(displays.sample.screens)
        let delegate = AppDelegate(model: app, readDisplays: displays.read)
        defer { withExtendedLifetime(delegate) {} }
        try startControl(app)
        delegate.screenChange()
        delegate.applicationDidResignActive(Notification(name: NSApplication.didResignActiveNotification))
        #expect(!desktop.keyboard.parked && app.desk.session.role == .local)
        try await eventually { displays.reads >= 3 }
        #expect(app.desk.session.history.map(\.reason) == [.focus])
        #expect(desktop.keyboard.restores == 1 && app.desk.session.role == .local)
    }
}
