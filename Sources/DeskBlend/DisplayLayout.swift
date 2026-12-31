import AppKit
import CoreGraphics
import CryptoKit
import Foundation

/// AppKit already has these values while reporting an EDR ramp. The Quartz
/// generation also covers mode, rotation and mirroring changes with equal frames.
struct DisplayParameters {
    struct Panel: Equatable {
        let id: CGDirectDisplayID
        let frame: CGRect
        var scale: CGFloat
    }

    var panels: [Panel]
    var headroom: [CGFloat]
    var generation: UInt64

    @MainActor static func current(generation: UInt64) -> Self? {
        let screens = NSScreen.screens
        guard (1...16).contains(screens.count) else { return nil }
        var parameters = Self(panels: [], headroom: [], generation: generation)
        for screen in screens {
            let frame = screen.frame, scale = screen.backingScaleFactor
            let value = screen.maximumExtendedDynamicRangeColorComponentValue
            guard let id = screen.cgDirectDisplayID, id != kCGNullDirectDisplay, !frame.isEmpty,
                  scale.isFinite, scale > 0, value.isFinite, value >= 1 else { return nil }
            parameters.panels.append(.init(id: id, frame: frame, scale: scale))
            parameters.headroom.append(value)
        }
        return parameters
    }
}

/// Local display modes can change without changing the desktop's point bounds.
/// Keep pixel sizes and mirrored outputs out of the shared layout and its wire format.
struct DisplaySnapshot {
    struct Mode: Equatable {
        let pixels: CGSize
        let mirrors: CGDirectDisplayID
    }

    var screens: [Monitor]
    var modes: [CGDirectDisplayID: Mode]?

    var isUsable: Bool { modes?.isEmpty == false && Monitor.validGroup(screens) }

    func matches(_ previous: Self) -> Bool {
        modes?.isEmpty == false && modes == previous.modes && Monitor.sameLayout(screens, as: previous.screens)
    }

    @MainActor static func current() -> Self {
        Self(screens: Monitor.current(), modes: onlineModes())
    }

    private static func onlineModes() -> [CGDirectDisplayID: Mode]? {
        // Include non-drawable mirror destinations that NSScreen omits.
        var ids = [CGDirectDisplayID](repeating: kCGNullDirectDisplay, count: 17)
        var count: UInt32 = 0
        guard CGGetOnlineDisplayList(UInt32(ids.count), &ids, &count) == .success,
              (1...16).contains(count) else { return nil }
        var modes: [CGDirectDisplayID: Mode] = [:]
        for id in ids.prefix(Int(count)) {
            guard id != kCGNullDirectDisplay, modes[id] == nil, let mode = CGDisplayCopyDisplayMode(id),
                  mode.pixelWidth > 0, mode.pixelHeight > 0 else { return nil }
            modes[id] = Mode(pixels: CGSize(width: mode.pixelWidth, height: mode.pixelHeight),
                             mirrors: CGDisplayMirrorsDisplay(id))
        }
        return modes
    }
}

/// All routing coordinates are Quartz global *points*, origin at the upper
/// left of the Mac's main display. No Retina pixel conversion is involved.
struct Monitor: Codable, Equatable, Identifiable, Sendable {
    let id: String
    let name: String
    let rect: CGRect
    let rotation: Int

    init(_ id: String, _ x: CGFloat, _ y: CGFloat, _ width: CGFloat, _ height: CGFloat,
         rotation: Int = 0, name: String = "") {
        self.id = id
        self.name = name
        rect = .init(x: x, y: y, width: width, height: height)
        self.rotation = rotation
    }

    @MainActor static func current() -> [Self] {
        var displays: [Self] = []
        for screen in NSScreen.screens {
            guard let display = screen.cgDirectDisplayID, display != kCGNullDirectDisplay else { return [] }
            guard CGDisplayMirrorsDisplay(display) == kCGNullDirectDisplay else { continue }
            let rect = CGDisplayBounds(display)
            guard let rotation = Int(exactly: CGDisplayRotation(display).rounded()) else { return [] }
            var id = "display-\(display)"
            if let uuid = CGDisplayCreateUUIDFromDisplayID(display)?.takeRetainedValue() {
                id = CFUUIDCreateString(nil, uuid) as String
            }
            if displays.contains(where: { $0.id == id }) { id += "-\(display)" }
            displays.append(.init(id, rect.minX, rect.minY, rect.width, rect.height,
                                  rotation: rotation % 360,
                                  name: String(screen.localizedName.prefix(40))))
        }
        return displays.sorted { a, b in
            if a.rect.origin == .zero { return b.rect.origin != .zero }
            if b.rect.origin == .zero { return false }
            return a.id < b.id
        }
    }

