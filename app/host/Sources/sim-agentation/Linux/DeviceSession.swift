#if os(Linux)
import Foundation
import SimBridge

// The macOS DeviceSession's protocol over an x86Sim phone: frames come from
// its frame ring and go out as JPEGs (`mjpeg`; the page falls back to it
// from the video formats, which ask for VideoToolbox), input goes to its
// SimulatorHID socket, and the accessibility tree comes from agent-sim.

enum StreamFormat: String, Sendable {
    case mjpeg, avcc, hevc, hevc422
}

struct StreamOptions: Sendable {
    var format: StreamFormat = .mjpeg
    var fps = 60
    var bitrate = 8_000_000
    /// Divisor of the native resolution: 1 is full size, 2 is half.
    var scale = 1
}

final class DeviceSession: @unchecked Sendable {
    private enum Tag: UInt8 { case still = 0x05, padding = 0x06 }

    private let udid: String
    private let socket: WebSocket
    private let format: StreamFormat
    private let ring: FrameRing?
    private let jpeg = JPEGEncoder(quality: 0.8)
    private let encodeQueue = DispatchQueue(label: "sim-agentation.encode")
    private let inputQueue = DispatchQueue(label: "sim-agentation.input")
    private let describeQueue = DispatchQueue(label: "sim-agentation.describe")
    private let input: HIDInput
    private let lock = NSLock()
    private var options: StreamOptions
    private var poll: DispatchSourceTimer?
    private var statsTimer: DispatchSourceTimer?
    private var lastSequence: UInt64 = 0
    private var lastSent: UInt64 = 0
    /// The next frame goes out even if the screen hasn't changed: a new
    /// viewer, a `snapshot`, a new scale.
    private var resend = true
    private var lastFrameBytes = 0
    private var lastRate = 0
    private var backedUpSince: UInt64?
    private var closed = false

    private struct Period {
        var start = DispatchTime.now().uptimeNanoseconds
        var frames = 0
        var bytes = 0
        var encodeNanos: UInt64 = 0
        var queued = 0
        var queuedSamples = 0
        var heldNanos: UInt64 = 0
    }
    private var period = Period()
    private var probing: Probe?
    private struct Probe {
        let bps: Int
        let until: UInt64
        let slack: Int
        var planned = 0
        var sent = 0
        var timer: DispatchSourceTimer
    }

    init(udid: String, socket: WebSocket, options: StreamOptions) {
        self.udid = udid
        self.socket = socket
        self.options = options
        self.format = options.format
        self.ring = X86Sim.phone(udid: udid).map { FrameRing(path: $0.ring) }
        self.input = HIDInput(udid: udid)
    }

    nonisolated(unsafe) private static var live: [ObjectIdentifier: DeviceSession] = [:]
    private static let liveLock = NSLock()

    func start() {
        Self.liveLock.withLock { Self.live[ObjectIdentifier(self)] = self }
        socket.start(
            onMessage: { [weak self] message in
                if case .text(let text) = message { self?.handle(text) }
            },
            onClose: { [weak self] in
                guard let self else { return }
                self.lock.withLock {
                    self.closed = true
                    self.poll?.cancel(); self.poll = nil
                    self.statsTimer?.cancel(); self.statsTimer = nil
                    self.probing?.timer.cancel(); self.probing = nil
                }
                Self.liveLock.withLock { Self.live[ObjectIdentifier(self)] = nil }
            }
        )
        guard ring != nil else {
            socket.send(json: ["type": "error", "error": "no x86Sim phone with udid \(udid)"])
            return socket.close()
        }
        if let reason = JPEGEncoder.unavailable {
            socket.send(json: ["type": "error", "error": reason])
            return socket.close()
        }
        guard format == .mjpeg else {
            // Only JPEG here; the page moves on to it.
            socket.send(json: ["type": "stream_error", "format": format.rawValue, "error": "only mjpeg streams on Linux"])
            return
        }
        let stats = DispatchSource.makeTimerSource(queue: encodeQueue)
        stats.schedule(deadline: .now() + 1, repeating: 1)
        stats.setEventHandler { [weak self] in self?.report() }
        stats.resume()
        // The ring has no wakeup to wait on: look at its sequence often
        // enough that a frame waits at most a quarter of the interval.
        let timer = DispatchSource.makeTimerSource(queue: encodeQueue)
        let interval = max(0.004, 0.25 / Double(max(1, options.fps)))
        timer.schedule(deadline: .now(), repeating: interval, leeway: .milliseconds(1))
        timer.setEventHandler { [weak self] in self?.tick() }
        timer.resume()
        lock.withLock { statsTimer = stats; poll = timer }
    }

