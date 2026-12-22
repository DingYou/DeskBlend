import AppKit
import Testing
@testable import DeskBlend

@Suite struct GestureBoundaryTests {
    @Test func sourceClosesDockWithoutMotion() throws {
        let incoming = GestureFrame(type: 30, subtype: 23, phase: 4,
                                    fields: [123: 1, 124: -0.75, 129: 2, 130: 3])
        let event = try #require(GestureAdapter.rebuild(incoming, at: .zero))
        let sent = try #require(GestureAdapter.capture(event))
        #expect(GestureAdapter.neutralizeEnd(event, original: sent))
        let local = try #require(GestureAdapter.capture(event))
        #expect(local.phase == 4)
        #expect(local.fields[124] == 0)
        #expect(event.number(124) == 0)
        #expect(local.fields[129] == nil && local.fields[130] == nil)
        #expect(local.hid?.values[2] == 0)
        #expect(local.hid?.children.first?.values[0] == 0)
        #expect(sent.hid?.values[2] == -0.75)
        #expect(sent.hid?.children.first?.values[0] == 2)
    }

    @Test func singleTouchIsNotADragOrSwipe() {
        var ledger = InputLedger()
        var point = Array(repeating: Double(0), count: 31)
        point[9] = 1
        let contact = TouchPayload(kind: 11, phase: 2, values: point)
        let first = GestureFrame(type: 29, subtype: 0, phase: 2, hid: contact)
        ledger.apply(.init(.gesture(first)))
        #expect(ledger.neutral)
        let two = TouchPayload(kind: 37, phase: 2, values: [], children: [contact, contact])
        ledger.apply(.init(.gesture(.init(type: 29, subtype: 0, phase: 2, hid: two))))
        #expect(!ledger.neutral)
        let end = first.cancelled()
        ledger.apply(.init(.gesture(end)))
        #expect(ledger.neutral)
    }

    @Test func systemZoomPreservesWheelFields() throws {
        let native = try #require(CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2,
                                          wheel1: -30, wheel2: 15, wheel3: 0))
        native.setInteger(55, 28)
        let frame = try #require(InputFrame.capture(native))
        guard case .wheel(let wheel) = frame.action else { Issue.record("Zoom lost"); return }
        #expect(wheel.zoom)
        #expect(wheel.fields[96] == -30 && wheel.fields[97] == 15)
        let restored = try #require(EventDelivery.build(frame, at: .zero, marker: 21))
        #expect(restored.integer(55) == 28)
        for field: UInt32 in [11, 12, 93, 94, 96, 97] {
            #expect(restored.integer(field) == native.integer(field))
        }
    }
}
