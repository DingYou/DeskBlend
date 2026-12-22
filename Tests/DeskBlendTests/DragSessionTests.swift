import Foundation
import Testing
@testable import DeskBlend

@MainActor
final class TestDrag: FileDragging {
    var enabled = true
    var held = false
    var selection: FileOffer?
    var started: FileOffer?
    var position: CGPoint?
    var ended = false
    var aborted = false
    var released = false
    var discarded: [UUID] = []
    func pressed() { held = true }
    func approach(_ point: CGPoint, layout: DisplayLayout) {}
    func releasedButton() { held = false }
    func prepare() -> FileOffer? { held ? selection : nil }
    func releaseSource(at: CGPoint) -> Bool { released = true; return true }
    func begin(_ offer: FileOffer, at point: CGPoint) -> Bool { started = offer; position = point; return enabled }
    func update(at point: CGPoint, ended: Bool) -> Bool { self.ended = ended; position = point; return enabled }
    func cancel() { aborted = true }
    func discard(_ id: UUID) { discarded.append(id) }
}

@Suite @MainActor struct DragSessionTests {
    let down = InputFrame(.button(index: 0, down: true, count: 1, pressure: 1))
    let up = InputFrame(.button(index: 0, down: false, count: 1, pressure: 0))
    let edge = CGPoint(x: 1199, y: 420)
    let right = InputFrame(.move(delta: CGPoint(x: 12, y: 0), drag: 0, pressure: 1))
    let files = FileOffer(items: [.init(name: "first.txt", directory: false), .init(name: "资料", directory: true)])

    @Test func verifiedFileDragCrossesOnlyAfterConsentAndDropsWithoutExtraMouseEvents() {
        let f = SessionFixture(), a = TestDrag(), b = TestDrag()
        f.a.dragging = a
        f.b.dragging = b
        a.selection = files
        #expect(!f.a.local(down, at: .init(x: 700, y: 420), now: f.t))
        #expect(!f.a.local(right, at: edge, now: f.t))
        #expect(f.a.role == .requesting && !a.released)
        f.deliver()
        #expect(f.a.role == .driving && a.released)
        #expect(f.b.role == .receiving && b.started == files && b.position == CGPoint(x: 4, y: 420))
        f.send(right)
        #expect(b.position == CGPoint(x: 16, y: 420) && !b.ended)
        f.send(up)
        #expect(b.ended && !b.aborted)
        #expect(!f.db.frames.contains(down) && !f.db.frames.contains(up))
        f.t += 1
        f.send(.init(.move(delta: CGPoint(x: -80, y: 0), drag: nil, pressure: 0)))
        #expect(f.a.role == .local && f.b.role == .local)
    }

    @Test func filesOnControlledMacReturnToPhysicalMouseDesk() {
        let f = SessionFixture(), a = TestDrag(), b = TestDrag()
        f.a.dragging = a
        f.b.dragging = b
        b.selection = files
        f.begin()
        f.send(down)
        f.t += 1
        f.send(.init(.move(delta: .init(x: -1200, y: 0), drag: 0, pressure: 1)))
        #expect(b.released && f.b.role == .local && f.a.role == .local)
        #expect(a.started == files && a.position == CGPoint(x: 1196, y: 400))
        #expect(!f.da.parked)
        #expect(f.a.local(up, at: .init(x: 901, y: 345), now: f.t))
        #expect(a.ended && a.position == CGPoint(x: 901, y: 345))
    }

    @Test func noFileOrDisabledEdgeStaysLocal() {
        let f = SessionFixture(), a = TestDrag()
        f.a.dragging = a
        _ = f.a.local(down, at: .zero, now: f.t)
        _ = f.a.local(right, at: edge, now: f.t)
        #expect(f.a.role == .local && !a.released)
        var layout = SessionFixture.desk
        layout.settings.disabled = Set(layout.segments.map(\.edge))
        f.a.configure(layout: layout, enabled: true, now: f.t)
        f.t += 1
        a.selection = files
        _ = f.a.local(down, at: .zero, now: f.t)
        _ = f.a.local(right, at: edge, now: f.t)
        #expect(f.a.role == .local && !a.released)
    }

    @Test func retreatBeforePeerAcceptsLeavesFinderInControl() {
        let f = SessionFixture(), a = TestDrag(), b = TestDrag()
        f.a.dragging = a
        f.b.dragging = b
        a.selection = files
        _ = f.a.local(down, at: .zero, now: f.t)
        _ = f.a.local(right, at: edge, now: f.t)
        let inward = InputFrame(.move(delta: .init(x: -70, y: 0), drag: 0, pressure: 1))
        #expect(!f.a.local(inward, at: .init(x: 1129, y: 420), now: f.t))
        f.deliver()
        #expect(!a.released && b.started == nil && a.discarded.contains(files.id))
        #expect(f.a.role == .local && f.b.role == .local)
    }

    @Test func rejectedEarlyReleaseAndEscapeRevokeOffers() {
        for scenario in 0..<4 {
            let f = SessionFixture(), a = TestDrag(), b = TestDrag()
            f.a.dragging = a
            f.b.dragging = b
            b.enabled = scenario != 0
            a.selection = files
            _ = f.a.local(down, at: .zero, now: f.t)
            _ = f.a.local(right, at: edge, now: f.t)
            if scenario == 1 { _ = f.a.local(up, at: edge, now: f.t) }
            f.deliver()
            if scenario == 2 {
                _ = f.a.local(.init(.key(code: 53, action: .down, keyboard: 0, repeated: false)), at: edge, now: f.t)
                f.deliver()
                #expect(b.aborted && !b.ended)
            } else if scenario == 3 {
                f.a.stop(now: f.t)
                f.deliver()
                #expect(b.aborted)
            } else {
                #expect(!a.released && b.started == nil)
            }
            #expect(f.a.role == .local && f.b.role == .local)
            #expect(a.discarded.contains(files.id))
        }
    }
}
