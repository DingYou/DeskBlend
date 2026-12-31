import Foundation
import Synchronization
import Testing
@testable import DeskBlend

final class SimulatedBacklights: Sendable {
    struct State {
        var values = [1: 50, 2: 72]
        var writes: [(Int, Int)] = []
        var opens: [Int: Int] = [:]
        var missing = Set<Int>()
        var invalid = false
        var reads = 0
    }
    let state = Mutex(State())
    let screens: [ColorScreen] = [1, 2].map {
        ColorScreen(id: "panel-\($0)", displayID: UInt32($0), hardware: .init(vendor: 0x10ac, product: 11, serial: UInt32($0)),
                    name: "Dell P2422HE", rotation: $0 == 1 ? 0 : 270, extendedRange: false)
    }

    var access: BrightnessAccess {
        BrightnessAccess { [self] screen, _ in
            let id = Int(screen.hardware.serial)
            let missing = state.withLock {
                $0.opens[id, default: 0] += 1
                return $0.missing.contains(id)
            }
            guard !missing else { return .failure(.unavailable) }
            return .success(BrightnessPort(path: UInt64(id), read: { [self] in
                state.withLock {
                    $0.reads += 1
                    guard let current = $0.values[id] else { return .failure(.noResponse) }
                    return .success(Backlight(current: current, maximum: id == 1 ? 100 : 200))
                }
            }, write: { [self] value, _ in
                state.withLock {
                    $0.writes.append((id, value))
                    if !$0.invalid { $0.values[id] = value }
                }
                return .sent
            }))
        }
    }
}

@Suite struct BrightnessOutputTests {
    @Test @MainActor func inFlightRestoreCannotWriteAfterPause() async throws {
        let screen = SimulatedBacklights().screens[0]
        let level = Mutex(42)
        let restoring = Mutex(false)
        let started = Mutex(false)
        let allow = DispatchSemaphore(value: 0)
        let output = BrightnessOutput(access: .init { _, _ in
            .success(BrightnessPort(path: 1, read: {
                if restoring.withLock({ $0 }) {
                    started.withLock { $0 = true }
                    _ = allow.wait(timeout: .now() + 2)
                }
                return .success(Backlight(current: level.withLock { $0 }, maximum: 100))
            }, write: { value, _ in level.withLock { $0 = value }; return .sent }))
        })
        output.apply(screen: screen, attached: [screen], target: 75, retry: false) { _ in }
        output.finish()
        #expect(level.withLock { $0 } == 30)
        restoring.withLock { $0 = true }
        output.restore { _ in Issue.record("stale restore completion") }
        try await eventually { started.withLock { $0 } }
        output.pause()
        restoring.withLock { $0 = false }
        allow.signal()
        output.finish()
        #expect(level.withLock { $0 } == 30)
    }

    @Test @MainActor func inFlightReadCannotWriteAfterPause() async throws {
        let lights = SimulatedBacklights()
        let start = Mutex(false)
        let allow = DispatchSemaphore(value: 0)
        let output = BrightnessOutput(access: .init { _, _ in
            .success(BrightnessPort(path: 1, read: {
                start.withLock { $0 = true }
                _ = allow.wait(timeout: .now() + 3)
                return .success(Backlight(current: 60, maximum: 100))
            }, write: { _, _ in Issue.record("stale write"); return .cancelled }))
        })
        output.apply(screen: lights.screens[0], attached: lights.screens, target: 22, retry: false) { _ in
            Issue.record("stale UI completion")
        }
        try await eventually { start.withLock { $0 } }
        output.pause()
        allow.signal()
        output.finish()
        await Task.yield()
    }

    @Test func panelAlreadyAtTargetStillHonoursLaterManualAdjustment() {
        let f = SimulatedBacklights()
        var driver = BrightnessDriver(access: f.access)
        _ = driver.apply(f.screens[0], attached: f.screens, target: 125)
        f.state.withLock { $0.values[1] = 35 }
        #expect(driver.apply(f.screens[0], attached: f.screens, target: 70).issue == .manual)
        #expect(f.state.withLock { $0.writes.isEmpty })
    }