    // MARK: - frames

    /// On `encodeQueue`: sends the newest frame when there is one the viewer
    /// hasn't had, the frame interval has passed and the viewer has caught
    /// up. The ring keeps only the newest frames, so a frame that waits is
    /// the newest one when it goes, and the last frame of an animation
    /// always goes out.
    private func tick() {
        guard let ring else { return }
        lock.lock()
        let now = DispatchTime.now().uptimeNanoseconds
        let sequence = ring.sequence()
        guard sequence != 0, sequence != lastSequence || resend else { lock.unlock(); return }
        let due = lastSent + 1_000_000_000 / UInt64(max(1, options.fps)) - 600_000
        let queued = socket.queuedBytes
        let backedUp = socket.isBackedUp || queued > max(64_000, options.bitrate / 8 * 15 / 100, lastFrameBytes * 2)
        period.queued += queued
        period.queuedSamples += 1
        if backedUp {
            if backedUpSince == nil { backedUpSince = now }
        } else if let since = backedUpSince {
            period.heldNanos += now - since
            backedUpSince = nil
        }
        if now < due || backedUp { lock.unlock(); return }
        let scale = options.scale
        lock.unlock()

        guard let frame = ring.latest() else { return }
        let (pixels, width, height, stride) = FrameScaler.scale(frame, by: scale)
        guard let bytes = jpeg.encode(pixels, width: width, height: height, stride: stride) else { return }
        socket.send(binary: bytes)
        lock.withLock {
            lastSequence = frame.sequence
            lastSent = now
            resend = false
            period.frames += 1
            period.bytes += bytes.count
            period.encodeNanos += DispatchTime.now().uptimeNanoseconds - now
            lastFrameBytes = bytes.count
        }
    }

    private func report() {
        lock.lock()
        let now = DispatchTime.now().uptimeNanoseconds
        if let since = backedUpSince {
            period.heldNanos += now - since
            backedUpSince = now
        }
        let p = period
        period = Period()
        let elapsed = Double(max(1, now - p.start))
        lastRate = Int(Double(p.bytes * 8) / (elapsed / 1e9))
        lock.unlock()
        socket.send(json: [
            "type": "stats",
            "frames": p.frames,
            "bytes": p.bytes,
            "queued": p.queuedSamples > 0 ? p.queued / p.queuedSamples : 0,
            "held": min(1, Double(p.heldNanos) / elapsed),
            "encodeMs": p.frames > 0 ? Double(p.encodeNanos) / Double(p.frames) / 1e6 : 0,
            "seconds": elapsed / 1e9,
            "t": Double(DispatchTime.now().uptimeNanoseconds) / 1e6,
        ])
    }

    private static func tagged(_ tag: Tag, _ payload: Data) -> Data {
        var out = Data(capacity: payload.count + 1)
        out.append(tag.rawValue)
        out.append(payload)
        return out
    }

    // MARK: - messages

