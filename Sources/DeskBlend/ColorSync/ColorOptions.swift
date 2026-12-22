import Foundation

enum ColorRole: String, Codable, CaseIterable, Sendable {
    case automatic, source, receiver
    var title: String {
        switch self {
        case .automatic: "自动"
        case .source: "提供环境光"
        case .receiver: "跟随对端"
        }
    }
}

struct ColorOptions: Equatable, Codable, Sendable {
    var enabled = false
    var role = ColorRole.automatic
    var strength = 100
    var offset = 0
    var offsets: [String: Int] = [:]

    mutating func clamp() {
        strength = min(100, max(0, strength))
        offset = min(1000, max(-1000, offset))
        offsets = offsets.mapValues { min(1000, max(-1000, $0)) }.filter { $0.value != 0 }
    }

    func trim(for id: String) -> Int { offset + (offsets[id] ?? 0) }
}

struct AmbientLight: Equatable, Codable, Sendable {
    let lux: Double
    let cct: Double

    var usable: Bool { (4...200_000).contains(lux) && (2500...20_000).contains(cct) }
}

enum AmbientSample: Equatable, Codable, Sendable {
    case reading(AmbientLight)
    case dark, lidClosed, unavailable

    var light: AmbientLight? {
        if case .reading(let value) = self, value.usable { return value }
        return nil
    }
}

/// The sensor can report plausible colours under a partially covered lid.
/// Stop accepting readings in darkness and require extra light to resume.
/// Use a three-sample median so a single excursion cannot shift a good target.
struct AmbientFilter {
    private var recent: [AmbientLight] = []
    private var dark = false
    private var previousLux = 0.0
    private var drops = 0

    mutating func accept(_ value: AmbientLight) -> AmbientSample {
        if value.lux >= 0 && value.lux < (dark ? 8 : 4) {
            self = AmbientFilter()
            dark = true
            return .dark
        }
        guard value.usable else { drops = 0; return .unavailable }
        // Compare with the last median, not a single flash. A real change
        // to a dim room must persist for three polls before we follow it.
        if value.lux < 40 && value.lux < previousLux * 0.12 {
            drops += 1
            recent.removeAll()
            if drops < 3 { return .dark }
        }
        drops = 0
        dark = false
        if recent.isEmpty { recent.append(value) }
        recent.append(value)
        if recent.count > 3 { recent.removeFirst() }
        let middle = (recent.count - 1) / 2
        previousLux = recent.map(\.lux).sorted()[middle]
        return .reading(.init(lux: previousLux, cct: recent.map(\.cct).sorted()[middle]))
    }
}
