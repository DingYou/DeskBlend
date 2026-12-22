import Foundation
import Testing
@testable import DeskBlend

@Suite @MainActor struct BrightnessLinkTests {
    @Test func onlyNegotiatedPeersReceiveReadings() async throws {
        let pair = try PairFixture()
        defer { pair.stop() }
        var received: [BrightnessSignal] = []
        pair.b.onBrightnessSignal = { received.append($0) }
        let offer = BrightnessSignal.offer(.init(role: .source, hasSensor: true))
        try await pair.connect()
        pair.a.publish(.brightnessSync(offer))
        try await pair.pair()
        #expect(pair.a.supportsBrightnessSync && pair.b.supportsBrightnessSync)
        pair.a.desktopAllowed = false
        pair.a.publish(.brightnessSync(offer))
        pair.a.desktopAllowed = true
        pair.a.publish(.brightnessSync(offer))
        try await eventually { received == [offer] }
        pair.b.desktopAllowed = false
        #expect(!pair.b.supportsBrightnessSync)
        pair.a.forget()
        try await eventually { pair.b.trusted == nil }
        #expect(!pair.a.supportsBrightnessSync && received == [offer])
    }

    @Test func freshSessionAndNitsRangeOnly() {
        let a = UUID(), b = UUID()
        var inbox = BrightnessInbox(source: a, recipient: b, pin: "pair")
        func accept(_ sequence: UInt64, _ value: Int?, from: UUID? = nil, to: UUID? = nil, pin: String = "pair") -> Bool {
            inbox.accept(.init(source: from ?? a, recipient: to ?? b, pin: pin, sequence: sequence, nits: value), now: 3)
        }
        #expect(!accept(1, 75, from: UUID()) && !accept(1, 75, to: UUID()) && !accept(1, 75, pin: "other"))
        #expect(!accept(1, -1) && !accept(1, 10001))
        #expect(accept(2, 222) && !accept(1, 75) && !accept(2, 75))
        #expect(inbox.current(now: 14.999) == 222 && inbox.current(now: 15) == nil)
        #expect(accept(3, 100) && accept(4, nil) && inbox.current(now: 3) == nil)
    }
}
