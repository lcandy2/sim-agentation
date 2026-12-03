#if os(Linux)
import Foundation

// The macOS HIDInput's API over an x86Sim phone's SimulatorHID socket (see
// `HIDSocket`): positions go as fractions of the screen, so `size` is only
// there to make them.

public enum TouchPhase: String, Sendable { case down, move, up }

public enum ScreenEdge: String, Sendable { case left, top, right, bottom }

public enum HardwareButton: String, Sendable, CaseIterable {
    case home, lock, power, action
    case volumeUp = "volume-up", volumeDown = "volume-down"
    case appSwitcher = "app-switcher"
    case swipeToHome = "swipe-to-home"
}

/// Touches, buttons, scrolls and keys for one phone. Calls block for the
/// gesture's duration; run them off the main and network queues.
public final class HIDInput: @unchecked Sendable {
    private let udid: String
    private let lock = NSLock()
    private var socket: HIDSocket?
    // A wheel becomes a drag: one finger held while deltas come in, lifted
    // once they stop (see `scroll`).
    private var scrollPoint: (x: Double, y: Double)?
    private var scrollLift: DispatchWorkItem?
    private let scrollQueue = DispatchQueue(label: "sim-agentation.scroll")

    public init(udid: String) {
        self.udid = udid
    }

    private func send(_ lines: String...) -> Bool {
        let socket: HIDSocket? = lock.withLock {
            if self.socket == nil, let phone = X86Sim.phone(udid: udid) { self.socket = HIDSocket(path: phone.hidSocket) }
            return self.socket
        }
        guard let socket else { return false }
        do {
            try socket.send(lines: lines)
            return true
        } catch {
            FileHandle.standardError.write(Data("sim-agentation: input: \(error)\n".utf8))
            return false
        }
    }

    private static func fraction(_ point: CGPoint, _ size: CGSize) -> String {
        let x = size.width > 0 ? min(1, max(0, Double(point.x / size.width))) : 0
        let y = size.height > 0 ? min(1, max(0, Double(point.y / size.height))) : 0
        return String(format: "%.5f %.5f", x, y)
    }

    // MARK: - touches (points are in screen points, `size` is the screen size)

    @discardableResult
    public func touch(_ phase: TouchPhase, at point: CGPoint, size: CGSize, edge: ScreenEdge? = nil) -> Bool {
        send("touch \(phase.rawValue) \(Self.fraction(point, size))" + (edge.map { " \($0.rawValue)" } ?? ""))
    }

    @discardableResult
    public func tap(at point: CGPoint, size: CGSize, hold: Double = 0.05) -> Bool {
        let p = Self.fraction(point, size)
        guard send("touch down \(p)") else { return false }
        usleep(UInt32(max(0.02, hold) * 1_000_000))
        return send("touch up \(p)")
    }

    @discardableResult
    public func swipe(from start: CGPoint, to end: CGPoint, size: CGSize, duration: Double = 0.25) -> Bool {
        drag(from: start, to: end, size: size, steps: 10, duration: duration, edge: nil)
    }

    private func drag(from start: CGPoint, to end: CGPoint, size: CGSize, steps: Int, duration: Double, edge: ScreenEdge?) -> Bool {
        let stepUs = UInt32(max(8, duration * 1000 / Double(steps + 2)) * 1000)
        let suffix = edge.map { " \($0.rawValue)" } ?? ""
        guard send("touch down \(Self.fraction(start, size))\(suffix)") else { return false }
        for i in 1...steps {
            usleep(stepUs)
            let t = CGFloat(i) / CGFloat(steps)
            let p = CGPoint(x: start.x + (end.x - start.x) * t, y: start.y + (end.y - start.y) * t)
            _ = send("touch move \(Self.fraction(p, size))\(suffix)")
        }
        usleep(stepUs)
        return send("touch up \(Self.fraction(end, size))\(suffix)")
    }

    @discardableResult
    public func touch2(_ phase: TouchPhase, first: CGPoint, second: CGPoint, size: CGSize) -> Bool {
        send("touch2 \(phase.rawValue) \(Self.fraction(first, size)) \(Self.fraction(second, size))")
    }

    /// A wheel or two-finger scroll, in points. A phone has no wheel (an
    /// iPad's pointer has; see x86Sim's `pointer scroll`), so the deltas move
    /// a finger held at the middle of the screen, as dragging the content
    /// would, and lift it 120 ms after the last one.
    @discardableResult
    public func scroll(dx: Double, dy: Double) -> Bool {
        // The page nudges a new stream with a scroll of nothing; as a drag
        // that would be a tap in the middle of the screen.
        if dx == 0 && dy == 0 { return true }
        guard let phone = X86Sim.phone(udid: udid) else { return false }
        let size = CGSize(width: phone.pointWidth, height: phone.pointHeight)
        return scrollQueue.sync {
            scrollLift?.cancel()
            var ok = true
            if scrollPoint == nil {
                scrollPoint = (size.width / 2, size.height / 2)
                ok = send("touch down \(Self.fraction(CGPoint(x: size.width / 2, y: size.height / 2), size))")
            }
            var p = scrollPoint!
            // Content follows the finger: scrolling down drags it up.
            p.x = min(size.width - 1, max(1, p.x - dx))
            p.y = min(size.height - 1, max(1, p.y - dy))
            scrollPoint = p
            ok = send("touch move \(Self.fraction(CGPoint(x: p.x, y: p.y), size))") && ok
            let lift = DispatchWorkItem { [weak self] in
                guard let self, let p = self.scrollPoint else { return }
                self.scrollPoint = nil
                _ = self.send("touch up \(Self.fraction(CGPoint(x: p.x, y: p.y), size))")
            }
            scrollLift = lift
            scrollQueue.asyncAfter(deadline: .now() + 0.12, execute: lift)
            return ok
        }
    }

    // MARK: - buttons and keys

    @discardableResult
    public func press(_ button: HardwareButton, hold: Double = 0) -> Bool {
        let name: String
        switch button {
        case .appSwitcher: return send("appswitcher")
        case .swipeToHome:
            let size = CGSize(width: 1, height: 1)
            return drag(from: CGPoint(x: 0.5, y: 0.998), to: CGPoint(x: 0.5, y: 0.30), size: size, steps: 12, duration: 0.22, edge: .bottom)
        case .home: name = "home"
        case .lock, .power: name = "lock"
        case .action: name = "action"
        case .volumeUp: name = "volup"
        case .volumeDown: name = "voldown"
        }
        guard send("button \(name) down") else { return false }
        usleep(UInt32(max(0.05, hold) * 1_000_000))
        return send("button \(name) up")
    }

    /// One keystroke. `usage` is a HID keyboard usage (page 7).
    @discardableResult
    public func key(usage: UInt32, modifiers: [UInt32] = [], hold: Double = 0) -> Bool {
        for m in modifiers { guard send("key down \(m)") else { return false } }
        guard send("key down \(usage)") else { return false }
        usleep(UInt32((hold == 0 ? 0.03 : hold) * 1_000_000))
        var ok = send("key up \(usage)")
        for m in modifiers.reversed() { ok = send("key up \(m)") && ok }
        return ok
    }

    /// A command SimulatorHID takes as it is: `orientation …`, `shake`,
    /// `biometric match`.
    @discardableResult
    public func command(_ line: String) -> Bool { send(line) }
}
#endif