    @Test func sameModelPanelsKeepTheirOwnOffsets() throws {
        let f = SimulatedBacklights()
        var a = BrightnessDriver(access: f.access), b = BrightnessDriver(access: f.access)
        let left = a.apply(f.screens[0], attached: f.screens, target: 75)
        let right = b.apply(f.screens[1], attached: f.screens, target: 70)
        #expect(left.current == 30 && right.current == 56)
        #expect(f.state.withLock { $0.values } == [1: 30, 2: 56])
        _ = a.apply(f.screens[0], attached: f.screens, target: 75)
        #expect(f.state.withLock { $0.writes.count } == 2)
        #expect(a.restore() == nil && b.restore() == nil)
        #expect(f.state.withLock { $0.values } == [1: 50, 2: 72])
    }

    @Test func manualChangeStopsOnlyThatPanel() {
        let f = SimulatedBacklights()
        var a = BrightnessDriver(access: f.access), b = BrightnessDriver(access: f.access)
        _ = a.apply(f.screens[0], attached: f.screens, target: 75)
        f.state.withLock { $0.values[1] = 44 }
        #expect(a.apply(f.screens[0], attached: f.screens, target: 80).issue == .manual)
        #expect(b.apply(f.screens[1], attached: f.screens, target: 80).current == 64)
        #expect(a.apply(f.screens[0], attached: f.screens, target: 25).issue == .manual)
        _ = a.restore()
        #expect(f.state.withLock { $0.values } == [1: 44, 2: 64])
    }

    @Test func ambiguousMatchingBadReplyAndReusedIDNeverOverwrite() {
        let f = SimulatedBacklights()
        let first = f.screens[0]
        let duplicate = ColorScreen(id: "other", displayID: 3, hardware: first.hardware, name: "Dell",
                                    rotation: 0, extendedRange: false)
        let screen = DDCBrightness.Identity(hardware: first.hardware)
        let screens = f.screens.map { DDCBrightness.Identity(hardware: $0.hardware) }
        #expect(DDCBrightness.match(screen, screens: [screen, .init(hardware: duplicate.hardware)], ports: [screen]) == nil)
        #expect(DDCBrightness.match(screen, screens: screens, ports: [screen, screen]) == nil)
        #expect(DDCBrightness.match(screen, screens: screens, ports: screens) == 0)
        var driver = BrightnessDriver(access: f.access)
        _ = driver.apply(first, attached: f.screens, target: 75, allowed: { false })
        #expect(f.state.withLock { $0.writes.isEmpty })
        f.state.withLock { $0.invalid = true }
        let paused = driver.apply(first, attached: f.screens, target: 75)
        #expect(paused.issue == .unchanged)
        #expect(paused.failure?.detail == "原值 50 · 目标 30/100 · 回读 50/100")
        #expect(driver.apply(first, attached: f.screens, target: 70).failure == paused.failure)
        #expect(f.state.withLock { $0.writes.count } == 2)
        _ = f.state.withLock { $0.missing.insert(1) }
        #expect(driver.apply(first, attached: f.screens, target: 75, retry: true).issue == .unavailable)
    }

    @Test func ddcPacketsValidateOpcodeChecksumAndRange() {
        #expect(DDCBrightness.request(nil) == [0x82, 1, 0x10, 0xac])
        #expect(DDCBrightness.request(75) == [0x84, 3, 0x10, 0, 75, 0xe3])
        func response(_ value: UInt8 = 66, code: UInt8 = 0x10, status: UInt8 = 0) -> [UInt8] {
            let bytes: [UInt8] = [0x6e, 0x88, 2, status, code, 0, 0, 100, 0, value]
            return bytes + [bytes.reduce(0x50, ^)]
        }
        #expect(DDCBrightness.decode(response())?.current == 66)
        #expect(DDCBrightness.decode(response(101)) == nil)
        #expect(DDCBrightness.decode(response(code: 0x12)) == nil)
        #expect(DDCBrightness.decode(response(status: 1)) == nil)
        var malformed = response()
        malformed[8] ^= 1
        #expect(DDCBrightness.decode(malformed) == nil && DDCBrightness.decode([]) == nil)
    }
}

