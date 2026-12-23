import Foundation
import LoginKit
import Testing
@testable import DeskBlend

@Suite struct LockEdgeTests {
    private let layout = DisplayLayout.arrange(local: [Monitor("a", 0, 0, 1000, 800)],
                                               remote: [Monitor("b", 0, 0, 1000, 800)], side: .right)
    private let inside = CGPoint(x: 850, y: 300)
    private let seam = CGPoint(x: 999, y: 300)
    private let offer = LoginOffer(surface: .locked)

    @MainActor @Test func clickOpensKeyboardOnlyAfterReady() throws {
        let control = LoginControl()
        var id: UUID?
        var focused = true
        var events: [LoginAction] = []
        control.focused = { focused }
        control.send = {
            if case .open(_, let token) = $0 { id = token }
            if case .action(_, _, let action) = $0 { events.append(action) }
        }
        let hit = try #require(layout.crossing(point: seam, movement: CGPoint(x: 9, y: 0)))
        let pointer = try #require(LockPointer(entry: hit, layout: layout))
        control.receive(.offer(offer), now: 0)
        control.begin(now: 0)
        pointer.move(.zero, click: true, control: control, now: 0.1)
        #expect(!pointer.clicked && events.isEmpty)
        control.receive(.ready(try #require(id)), now: 0.2)
        pointer.move(.zero, click: false, control: control, now: 0.25)
        pointer.key(.key(36, 0), control: control, now: 0.26)
        #expect(events.count == 1 && !pointer.clicked)
        pointer.move(.init(x: 2000, y: -1000), click: true, control: control, now: 0.3)
        #expect(events.last == .pointer(1, 0, click: true) && pointer.clicked)
        pointer.key(.key(48, 0), control: control, now: 0.4)
        #expect(events.count == 3 && events.last == .key(48, 0))
        focused = false
        pointer.key(.key(36, 0), control: control, now: 0.5)
        #expect(!control.active && events.count == 3)
    }

    @Test @MainActor func rotatedMainAndSecondaryEntry() throws {
        let multiple = DisplayLayout.arrange(local: layout.local,
            remote: [Monitor("main", 0, 0, 600, 900, rotation: 270), Monitor("second", -800, 0, 800, 600)], side: .right)
        let hit = try #require(multiple.crossing(point: seam, movement: .init(x: 2, y: 0)))
        #expect(hit.edge.remote == "second")
        let cursor = try #require(LockPointer(entry: hit, layout: multiple))
        #expect(cursor.point.x < 0.01 && abs(cursor.point.y - 0.5) < 0.01)
    }

    @Test func requiresFreshTravelAndLockedOffer() throws {
        var gate = LockEdge()
        let context = LockEdge.Context(pin: "p", layout: layout, application: 123, activity: 4)
        func sample(_ p: CGPoint, _ now: Double, _ grant: LoginOffer?) -> LockEdge.Action? {
            gate.sample(p, context: context, offer: grant, wake: false, now: now)
        }
        #expect(sample(seam, 0, offer) == nil)
        #expect(sample(inside, 0.5, offer) == nil)
        #expect(sample(seam, 1, offer) == nil)
        #expect(sample(seam, 1.69, offer) == nil)
        guard case .enter(let hit) = sample(seam, 1.7, offer) else { Issue.record("not armed"); return }
        #expect(hit.edge.side == .right)
        #expect(sample(seam, 2.9, offer) == nil)
        for invalid in [nil, .init(surface: .loginWindow), .init(surface: .locked)] as [LoginOffer?] {
            gate = LockEdge()
            #expect(sample(inside, 0, offer) == nil)
            #expect(sample(seam, 1, offer) == nil)
            #expect(sample(seam, 2, invalid) == nil)
            #expect(sample(seam, 3, offer) == nil)
        }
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
        #expect(!access.edgeLockEnabled && !access.lockEnabled)
        #expect(access.setEdgeLock(true))
        #expect(access.edgeLockEnabled && !access.lockEnabled && !access.wake.automatic)
        #expect(access.setEdgeLock(false))
        access.setConsole(.locked)
        #expect(!access.setEdgeLock(true))
        #expect(!access.edgeLockEnabled)
    }
}
