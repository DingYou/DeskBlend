import Foundation

/// A single maximum gives a rough linear estimate. Measurements are taken
/// at the minimum, midpoint and maximum of the monitor's backlight control.
struct BrightnessCurve: Codable, Equatable, Sendable {
    var low: Int?
    var middle: Int?
    let high: Int

    var valid: Bool {
        guard (1...BrightnessMessage.maximumNits).contains(high) else { return false }
        if low == nil && middle == nil { return true }
        guard let low, let middle else { return false }
        return low >= 0 && low < middle && middle < high
    }
    var calibrated: Bool { low != nil && middle != nil }

    static func estimate(for screen: ColorScreen) -> Self? {
        let words = screen.name.uppercased().components(separatedBy: CharacterSet.alphanumerics.inverted)
        guard screen.hardware.vendor == 0x10ac, words.contains("P2422HE") else { return nil }
        return Self(high: 250)
    }

    func units(forNits target: Int, maximum: Int) -> Int {
        if target >= high { return maximum }
        if target <= (low ?? 0) { return 0 }
        let fraction: Double
        if let low, let middle {
            if target <= middle {
                fraction = 0.5 * Double(target - low) / Double(middle - low)
            } else {
                fraction = 0.5 + 0.5 * Double(target - middle) / Double(high - middle)
            }
        } else {
            fraction = Double(target) / Double(high)
        }
        return Int((fraction * Double(maximum)).rounded())
    }
}
