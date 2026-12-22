import Foundation
import Testing
@testable import DeskBlend

@Suite struct DisplayLayoutTests {
    static let host = [
        Monitor("internal", 0, 0, 1512, 982),
        Monitor("wide", -408, -1080, 1920, 1080),
        Monitor("portrait", 1512, -1479, 1080, 1920, rotation: 270)
    ]
    static let peer = [Monitor("remote", 0, 0, 1440, 900)]

    @Test func actualDeskBoundary() throws {
        let layout = DisplayLayout(local: Self.host, remote: Self.peer,
                                   settings: .init(offset: .init(x: 1512, y: 441)))
        #expect(layout.valid)
        let y = { (y: CGFloat) in layout.crossing(point: .init(x: 1511, y: y), movement: .init(x: 5, y: 0)) }
        #expect(y(300) == nil)
        #expect(y(440) == nil)
        #expect(y(441)?.target.y == 0)
        #expect(y(700)?.target.y == 259)
        #expect(y(700)?.target.x == 4)
        #expect(layout.crossing(point: .init(x: 1511, y: 700), movement: .init(x: -2, y: 0)) == nil)
        #expect(layout.crossing(point: .init(x: 1511, y: 982), movement: .init(x: 5, y: 0)) == nil)
        let backwards = layout.mirrored()
        #expect(backwards.crossing(point: .init(x: 0, y: 259), movement: .init(x: -2, y: 0))?.target.y == 700)
        #expect(backwards.mirrored() == layout)
        var off = layout
        off.settings.disabled.insert(try #require(y(700)).edge)
        #expect(off.crossing(point: .init(x: 1511, y: 700), movement: .init(x: 5, y: 0)) == nil)
        #expect(off.mirrored().crossing(point: .init(x: 0, y: 259), movement: .init(x: -2, y: 0)) == nil)
    }

    @Test func allDirectionsSnapAndRoundTrip() throws {
        for side in Side.allCases {
            let desk = DisplayLayout.arrange(local: Self.host, remote: Self.peer, side: side)
            #expect(desk.valid)
            #expect(desk.segments.contains { $0.edge.side == side })
            let payload = try JSONEncoder().encode(desk.settings)
            #expect(try JSONDecoder().decode(Arrangement.self, from: payload) == desk.settings)
            #expect(desk.mirrored().valid)
        }
        var layout = DisplayLayout.arrange(local: Self.host, remote: Self.peer, side: .right)
        layout.move(near: .init(x: 1517, y: 443))
        #expect(layout.settings.offset.x == 1512)
        #expect(layout.valid)
        layout.move(near: .init(x: -40, y: -100))
        #expect(layout.valid)
    }

    @Test func cornersGapAndOverlap() {
        let empty = DisplayLayout(local: [Self.host[0]], remote: Self.peer, settings: .init(offset: .init(x: 1512, y: 982)))
        #expect(empty.segments.isEmpty)
        #expect(!empty.valid)
        var wrong = empty
        wrong.settings.offset = CGPoint(x: 1513, y: 0)
        #expect(wrong.segments.isEmpty && !wrong.valid)
        wrong.settings.offset = CGPoint(x: 1500, y: 0)
        #expect(!wrong.valid)
        #expect(!Monitor.validGroup([]))
        #expect(!Monitor.validGroup([Self.host[0], Self.host[0]]))
        #expect(!Monitor.validGroup([Monitor("bad", .infinity, 0, 100, 100)]))
    }

    @Test func pushingAndAntiBounce() {
        let layout = DisplayLayout.arrange(local: [Self.host[0]], remote: Self.peer, side: .right)
        var router = EdgeRouter()
        let point = CGPoint(x: 1511, y: 180)
        let delta = CGPoint(x: 5, y: 0)
        #expect(router.push(at: point, by: delta, layout: layout, resistance: 10, now: 1) == nil)
        #expect(router.push(at: point, by: delta, layout: layout, resistance: 10, now: 1.1) != nil)
        #expect(router.push(at: point, by: delta, layout: layout, resistance: 0, now: 1.2) == nil)
        #expect(router.push(at: point, by: delta, layout: layout, resistance: 1, now: 1.8) != nil)
    }

    @Test func transformedAcrossDevicesAndRestored() throws {
        let name = "local.deskblend.layout.tests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let a = LayoutArchive(defaults: defaults, localPin: "a", peerPin: "b")
        let b = LayoutArchive(defaults: defaults, localPin: "b", peerPin: "a")
        var layout = a.load(local: Self.host, remote: Self.peer)
        layout.settings.offset = .init(x: 1512, y: 441)
        let update = try #require(a.save(layout))
        let remote = try #require(b.resolve(update, local: Self.peer, remote: Self.host))
        #expect(remote == layout.mirrored())
        #expect(a.load(local: [Self.host[0]], remote: Self.peer).valid)
        #expect(a.load(local: Self.host, remote: Self.peer) == layout)
        #expect(b.resolve(update, local: Self.peer, remote: [Self.host[0]]) == nil)
    }

    @Test @MainActor func currentMonitorsUseRealCoordinates() {
        let screens = Monitor.current()
        #expect(Monitor.validGroup(screens))
        #expect(screens.contains { $0.rect.origin == .zero })
        #expect(Set(screens.map(\.id)).count == screens.count)
    }
}
