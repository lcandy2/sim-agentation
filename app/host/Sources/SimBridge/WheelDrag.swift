import Foundation

/// Wheel and trackpad scrolls as one finger dragging the content, the way
/// both hosts scroll (see `HIDInput.scroll`). Points are screen points.
///
/// The finger goes down once the deltas add up to more than a tap's slop,
/// so a nudge of the wheel never taps; under the pointer, kept off the
/// edges where it would start a system gesture, and moved in from them far
/// enough that the first move fits. When the drag runs out of screen it
/// lets go and takes hold there again.
struct WheelDrag {
    enum Step {
        case down(CGPoint), move(CGPoint), up(CGPoint)
    }

    /// Kept off the edges: home, Notification Center, Control Center, back.
    static let margin = 0.1
    /// Further than this and a touch is no longer a tap.
    static let slop = 12.0

    private(set) var size = CGSize(width: 1, height: 1)
    private var point: CGPoint?
    private var start: CGPoint?
    private var pending = CGPoint.zero

    mutating func add(dx: Double, dy: Double, at start: CGPoint?, size: CGSize) -> [Step] {
        if let point { return drag(from: point, by: CGPoint(x: dx, y: dy)) }
        if pending == .zero {
            self.start = start
            self.size = size
        }
        pending.x += dx
        pending.y += dy
        return press()
    }

    /// The finger up, once the deltas stop.
    mutating func lift() -> [Step] {
        pending = .zero
        guard let point else { return [] }
        self.point = nil
        return [.up(point)]
    }

    /// Puts the finger down and drags it by what has added up, once that's
    /// more than a tap.
    private mutating func press() -> [Step] {
        guard hypot(pending.x, pending.y) > Self.slop else { return [] }
        let delta = pending
        pending = .zero
        let origin = grip(start, delta)
        let moved = clamp(CGPoint(x: origin.x - delta.x, y: origin.y - delta.y))
        point = moved
        return [.down(origin), .move(moved)]
    }

    /// Content follows the finger: scrolling down drags it up.
    private mutating func drag(from point: CGPoint, by delta: CGPoint) -> [Step] {
        let next = CGPoint(x: point.x - delta.x, y: point.y - delta.y)
        if clamp(next) == next {
            self.point = next
            return [.move(next)]
        }
        // Out of room: up, and down again where the scroll started, which
        // the pointer chose; the far side may be a toolbar.
        self.point = nil
        pending = delta
        return [.up(point)] + press()
    }

    /// Under the pointer (the middle without one), off the edges, and in
    /// far enough that `delta` fits.
    private func grip(_ start: CGPoint?, _ delta: CGPoint) -> CGPoint {
        let (lo, hi) = bounds
        let p = clamp(start ?? CGPoint(x: size.width / 2, y: size.height / 2))
        func fit(_ v: CGFloat, _ d: CGFloat, _ low: CGFloat, _ high: CGFloat) -> CGFloat {
            min(max(v, low + d), high + d)
        }
        return clamp(CGPoint(x: fit(p.x, delta.x, lo.x, hi.x), y: fit(p.y, delta.y, lo.y, hi.y)))
    }

    private var bounds: (CGPoint, CGPoint) {
        (CGPoint(x: size.width * Self.margin, y: size.height * Self.margin),
         CGPoint(x: size.width * (1 - Self.margin), y: size.height * (1 - Self.margin)))
    }

    private func clamp(_ p: CGPoint) -> CGPoint {
        let (lo, hi) = bounds
        return CGPoint(x: min(max(p.x, lo.x), hi.x), y: min(max(p.y, lo.y), hi.y))
    }
}