extension BrightnessOutputTests {
    @Test func abovePanelMaximumUsesFullBacklightThenFollowsAgain() {
        let f = SimulatedBacklights()
        var driver = BrightnessDriver(access: f.access)
        let screen = f.screens[1]
        for target in [250, 300, 600] {
            _ = driver.apply(screen, attached: f.screens, target: target)
            #expect(f.state.withLock { $0.values[2] } == 200)
        }
        #expect(f.state.withLock { $0.writes.count } == 1)
        _ = driver.apply(screen, attached: f.screens, target: 222)
        #expect(f.state.withLock { $0.values[2] } == 178)
    }
}

extension BrightnessOutputTests {
    @Test func twoCurvesClampIndependentlyAndRejectInvalidMeasurements() {
        let f = SimulatedBacklights()
        let curve = BrightnessCurve(low: 35, middle: 110, high: 200)
        let other = BrightnessCurve(low: 30, middle: 150, high: 300)
        #expect(curve.valid && curve.calibrated && !BrightnessCurve(high: 250).calibrated)
        #expect([0, 35, 110, 155, 200, 500].map { curve.units(forNits: $0, maximum: 200) } == [0, 0, 100, 150, 200, 200])
        #expect(curve.units(forNits: 201, maximum: 65535) == 65535)
        for invalid in [BrightnessCurve(high: 0), .init(low: -1, middle: 50, high: 100),
                        .init(low: 50, middle: 50, high: 100), .init(low: 0, middle: 110, high: 100),
                        .init(middle: 120, high: 240), .init(high: 10001)] {
            #expect(!invalid.valid)
        }
        var a = BrightnessDriver(access: f.access), b = BrightnessDriver(access: f.access)
        #expect(a.apply(f.screens[0], attached: f.screens, target: 225, curve: curve).current == 100)
        #expect(b.apply(f.screens[1], attached: f.screens, target: 225, curve: other).current == 150)
        #expect(a.apply(f.screens[0], attached: f.screens, target: 110, curve: curve).current == 50)
        #expect(a.restore() == nil && b.restore() == nil)
    }

    @Test func onlyTheKnownModelGetsTheFactoryEstimate() {
        let f = SimulatedBacklights()
        var driver = BrightnessDriver(access: f.access)
        func panel(_ name: String) -> ColorScreen {
            ColorScreen(id: "1", displayID: 1, hardware: f.screens[0].hardware, name: name, rotation: 0, extendedRange: false)
        }
        let unknown = panel("DELL P2422HEPlus")
        #expect(BrightnessCurve.estimate(for: panel("DELL P2422HE(1)"))?.high == 250)
        #expect(driver.apply(unknown, attached: [unknown], target: 110).issue == .calibration)
        #expect(f.state.withLock { $0.writes.isEmpty })
        #expect(driver.apply(unknown, attached: [unknown], target: 180, curve: .init(high: 300)).current == 60)
    }
}

