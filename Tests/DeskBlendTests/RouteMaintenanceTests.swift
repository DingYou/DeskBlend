import Foundation
import Testing
@testable import DeskBlend

@Suite struct RouteMaintenanceTests {
    let pin = String(repeating: "a", count: 64)
    let peer = "db-" + String(repeating: "a", count: 24)
    let another = "db-" + String(repeating: "b", count: 24)

    @Test func healthyUSBHasNoSpareWorkAndLostRouteFallsBack() {
        var routes = RouteMaintenance(trusted: pin, mode: .auto)
        #expect(routes.includes(peer) && !routes.includes(another))
        routes.select(.usb)
        for _ in 0..<300 {
            #expect(!routes.shouldDial(.wifi, index: 1))
            #expect(!routes.shouldDial(.ethernet, index: 2))
            #expect(!routes.shouldDial(.usb, index: 3))
        }
        #expect(routes.shouldDial(.thunderbolt, index: 4))
        routes.select(nil)
        #expect(routes.shouldDial(.wifi, index: 1))
        routes.select(.wifi)
        #expect(routes.shouldDial(.usb, index: 3))
        routes.select(.usb)
        #expect(!routes.shouldDial(.wifi, index: 1))
    }

    @Test func mixedLANDoesNotRedialAnAlreadyEvaluatedInterface() {
        var routes = RouteMaintenance(trusted: pin, mode: .auto)
        routes.select(.wifi)
        routes.retire(2)
        routes.refresh(indices: [1, 2])
        #expect(!routes.shouldDial(.ethernet, index: 2))
        routes.refresh(indices: [1])
        routes.refresh(indices: [1, 2])
        #expect(routes.shouldDial(.ethernet, index: 2))
    }

    @Test func singleDialerAndModeRestrictions() {
        var routes = RouteMaintenance(trusted: nil, mode: .direct)
        #expect(!routes.shouldDial(.wifi, index: 1))
        #expect(routes.shouldDial(.usb, index: 2))
        routes.mode = .lan
        #expect(routes.shouldDial(.ethernet, index: 1))
        #expect(!routes.shouldDial(.usb, index: 2))
        #expect(RouteMaintenance.initiates(local: peer, peer: another))
        #expect(!RouteMaintenance.initiates(local: another, peer: peer))
        #expect(!RouteMaintenance.initiates(local: peer, peer: peer))
    }

    @Test func retriesBackOffAndNetworkChangesRearm() {
        var routes = RouteMaintenance(trusted: pin, mode: .auto)
        let delays = (0..<8).map { _ in routes.retryDelay() }
        #expect(delays == [1, 2, 4, 8, 16, 30, 30, 30])
        routes.refresh(indices: [1])
        #expect(routes.retryDelay() == 1)
        routes.select(.wifi)
        #expect(routes.retryDelay() == 1)
    }

    @Test @MainActor func bothEndsSwitchAfterValidationAndRetireTheSpare() async throws {
        let pair = try PairFixture()
        defer { pair.stop() }
        func label(_ a: LinkKind, _ b: LinkKind) {
            pair.a.nextLoopbackLabel = Route(kind: a, name: "test-a")
            pair.b.nextLoopbackLabel = Route(kind: b, name: "test-b")
        }
        func waitForRetirement() async throws {
            // Both sides start with one channel. Wait for this TLS attempt to
            // actually open before accepting a single remaining channel.
            try await eventually {
                pair.a.nextLoopbackLabel == nil && pair.b.nextLoopbackLabel == nil &&
                pair.a.channelCount == 1 && pair.b.channelCount == 1
            }
        }
        label(.ethernet, .wifi)
        try await pair.connect()
        try await pair.pair()
        let port = try #require(pair.b.port)
        var changes = 0
        pair.a.onConnectionChanged = { _ in changes += 1 }
        label(.usb, .wifi) // these endpoints cannot represent the same direct cable
        pair.a.connectTest(port: port)
        try await waitForRetirement()
        #expect(changes == 0 && pair.a.online?.route.kind == .ethernet && pair.b.online?.route.kind == .wifi)
        #expect(pair.a.channelCount == 1 && pair.b.channelCount == 1)
        label(.usb, .usb)
        let start = ContinuousClock.now
        pair.a.connectTest(port: port)
        try await eventually {
            pair.a.online?.route.kind == .usb && pair.b.online?.route.kind == .usb &&
            pair.a.channelCount == 1 && pair.b.channelCount == 1
        }
        print("Loopback upgrade with simulated routes · \(ContinuousClock.now - start)")
        #expect(changes == 2 && pair.a.confirmation == nil && pair.b.confirmation == nil)
        // An extra unsolicited lower priority path cannot churn the current one.
        label(.ethernet, .wifi)
        pair.a.connectTest(port: port)
        try await waitForRetirement()
        #expect(changes == 2 && pair.a.channelCount == 1 && pair.b.channelCount == 1)
        #expect(pair.a.online?.route.kind == .usb && pair.b.online?.route.kind == .usb)
        let lost = ContinuousClock.now
        pair.a.disconnectCurrent()
        try await eventually { pair.a.online == nil && pair.b.online == nil }
        #expect(pair.a.timings.isEmpty && pair.b.latency.samples.isEmpty)
        label(.ethernet, .wifi)
        try await pair.connect()
        try await eventually { pair.a.online?.route.kind == .ethernet && pair.b.online?.route.kind == .wifi }
        print("Loopback reconnect with simulated routes · \(ContinuousClock.now - lost)")
        #expect(changes == 4 && pair.a.confirmation == nil && pair.b.confirmation == nil)
    }

    @Test func nextMaintenanceUsesOnlyRealDeadlines() throws {
        var meter = Latency()
        let one = meter.due(now: 100)
        let first = try #require(one)
        #expect(meter.nextDeadline == 101)
        let two = meter.due(now: 101.25)
        let second = try #require(two)
        #expect(meter.nextDeadline == 102)
        let matched = meter.reply(second, now: 101.3)
        #expect(matched)
        #expect(meter.nextDeadline == 102)
        #expect(meter.due(now: 102) == nil && meter.timeouts == 1)
        #expect(meter.nextDeadline == 102.25)
        let late = meter.reply(first, now: 102.1)
        #expect(!late)
    }
}
