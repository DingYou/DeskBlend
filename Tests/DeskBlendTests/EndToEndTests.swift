import AppKit
import Foundation
import Testing
@testable import DeskBlend

@Suite @MainActor struct EndToEndTests {
    @Test func mouseWheelUsesOnlyTheControllingMacSettings() async throws {
        let pair = try PairFixture(), left = Desktop(), right = Desktop()
        defer { pair.stop(); left.cleanUp(); right.cleanUp() }
        let first = try left.app(pair.a)
        #expect(!first.reverseVerticalScroll && !first.reverseHorizontalScroll)
        first.reverseVerticalScroll = true
        first.terminate()
        let second = try right.app(pair.b)
        second.reverseHorizontalScroll = true
        second.terminate()
        let a = try left.app(pair.a), b = try right.app(pair.b)
        defer { a.terminate(); b.terminate() }
        #expect(a.reverseVerticalScroll && !a.reverseHorizontalScroll)
        #expect(!b.reverseVerticalScroll && b.reverseHorizontalScroll)
        a.desk.updateScreens(SessionFixture.desk.local)
        b.desk.updateScreens(SessionFixture.desk.remote)
        try await pair.addAgain()
        try await pair.pair()
        a.setSharing(true)
        b.setSharing(true)
        try await eventually { a.desk.session.enabled && b.desk.session.enabled }

        for (source, receiver, tap, target, vertical) in [
            (a, b, left.tap, right.keyboard, true), (b, a, right.tap, left.keyboard, false)
        ] {
            source.desk.session.takeOver(now: source.now)
            try await eventually { source.desk.session.role == .driving && receiver.desk.session.role == .receiving }
            let ticks: [Int32] = [1, 2, -3, -1]
            let offset = target.frames.count
            for tick in ticks {
                let event = try #require(CGEvent(scrollWheelEvent2Source: nil, units: .line, wheelCount: 2,
                                                 wheel1: tick, wheel2: -2 * tick, wheel3: 0))
                event.flags = []
                let input = try #require(InputFrame.capture(event))
                #expect(tap.consume(input, .zero))
            }
            try await eventually { target.frames.count == offset + ticks.count }
            for (tick, frame) in zip(ticks, target.frames.suffix(ticks.count)) {
                let cg = try #require(EventDelivery.build(frame, at: target.point, marker: 904))
                let event = try #require(NSEvent(cgEvent: cg))
                #expect(event.scrollingDeltaY == CGFloat(vertical ? -tick : tick))
                #expect(event.scrollingDeltaX == CGFloat(vertical ? -2 * tick : 2 * tick))
                #expect(!event.hasPreciseScrollingDeltas)
            }
            source.reverseVerticalScroll = false
            source.reverseHorizontalScroll = false
            let normal = InputFrame(.wheel(.init(fields: [11: 1, 12: -2])))
            #expect(tap.consume(normal, .zero))
            try await eventually { target.frames.last == normal }
            source.desk.session.stop(now: source.now)
            try await eventually { a.desk.session.role == .local && b.desk.session.role == .local }
            #expect(!tap.consume(normal, .zero))
        }
    }

    @Test func gesturesOverBothDirectionsAndDisplayChanges() async throws {
        let f = try PairFixture()
        let idA = "local.deskblend.swap.a.\(UUID())", idB = "local.deskblend.swap.b.\(UUID())"
        let settingsA = try #require(UserDefaults(suiteName: idA))
        let settingsB = try #require(UserDefaults(suiteName: idB))
        defer {
            f.stop()
            settingsA.removePersistentDomain(forName: idA)
            settingsB.removePersistentDomain(forName: idB)
        }
        let da = TestDevice(), db = TestDevice(), host = DisplayLayoutTests.host
        let a = DeskController(links: f.a, device: da, screens: host, defaults: settingsA)
        let b = DeskController(links: f.b, device: db, screens: DisplayLayoutTests.peer, defaults: settingsB)
        try await f.connect()
        try await f.pair()
        a.setReady(true)
        b.setReady(true)
        try await eventually { a.session.enabled && b.session.enabled }
        var layout = try #require(a.layout)
        layout.settings.offset = CGPoint(x: 1512, y: 441)
        layout.settings.disabled.insert(try #require(layout.segments.first(where: { $0.edge.side == .bottom })).edge)
        a.save(layout)
        try await eventually { b.layout == layout.mirrored() }
        let time = { ProcessInfo.processInfo.systemUptime }
        let samples: [GestureFrame] = [
            .init(type: 29, subtype: 8, phase: 2, fields: [113: 0.25]),
            .init(type: 29, subtype: 8, phase: 4),
            .init(type: 29, subtype: 5, phase: 2, fields: [114: -15]),
            .init(type: 29, subtype: 5, phase: 4),
            .init(type: 29, subtype: 22, phase: 0),
            .init(type: 29, subtype: 16, phase: 4, fields: [115: 1]),
            .init(type: 29, subtype: 32, phase: 2, fields: [143: 2, 144: 5, 147: 0.375, 148: 0.625]),
            .init(type: 29, subtype: 32, phase: 4, fields: [144: 5]),
            .init(type: 31, subtype: 27, phase: 2, fields: [124: 0.125]),
            .init(type: 31, subtype: 27, phase: 8, fields: [124: 0.125])
        ] + [1.0, 2.0, 3.0].flatMap { axis in
            [UInt8(1), 2, 2, 8].enumerated().map { index, phase in
                GestureFrame(type: 30, subtype: 23, phase: phase,
                             fields: [123: axis, 124: [0, 0.625, 0.25, 0][index], 136: 1])
            }
        }
        for (source, receiver, device) in [(a, b, db), (b, a, da)] {
            source.session.takeOver(now: time())
            try await eventually { source.session.role == .driving && receiver.session.role == .receiving }
            let start = device.point
            let ticks: [Int32] = [-1, -1, -3, 2, 1, 1]
            let offset = device.frames.count
            for tick in ticks {
                let event = try #require(CGEvent(scrollWheelEvent2Source: nil, units: .line, wheelCount: 1,
                                                 wheel1: tick, wheel2: 0, wheel3: 0))
                let wheel = try #require(InputFrame.capture(event))
                #expect(source.session.local(wheel, at: .zero, now: time()))
            }
            try await eventually { device.frames.count == offset + ticks.count }
            for (tick, frame) in zip(ticks, device.frames.suffix(ticks.count)) {
                let cg = try #require(EventDelivery.build(frame, at: device.point, marker: 904))
                let wheel = try #require(NSEvent(cgEvent: cg))
                #expect(wheel.scrollingDeltaY == CGFloat(tick) && !wheel.hasPreciseScrollingDeltas)
                #expect(cg.location == start)
            }
            let before = device.frames.count
            var captured: [InputFrame] = []
            for sample in samples {
                let event = try #require(GestureAdapter.rebuild(sample, at: .zero))
                let frame = try #require(InputFrame.capture(event))
                captured.append(frame)
                #expect(source.session.local(frame, at: .zero, now: time()))
            }
            try await eventually { device.frames.count == before + samples.count }
            let arrived = device.frames.suffix(samples.count)
            #expect(captured == Array(arrived))
            let check = WindowProbe()
            let target = GesturePad(frame: .init(x: 0, y: 0, width: 300, height: 160))
            target.check = check
            check.start(now: time())
            for input in arrived {
                let cg = try #require(EventDelivery.build(input, at: device.point, marker: 904))
                #expect(EventTap.isInjected(cg, marker: 904))
                if case .gesture(let g) = input.action, g.type != 29 {
                    let response = try #require(GestureAdapter.capture(cg))
                    #expect(response.hid == g.hid)
                    continue
                }
                let event = try #require(NSEvent(cgEvent: cg))
                switch event.type {
                case .magnify: target.magnify(with: event)
                case .rotate: target.rotate(with: event)
                case .pressure: target.pressureChange(with: event)
                case .smartMagnify: target.smartMagnify(with: event)
                case .swipe: target.swipe(with: event)
                default: Issue.record("Unexpected gesture type \(event.type)")
                }
            }
            #expect(check.peakStage == 2 && check.stage == 0)
            #expect(check.angle == -15 && check.scale == 1)
            // Removing the external screens and restoring the original set
            // must surrender control and reload the exact disabled seam.
            a.updateScreens([host[0]])
            try await eventually { b.peerScreens == [host[0]] && a.session.role == .local && b.session.role == .local }
            #expect(!da.parked && !db.parked)
            #expect(a.layout?.valid == true && a.layout?.mirrored() == b.layout)
            a.updateScreens(host)
            try await eventually { a.layout == layout && b.layout == layout.mirrored() }
        }
    }

    @Test func trustedInputOnlyOverRealTLS() async throws {
        let f = try PairFixture()
        let nameA = "local.deskblend.desk.tests.\(UUID())"
        let nameB = "local.deskblend.desk.tests.\(UUID())"
        let defaultsA = try #require(UserDefaults(suiteName: nameA))
        let defaultsB = try #require(UserDefaults(suiteName: nameB))
        defer {
            f.stop()
            defaultsA.removePersistentDomain(forName: nameA)
            defaultsB.removePersistentDomain(forName: nameB)
        }
        let da = TestDevice(), db = TestDevice()
        let sender = DeskController(links: f.a, device: da, screens: DisplayLayoutTests.host, defaults: defaultsA)
        let receiver = DeskController(links: f.b, device: db, screens: DisplayLayoutTests.peer, defaults: defaultsB)
        sender.setReady(true)
        try await f.connect()
        let key = InputFrame(.key(code: 6, action: .down, keyboard: 41, repeated: false))
        f.a.publish(.input(.request(UUID(), .init(x: 50, y: 40))))
        #expect(!sender.session.enabled && !receiver.session.enabled)
        try await f.pair()
        try await eventually { sender.layout != nil && receiver.layout != nil }
        #expect(!sender.session.enabled && !receiver.session.enabled)
        #expect(sender.layout?.mirrored() == receiver.layout)
        receiver.setReady(true)
        try await eventually { sender.session.enabled && receiver.session.enabled }
        var custom = try #require(sender.layout)
        custom.settings.offset = .init(x: 1512, y: 441)
        sender.save(custom)
        try await eventually { receiver.layout == custom.mirrored() }
        let time = { ProcessInfo.processInfo.systemUptime }
        sender.session.takeOver(now: time())
        try await eventually { sender.session.role == .driving && receiver.session.role == .receiving }
        let begin = InputFrame(.gesture(.init(type: 30, subtype: 23, phase: 1, fields: [123: 1, 124: 0.25])))
        let changed = InputFrame(.gesture(.init(type: 30, subtype: 23, phase: 2, fields: [123: 1, 124: -0.125])))
        let end = InputFrame(.gesture(.init(type: 30, subtype: 23, phase: 8, fields: [123: 1])))
        let events = [begin, changed, end, InputFrame(.wheel(.init(fields: [88: 1, 96: -6, 123: 2]))),
                      InputFrame(.button(index: 3, down: true, count: 1, pressure: 0.6)), key]
        for event in events {
            let intercepted = sender.session.local(event, at: .zero, now: time())
            #expect(intercepted)
        }
        try await eventually { db.frames.last == key }
        #expect(Array(db.frames.suffix(events.count)) == events)
        #expect(da.frames.isEmpty)
        f.a.stop()
        try await eventually { receiver.session.role == .local && !da.parked }
        #expect(db.frames.contains(.init(.key(code: 6, action: .up, keyboard: 41, repeated: false))))
        #expect(db.frames.contains(.init(.button(index: 3, down: false, count: 1, pressure: 0))))
    }

    @Test func emergencyShortcutAndMarker() throws {
        let key = InputFrame(.key(code: 53, action: .down, keyboard: 41, repeated: false), flags: 0xc0000)
        let e = try #require(EventDelivery.build(key, at: .zero, marker: 305))
        #expect(EventTap.isEscape(e))
        #expect(EventTap.isInjected(e, marker: 305))
        #expect(!EventTap.isInjected(e, marker: 71))
        e.flags = [.maskCommand, .maskAlternate]
        #expect(!EventTap.isEscape(e))
        e.type = .keyUp
        #expect(!EventTap.isEscape(e))
    }
}
