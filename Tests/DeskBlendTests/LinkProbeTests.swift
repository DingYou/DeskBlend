import CoreGraphics
import Foundation
import Testing
@testable import DeskBlend

@Suite struct LinkProbeTests {
    @Test func interfacesAndPolicies() {
        let physical = LinkProbe.identify(controllers: [
            "en4": ["AppleUSBDeviceNCM11Data"], "anpi2": ["AppleUSBDeviceNCM11Data"],
            "en7": ["AppleUSBRealtek8153"], "en1": ["AppleThunderboltIPPort"],
            "en2": ["AppleThunderboltIPPort"], "en10": ["AppleUSBNCMData"]
        ], bridges: ["bridge2": ["en1", "en2"], "bridge0": ["en1", "en7"]], macUSBHosts: ["en10"])
        #expect(physical["bridge2"] == .thunderbolt)
        #expect(physical["bridge0"] == nil)
        #expect(physical["en4"] == .usb)
        #expect(physical["en10"] == .usb)
        #expect(physical["anpi2"] == nil)
        #expect(physical["en7"] == nil)
        #expect(LinkMode.direct.allows(.usb))
        #expect(LinkMode.direct.allows(.thunderbolt))
        #expect(!LinkMode.direct.allows(.ethernet))
        #expect(!LinkMode.direct.allows(.wifi))
        #expect(!LinkMode.lan.allows(.thunderbolt))
        #expect(LinkMode.lan.allows(.ethernet))
        #expect(LinkMode.auto.allows(.wifi))
        #expect(LinkKind.usb.rank < LinkKind.ethernet.rank)
    }

    @Test func genericNCMAdapterIsNotAPeerCable() {
        let inventory = LinkProbe.identify(controllers: ["en8": ["AppleUSBNCM"], "en4": ["AppleUSBDeviceNCM11Data"]], bridges: [:])
        #expect(inventory["en8"] == nil)
        #expect(inventory["en4"] == .usb)
    }

    @Test func bothEndsChooseSameRouteEvenOnMixedLAN() throws {
        let a = UUID(), b = UUID()
        let cable = try #require(PathRank(.usb, .usb, a, b))
        let lanA = try #require(PathRank(.ethernet, .wifi, a, b))
        let lanB = try #require(PathRank(.wifi, .ethernet, b, a))
        let wired = try #require(PathRank(.ethernet, .ethernet, b, a))
        #expect(lanA == lanB)
        #expect(cable < wired && wired < lanA)
        #expect(PathRank(.thunderbolt, .usb, a, b) == nil)
        #expect(PathRank(.wifi, .usb, a, b) == nil)
        #expect(PathRank(.loopback, .wifi, a, b) == nil)
    }
    @Test func currentInterfaces() {
        let p = LinkProbe.snapshot()
        #expect(p.addresses.values.contains("lo0"))
        #expect(!p.direct.keys.contains { $0.hasPrefix("anpi") })
    }

    @Test func unscopedDiscoveryCanRecoverAfterInsertingACable() {
        let result: [String] = []
        let available = ["en0", "bridge0", "en4"]
        #expect(Transport.scopes(result, hint: nil, available: []) == [])
        #expect(Transport.scopes(result, hint: nil, available: available) == available)
        #expect(Transport.scopes(result, hint: "en4", available: available) == ["en4"])
        #expect(Transport.scopes(["bridge0"], hint: "en4", available: available) == ["bridge0"])
        #expect(Transport.scopes(["en0", "en4"], hint: nil, available: available) == ["en0", "en4"])
    }

    @Test func nativeGestureConversion() throws {
        let sample = GestureFrame(type: 30, subtype: 23, phase: 2, fields: [123: 1, 124: 0.5])
        let event = try #require(GestureAdapter.rebuild(sample, at: .zero))
        let serialized = try #require(event.data)
        let roundtrip = try #require(CGEvent(withDataAllocator: nil, data: serialized))
        let read = try #require(GestureAdapter.capture(roundtrip))
        #expect(read.fields[124] == 0.5)
        #expect(read.phase == 2)
        #expect(read.hid?.kind == 23)
    }
}
