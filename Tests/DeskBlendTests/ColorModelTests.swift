import Foundation
import Testing
@testable import DeskBlend

@Suite struct ColorModelTests {
    private let office = AmbientLight(lux: 320, cct: 3840)

    @Test func darkOrInvalidReadingsCannotWarmTheScreen() {
        var filter = AmbientFilter()
        for light in [AmbientLight(lux: 0, cct: 250), .init(lux: 3, cct: 3900),
                      .init(lux: .nan, cct: 4100), .init(lux: 80, cct: .infinity),
                      .init(lux: -5, cct: 3800), .init(lux: 200, cct: 1000),
                      .init(lux: 100, cct: 50000), .init(lux: 1e8, cct: 5000)] {
            #expect(filter.accept(light).light == nil)
        }
        #expect(filter.accept(office).light == office)
        #expect(filter.accept(.init(lux: 1, cct: 3900)) == .dark)
        #expect(filter.accept(.init(lux: 6, cct: 3900)) == .dark)
        #expect(filter.accept(.init(lux: 9, cct: 3900)).light != nil)
    }

    @Test func aSingleSpikeAndBriefObstructionAreNotNewRoomColours() {
        var filter = AmbientFilter()
        _ = filter.accept(office)
        let sun = AmbientLight(lux: 800, cct: 7200)
        #expect(filter.accept(sun).light == office)
        #expect(filter.accept(office).light == office)
        #expect(filter.accept(.init(lux: 14, cct: 2700)).light == nil)
        #expect(filter.accept(office).light == office)
        _ = filter.accept(sun)
        #expect(filter.accept(sun).light == sun)
    }

    @Test func measuredOfficeReadingReproducesReferenceInsteadOfCopyingAmbientCCT() {
        var model = WhitePointModel(panel: .sRGB)
        model.target(office, strength: 100, trim: 0)
        #expect(abs(model.targetCCT - 5762.9155) < 0.1)
        #expect(model.displayCCT == 6504)
        model.advance(dt: 0.3)
        #expect(model.displayCCT > 6400 && model.displayCCT < 6504)
        for _ in 0..<240 { model.advance(dt: 0.3) }
        let gain = model.rgbGains()
        #expect(abs(model.displayCCT - 5762.9155) < 0.2)
        #expect(abs(gain.r - 1) < 0.0001)
        #expect(abs(gain.g - 0.92888) < 0.0002)
        #expect(abs(gain.b - 0.82442) < 0.0002)
        model.target(.init(lux: 321, cct: 3842), strength: 100, trim: 0)
        #expect(abs(model.targetCCT - 5762.9155) < 0.1)
        model.target(nil, strength: 100, trim: -1000)
        model.advance(dt: 0.3)
        #expect(model.displayCCT < 6000)
        for _ in 0..<260 { model.advance(dt: 0.3) }
        #expect(model.displayCCT == 6504)
    }

    @Test func bothTrimsAreBoundedAndZeroStrengthAlwaysRestoresNative() {
        var options = ColorOptions()
        options.strength = 250
        options.offset = -1500
        options.offsets = ["a": -1100, "b": 1750]
        options.clamp()
        #expect(options.strength == 100)
        #expect(options.trim(for: "a") == -2000 && options.trim(for: "b") == 0)
        #expect(options.trim(for: "c") == -1000)
        var model = WhitePointModel(panel: .sRGB)
        model.target(.init(lux: 800, cct: 2700), strength: 100, trim: -2000)
        #expect(abs(model.targetCCT - 3500) < 0.1)
        model.target(.init(lux: 800, cct: 9000), strength: 100, trim: 2000)
        #expect(abs(model.targetCCT - 7500) < 0.1)
        model.target(office, strength: 0, trim: -1600)
        #expect(model.targetCCT == 6504)
        model.target(office, strength: 50, trim: 0)
        #expect(model.targetCCT > 5800 && model.targetCCT < 6504)
    }

    @Test func aCoveredSensorNeedsCorroborationAndASpikeCannotTriggerFalseDarkness() {
        var filter = AmbientFilter()
        let covered = AmbientLight(lux: 14, cct: 2700)
        _ = filter.accept(office)
        #expect(filter.accept(covered) == .dark)
        #expect(filter.accept(covered) == .dark)
        #expect(filter.accept(office).light == office)
        #expect(filter.accept(covered) == .dark)
        #expect(filter.accept(covered) == .dark)
        #expect(filter.accept(covered).light == covered)
        var dim = AmbientFilter()
        _ = dim.accept(covered)
        let flash = AmbientLight(lux: 2500, cct: 6500)
        #expect(dim.accept(flash).light == covered)
        #expect(dim.accept(covered).light == covered)
    }
}
