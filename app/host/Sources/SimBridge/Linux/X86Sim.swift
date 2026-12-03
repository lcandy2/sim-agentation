#if os(Linux)
import Foundation
import Glibc

// x86Sim (https://github.com/x86sim/x86sim) runs Apple's arm64 iOS simulator
// runtime on x86-64 Linux, and agent-sim (https://github.com/Developing-Gamer/agent-sim)
// manages its phones. This file is what the Linux host knows about them:
//
// - A phone is a directory `<X86SIM_DATA>/var/device-a64-<name>` with
//   `sim.env` (its UDID, model, screen and frame ring), `name`, `model`
//   and `runtime`.
// - Its screen is a shared-memory ring of BGRA frames (`FrameRing`).
// - Touches, buttons and keys are text lines on its SimulatorHID socket,
//   `data/simhid.sock` (`HIDSocket`).
// - Booting, shutting down, the accessibility tree and the clipboard go
//   through the `agent-sim` command.

/// One x86Sim phone, as its directory describes it.
public struct X86SimPhone: Sendable {
    public let name: String
    public let directory: String
    public let udid: String
    /// "iPhone 17 Pro (at 2x)", from the phone's `model` file.
    public let model: String
    /// "iPhone18,1"
    public let modelIdentifier: String
    /// "27.2"
    public let runtimeVersion: String
    /// The screen in device pixels, and pixels per point.
    public let pixelWidth: Int
    public let pixelHeight: Int
    public let scale: Double
    /// The frame ring's path on this machine.
    public let ring: String

    public var hidSocket: String { (directory as NSString).appendingPathComponent("data/simhid.sock") }
    public var isPad: Bool { modelIdentifier.hasPrefix("iPad") }
    /// The screen in points.
    public var pointWidth: Double { Double(pixelWidth) / scale }
    public var pointHeight: Double { Double(pixelHeight) / scale }
}

public enum X86Sim {
    /// x86Sim's data directory: X86SIM_DATA, else $XDG_DATA_HOME/x86sim.
    public static var dataDirectory: String {
        let env = ProcessInfo.processInfo.environment
        if let data = env["X86SIM_DATA"], !data.isEmpty { return data }
        let base = env["XDG_DATA_HOME"].flatMap { $0.isEmpty ? nil : $0 } ?? (NSHomeDirectory() + "/.local/share")
        return base + "/x86sim"
    }

    /// Darling sees the host's root under this prefix; paths in sim.env carry it.
    private static let darlingRoot = "/Volumes/SystemRoot"

    /// Every phone set up on this machine, by name.
    public static func phones() -> [X86SimPhone] {
        let varDir = dataDirectory + "/var"
        let names = (try? FileManager.default.contentsOfDirectory(atPath: varDir)) ?? []
        return names.filter { $0.hasPrefix("device-a64-") }.sorted().compactMap { phone(at: varDir + "/" + $0) }
    }

    public static func phone(udid: String) -> X86SimPhone? {
        phones().first { $0.udid.caseInsensitiveCompare(udid) == .orderedSame }
    }

