// Per-channel ramp scaling adapted from SaintD1smas/TrueTone (d28cb18), MIT.
// Copyright (c) 2026 Dmitry (SaintD1smas). See Resources/TrueTone-LICENSE.txt.
import CoreGraphics
import Foundation
import LoginKit

struct GammaRamp: Equatable, Sendable {
    let red: [CGGammaValue]
    let green: [CGGammaValue]
    let blue: [CGGammaValue]

    init?(red: [Float], green: [Float], blue: [Float]) {
        guard (2...65536).contains(red.count), green.count == red.count, blue.count == red.count,
              [red, green, blue].allSatisfy({ channel in
                  channel[0] < channel[channel.count - 1] && channel.allSatisfy { (0...1).contains($0) }
              }) else { return nil }
        self.red = red
        self.green = green
        self.blue = blue
    }

    func tinted(_ gains: (r: Double, g: Double, b: Double)) -> GammaRamp? {
        guard [gains.r, gains.g, gains.b].allSatisfy({ (0.1...1).contains($0) }) else { return nil }
        return .init(red: red.map { $0 * Float(gains.r) },
                     green: green.map { $0 * Float(gains.g) },
                     blue: blue.map { $0 * Float(gains.b) })
    }

    /// Allow for quantisation when reading back hardware tables.
    func matches(_ other: Self) -> Bool {
        guard red.count == other.red.count else { return false }
        for i in red.indices {
            if abs(red[i] - other.red[i]) > 0.001 || abs(green[i] - other.green[i]) > 0.001 ||
                abs(blue[i] - other.blue[i]) > 0.001 { return false }
        }
        return true
    }
}

struct GammaAccess: Sendable {
    let read: @Sendable (ColorScreen) -> GammaRamp?
    let write: @Sendable (ColorScreen, GammaRamp) -> Bool
    let profiles: @Sendable () -> [PanelEDID]
    var canAdjust: @Sendable () -> Bool = { true }

    static let system = Self(read: { panel in
        guard panel.isCurrent, !panel.extendedRange else { return nil }
        let capacity = CGDisplayGammaTableCapacity(panel.displayID)
        guard (2...65536).contains(capacity) else { return nil }
        var red = [CGGammaValue](repeating: 0, count: Int(capacity))
        var green = red, blue = red, count: UInt32 = 0
        guard CGGetDisplayTransferByTable(panel.displayID, capacity, &red, &green, &blue, &count) == .success,
              (2...capacity).contains(count) else { return nil }
        let n = Int(count)
        return GammaRamp(red: Array(red.prefix(n)), green: Array(green.prefix(n)), blue: Array(blue.prefix(n)))
    }, write: { panel, table in
        guard !panel.extendedRange, panel.isCurrent else { return false }
        return CGSetDisplayTransferByTable(panel.displayID, UInt32(table.red.count),
                                           table.red, table.green, table.blue) == .success
    }, profiles: PanelEDID.inventory, canAdjust: { ConsoleState.current() == .desktop })
}

enum GammaIssue: String, Sendable {
    case extendedRange = "HDR / EDR 屏幕已跳过"
    case readFailed = "无法读取原曲线"
    case writeFailed = "写入或回读失败"
    case conflict = "其他调色已接管"
    case restoreFailed = "未能恢复原曲线"
}

struct ColorPanelState: Identifiable, Equatable, Sendable {
    let screen: ColorScreen
    let estimated: Bool
    var kelvin: Int?
    var issue: GammaIssue?
    var id: String { screen.id }
}
