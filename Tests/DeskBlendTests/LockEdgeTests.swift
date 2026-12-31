import AppKit
import LoginKit
import Testing
@testable import DeskBlend

extension LoginPad {
    func pressForTest(_ code: UInt16) throws {
        let event = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: 0, context: nil, characters: "",
            charactersIgnoringModifiers: "", isARepeat: false, keyCode: code))
        keyDown(with: event)
    }
}

@Suite struct LockEdgeTests {
    private let layout = DisplayLayout.arrange(local: [Monitor("a", 0, 0, 1000, 800)],
                                               remote: [Monitor("b", 0, 0, 1000, 800)], side: .right)
    private let inside = CGPoint(x: 850, y: 300)
    private let seam = CGPoint(x: 999, y: 300)
    private let offer = LoginOffer(surface: .locked)

    @MainActor private func openLock() throws -> (LoginControl, UUID) {
        let control = LoginControl()
        var pending: UUID?
        control.focused = { true }
        control.send = { if case .open(_, let id) = $0 { pending = id } }
        control.receive(.offer(offer), now: 0)
        control.begin(now: 0)
        let id = try #require(pending)
        control.receive(.ready(id), now: 0)
        return (control, id)
    }

    @Test(arguments: Side.allCases)
    @MainActor func pushingBackAcrossTheEntrySeamEndsControlBeforeUnlock(_ side: Side) throws {
        let desk = DisplayLayout.arrange(local: layout.local, remote: layout.remote, side: side)
        let segment = try #require(desk.enabledSegments.first)
        let start = side.point(axis: segment.boundary - side.sign, along: 300)
        let hit = try #require(desk.crossing(point: start, movement: side.point(axis: side.sign, along: 0)))
        let pointer = try #require(LockPointer(entry: hit, layout: desk, resistance: 12))
        let (control, id) = try openLock()
        var stops = 0, actions = 0
        var released: CGPoint?
        control.ended = { released = pointer.returnTarget }
        control.send = { message in
            switch message {
            case .stop(let token, _) where token == id: stops += 1
            case .action: actions += 1
            default: break
            }
        }
        pointer.move(side.point(axis: 200 * side.sign, along: 50), click: false, control: control, now: 0.1)
        try #require(control.active && actions == 1)
        // Returning cannot wait for the next 60 Hz network update.
        pointer.move(side.point(axis: -300 * side.sign, along: 0), click: false, control: control, now: 0.101, post: false)
        #expect(!control.engaged && stops == 1)
        let target = try #require(released)
        #expect(side.axis(target) == segment.boundary - side.sign * 4)
        #expect(abs(side.along(target) - 350) < 1)
        control.perform(.key(48, 0), now: 0.2)
        #expect(actions == 1)
    }

    @MainActor @Test func onlyTheOriginalSeamAcceptsReturnAndSmallPushesAccumulate() throws {
        var desk = DisplayLayout(local: layout.local + [Monitor("above", 0, -300, 1000, 300)],
                                 remote: layout.remote, settings: .init(offset: .init(x: 1000, y: -200)))
        let hit = try #require(desk.crossing(point: seam, movement: .init(x: 5, y: 0)))
        let pointer = try #require(LockPointer(entry: hit, layout: desk, resistance: 12))
        desk.settings.disabled.insert(hit.edge)
        #expect(LockPointer(entry: hit, layout: desk, resistance: 12) == nil)
        let (control, _) = try openLock()
        // This part of the same edge leads to a different local display.
        pointer.move(.init(x: -50, y: -360), click: false, control: control, now: 0.1)
        try #require(control.active && pointer.returnTarget == nil)
        pointer.move(.init(x: 0, y: 300), click: false, control: control, now: 0.2)
        pointer.move(.zero, click: true, control: control, now: 0.25)
        pointer.move(.init(x: -6, y: 0), click: false, control: control, now: 0.3, post: false)
        pointer.move(.zero, click: false, control: control, now: 0.33)
        try #require(control.active && pointer.returnTarget == nil)
        pointer.move(.init(x: -6, y: 0), click: false, control: control, now: 0.35)
        let target = try #require(pointer.returnTarget)
        #expect(!control.engaged && target.x == 996 && abs(target.y - 240) < 1)
    }