    private func handle(_ text: String) {
        guard let data = text.data(using: .utf8),
              let msg = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let type = msg["type"] as? String
        else { return }
        switch type {
        case "snapshot", "force_idr":
            lock.withLock { resend = true }
        case "still":
            sendStill()
        case "set_fps", "set_bitrate", "set_scale":
            reconfigure(type, msg)
        case "probe":
            guard let bps = (msg["bps"] as? NSNumber)?.intValue, bps > 0 else { return }
            let slackMs = min(300, max(40, (msg["slackMs"] as? NSNumber)?.intValue ?? 60))
            probe(bps: min(bps, 100_000_000), ms: min(1000, max(100, (msg["ms"] as? NSNumber)?.intValue ?? 400)), slackMs: slackMs)
        case "orientation":
            guard let name = msg["orientation"] as? String else { return }
            let names = ["portrait": "portrait", "portrait-upside-down": "portraitUpsideDown",
                         "landscape-left": "landscapeLeft", "landscape-right": "landscapeRight"]
            guard let simhid = names[name] else { return }
            inputQueue.async { [weak self] in
                guard let self else { return }
                let ok = self.input.command("orientation \(simhid)")
                self.socket.send(json: ["type": "orientation_result", "ok": ok, "orientation": name])
            }
        case "describe_ui":
            describe(msg)
        case "view", "pose", "hinge":
            break // foldables only
        default:
            nonisolated(unsafe) let message = msg // decoded JSON, only read on inputQueue
            inputQueue.async { [weak self] in self?.perform(type, message) }
        }
    }

    /// The screen at full resolution, as a 0x05-tagged JPEG.
    private func sendStill() {
        encodeQueue.async { [weak self] in
            guard let self, let frame = self.ring?.latest(),
                  let bytes = JPEGEncoder(quality: 0.92).encode(frame.pixels, width: frame.width, height: frame.height, stride: frame.stride)
            else { return }
            self.socket.send(binary: Self.tagged(.still, bytes))
        }
    }