    /// Match the fields used to route input, independent of labels and enumeration order.
    static func sameLayout(_ screens: [Self], as previous: [Self]) -> Bool {
        guard screens.count == previous.count, validGroup(screens) else { return false }
        return screens.allSatisfy { screen in
            previous.contains { $0.id == screen.id && $0.rect == screen.rect && $0.rotation == screen.rotation }
        }
    }

    static func validGroup(_ screens: [Self]) -> Bool {
        guard (1...16).contains(screens.count), Set(screens.map(\.id)).count == screens.count else { return false }
        for (index, screen) in screens.enumerated() {
            let r = screen.rect
            guard (1...80).contains(screen.id.utf8.count), screen.name.utf8.count <= 512,
                  screen.id.utf8.allSatisfy({ (45...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) }),
                  [0, 90, 180, 270].contains(screen.rotation),
                  abs(r.origin.x) <= 100_000, abs(r.origin.y) <= 100_000,
                  (32...32_768).contains(r.size.width), (32...32_768).contains(r.size.height),
                  [r.minX, r.minY, r.width, r.height].allSatisfy({ $0.isFinite && $0.rounded() == $0 }),
                  screens.prefix(index).allSatisfy({ r.intersection($0.rect).isEmpty }) else { return false }
        }
        return true
    }
}

extension Array where Element == Monitor {
    var bounds: CGRect { reduce(CGRect.null) { $0.union($1.rect) } }
    func contains(_ p: CGPoint) -> Bool { contains { $0.rect.hasPoint(p) } }
    var mainCenter: CGPoint {
        let r = first(where: { $0.rect.origin == .zero })?.rect ?? first?.rect ?? .zero
        return CGPoint(x: r.midX, y: r.midY)
    }
    func constrained(_ point: CGPoint, from origin: CGPoint? = nil) -> CGPoint {
        if contains(point) { return point }
        if let origin, let current = first(where: { $0.rect.hasPoint(origin) }) {
            return current.rect.clamped(point)
        }
        return map { $0.rect.clamped(point) }.min { $0.distanceSquared(to: point) < $1.distanceSquared(to: point) } ?? .zero
    }
}

extension CGPoint {
    var bounded: Bool { x.isFinite && y.isFinite && abs(x) <= 400_000 && abs(y) <= 400_000 }
    func distanceSquared(to p: Self) -> CGFloat { (x - p.x) * (x - p.x) + (y - p.y) * (y - p.y) }
    static func + (a: Self, b: Self) -> Self { .init(x: a.x + b.x, y: a.y + b.y) }
    static func - (a: Self, b: Self) -> Self { .init(x: a.x - b.x, y: a.y - b.y) }
}
extension CGRect {
    func hasPoint(_ p: CGPoint) -> Bool { p.x >= minX && p.x < maxX && p.y >= minY && p.y < maxY }
    func clamped(_ p: CGPoint) -> CGPoint {
        .init(x: min(maxX - 1, max(minX, p.x)), y: min(maxY - 1, max(minY, p.y)))
    }
    func moved(by p: CGPoint) -> CGRect { offsetBy(dx: p.x, dy: p.y) }
}

enum Side: String, Codable, Sendable, CaseIterable {
    case left = "左侧", right = "右侧", top = "上方", bottom = "下方"
    var opposite: Self {
        switch self {
        case .left: .right
        case .right: .left
        case .top: .bottom
        case .bottom: .top
        }
    }
    var horizontalMove: Bool { self == .left || self == .right }
    var sign: CGFloat { self == .right || self == .bottom ? 1 : -1 }
    var icon: String {
        switch self {
        case .left: "arrow.left"
        case .right: "arrow.right"
        case .top: "arrow.up"
        case .bottom: "arrow.down"
        }
    }
    func axis(_ p: CGPoint) -> CGFloat { horizontalMove ? p.x : p.y }
    func along(_ p: CGPoint) -> CGFloat { horizontalMove ? p.y : p.x }
    func point(axis: CGFloat, along: CGFloat) -> CGPoint {
        horizontalMove ? .init(x: axis, y: along) : .init(x: along, y: axis)
    }
    func boundary(_ r: CGRect) -> CGFloat {
        switch self {
        case .left: r.minX
        case .right: r.maxX
        case .top: r.minY
        case .bottom: r.maxY
        }
    }
    func low(_ r: CGRect) -> CGFloat { horizontalMove ? r.minY : r.minX }
    func high(_ r: CGRect) -> CGFloat { horizontalMove ? r.maxY : r.maxX }
}

