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
        guard fired, let entry = next.layout.crossing(point: point,
            movement: edge.side.point(axis: edge.side.sign, along: 0)) else { return nil }
        if wake {
            waiting = (entry, now + 30)
            return .wake
        }
        return .enter(entry)
    }
}

/// The restricted protocol accepts main-screen fractions only. Retain the
/// resize/rotation-independent fraction even when entering via a second panel.
@MainActor
final class LockPointer {
    private let size: CGSize
    private(set) var point: CGPoint
    private(set) var clicked = false

    init?(entry: Crossing, layout: DisplayLayout) {
        guard layout.valid, !layout.settings.disabled.contains(entry.edge),
              let display = layout.remote.first(where: { $0.id == entry.edge.remote }),
              display.rect.hasPoint(entry.target),
              let main = layout.remote.first(where: { $0.rect.origin == .zero }) else { return nil }
        size = main.rect.size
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
        guard post || click else { return }
        control.perform(.pointer(point.x, point.y, click: click), now: now)
        if click && control.active { clicked = true }
    }

    func key(_ action: LoginAction, control: LoginControl, now: TimeInterval) {
        guard clicked, control.active, case .key = action else { return }
        control.perform(action, now: now)
    }
}
