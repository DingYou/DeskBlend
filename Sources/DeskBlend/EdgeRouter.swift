import Foundation

struct Crossing: Equatable {
    let edge: SharedEdge
    let target: CGPoint
    let force: CGFloat
}

struct EdgeRouter {
    let layout: DisplayLayout?
    private let paths: [Segment]
    private var last: SharedEdge?
    private var previous: TimeInterval = 0
    private var accumulated: CGFloat = 0
    private var suspendedUntil: TimeInterval = 0

    // A session replaces the layout and its eligible seams together.
    init(layout: DisplayLayout? = nil) {
        self.layout = layout
        paths = layout?.enabledSegments ?? []
    }

    mutating func pause(now: TimeInterval, duration: TimeInterval = 0.32) {
        last = nil
        accumulated = 0
        suspendedUntil = now + duration
    }

    mutating func push(at point: CGPoint, by delta: CGPoint, resistance: CGFloat, now: TimeInterval,
                       captured: TimeInterval? = nil) -> Crossing? {
        guard min(captured ?? now, now) >= suspendedUntil,
              let crossing = layout?.crossing(point: point, movement: delta, through: paths) else {
            accumulated = 0
            last = nil
            return nil
        }
        if last != crossing.edge || now - previous > 0.24 { accumulated = 0 }
        previous = now
        last = crossing.edge
        accumulated += crossing.force
        guard accumulated >= resistance else { return nil }
        pause(now: now)
        return crossing
    }
}