    static func phone(at directory: String) -> X86SimPhone? {
        guard let text = try? String(contentsOfFile: directory + "/sim.env", encoding: .utf8) else { return nil }
        var env: [String: String] = [:]
        for line in text.split(separator: "\n") {
            guard let eq = line.firstIndex(of: "=") else { continue }
            env[String(line[..<eq])] = String(line[line.index(after: eq)...])
        }
        func file(_ name: String) -> String? {
            (try? String(contentsOfFile: directory + "/" + name, encoding: .utf8))?
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard let udid = env["SIMULATOR_UDID"] else { return nil }
        let name = file("name") ?? env["SIMULATOR_DEVICE_NAME"] ?? String(directory.split(separator: "-").last ?? "")
        var ring = env["SIMFB_RING"] ?? "\(NSHomeDirectory())/.cache/x86sim/rings/x86sim-a64-\(name)-simfb.ring"
        if ring.hasPrefix(darlingRoot) { ring = String(ring.dropFirst(darlingRoot.count)) }
        return X86SimPhone(
            name: name,
            directory: directory,
            udid: udid,
            model: file("model") ?? env["SIMULATOR_MODEL_IDENTIFIER"] ?? "iPhone",
            modelIdentifier: env["SIMULATOR_MODEL_IDENTIFIER"] ?? "",
            runtimeVersion: env["SIMULATOR_RUNTIME_VERSION"] ?? "",
            pixelWidth: Int(env["SIMULATOR_MAINSCREEN_WIDTH"] ?? "") ?? 1206,
            pixelHeight: Int(env["SIMULATOR_MAINSCREEN_HEIGHT"] ?? "") ?? 2622,
            scale: Double(env["SIMULATOR_MAINSCREEN_SCALE"] ?? "") ?? 3,
            ring: ring
        )
    }

    /// The names of the phones `agent-sim status` lists as running.
    public static func running() -> Set<String> {
        guard let out = try? agentSim(["status"]) else { return [] }
        var names: Set<String> = []
        for line in out.split(separator: "\n") {
            let fields = line.split(separator: "\t").map { $0.trimmingCharacters(in: .whitespaces) }
            if fields.count >= 2, fields[1] == "running" { names.insert(fields[0]) }
        }
        return names
    }

    /// Runs `agent-sim` (AGENT_SIM, else from PATH) and returns its stdout;
    /// throws its stderr when it fails.
    @discardableResult
    public static func agentSim(_ arguments: [String], input: Data? = nil) throws -> String {
        let task = Process()
        let env = ProcessInfo.processInfo.environment
        if let path = env["AGENT_SIM"], !path.isEmpty {
            task.executableURL = URL(fileURLWithPath: path)
            task.arguments = arguments
        } else {
            task.executableURL = URL(fileURLWithPath: "/usr/bin/env")
            task.arguments = ["agent-sim"] + arguments
        }
        let stdout = Pipe(), stderr = Pipe()
        task.standardOutput = stdout
        task.standardError = stderr
        let stdin = Pipe()
        task.standardInput = input == nil ? FileHandle.nullDevice : stdin
        try task.run()
        if let input {
            stdin.fileHandleForWriting.write(input)
            try? stdin.fileHandleForWriting.close()
        }
        nonisolated(unsafe) var errorData = Data()
        let group = DispatchGroup()
        group.enter()
        DispatchQueue.global().async {
            errorData = stderr.fileHandleForReading.readDataToEndOfFile()
            group.leave()
        }
        let out = stdout.fileHandleForReading.readDataToEndOfFile()
        group.wait()
        task.waitUntilExit()
        if task.terminationStatus != 0 {
            let message = String(decoding: errorData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            throw SimulatorError.command(message.isEmpty ? "agent-sim \(arguments.first ?? "") exited \(task.terminationStatus)" : message)
        }
        return String(decoding: out, as: UTF8.self)
    }
}

/// One frame from the ring: BGRA rows, `stride` bytes apart.
public struct RingFrame: Sendable {
    public let width: Int
    public let height: Int
    public let stride: Int
    public let sequence: UInt64
    public let pixels: Data
}

/// Reads a phone's frame ring, which x86Sim's simfb writes as SpringBoard
/// presents (layout in x86Sim's cli/libexec/fbring.py):
///
///     header (4096 bytes): 'SFBR', version, nslots, slot_bytes, width, height, stride, pad,
///         seq u64 at 32 (frames published), latest u32 at 40 (slot of frame seq);
///         per slot at 64 + 32*i: seq u64, time_ns u64, width, height, stride u32
///     slot i at 4096 + i*slot_bytes: BGRA rows
///
/// A reader copies the latest slot and keeps it only if the slot's seq is
/// the same afterwards.
public final class FrameRing: @unchecked Sendable {
    private let path: String
    private var base: UnsafeMutableRawPointer?
    private var length = 0
    private var identity: (dev: UInt64, ino: UInt64, size: Int)?

    public init(path: String) { self.path = path }
    deinit { unmap() }

    /// Frames published so far; 0 when there is no ring yet.
    public func sequence() -> UInt64 {
        guard let base = mapped(), header(base) else { return 0 }
        return base.loadUnaligned(fromByteOffset: 32, as: UInt64.self)
    }

    /// The newest frame, unless it is `after` (the caller has it already).
    public func latest(after: UInt64 = 0) -> RingFrame? {
        guard let base = mapped(), header(base) else { return nil }
        let slots = Int(base.loadUnaligned(fromByteOffset: 8, as: UInt32.self))
        let slotBytes = Int(base.loadUnaligned(fromByteOffset: 12, as: UInt32.self))
        for _ in 0..<4 {
            let seq = base.loadUnaligned(fromByteOffset: 32, as: UInt64.self)
            let slot = Int(base.loadUnaligned(fromByteOffset: 40, as: UInt32.self))
            guard seq != 0, slot < slots else { return nil }
            if seq == after { return nil }
            let meta = 64 + 32 * slot
            let slotSeq = base.loadUnaligned(fromByteOffset: meta, as: UInt64.self)
            let width = Int(base.loadUnaligned(fromByteOffset: meta + 16, as: UInt32.self))
            let height = Int(base.loadUnaligned(fromByteOffset: meta + 20, as: UInt32.self))
            let stride = Int(base.loadUnaligned(fromByteOffset: meta + 24, as: UInt32.self))
            let start = 4096 + slot * slotBytes
            guard slotSeq != 0, width > 0, height > 0, stride >= width * 4, stride * height <= slotBytes,
                  start + stride * height <= length
            else { continue }
            let pixels = Data(bytes: base + start, count: stride * height)
            guard base.loadUnaligned(fromByteOffset: meta, as: UInt64.self) == slotSeq else { continue }
            return RingFrame(width: width, height: height, stride: stride, sequence: slotSeq, pixels: pixels)
        }
        return nil
    }

    private func header(_ base: UnsafeMutableRawPointer) -> Bool {
        length >= 4096 && base.loadUnaligned(as: UInt32.self) == 0x5242_4653 // "SFBR"
    }

    /// The ring mapped; mapped again when the phone restarted with a new one.
    private func mapped() -> UnsafeMutableRawPointer? {
        var st = stat()
        guard stat(path, &st) == 0, st.st_size >= 4096 else { unmap(); return nil }
        let id = (dev: UInt64(st.st_dev), ino: UInt64(st.st_ino), size: Int(st.st_size))
        if let base, let identity, identity == id { return base }
        unmap()
        let fd = open(path, O_RDONLY)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        let map = mmap(nil, id.size, PROT_READ, MAP_SHARED, fd, 0)
        guard let map, map != MAP_FAILED else { return nil }
        base = map
        length = id.size
        identity = id
        return map
    }

    private func unmap() {
        if let base { munmap(base, length) }
        base = nil
        length = 0
        identity = nil
    }
}

/// A phone's SimulatorHID socket (x86Sim's host/simhid): one text command
/// per line, positions as fractions of the screen.
///
///     touch down|move|up <nx> <ny> [top|bottom|left|right]
///     touch2 down|move|up <nx1> <ny1> <nx2> <ny2>
///     button <home|lock|side|volup|voldown|siri|action> down|up
///     key down|up <HID usage>
///     orientation <portrait|portraitUpsideDown|landscapeLeft|landscapeRight>
///     shake | rotate left|right | biometric match|nomatch
public final class HIDSocket: @unchecked Sendable {
    private let path: String
    private let lock = NSLock()
    private var fd: Int32 = -1

    public init(path: String) { self.path = path }
    deinit { if fd >= 0 { close(fd) } }

    /// Sends the lines, connecting (again) first when needed.
    public func send(_ lines: String...) throws { try send(lines: lines) }

    public func send(lines: [String]) throws {
        try lock.withLock {
            let bytes = Array(lines.map { $0 + "\n" }.joined().utf8)
            for attempt in 0..<2 {
                if fd < 0 { fd = try connect() }
                if writeAll(bytes) { return }
                close(fd)
                fd = -1
                if attempt == 1 { throw SimulatorError.command("could not write to \(path)") }
            }
        }
    }

    private func writeAll(_ bytes: [UInt8]) -> Bool {
        var offset = 0
        while offset < bytes.count {
            let n = bytes[offset...].withUnsafeBytes { Glibc.send(fd, $0.baseAddress, $0.count, Int32(MSG_NOSIGNAL)) }
            if n < 0 { if errno == EINTR { continue }; return false }
            offset += n
        }
        return true
    }

    private func connect() throws -> Int32 {
        // A long phone path is a symlink to a short socket (sun_path holds 108 bytes).
        let target = (try? FileManager.default.destinationOfSymbolicLink(atPath: path))
            .map { $0.hasPrefix("/") ? $0 : ((path as NSString).deletingLastPathComponent as NSString).appendingPathComponent($0) } ?? path
        let fd = socket(AF_UNIX, Int32(SOCK_STREAM.rawValue), 0)
        guard fd >= 0 else { throw SimulatorError.command("socket: \(String(cString: strerror(errno)))") }
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let capacity = MemoryLayout.size(ofValue: address.sun_path)
        let bytes = Array(target.utf8)
        guard bytes.count < capacity else { close(fd); throw SimulatorError.command("socket path too long: \(target)") }
        withUnsafeMutableBytes(of: &address.sun_path) { raw in
            raw.copyBytes(from: bytes)
            raw[bytes.count] = 0
        }
        let ok = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Glibc.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard ok == 0 else {
            let message = String(cString: strerror(errno))
            close(fd)
            throw SimulatorError.command("\(target): \(message) (is the phone running?)")
        }
        return fd
    }
}
#endif
