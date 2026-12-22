import Foundation

struct Crossing: Equatable {
    let edge: SharedEdge
    let target: CGPoint
    let force: CGFloat
}

struct EdgeRouter {
    private var last: SharedEdge?
    private var previous: TimeInterval = 0
    private var accumulated: CGFloat = 0
    private var suspendedUntil: TimeInterval = 0
    mutating func pause(now: TimeInterval) {
        last = nil
        accumulated = 0
        suspendedUntil = now + 0.32
    }

    mutating func push(at point: CGPoint, by delta: CGPoint, layout: DisplayLayout,
                       resistance: CGFloat, now: TimeInterval) -> Crossing? {
        guard now >= suspendedUntil, let crossing = layout.crossing(point: point, movement: delta) else {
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