extension BrightnessOutputTests {
    @Test func identicalDellPanelsNeedAnIndependentPathOrSerial() {
        let same = PanelID(vendor: 0x10ac, product: 11, serial: 0)
        typealias Identity = DDCBrightness.Identity
        let left = Identity(hardware: same, location: "dispext0")
        let right = Identity(hardware: same, location: "dispext1")
        let unknown = Identity(hardware: same)
        let a = Identity(hardware: same, serial: "first")
        let b = Identity(hardware: same, serial: "second")
        #expect(DDCBrightness.match(left, screens: [left, right], ports: [right, left]) == 1)
        #expect(DDCBrightness.match(right, screens: [left, right], ports: [right, left]) == 0)
        #expect(DDCBrightness.match(left, screens: [left, right], ports: [left, left]) == nil)
        #expect(DDCBrightness.match(left, screens: [left, right], ports: [right]) == nil)
        #expect(DDCBrightness.match(unknown, screens: [unknown, unknown], ports: [unknown]) == nil)
        #expect(DDCBrightness.match(a, screens: [a, b], ports: [b, a]) == 1)
        let conflict = Identity(hardware: same, location: "dispext0", serial: "second")
        let original = Identity(hardware: same, location: "dispext0", serial: "first")
        #expect(DDCBrightness.match(original, screens: [original], ports: [conflict]) == nil)
        #expect(DDCBrightness.match(left, screens: [left, right], ports: [.init(hardware: nil, location: "dispext0")]) == 0)
    }

    @Test func retryReadNeverAcceptsAnOldOrInvalidResponse() throws {
        var bytes: [UInt8] = [0x6e, 0x88, 2, 0, 0x10, 0, 0, 100, 0, 81]
        bytes.append(bytes.reduce(0x50, ^))
        var attempts = 0
        let success = DDCBrightness.readReply(current: { true }) { _, _ in
            attempts += 1
            return attempts == 1 ? nil : bytes
        }
        #expect(try success.get() == Backlight(current: 81, maximum: 100))
        #expect(attempts == 2)
        attempts = 0
        let lost = DDCBrightness.readReply(current: { attempts == 0 }) { _, _ in attempts += 1; return nil }
        #expect(lost == .failure(.identity) && attempts == 1)
        attempts = 0
        let timeout = DDCBrightness.readReply(current: { true }) { _, _ in attempts += 1; return nil }
        #expect(timeout == .failure(.noResponse) && attempts == 4)
        bytes[10] ^= 1
        #expect(DDCBrightness.readReply(current: { true }) { _, _ in bytes } == .failure(.invalidResponse))
    }
}

extension BrightnessOutputTests {
    @Test func pathAndSerialMustAgreeOnWhichDisplayOwnsAPort() {
        let panel = PanelID(vendor: 0x10ac, product: 11, serial: 0)
        let a = DDCBrightness.Identity(hardware: panel, location: "dispext0")
        let b = DDCBrightness.Identity(hardware: panel, serial: "DELL-B")
        let port = DDCBrightness.Identity(hardware: panel, location: "dispext0", serial: "DELL-B")
        #expect(DDCBrightness.match(a, screens: [a, b], ports: [port]) == nil)
        #expect(DDCBrightness.match(b, screens: [a, b], ports: [port]) == nil)
    }

    @Test func readsRouteAndEDIDDescriptorWithoutUsingDisplayOrder() throws {
        #expect(DDCBrightness.displayRoute("IOService:/AppleARMPE/arm-io@1000/dispext0@F4000000/IOMobileFramebufferShim") == "dispext0")
        #expect(DDCBrightness.displayRoute("dispext0:dcpav-service-epic:0") == "dispext0")
        #expect(DDCBrightness.displayRoute("unknown:dcpav-service-epic:0") == nil)
        var bytes = [UInt8](repeating: 0, count: 128)
        bytes[0...11] = [0,255,255,255,255,255,255,0,0x10,0xac,0x12,0x34]
        bytes[18] = 1
        bytes[108...112] = [0,0,0,255,0]
        bytes[113...125] = ArraySlice("Dell-42 \n    ".utf8)
        bytes[127] = 0 &- bytes.reduce(0, &+)
        let id = try #require(DDCBrightness.edidIdentity(bytes))
        #expect(id.hardware == PanelID(vendor: 0x10ac, product: 0x3412, serial: 0))
        #expect(id.serial == "DELL-42")
        bytes[12] ^= 1
        #expect(DDCBrightness.edidIdentity(bytes) == nil)
    }

