import CoreGraphics
import Foundation
import LoginKit

/// A single physical approach can request wake and then consume one fresh lock offer.
/// Neither a reconnect nor an offer appearing under a stationary pointer is an approach.
struct LockEdge {
    struct Context: Equatable {
        var pin: String
        var layout: DisplayLayout
        var application: pid_t
        var activity: UInt64
    }
    enum Action: Equatable { case wake, enter(Crossing) }

    private var context: Context?
    private var dwell = WakeDwell()
    private var candidateOffer: UUID?
    private var waiting: (entry: Crossing, until: TimeInterval)?
    var pending: Bool { waiting != nil }

    mutating func reset() { self = Self() }

    mutating func sample(_ point: CGPoint, context next: Context, offer: LoginOffer?,
                         wake: Bool, now: TimeInterval, progress: WakeCoordinator.Status = .connected) -> Action? {
        if context != next { reset(); context = next }
        guard next.layout.valid, offer?.surface != .loginWindow else { reset(); return nil }
        let wasAtEdge = dwell.edge != nil
        let fired = dwell.sample(point, in: next.layout, now: now)
        if let waiting {
            guard now < waiting.until, dwell.edge == waiting.entry.edge,
                  progress == .waiting || progress == .connected else { reset(); return nil }
            // A locked Mac may have advertised the offer before its display woke.
            guard progress == .connected, !wake, offer?.surface == .locked else { return nil }
            reset()
            return .enter(waiting.entry)
        }
        guard wake || offer != nil else { reset(); return nil }
        guard let edge = dwell.edge else { candidateOffer = offer?.id; return nil }
        guard candidateOffer == offer?.id else { reset(); return nil }
        // An awake, authorized peer can take input on the first outward
        // crossing. Only the wake request requires lingering at the seam.
        guard wake ? fired : !wasAtEdge, let entry = next.layout.crossing(point: point,
            movement: edge.side.point(axis: edge.side.sign, along: 0)) else { return nil }
        if wake {
            waiting = (entry, now + 30)
            return .wake
        }
        reset()
        return .enter(entry)
    }
}

/// The restricted protocol accepts main-screen fractions only. Retain the
/// resize/rotation-independent fraction even when entering via a second panel.
@MainActor
final class LockPointer {
    private let size: CGSize
    private let entryDisplay: CGRect
    private let resistance: CGFloat
    private var router: EdgeRouter
    private(set) var point: CGPoint
    private(set) var returnTarget: CGPoint?

    init?(entry: Crossing, layout: DisplayLayout, resistance: CGFloat) {
        guard layout.valid, layout.enabledSegments.contains(where: { $0.edge == entry.edge }),
              let display = layout.remote.first(where: { $0.id == entry.edge.remote }),
              display.rect.hasPoint(entry.target),
              let main = layout.remote.first(where: { $0.rect.origin == .zero }) else { return nil }
        size = main.rect.size
        entryDisplay = display.rect
        self.resistance = resistance
        // The lock screen only exposes one pointer. Route it back through
        // the same physical seam even when it entered via a secondary display.
        var reverse = layout.mirrored()
        reverse.settings.disabled = Set(reverse.segments.map(\.edge))
        reverse.settings.disabled.remove(entry.edge.mirrored())
        router = EdgeRouter(layout: reverse)
        let side = entry.edge.side
        let along = (side.along(entry.target) - side.low(display.rect)) /
                    (side.high(display.rect) - side.low(display.rect))
        let inset = 4 / (side.horizontalMove ? size.width : size.height)
        point = side.point(axis: side.sign > 0 ? inset : 1 - inset, along: along)
    }

    func move(_ delta: CGPoint, click: Bool, control: LoginControl, now: TimeInterval, post: Bool = true) {
        guard control.active, delta.bounded else { return }
        point.x = min(1, max(0, point.x + delta.x / (size.width - 1)))
        point.y = min(1, max(0, point.y + delta.y / (size.height - 1)))
        if !click, delta != .zero {
            let mapped = entryDisplay.clamped(.init(x: entryDisplay.minX + point.x * entryDisplay.width,
                                                     y: entryDisplay.minY + point.y * entryDisplay.height))
            if let crossing = router.push(at: mapped, by: delta, resistance: resistance, now: now) {
                // Cancellation synchronously releases the cursor, even on a
                // move that would otherwise be coalesced before transmission.
                returnTarget = crossing.target
                control.cancel()
                return
            }
        }
        guard post || click else { return }
        control.perform(.pointer(point.x, point.y, click: click), now: now)
    }
}
