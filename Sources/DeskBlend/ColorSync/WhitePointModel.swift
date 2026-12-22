// Adapted from SaintD1smas/TrueTone (d28cb18), MIT.
// Copyright (c) 2026 Dmitry (SaintD1smas). See Resources/TrueTone-LICENSE.txt.
import Foundation

/// Preserve the upstream adaptation and panel math. Apply the deadband to
/// *changes in target* so a transition can finish at the exact requested white.
/// A lost sensor returns to calibration instead of selecting a dark-room tint.
struct WhitePointModel: Sendable {
    let panel: PanelProfile
    private(set) var displayCCT: Double
    private(set) var targetCCT: Double
    private var lastStrength: Int?
    private var lastTrim: Int?

    init(panel: PanelProfile) {
        self.panel = panel
        displayCCT = panel.nativeCCT
        targetCCT = panel.nativeCCT
    }

    private func reciprocal(_ value: Double) -> Double { 1_000_000 / value }

    mutating func target(_ light: AmbientLight?, strength: Int, trim: Int) {
        defer { lastStrength = strength; lastTrim = trim }
        guard let light, light.usable, strength > 0 else {
            targetCCT = panel.nativeCCT
            return
        }
        let ambient = min(max(light.cct, 3500), 10_000)
        let fraction = min(Double(strength) / 100, 1) * (0.10 + 0.90 * smoothstep(light.lux, 5, 800)) * 0.45
        let native = reciprocal(panel.nativeCCT)
        let mired = native + fraction * (reciprocal(ambient) - native)
        let automatic = min(max(reciprocal(mired), 4300), 6900)
        let next = min(max(automatic + Double(trim), 3500), 7500)
        if lastStrength == strength, lastTrim == trim, abs(reciprocal(next) - reciprocal(targetCCT)) < 1.5 {
            return
        }
        targetCCT = next
    }

    mutating func advance(dt: TimeInterval) {
        guard displayCCT != targetCCT, dt.isFinite, dt > 0 else { return }
        let current = reciprocal(displayCCT)
        let distance = reciprocal(targetCCT) - current
        if abs(distance) < 0.02 { displayCCT = targetCCT; return }
        // A delayed tick (wake, display negotiation) is not time spent fading.
        let alpha = 1 - exp(-min(dt, 0.5) / 6)
        displayCCT = reciprocal(current + alpha * distance)
    }

    func rgbGains() -> (r: Double, g: Double, b: Double) {
        Self.gains(fromCCT: displayCCT, nativeCCT: panel.nativeCCT, panel: panel)
    }

    private func smoothstep(_ x: Double, _ a: Double, _ b: Double) -> Double {
        guard b > a else { return x >= b ? 1 : 0 }
        let t = min(max((x - a) / (b - a), 0), 1)
        return t * t * (3 - 2 * t)
    }

    // MARK: colour math  (CCT → xy → linear panel RGB → normalised gains)

    static func gains(fromCCT cct: Double, nativeCCT: Double,
                      panel: PanelProfile = .sRGB) -> (r: Double, g: Double, b: Double) {
        let want = panelWhite(cct: cct, panel: panel)
        let have = panelWhite(cct: nativeCCT, panel: panel)
        // ratio that maps the native white onto the wanted white
        var r = want.0 / have.0
        var g = want.1 / have.1
        var b = want.2 / have.2
        let m = max(r, max(g, b))
        r /= m; g /= m; b /= m
        return (clamp01(r), clamp01(g), clamp01(b))
    }

    /// Linear RGB (in the panel's own primaries) of a black-body white at `cct`, Y = 1.
    private static func panelWhite(cct: Double, panel: PanelProfile) -> (Double, Double, Double) {
        let (x, y) = chromaticity(cct: cct)
        let xyz = [x / y, 1.0, (1 - x - y) / y]
        let m = panel.xyzToRGB
        let rgb = (0..<3).map { i in (0..<3).map { j in m[i][j] * xyz[j] }.reduce(0, +) }
        return (max(rgb[0], 0), max(rgb[1], 0), max(rgb[2], 0))
    }

    /// Kim et al. CCT → CIE 1931 xy (valid ~1667–25000 K).
    private static func chromaticity(cct: Double) -> (Double, Double) {
        let T = min(max(cct, 1667), 25_000)
        let t = 1000.0 / T, t2 = t * t, t3 = t2 * t
        let x: Double
        if T <= 4000 {
            x = -0.2661239 * t3 - 0.2343589 * t2 + 0.8776956 * t + 0.179910
        } else {
            x = -3.0258469 * t3 + 2.1070379 * t2 + 0.2226347 * t + 0.240390
        }
        let x2 = x * x, x3 = x2 * x
        let y: Double
        if T <= 2222 {
            y = -1.1063814 * x3 - 1.34811020 * x2 + 2.18555832 * x - 0.20219683
        } else if T <= 4000 {
            y = -0.9549476 * x3 - 1.37418593 * x2 + 2.09137015 * x - 0.16748867
        } else {
            y =  3.0817580 * x3 - 5.87338670 * x2 + 3.75112997 * x - 0.37001483
        }
        return (x, y)
    }

    private static func clamp01(_ v: Double) -> Double { min(max(v, 0), 1) }
}
