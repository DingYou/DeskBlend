import AppKit
import Testing
@testable import DeskBlend

@Suite struct PanelTests {
    @Test func brightnessOffsetsAreSeparateFromWhitePoint() throws {
        var brightness = BrightnessOptions(enabled: true, offsets: ["a": -90, "b": 50, "c": 0])
        let color = ColorOptions(enabled: true, strength: 74, offsets: ["a": -250])
        brightness.clamp()
        #expect(brightness.offsets == ["a": -30, "b": 30])
        #expect(try JSONDecoder().decode(ColorOptions.self, from: JSONEncoder().encode(color)) == color)
        #expect(color.trim(for: "a") == -250 && !BrightnessOptions().enabled)
    }

    /// Two fictitious EDIDs for the same product, deliberately different
    /// primaries. Never associate them with displays by enumeration order.
    private func block(serial: UInt8, wide: Bool) -> Data {
        var bytes = [UInt8](repeating: 0, count: 128)
        bytes[0...12] = [0, 255, 255, 255, 255, 255, 255, 0, 0x10, 0xac, 0x34, 0x12, serial]
        bytes[18] = 1
        bytes[19] = 4
        bytes[25...34] = wide ? [111, 49, 172, 82, 65, 172, 38, 13, 80, 84]
                               : [238, 145, 163, 84, 76, 153, 38, 15, 80, 84]
        bytes[127] = 0 &- bytes.reduce(0, &+)
        return Data(bytes)
    }

    @Test func swappedIdenticalModelsMatchBySerialAndUseTheirOwnPrimaries() throws {
        let raw = [block(serial: 8, wide: true), block(serial: 7, wide: false)]
        let panels = raw.compactMap(PanelEDID.init)
        let a = try #require(PanelEDID.match(.init(vendor: 0x10ac, product: 0x1234, serial: 7), in: panels))
        let b = try #require(PanelEDID.match(.init(vendor: 0x10ac, product: 0x1234, serial: 8), in: panels))
        #expect(abs(a.nativeCCT - 6500) < 50)
        #expect(abs(a.xyzToRGB[0][0] - 3.2406) < 0.025)
        let s = WhitePointModel.gains(fromCCT: 5000, nativeCCT: a.nativeCCT, panel: a)
        let w = WhitePointModel.gains(fromCCT: 5000, nativeCCT: b.nativeCCT, panel: b)
        #expect(w.b > s.b && w.g > s.g)
        #expect(PanelEDID.match(.init(vendor: 0x10ac, product: 0x1234, serial: 0), in: panels) == nil)
        #expect(PanelEDID.match(.init(vendor: 0x10ac, product: 0x1234, serial: 9), in: panels) == nil)
        #expect(PanelEDID.match(.init(vendor: 0x10ac, product: 0x1234, serial: 7), in: panels + panels) == nil)
    }

    @Test func brokenDataAndSingularMatricesAreRejected() {
        var data = block(serial: 8, wide: false)
        #expect(PanelEDID(data.prefix(35)) == nil)
        data[27] = 0
        #expect(PanelEDID(data) == nil)
        #expect(PanelProfile(rx: 0.4, ry: 0.4, gx: 0.4, gy: 0.4, bx: 0.4, by: 0.4,
                             wx: 0.3, wy: 0.35) == nil)
        #expect(PanelProfile(rx: 0.64, ry: 0.33, gx: 0.3, gy: 0.6, bx: 0.15, by: 0.06,
                             wx: 0.8, wy: 0.7) == nil)
    }

    @Test @MainActor func realInventoryExcludesBuiltInAndMirroredDisplays() {
        for panel in ColorScreen.current() {
            #expect(CGDisplayIsBuiltin(panel.displayID) == 0)
            #expect(CGDisplayIsInMirrorSet(panel.displayID) == 0)
            #expect(panel.isCurrent)
        }
        for screen in NSScreen.screens {
            if let id = screen.cgDirectDisplayID, CGDisplayIsBuiltin(id) != 0 {
                #expect(!ColorScreen.current().contains { $0.displayID == id })
            }
        }
    }

    @Test func aSingleEDIDCannotBeSharedBetweenTwoIndistinguishablePanels() throws {
        let info = try #require(PanelEDID(block(serial: 7, wide: true)))
        let unspecified = PanelID(vendor: 0x10ac, product: 0x1234, serial: 0)
        let attached = [unspecified, info.hardware]
        #expect(PanelEDID.match(unspecified, in: [info], attached: attached) == nil)
        #expect(PanelEDID.match(info.hardware, in: [info], attached: attached) == info.profile)
        #expect(PanelEDID.match(info.hardware, in: [info], attached: [info.hardware, info.hardware]) == nil)
        #expect(PanelEDID.match(unspecified, in: [info], attached: [unspecified]) == info.profile)
    }

    @Test func perDisplayEDIDDrivesEachRampIndependentlyOfEnumerationOrder() throws {
        let f = GammaFixture()
        let normal = try #require(PanelEDID(block(serial: 7, wide: false)))
        let wide = try #require(PanelEDID(block(serial: 8, wide: true)))
        let pair = [ColorScreen(id: "a", displayID: 4, hardware: normal.hardware, name: "Dell", rotation: 0,
                                extendedRange: false),
                    ColorScreen(id: "b", displayID: 8, hardware: wide.hardware, name: "Dell", rotation: 90,
                                extendedRange: false)]
        let access = GammaAccess(read: f.access.read, write: f.access.write, profiles: { [wide, normal] })
        var driver = DisplayGammaController(access: access)
        driver.configure(pair)
        let options = ColorOptions(enabled: true, role: .receiver)
        let light = AmbientLight(lux: 320, cct: 3840)
        for _ in 0..<180 { driver.update(light, options: options, dt: 0.35) }
        #expect(driver.states.allSatisfy { !$0.estimated && $0.issue == nil && $0.kelvin != nil })
        let first = try #require(f.table(4))
        let second = try #require(f.table(8))
        let gainA = first.blue[2] / f.a.blue[2]
        let gainB = second.blue[2] / f.b.blue[2]
        #expect(gainB > gainA && gainB < 1)
        driver.configure(pair.reversed())
        driver.update(light, options: options, dt: 0.35)
        #expect(f.table(4) == first && f.table(8) == second)
        driver.restore()
        #expect(f.table(4) == f.a && f.table(8) == f.b)
    }
}