    @MainActor @Test func firstKeyAfterReadyDoesNotRequireClickOrRefreshTick() throws {
        let access = AccessCenter(links: Connections(name: "A", localTest: true))
        let control = access.control
        var id: UUID?
        var focused = true
        var events: [LoginAction] = []
        control.focused = { focused }
        control.send = {
            if case .open(_, let token) = $0 { id = token }
            if case .action(_, _, let action) = $0 { events.append(action) }
        }
        let hit = try #require(layout.crossing(point: seam, movement: CGPoint(x: 9, y: 0)))
        let pointer = try #require(LockPointer(entry: hit, layout: layout, resistance: 12))
        let pad = LoginPad(frame: .zero)
        pad.access = access
        pad.pointer = pointer
        control.receive(.offer(offer), now: access.now)
        control.begin(now: access.now)
        pointer.move(.zero, click: true, control: control, now: access.now)
        try pad.pressForTest(48)
        #expect(events.isEmpty)
        control.receive(.ready(try #require(id)), now: access.now)
        try pad.pressForTest(0)
        pad.refreshPointer()
        #expect(events == [.pointer(pointer.point.x, pointer.point.y, click: false), .key(0, 0)])
        pointer.move(.init(x: 2000, y: -1000), click: true, control: control, now: access.now)
        #expect(events.last == .pointer(1, 0, click: true))
        focused = false
        try pad.pressForTest(36)
        #expect(!control.active && events.count == 3)
    }

    @Test @MainActor func rotatedMainAndSecondaryEntry() throws {
        let multiple = DisplayLayout.arrange(local: layout.local,
            remote: [Monitor("main", 0, 0, 600, 900, rotation: 270), Monitor("second", -800, 0, 800, 600)], side: .right)
        let hit = try #require(multiple.crossing(point: seam, movement: .init(x: 2, y: 0)))
        #expect(hit.edge.remote == "second")
        let cursor = try #require(LockPointer(entry: hit, layout: multiple, resistance: 12))
        #expect(cursor.point.x < 0.01 && abs(cursor.point.y - 0.5) < 0.01)
        let (control, _) = try openLock()
        cursor.move(.init(x: -25, y: 89.9), click: false, control: control, now: 0.1)
        let target = try #require(cursor.returnTarget)
        #expect(!control.active && target.x == 996 && abs(target.y - 360) < 1)
    }

    @Test func requiresFreshTravelAndLockedOffer() throws {
        var gate = LockEdge()
        let context = LockEdge.Context(pin: "p", layout: layout, application: 123, activity: 4)
        func sample(_ p: CGPoint, _ now: Double, _ grant: LoginOffer?) -> LockEdge.Action? {
            gate.sample(p, context: context, offer: grant, wake: false, now: now)
        }
        #expect(sample(seam, 0, offer) == nil)
        #expect(sample(inside, 0.5, offer) == nil)
        guard case .enter(let hit) = sample(seam, 0.55, offer) else { Issue.record("expected immediate entry"); return }
        #expect(hit.edge.side == .right)
        #expect(sample(seam, 0.6, offer) == nil)
        #expect(sample(seam, 2.9, offer) == nil)
        for invalid in [nil, .init(surface: .loginWindow), .init(surface: .locked)] as [LoginOffer?] {
            gate = LockEdge()
            #expect(sample(inside, 0, offer) == nil)
            #expect(sample(seam, 1, invalid) == nil)
            #expect(sample(seam, 2, offer) == nil)
            #expect(sample(seam, 3, offer) == nil)
        }
    }

    @Test func lockEntryMigrationKeepsOldChoicesAndOtherGrants() throws {
        for (suffix, expected) in [("", LockEntryMode.off), (#","edgeLock":true"#, .direct),
                                   (#","edgeLock":false"#, .off), (#","edgeLockMode":"unknown","edgeLock":true"#, .off)] {
            let record = Data("{\"lock\":true,\"resumeWake\":\"all\"\(suffix)}".utf8)
            let grant = try JSONDecoder().decode(AccessGrant.self, from: record)
            #expect(grant.lockEntry == expected && grant.lock && grant.resumeWake == .all)
        }
    }

    @Test(arguments: [LoginKit.LinkKind.thunderbolt, .usb, .wifi, .ethernet])
    @MainActor func onlyTheCurrentRouteGatesSlidingAndManualControlRemains(_ kind: LoginKit.LinkKind) async throws {
        let pair = try PairFixture()
        defer { pair.stop() }
        let a = AccessCenter(links: pair.a), b = AccessCenter(links: pair.b)
        a.console = { .desktop }
        b.console = { .desktop }
        b.canPost = { true }
        pair.a.nextLoopbackLabel = Route(kind: kind, name: "en1")
        pair.b.nextLoopbackLabel = Route(kind: kind, name: "en2")
        try await pair.connect()
        try await pair.pair()
        #expect(a.edgeOffer == nil && !b.lockEnabled)
        try #require(b.setLockGrant(true))
        b.console = { .locked }
        b.setConsole(.locked)
        try await eventually { a.control.offer?.surface == .locked }
        let offer = try #require(a.control.offer)
        #expect(a.edgeOffer == (kind == .usb || kind == .thunderbolt ? offer : nil))
        try #require(a.setEdgeLock(.off))
        #expect(a.edgeOffer == nil && a.control.offer == offer)
        try #require(a.setEdgeLock(.all))
        #expect(a.edgeOffer == offer && !a.lockEnabled && !a.wake.automatic)
        try #require(a.setEdgeLock(.direct))
        #expect(a.edgeOffer == (kind == .usb || kind == .thunderbolt ? offer : nil))
        #expect(a.control.offer == offer)
    }

    @Test func wakeDoesNotGrantControl() {
        for variant in 0...7 {
            var gate = LockEdge()
            var context = LockEdge.Context(pin: "p", layout: layout, application: 123, activity: 4)
            #expect(gate.sample(inside, context: context, offer: nil, wake: true, now: 0) == nil)
            #expect(gate.sample(seam, context: context, offer: nil, wake: true, now: 1) == nil)
            #expect(gate.sample(seam, context: context, offer: nil, wake: true, now: 2) == .wake)
            #expect(gate.sample(seam, context: context, offer: nil, wake: false, now: 3) == nil)
            switch variant {
            case 1: context.application += 1
            case 2: context.activity += 1
            case 3: context.pin = "new"
            case 4: context.layout.settings.disabled = Set(layout.segments.map(\.edge))
            case 5: gate.reset()
            case 6: _ = gate.sample(inside, context: context, offer: nil, wake: false, now: 4)
            default: break
            }
            let result = gate.sample(seam, context: context, offer: offer, wake: false, now: variant == 7 ? 32 : 5)
            #expect((result != nil) == (variant == 0))
            #expect(gate.sample(seam, context: context, offer: offer, wake: false, now: 35) == nil)
        }
    }

    @Test func sleepingPeerWithAnExistingOfferMustConfirmWake() {
        for result in [WakeCoordinator.Status.connected, .failed, .displayFailed, .timedOut, .idle] {
            var gate = LockEdge()
            let context = LockEdge.Context(pin: "p", layout: layout, application: 125, activity: 1)
            func sample(_ point: CGPoint, _ time: Double, _ progress: WakeCoordinator.Status) -> LockEdge.Action? {
                gate.sample(point, context: context, offer: offer, wake: time <= 2, now: time, progress: progress)
            }
            #expect(sample(inside, 0, .idle) == nil)
            #expect(sample(seam, 1, .idle) == nil)
            #expect(sample(seam, 2, .idle) == .wake)
            #expect(sample(seam, 2.1, .waiting) == nil && gate.pending)
            #expect((sample(seam, 3, result) != nil) == (result == .connected))
            #expect(sample(seam, 4, .connected) == nil)
        }
    }

    @Test @MainActor func lockEntryChoiceIsPerPairAndDoesNotGrantRemoteAccess() async throws {
        let f = try PairFixture()
        let access = AccessCenter(links: f.a)
        access.console = { .desktop }
        defer { f.stop() }
        try await f.connect()
        try await f.pair()
        #expect(access.edgeLockEnabled && !access.lockEnabled && !access.wake.automatic)
        #expect(access.edgeLockMode == .direct && f.vaultA.record?.access?.lockEntry == .direct)
        #expect(access.setEdgeLock(.all))
        #expect(access.edgeLockEnabled && !access.lockEnabled && !access.wake.automatic)
        #expect(access.setEdgeLock(.off))
        access.setConsole(.locked)
        #expect(!access.setEdgeLock(.direct))
        #expect(!access.edgeLockEnabled)
    }

    @Test @MainActor func failedRestrictionCannotReenableSlidingOnRelaunch() async throws {
        let pair = try PairFixture()
        let domain = "local.deskblend.lock-entry.\(UUID())"
        let prefs = try #require(UserDefaults(suiteName: domain))
        defer { pair.stop(); prefs.removePersistentDomain(forName: domain) }
        let access = AccessCenter(links: pair.a, defaults: prefs)
        access.console = { .desktop }
        try await pair.connect()
        try await pair.pair()
        try #require(access.setEdgeLock(.all))
        pair.vaultA.fail = true
        #expect(!access.setEdgeLock(.direct))
        #expect(access.edgeLockMode == .off && pair.vaultA.record?.access?.lockEntry == .all)
        pair.vaultA.fail = false
        let reloaded = AccessCenter(links: pair.a, defaults: prefs)
        reloaded.console = { .desktop }
        #expect(reloaded.edgeLockMode == .off)
        try #require(reloaded.setEdgeLock(.direct))
        #expect(reloaded.edgeLockMode == .direct && pair.vaultA.record?.access?.lockEntry == .direct)
    }
}
