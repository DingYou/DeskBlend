import Foundation
import Synchronization
import Testing
@testable import DeskBlend

private final class TestLightSensor: AmbientDevice {
    var readings: [AmbientLight?]
    init(_ readings: [AmbientLight?]) { self.readings = readings }
    func read() -> AmbientLight? { readings.isEmpty ? nil : readings.removeFirst() }
}

@Suite struct AmbientSamplerTests {
    @Test func consecutiveFailuresAndNewSessionsReopenTheService() async {
        let index = Mutex(0)
        let sampler = AmbientSampler(lidClosed: { false }) {
            let count = index.withLock { $0 += 1; return $0 }
            return TestLightSensor([AmbientLight(lux: 300, cct: 4000 + 100 * Double(count)), nil, nil])
        }
        let id = UUID()
        let first = await sampler.poll(session: id)
        #expect(first.hasSensor && first.sample.light?.cct == 4100)
        #expect(await sampler.poll(session: id).sample == .unavailable)
        #expect(await sampler.poll(session: id).sample == .unavailable)
        #expect(await sampler.poll(session: id).sample.light?.cct == 4200)
        #expect(await sampler.poll(session: UUID()).sample.light?.cct == 4300)
    }

    @Test func closedLidPausesAndReopeningDoesNotReuseOldLight() async {
        let closed = Mutex(false)
        let sampler = AmbientSampler(lidClosed: { closed.withLock { $0 } }) {
            TestLightSensor([.init(lux: 300, cct: 4200), .init(lux: 200, cct: 3000)])
        }
        let id = UUID()
        #expect(await sampler.poll(session: id).sample.light?.cct == 4200)
        closed.withLock { $0 = true }
        let result = await sampler.poll(session: id)
        #expect(result.hasSensor && result.sample == .lidClosed)
        closed.withLock { $0 = false }
        #expect(await sampler.poll(session: id).sample.light?.cct == 4200)
        let none = AmbientSampler(lidClosed: { false }, open: { nil })
        #expect(await !none.poll(session: id).hasSensor)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["DESKBLEND_TEST_ALS"] == "1"))
    func optInReadOnlyLiveSensor() async throws {
        let sensor = AmbientSampler()
        let id = UUID()
        for i in 0..<4 {
            if i != 0 { try await Task.sleep(for: .seconds(3)) }
            let result = await sensor.poll(session: id)
            let light = try #require(result.sample.light)
            print("Live ALS · \(Int(light.lux)) lx · \(Int(light.cct)) K")
            #expect(light.usable)
        }
    }
}