    /// As on macOS: pads the stream to `bps` for `ms` while the viewer keeps
    /// up, and says whether at least 85% of the padding went out.
    private func probe(bps: Int, ms: Int, slackMs: Int) {
        let tick = 0.02
        lock.lock()
        guard probing == nil, !closed else { lock.unlock(); return }
        let chunk = max(1, Int(Double(max(0, bps - lastRate)) / 8 * tick))
        let timer = DispatchSource.makeTimerSource(queue: encodeQueue)
        probing = Probe(
            bps: bps,
            until: DispatchTime.now().uptimeNanoseconds + UInt64(ms) * 1_000_000,
            slack: max(16_000, bps / 8 * slackMs / 1000),
            timer: timer
        )
        lock.unlock()
        timer.schedule(deadline: .now(), repeating: tick)
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            self.lock.lock()
            guard var probe = self.probing else { self.lock.unlock(); return }
            if DispatchTime.now().uptimeNanoseconds >= probe.until {
                probe.timer.cancel()
                self.probing = nil
                self.lock.unlock()
                self.socket.send(json: [
                    "type": "probe_result", "ok": probe.sent >= probe.planned * 85 / 100, "bps": probe.bps,
                    "planned": probe.planned, "sent": probe.sent, "t": Double(DispatchTime.now().uptimeNanoseconds) / 1e6,
                ])
                return
            }
            probe.planned += chunk
            let room = self.socket.queuedBytes < probe.slack
            if room { probe.sent += chunk }
            self.probing = probe
            self.lock.unlock()
            if room {
                var bytes = Data(count: chunk + 1)
                bytes[0] = Tag.padding.rawValue
                self.socket.send(binary: bytes)
            }
        }
        timer.resume()
    }

    private func reconfigure(_ type: String, _ msg: [String: Any]) {
        let value = { (key: String) in (msg[key] as? NSNumber).map { Int($0.doubleValue) } }
        lock.withLock {
            switch type {
            case "set_fps": if let fps = value("fps"), fps > 0 { options.fps = min(fps, 120) }
            case "set_bitrate": if let bps = value("bps"), bps > 0 { options.bitrate = bps }
            default: if let scale = value("scale"), scale > 0 { options.scale = min(scale, 4) }
            }
            resend = true
        }
    }

    /// agent-sim reads the tree in a fraction of a second; off the socket's queue.
    private func describe(_ msg: [String: Any]) {
        let point = (msg["x"] as? Double).flatMap { x in (msg["y"] as? Double).map { CGPoint(x: x, y: $0) } }
        describeQueue.async { [udid, socket] in
            let tree: [String: Any]? = if let point {
                Accessibility.describe(udid: udid, at: point)
            } else {
                Accessibility.describe(udid: udid)
            }
            if let tree {
                socket.send(json: ["type": "describe_ui_result", "ok": true, "tree": tree])
            } else {
                socket.send(json: ["type": "describe_ui_result", "ok": false, "error": "no accessibility data"])
            }
        }
    }

    /// Runs on `inputQueue`: gestures block for their duration.
    private func perform(_ type: String, _ msg: [String: Any]) {
        func num(_ key: String) -> Double? { (msg[key] as? NSNumber)?.doubleValue }
        func point(_ x: String, _ y: String) -> CGPoint? {
            guard let px = num(x), let py = num(y) else { return nil }
            return CGPoint(x: px, y: py)
        }
        let size = CGSize(width: num("width") ?? 1, height: num("height") ?? 1)
        let edge = (msg["edge"] as? String).flatMap(ScreenEdge.init(rawValue:))

        switch type {
        case "tap":
            if let p = point("x", "y") { input.tap(at: p, size: size, hold: num("duration") ?? 0.05) }
        case "swipe":
            if let a = point("startX", "startY"), let b = point("endX", "endY") {
                input.swipe(from: a, to: b, size: size, duration: num("duration") ?? 0.25)
            }
        case "touch1-down", "touch1-move", "touch1-up":
            let phase = TouchPhase(rawValue: String(type.dropFirst("touch1-".count)))!
            if let p = point("x", "y") { input.touch(phase, at: p, size: size, edge: edge) }
        case "touch2-down", "touch2-move", "touch2-up":
            let phase = TouchPhase(rawValue: String(type.dropFirst("touch2-".count)))!
            if let a = point("x1", "y1"), let b = point("x2", "y2") { input.touch2(phase, first: a, second: b, size: size) }
        case "scroll":
            input.scroll(dx: num("deltaX") ?? 0, dy: num("deltaY") ?? 0)
        case "button":
            guard let name = msg["button"] as? String, let button = HardwareButton(rawValue: name) else { return }
            input.press(button, hold: num("duration") ?? 0)
        case "key":
            let mods = (msg["modifiers"] as? [String] ?? []).compactMap { Keyboard.modifiers[$0] }
            if let code = msg["code"] as? String, let usage = Keyboard.usage(forCode: code) {
                input.key(usage: usage, modifiers: mods, hold: num("duration") ?? 0)
            }
        case "type":
            for character in (msg["text"] as? String ?? "") {
                guard let stroke = Keyboard.keystroke(for: character) else { break }
                input.key(usage: stroke.usage, modifiers: stroke.shift ? [Keyboard.modifiers["shift"]!] : [])
            }
        case "paste":
            paste(msg["text"] as? String ?? "", press: msg["press"] as? Bool ?? true)
        default:
            break
        }
    }

    /// Arbitrary text goes through the pasteboard, then ⌘V.
    private func paste(_ text: String, press: Bool) {
        do {
            try Simulators.shared.copyToPasteboard(udid, text: text)
            usleep(150_000)
            if press { input.key(usage: Keyboard.usage(forCode: "KeyV")!, modifiers: [Keyboard.modifiers["command"]!]) }
            socket.send(json: ["type": "paste_result", "ok": true])
        } catch {
            socket.send(json: ["type": "paste_result", "ok": false, "error": "\(error)"])
        }
    }
}
#endif
