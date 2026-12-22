import Foundation
import Synchronization
import Testing
@testable import DeskBlend

/// Replace only physical gamma I/O. The full per-panel model, ownership and
/// reconfiguration logic runs against two different, non-linear calibrations.
final class GammaFixture: Sendable {
    let first = ColorScreen(id: "a", displayID: 4, hardware: .init(vendor: 0x10ac, product: 12, serial: 7),
                            name: "DELL P2422HE", rotation: 0, extendedRange: false)
    let second = ColorScreen(id: "b", displayID: 8, hardware: .init(vendor: 0x10ac, product: 12, serial: 8),
                             name: "DELL P2422HE", rotation: 90, extendedRange: false)
    let hdr = ColorScreen(id: "hdr", displayID: 9, hardware: .init(vendor: 0x10ac, product: 11, serial: 9),
                          name: "HDR", rotation: 0, extendedRange: true)
    let a = GammaRamp(red: [0, 0.2, 0.99], green: [0, 0.23, 1], blue: [0, 0.17, 0.96])!
    let b = GammaRamp(red: [0, 0.25, 1], green: [0, 0.21, 1], blue: [0, 0.24, 1])!

    struct State {
        var tables: [UInt32: GammaRamp]
        var connected = true
        var writes: [UInt32: Int] = [:]
        var reject = Set<UInt32>()
        var ignore = Set<UInt32>()
    }
    let state: Mutex<State>
    init() { state = .init(.init(tables: [4: a, 8: b, 9: a])) }
    var access: GammaAccess {
        GammaAccess(read: { screen in self.state.withLock { $0.tables[screen.displayID] } },
                    write: { screen, ramp in
            let id = screen.displayID
            return self.state.withLock { current in
                current.writes[id, default: 0] += 1
                if current.reject.contains(id) { return false }
                if !current.ignore.contains(id) { current.tables[id] = ramp }
                return true
            }
        }, profiles: { [] })
    }
    func table(_ id: UInt32) -> GammaRamp? { state.withLock { $0.tables[id] } }
    var writes: [UInt32: Int] { state.withLock { $0.writes } }
}

@Suite struct ColorGammaTests {
    let office = AmbientLight(lux: 320, cct: 3840)
    var settings: ColorOptions { .init(enabled: true, role: .receiver, strength: 100, offset: -100,
                                       offsets: ["a": -300, "b": 300]) }

    @Test func twoPortraitAndLandscapeCalibrationsNeverCompoundOrTouchHDR() throws {
        let f = GammaFixture()
        var driver = DisplayGammaController(access: f.access)
        driver.configure([f.first, f.second, f.hdr])
        let first = driver.update(office, options: settings, dt: 0.3)
        #expect(first.last?.issue == .extendedRange)
        #expect(f.writes[9] == nil && f.table(9) == f.a)
        var panels = first
        for _ in 0..<180 { panels = driver.update(office, options: settings, dt: 0.3) }
        #expect(panels[0].kelvin == 5363 && panels[1].kelvin == 5963)
        #expect(panels[0].estimated && panels[1].estimated)
        let a = try #require(f.table(4))
        let b = try #require(f.table(8))
        #expect(a.red == f.a.red && b.red == f.b.red)
        #expect(a.blue[2] < b.blue[2] && b.blue[2] < 1)
        #expect(abs(a.blue[1] / a.blue[2] - 0.17 / 0.96) < 0.0001)
        let count = f.writes
        for _ in 0..<40 { driver.update(office, options: settings, dt: 0.3) }
        #expect(f.writes == count)
        driver.configure([f.second, f.first])
        for _ in 0..<180 { driver.update(office, options: settings, dt: 0.3) }
        #expect(f.table(4) == a && f.table(8) == b)
        driver.restore()
        #expect(f.table(4) == f.a && f.table(8) == f.b)
        let restored = f.writes
        driver.restore()
        #expect(f.writes == restored)
    }

    @Test func unavailableLightFadesButExplicitOffAndZeroRestoreExactly() throws {
        let f = GammaFixture()
        var driver = DisplayGammaController(access: f.access)
        driver.configure([f.first])
        for _ in 0..<24 { driver.update(office, options: settings, dt: 0.3) }
        let blue = try #require(f.table(4)).blue[2]
        driver.update(nil, options: settings, dt: 0.3)
        let fading = try #require(f.table(4)).blue[2]
        #expect(blue < fading && fading < f.a.blue[2])
        for _ in 0..<180 { driver.update(nil, options: settings, dt: 0.3) }
        #expect(f.table(4) == f.a)
        for option in [ColorOptions(enabled: true, strength: 0, offset: -600), ColorOptions()] {
            driver.update(office, options: settings, dt: 0.3)
            #expect(f.table(4) != f.a)
            driver.update(office, options: option, dt: 0.3)
            #expect(f.table(4) == f.a)
        }
    }