struct SharedEdge: Hashable, Codable, Sendable {
    let local: String
    let side: Side
    let remote: String
    func mirrored() -> Self { .init(local: remote, side: side.opposite, remote: local) }
}

struct Segment: Equatable, Identifiable {
    let edge: SharedEdge
    let boundary: CGFloat
    let low: CGFloat
    let high: CGFloat
    var id: SharedEdge { edge }
    var start: CGPoint { edge.side.point(axis: boundary, along: low) }
    var end: CGPoint { edge.side.point(axis: boundary, along: high) }
}

struct Arrangement: Codable, Equatable, Sendable {
    var offset: CGPoint
    var disabled: Set<SharedEdge> = []
    func mirrored() -> Self { .init(offset: .zero - offset, disabled: Set(disabled.map { $0.mirrored() })) }
}

struct DisplayLayout: Equatable, Codable, Sendable {
    let local: [Monitor]
    let remote: [Monitor]
    var settings: Arrangement

    var valid: Bool {
        let offset = settings.offset
        guard offset.bounded, offset.x.rounded() == offset.x, offset.y.rounded() == offset.y,
              Monitor.validGroup(local), Monitor.validGroup(remote), !overlap(at: offset) else { return false }
        let paths = segments
        return !paths.isEmpty && settings.disabled.isSubset(of: Set(paths.map(\.edge)))
    }
    var union: CGRect { local.bounds.union(remote.bounds.moved(by: settings.offset)) }
    var segments: [Segment] {
        var segments: [Segment] = []
        for a in local {
            for b in remote {
                let target = b.rect.moved(by: settings.offset)
                for side in Side.allCases where side.boundary(a.rect) == side.opposite.boundary(target) {
                    let low = max(side.low(a.rect), side.low(target))
                    let high = min(side.high(a.rect), side.high(target))
                    guard high > low else { continue }
                    let edge = SharedEdge(local: a.id, side: side, remote: b.id)
                    segments.append(.init(edge: edge, boundary: side.boundary(a.rect), low: low, high: high))
                }
            }
        }
        return segments
    }

    func mirrored() -> Self { .init(local: remote, remote: local, settings: settings.mirrored()) }
    private func overlap(at offset: CGPoint) -> Bool {
        remote.contains { other in
            let target = other.rect.moved(by: offset)
            return local.contains { !$0.rect.intersection(target).isEmpty }
        }
    }

    static func arrange(local: [Monitor], remote: [Monitor], side: Side) -> Self {
        guard !local.isEmpty, !remote.isEmpty else { return .init(local: local, remote: remote, settings: .init(offset: .zero)) }
        let a = local.bounds, b = remote.bounds
        let value = side.boundary(a) - side.opposite.boundary(b)
        let start = side.point(axis: value, along: 0)
        var layout = Self(local: local, remote: remote, settings: .init(offset: start))
        layout.move(near: start, limit: side)
        return layout
    }

    /// Snap to the closest legal shared edge. For non-rectangular multi-display
    /// groups the best free offset can be at a third display's outer corner.
    mutating func move(near proposal: CGPoint, limit: Side? = nil) {
        guard proposal.bounded else { return }
        var best = CGFloat.infinity
        var destination = settings.offset
        for side in Side.allCases where limit == nil || side == limit {
            let wanted = side.along(proposal).rounded()
            var stops: Set<CGFloat> = []
            for a in local {
                for b in remote {
                    stops.insert(side.high(a.rect) - side.low(b.rect))
                    stops.insert(side.low(a.rect) - side.high(b.rect))
                    stops.insert(side.low(a.rect) - side.low(b.rect))
                    stops.insert(side.high(a.rect) - side.high(b.rect))
                }
            }
            let sortedStops = stops.sorted()
            let aligned = sortedStops.min { abs($0 - wanted) < abs($1 - wanted) } ?? wanted
            let magnet = abs(aligned - wanted) <= 8 ? aligned : wanted
            for a in local {
                for b in remote {
                    let axis = side.boundary(a.rect) - side.opposite.boundary(b.rect)
                    let alignment = min(32, (side.high(a.rect) - side.low(a.rect)) / 2,
                                        (side.high(b.rect) - side.low(b.rect)) / 2)
                    let minAlong = side.low(a.rect) - side.high(b.rect) + alignment
                    let maxAlong = side.high(a.rect) - side.low(b.rect) - alignment
                    let clamp = min(maxAlong, max(minAlong, magnet))
                    for value in [clamp] + sortedStops where value >= minAlong && value <= maxAlong {
                        let p = side.point(axis: axis, along: value)
                        let cost = p.distanceSquared(to: proposal)
                        guard cost < best, !overlap(at: p) else { continue }
                        best = cost
                        destination = p
                    }
                }
            }
        }
        settings.offset = destination
        settings.disabled.formIntersection(segments.map(\.edge))
    }