    @Test func readFailureDoesNotWriteAndRetryCanRecover() {
        let f = SimulatedBacklights()
        var driver = BrightnessDriver(access: f.access)
        f.state.withLock { $0.values[1] = nil }
        #expect(driver.apply(f.screens[0], attached: f.screens, target: 222).issue == .noResponse)
        #expect(f.state.withLock { $0.writes.isEmpty })
        f.state.withLock { $0.values[1] = 68 }
        #expect(driver.apply(f.screens[0], attached: f.screens, target: 222, retry: true).current == 89)
        #expect(driver.restore() == nil && f.state.withLock { $0.values[1] } == 68)
    }

    @Test func transientMissingPortKeepsTheLastVerifiedLevelForManualDetectionAndRestore() {
        let f = SimulatedBacklights()
        var a = BrightnessDriver(access: f.access), b = BrightnessDriver(access: f.access)
        let first = f.screens[0], second = f.screens[1]
        _ = a.apply(first, attached: f.screens, target: 200)
        _ = b.apply(second, attached: f.screens, target: 200)
        f.state.withLock { $0.missing = [1, 2] }
        #expect(a.apply(first, attached: f.screens, target: 150, refresh: true).issue == .unavailable)
        #expect(b.apply(second, attached: f.screens, target: 150, refresh: true).issue == .unavailable)
        f.state.withLock { $0.missing = []; $0.values[1] = 44 }
        #expect(a.apply(first, attached: f.screens, target: 150, refresh: true).issue == .manual)
        #expect(b.apply(second, attached: f.screens, target: 150, refresh: true).current == 120)
        #expect(b.restore() == nil)
        #expect(f.state.withLock { $0.values } == [1: 44, 2: 72])
    }
}

extension BrightnessOutputTests {
    @Test func p2422heRequiresConsecutiveSetsBeforeReadbackForApplyAndRestore() {
        let screen = SimulatedBacklights().screens[0]
        let writes = Mutex([UInt16]())
        var driver = BrightnessDriver(access: .init { screen, _ in
            var level = 100
            var pending: UInt16?
            return .success(BrightnessPort(path: 1, read: {
                pending = nil
                return .success(.init(current: level, maximum: 100))
            }, write: { target, allowed in
                DDCBrightness.sendLevel(UInt16(target), to: screen, allowed: allowed, sameRoute: { true }) { value in
                    writes.withLock { $0.append(value) }
                    if pending == value { level = Int(value) }
                    pending = value
                    return 0
                }
            }))
        })
        let result = driver.apply(screen, attached: [screen], target: 168)
        #expect(result.issue == nil && result.current == 67)
        #expect(driver.restore() == nil)
        #expect(writes.withLock { $0 } == [67, 67, 100, 100])
    }

    @Test func onlyDellP2422HEUsesPairedSets() {
        func writes(_ name: String, vendor: UInt32 = 0x10ac) -> [UInt16] {
            let screen = ColorScreen(id: "panel", displayID: 1, hardware: .init(vendor: vendor, product: 1, serial: 1),
                                     name: name, rotation: 270, extendedRange: false)
            var sent: [UInt16] = []
            _ = DDCBrightness.sendLevel(95, to: screen, allowed: { true }, sameRoute: { true }) { value in
                sent.append(value)
                return 0
            }
            return sent
        }
        #expect(writes("DELL P2422HE (2)") == [95, 95])
        #expect(writes("DELL P2422HEPlus") == [95])
        #expect(writes("P2422HE", vendor: 1) == [95])
    }