    @Test func aReplugCanChangeDisplayIDWithoutTintingTheBaseline() throws {
        let f = GammaFixture()
        var driver = DisplayGammaController(access: f.access)
        driver.configure([f.first])
        driver.update(office, options: settings, dt: 0.4)
        let tinted = try #require(f.table(4))
        f.state.withLock { $0.tables[4] = nil }
        driver.configure([])
        let replacement = ColorScreen(id: "a", displayID: 15, hardware: f.first.hardware,
                                      name: "DELL P2422HE", rotation: 90, extendedRange: false)
        f.state.withLock { $0.tables[15] = tinted; $0.tables[4] = f.b }
        driver.configure([replacement])
        driver.update(office, options: settings, dt: 0.4)
        driver.restore()
        #expect(f.table(15) == f.a && f.table(4) == f.b)
    }

    @Test func anotherWriterTakesPrecedenceEvenWhenQuitting() {
        let f = GammaFixture()
        var driver = DisplayGammaController(access: f.access)
        driver.configure([f.first, f.second])
        driver.update(office, options: settings, dt: 0.3)
        f.state.withLock { $0.tables[4] = f.b; $0.tables[8] = f.a }
        let report = driver.update(office, options: settings, dt: 0.3)
        #expect(report[0].issue == .conflict)
        driver.restore()
        #expect(f.table(4) == f.b && f.table(8) == f.a)
        #expect(f.writes[4] == 1 && f.writes[8] == 1)
    }

    @Test func failedOrIgnoredWritesAreVisibleAndNeverReplaceABadBaseline() {
        let f = GammaFixture()
        f.state.withLock { $0.reject = [4]; $0.ignore = [8] }
        var driver = DisplayGammaController(access: f.access)
        driver.configure([f.first, f.second])
        let panels = driver.update(office, options: settings, dt: 0.3)
        #expect(panels.map(\.issue) == [.writeFailed, .writeFailed])
        #expect(f.table(4) == f.a && f.table(8) == f.b)
        f.state.withLock { $0.tables[4] = nil; $0.reject = [] }
        driver.configure([f.first])
        #expect(driver.update(office, options: settings, dt: 0.3)[0].issue == .readFailed)
        #expect(f.writes[4] == 1)
        #expect(GammaRamp(red: [0, 1], green: [0, 1], blue: [0, .nan]) == nil)
        #expect(GammaRamp(red: [0], green: [0, 1], blue: [0, 1]) == nil)
    }

    @Test func aCalibrationChangePausesTintAcrossRepeatedDisplayNotificationsUntilRetry() {
        let f = GammaFixture()
        var driver = DisplayGammaController(access: f.access)
        driver.configure([f.first])
        driver.update(office, options: settings, dt: 0.3)
        f.state.withLock { $0.tables[4] = f.b }
        for _ in 0..<2 {
            driver.configure([f.first])
            let state = driver.update(office, options: settings, dt: 0.3)
            #expect(state.first?.issue == .conflict && f.table(4) == f.b)
        }
        #expect(f.writes[4] == 1)
        driver.configure([f.first], retry: true)
        driver.update(office, options: settings, dt: 0.3)
        #expect(f.table(4) != f.b)
        driver.restore()
        #expect(f.table(4) == f.b)
    }

    @Test func temporaryFailureWhileTintedLeavesARecoverableBaseline() {
        let f = GammaFixture()
        var driver = DisplayGammaController(access: f.access)
        driver.configure([f.first, f.second])
        driver.update(office, options: settings, dt: 0.3)
        f.state.withLock { $0.reject = [4] }
        let failed = driver.update(office, options: settings, dt: 0.3)
        #expect(failed[0].issue == .restoreFailed && failed[1].issue == nil)
        f.state.withLock { $0.reject = [] }
        let recovered = driver.update(office, options: settings, dt: 0.3)
        #expect(f.table(4) == f.a && recovered[0].issue == .writeFailed)
        #expect(f.table(8) != f.b)
        driver.restore()
        #expect(f.table(8) == f.b)
    }

    @Test func aLateFrameCannotTintAnInactiveConsoleOrPreventRestoration() {
        let f = GammaFixture()
        let allowed = Mutex(true)
        var access = f.access
        access.canAdjust = { allowed.withLock { $0 } }
        var driver = DisplayGammaController(access: access)
        driver.configure([f.first])
        driver.update(office, options: settings, dt: 0.3)
        #expect(f.table(4) != f.a)
        allowed.withLock { $0 = false }
        driver.update(office, options: settings, dt: 0.3)
        driver.update(office, options: settings, dt: 0.3)
        #expect(f.table(4) == f.a && f.writes[4] == 2)
    }
}
