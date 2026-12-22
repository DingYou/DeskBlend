import AppKit
import Foundation
import Testing
@testable import DeskBlend

@Suite @MainActor struct NativeGestureTests {
    private func appKit(_ frame: GestureFrame) throws -> NSEvent {
        let event = try #require(EventDelivery.build(.init(.gesture(frame)), at: .init(x: 20, y: 30), marker: 80))
        let converted = try #require(GestureAdapter.capture(event))
        let transmitted = try JSONEncoder().encode(converted)
        let target = try JSONDecoder().decode(GestureFrame.self, from: transmitted)
        let native = try #require(EventDelivery.build(.init(.gesture(target)), at: CGPoint(x: 75, y: 25), marker: 206))
        return try #require(NSEvent(cgEvent: native))
    }

    @Test func magnificationRotationSmartZoomAndSwipe() throws {
        let magnify = try appKit(.init(type: 29, subtype: 8, phase: 2, fields: [113: 0.125]))
        #expect(magnify.type == .magnify)
        #expect(magnify.phase == .changed)
        #expect(abs(magnify.magnification - 0.125) < 0.0001)
        let rotation = try appKit(.init(type: 29, subtype: 5, phase: 2, fields: [114: -35]))
        #expect(rotation.type == .rotate)
        #expect(rotation.phase == .changed)
        #expect(abs(rotation.rotation + 35) < 0.001)
        let smart = try appKit(.init(type: 29, subtype: 22, phase: 0))
        #expect(smart.type == .smartMagnify)
        let swipe = try appKit(.init(type: 29, subtype: 16, phase: 1, fields: [115: 1, 134: 1]))
        #expect(swipe.type == .swipe)
    }

    @Test func pressStagesAndTransitions() throws {
        for pressure in [0.1, 0.375, 0.825] {
            let event = try appKit(.init(type: 29, subtype: 32, phase: 2,
                                        fields: [143: 2, 144: 5, 147: 0.375, 148: pressure]))
            try #require(event.type == .pressure)
            #expect(event.stage == 2)
            #expect(event.phase == .changed)
            #expect(abs(Double(event.pressure) - pressure) < 0.0001)
            #expect(abs(Double(event.stageTransition) - 0.375) < 0.0001)
        }
    }

    @Test func windowRespondsToNativeGesturesOnlyDuringTheCheck() throws {
        let check = WindowProbe()
        let view = GesturePad(frame: .init(x: 0, y: 0, width: 300, height: 160))
        view.check = check
        let zoom = try appKit(.init(type: 29, subtype: 8, phase: 2, fields: [113: 0.125]))
        let spin = try appKit(.init(type: 29, subtype: 5, phase: 2, fields: [114: 30]))
        let deep = try appKit(.init(type: 29, subtype: 32, phase: 2,
                                    fields: [143: 2, 144: 5, 147: 0.375, 148: 0.625]))
        view.magnify(with: zoom)
        #expect(check.scale == 1)
        let start = ProcessInfo.processInfo.systemUptime
        check.start(now: start)
        view.magnify(with: zoom)
        view.rotate(with: spin)
        view.pressureChange(with: deep)
        #expect(check.lookupRequests == 0)
        view.quickLook(with: deep)
        #expect(check.lookupRequests == 1)
        #expect(abs(check.scale - 1.125) < 0.001)
        #expect(check.angle == 30)
        #expect(check.stage == 2 && check.peakStage == 2 && check.pressure == 0.625)
        #expect(check.transition == 0.375)
        check.contacts(4, now: start + 1)
        check.contacts(0, now: start + 2)
        #expect(check.touches == 0 && check.peakTouches == 4)
        check.advance(now: start + 21)
        view.rotate(with: spin)
        view.quickLook(with: deep)
        #expect(check.lookupRequests == 1)
        #expect(!check.active && check.angle == 30)
        check.start(now: start + 22)
        #expect(check.scale == 1 && check.peakStage == 0 && check.peakTouches == 0)
        #expect(check.lookupRequests == 0)
    }

    @Test func naturalDirectionAndInertialPhasesInAppKit() throws {
        for natural in [false, true] {
            for (touch, momentum, expectedTouch, expectedMomentum): (Double, Double, NSEvent.Phase, NSEvent.Phase) in [
                (1, 0, .began, []), (2, 0, .changed, []), (4, 0, .ended, []), (8, 0, .cancelled, []),
                (0, 1, [], .began), (0, 2, [], .changed), (0, 3, [], .ended)
            ] {
                let fields: [UInt32: Double] = [88: 1, 96: -9, 97: 7, 99: touch, 123: momentum, 137: natural ? 1 : 0]
                let source = try #require(EventDelivery.build(.init(.wheel(.init(fields: fields))), at: .zero, marker: 1))
                let encoded = try #require(InputFrame.capture(source))
                let target = try #require(EventDelivery.build(encoded, at: .zero, marker: 2))
                let read = try #require(NSEvent(cgEvent: target))
                #expect(read.isDirectionInvertedFromDevice == natural)
                #expect(read.scrollingDeltaX == 7 && read.scrollingDeltaY == -9)
                #expect(read.hasPreciseScrollingDeltas)
                #expect(read.phase == expectedTouch && read.momentumPhase == expectedMomentum)
            }
        }
    }

    @Test func digitizerPreservesContactDetails() throws {
        var values = Array(repeating: Double(0), count: 31)
        values[0] = 0.625
        values[1] = 0.375
        values[4] = 2
        values[5] = 1
        values[6] = 8
        values[7] = 7
        values[8] = 1
        values[9] = 1
        values[10] = 0.25
        let child = TouchPayload(kind: 11, phase: 2, values: values)
        var parent = Array(repeating: Double(0), count: 31)
        parent[22] = 1
        let data = TouchPayload(kind: 11, phase: 2, values: parent, children: [child])
        let frame = GestureFrame(type: 29, subtype: 0, phase: 2, hid: data)
        let output = try #require(GestureAdapter.rebuild(frame, at: .zero))
        let decoded = try #require(GestureAdapter.capture(output)?.hid)
        let contact = try #require(decoded.children.first)
        #expect(contact.kind == 11)
        for key in [0, 1, 5, 6, 8, 9, 10] { #expect(contact.values[key] == values[key]) }
        let cancelled = try #require(frame.cancelled().hid?.children.first)
        #expect(cancelled.values[9] == 0 && cancelled.values[10] == 0)
    }

    @Test func dockAndFluidTouchProgressAndCancellation() throws {
        for (kind, type): (UInt32, UInt32) in [(23, 30), (27, 31)] {
            for amount: Double in [0.125, 0.75, 0.5, -0.125, 0] {
                let f = GestureFrame(type: type, subtype: kind, phase: 2,
                                     fields: [123: 1, 124: amount, 129: -2.5, 138: 3])
                let output = try #require(GestureAdapter.rebuild(f, at: .zero))
                let read = try #require(GestureAdapter.capture(output))
                #expect(read.hid?.values[2] == amount)
                let cancel = try #require(GestureAdapter.rebuild(read.cancelled(), at: .zero))
                let ended = try #require(GestureAdapter.capture(cancel))
                #expect(ended.hid?.phase == 8)
                #expect(ended.hid?.children.first?.values[0] == 0)
            }
        }
    }
}