    @Test func pairedSetsRecheckPermissionAndRouteBetweenPackets() {
        let screen = SimulatedBacklights().screens[0]
        var sent: [UInt16] = []
        let stopped = DDCBrightness.sendLevel(67, to: screen, allowed: { false }, sameRoute: { true }) { value in
            sent.append(value)
            return 0
        }
        #expect(sent.isEmpty)
        guard case .cancelled = stopped else { Issue.record("Cancelled before the first Set"); return }

        let cancelled = DDCBrightness.sendLevel(67, to: screen, allowed: { sent.isEmpty }, sameRoute: { true }) { value in
            sent.append(value)
            return 0
        }
        #expect(sent == [67])
        guard case .sent = cancelled else { Issue.record("The first Set still needs readback"); return }

        sent.removeAll()
        let detached = DDCBrightness.sendLevel(67, to: screen, allowed: { true }, sameRoute: { false }) { value in
            sent.append(value)
            return 0
        }
        #expect(sent == [67])
        guard case .identity = detached else { Issue.record("Route changed during the pair"); return }
    }

    @Test func pairedSetsStopAndReportEitherTransferError() {
        let screen = SimulatedBacklights().screens[0]
        for failAt in 1...2 {
            var attempts = 0
            let result = DDCBrightness.sendLevel(67, to: screen, allowed: { true }, sameRoute: { true }) { _ in
                attempts += 1
                return attempts == failAt ? -1 : 0
            }
            #expect(attempts == failAt)
            guard case .failed(-1) = result else { Issue.record("Missing I/O error on Set \(failAt)"); continue }
        }
    }

    @Test func delayedPanelNeedsOneWriteAndASecondRead() {
        let screen = SimulatedBacklights().screens[0]
        let writes = Mutex([Int]())
        var driver = BrightnessDriver(access: .init { _, _ in
            var level = 50
            var pending: Int?
            return .success(BrightnessPort(path: 1, read: {
                defer { if let pending { level = pending } }
                return .success(.init(current: level, maximum: 100))
            }, write: { target, _ in
                writes.withLock { $0.append(target) }
                pending = target
                return .sent
            }))
        })
        let result = driver.apply(screen, attached: [screen], target: 222)
        #expect(result.issue == nil && result.current == 89)
        #expect(driver.restore() == nil)
        #expect(writes.withLock { $0 } == [89, 50])
    }

    @Test func droppedFirstWriteRecoversAndRestoresEachDellIndependently() {
        let f = SimulatedBacklights()
        let writes = Mutex([Int: [Int]]())
        let access = BrightnessAccess { screen, _ in
            let id = Int(screen.hardware.serial)
            var level = id == 1 ? 50 : 72
            return .success(BrightnessPort(path: UInt64(id), read: {
                .success(.init(current: level, maximum: id == 1 ? 100 : 200))
            }, write: { target, _ in
                let count = writes.withLock { history in
                    history[id, default: []].append(target)
                    return history[id]?.count ?? 0
                }
                if count.isMultiple(of: 2) { level = target }
                return .sent
            }))
        }
        var a = BrightnessDriver(access: access), b = BrightnessDriver(access: access)
        #expect(a.apply(f.screens[0], attached: f.screens, target: 222).current == 89)
        #expect(b.apply(f.screens[1], attached: f.screens, target: 217).current == 174)
        #expect(a.restore() == nil && b.restore() == nil)
        #expect(writes.withLock { $0 } == [1: [89, 89, 50, 50], 2: [174, 174, 72, 72]])
    }
}

extension BrightnessOutputTests {
    @Test func failedWriteRetainsTheOriginalDiagnosticUntilExplicitRetry() throws {
        let f = SimulatedBacklights()
        let writes = Mutex([Int]())
        let available = Mutex(false)
        var driver = BrightnessDriver(access: .init { _, _ in
            var level = 50
            return .success(BrightnessPort(path: 1, read: {
                .success(.init(current: level, maximum: 100))
            }, write: { target, _ in
                writes.withLock { $0.append(target) }
                guard available.withLock({ $0 }) else { return .failed(-1) }
                level = target
                return .sent
            }))
        })
        let result = driver.apply(f.screens[0], attached: f.screens, target: 222)
        let failure = try #require(result.failure)
        #expect(result.issue == .writeFailed && result.current == nil)
        #expect(failure.detail == "原值 50 · 目标 89/100 · 回读 50/100 · 0xFFFFFFFF")
        available.withLock { $0 = true }
        #expect(driver.apply(f.screens[0], attached: f.screens, target: 160).failure == failure)
        #expect(driver.apply(f.screens[0], attached: f.screens, target: 160, refresh: true).failure == failure)
        #expect(writes.withLock { $0 } == [89, 89])
        let retry = driver.apply(f.screens[0], attached: f.screens, target: 160, retry: true)
        #expect(retry.current == 64 && retry.failure == nil && retry.issue == nil)
        #expect(writes.withLock { $0 } == [89, 89, 64])
    }