    var enabledSegments: [Segment] {
        guard !settings.disabled.isEmpty else { return segments }
        return segments.filter { !settings.disabled.contains($0.edge) }
    }

    func crossing(point: CGPoint, movement: CGPoint, through paths: [Segment]? = nil) -> Crossing? {
        guard let monitor = local.first(where: { $0.rect.hasPoint(point) }) else { return nil }
        for segment in paths ?? enabledSegments where segment.edge.local == monitor.id {
            let side = segment.edge.side
            let outward = side.sign * side.axis(movement)
            let along = side.along(point)
            let remaining = side.sign * (segment.boundary - side.axis(point))
            guard outward > 0, remaining <= 1.5, along >= segment.low, along < segment.high else { continue }
            // An adjacent local monitor always wins even for a malformed overlap.
            let beyond = side.point(axis: segment.boundary + side.sign * 0.5, along: along)
            guard !local.contains(beyond) else { continue }
            let entry = side.point(axis: segment.boundary + side.sign * 4, along: along) - settings.offset
            guard remote.contains(entry) else { continue }
            return .init(edge: segment.edge, target: entry, force: outward)
        }
        return nil
    }
}

struct LayoutUpdate: Codable, Equatable, Sendable {
    let key: String
    let settings: Arrangement
    let generation: UInt64
    let author: String
    func newer(than other: Self) -> Bool {
        generation > other.generation || (generation == other.generation && author > other.author)
    }
}

/// One canonical frame per pair and physical display constellation. Mirroring
/// maps either editor back to it without mutating macOS display settings.
struct LayoutArchive {
    let defaults: UserDefaults
    let localPin: String
    let peerPin: String
    private var first: Bool { localPin < peerPin }

    private func key(_ local: [Monitor], _ remote: [Monitor]) -> String {
        let a = first ? local : remote, b = first ? remote : local
        func group(_ screens: [Monitor]) -> String {
            screens.sorted { $0.id < $1.id }.map {
                "\($0.id):\($0.rect.origin.x),\($0.rect.origin.y),\($0.rect.width),\($0.rect.height),\($0.rotation)"
            }.joined(separator: "|")
        }
        let raw = "\(min(localPin, peerPin))/\(max(localPin, peerPin))/\(group(a))/\(group(b))"
        return "layout.v1." + SHA256.hash(data: Data(raw.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    func saved(local: [Monitor], remote: [Monitor]) -> LayoutUpdate? {
        guard let bytes = defaults.data(forKey: key(local, remote)),
              let update = try? JSONDecoder().decode(LayoutUpdate.self, from: bytes),
              resolve(update, local: local, remote: remote) != nil else { return nil }
        return update
    }
    func load(local: [Monitor], remote: [Monitor]) -> DisplayLayout {
        if let update = saved(local: local, remote: remote),
           let layout = resolve(update, local: local, remote: remote) { return layout }
        if first { return .arrange(local: local, remote: remote, side: .right) }
        return DisplayLayout.arrange(local: remote, remote: local, side: .right).mirrored()
    }
    func resolve(_ update: LayoutUpdate, local: [Monitor], remote: [Monitor]) -> DisplayLayout? {
        guard update.key == key(local, remote), [localPin, peerPin].contains(update.author),
              update.generation < 1_000_000_000 else { return nil }
        let layout = DisplayLayout(local: local, remote: remote,
                                   settings: first ? update.settings : update.settings.mirrored())
        return layout.valid ? layout : nil
    }
    func store(_ update: LayoutUpdate, local: [Monitor], remote: [Monitor]) -> DisplayLayout? {
        guard let layout = resolve(update, local: local, remote: remote),
              let bytes = try? JSONEncoder().encode(update) else { return nil }
        if let current = saved(local: local, remote: remote), !update.newer(than: current) { return nil }
        defaults.set(bytes, forKey: update.key)
        return layout
    }
    func save(_ layout: DisplayLayout) -> LayoutUpdate? {
        guard layout.valid else { return nil }
        let revision = saved(local: layout.local, remote: layout.remote)?.generation ?? 0
        let update = LayoutUpdate(key: key(layout.local, layout.remote),
                                  settings: first ? layout.settings : layout.settings.mirrored(),
                                  generation: revision + 1, author: localPin)
        guard store(update, local: layout.local, remote: layout.remote) != nil else { return nil }
        return update
    }
}