    @Test func changedOrUnreliableSecondReadingNeverTriggersAnotherWrite() {
        let f = SimulatedBacklights()
        let cases: [(Result<Backlight, BrightnessIssue>, BrightnessIssue)] = [
            (.success(.init(current: 45, maximum: 100)), .mismatch),
            (.success(.init(current: 89, maximum: 200)), .mismatch),
            (.failure(.identity), .identity), (.failure(.noResponse), .readbackTimeout),
            (.failure(.invalidResponse), .readbackInvalid),
            (.success(.init(current: 105, maximum: 100)), .readbackInvalid)
        ]
        for (response, issue) in cases {
            let writes = Mutex(0)
            var driver = BrightnessDriver(access: .init { _, _ in
                var reads = 0
                return .success(BrightnessPort(path: 1, read: {
                    reads += 1
                    return reads < 3 ? .success(.init(current: 50, maximum: 100)) : response
                }, write: { _, _ in writes.withLock { $0 += 1 }; return .sent }))
            })
            let result = driver.apply(f.screens[0], attached: f.screens, target: 222)
            #expect(result.issue == issue && result.failure?.expected.current == 89)
            #expect(result.failure?.actual == (issue == .mismatch ? try? response.get() : nil))
            #expect(driver.restore() == .restoreFailed)
            #expect(writes.withLock { $0 } == 1)
        }
    }

    @Test func cancelledRetryNeverWritesOrPausesTheNextTarget() {
        let f = SimulatedBacklights()
        let writes = Mutex([Int]())
        let active = Mutex(true)
        var driver = BrightnessDriver(access: .init { _, _ in
            var reads = 0
            var level = 50
            return .success(BrightnessPort(path: 1, read: {
                reads += 1
                if reads == 3 { active.withLock { $0 = false } }
                return .success(.init(current: level, maximum: 100))
            }, write: { target, _ in
                writes.withLock { $0.append(target) }
                if target == 64 { level = target }
                return .sent
            }))
        })
        _ = driver.apply(f.screens[0], attached: f.screens, target: 222, allowed: { active.withLock { $0 } })
        #expect(driver.apply(f.screens[0], attached: f.screens, target: 160).current == 64)
        #expect(writes.withLock { $0 } == [89, 64])
    }

    @Test func cancelledRestoreRetryKeepsTheOriginalBacklight() {
        let f = SimulatedBacklights()
        let writes = Mutex([Int]())
        let active = Mutex(true)
        var driver = BrightnessDriver(access: .init { _, _ in
            var level = 50
            return .success(BrightnessPort(path: 1, read: {
                .success(.init(current: level, maximum: 100))
            }, write: { target, _ in
                writes.withLock { $0.append(target) }
                if target == 50 && active.withLock({ $0 }) {
                    active.withLock { $0 = false }
                } else {
                    level = target
                }
                return .sent
            }))
        })
        _ = driver.apply(f.screens[0], attached: f.screens, target: 222)
        #expect(driver.restore(allowed: { active.withLock { $0 } }) == nil)
        #expect(writes.withLock { $0 } == [89, 50])
        _ = driver.apply(f.screens[0], attached: f.screens, target: 160)
        #expect(driver.restore() == nil)
        #expect(writes.withLock { $0 } == [89, 50, 64, 50])
    }
}
