#if os(Linux)
import Foundation
import SimBridge

struct ChromeError: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}

/// Device chrome for x86Sim phones. There is no Xcode here and so none of
/// its device artwork: each phone gets a plain bezel drawn to its screen's
/// size (from sim.env), as one composite image, in the shape the page reads
/// on macOS (see Chrome.swift there).
final class ChromeService: @unchecked Sendable {
    /// Around the screen, in points.
    private static let bezel = 14.0

    private let cache: String

    init(cache: String) {
        self.cache = cache
    }

    func chrome(for udid: String, panel: String? = nil) async throws -> JSON {
        guard let phone = X86Sim.phone(udid: udid) else { throw ChromeError("no simulator with udid \(udid)") }
        let width = phone.pointWidth.rounded(), height = phone.pointHeight.rounded()
        // The display's own corner radius, as Apple's devices round them.
        let radius = phone.isPad ? 18.0 : 62.0
        let bezel = Self.bezel
        // The id carries the drawing, so the image needs nothing else.
        let id = "x86sim-\(Int(width))x\(Int(height))-r\(Int(radius))"
        let size = JSONObject(["width": .number(width + 2 * bezel), "height": .number(height + 2 * bezel)])
        return .object(JSONObject([
            "id": .string(id),
            "size": .object(size),
            "screen": .object(JSONObject([
                "x": .number(bezel), "y": .number(bezel), "width": .number(width), "height": .number(height),
            ])),
            "cornerRadius": .number(radius + bezel),
            "slices": .object(JSONObject()),
            "composite": .object(JSONObject([
                "url": .string("/chrome/\(id)/bezel.svg"),
                "width": size["width"]!,
                "height": size["height"]!,
            ])),
            "mask": .null,
            "buttons": .array([]),
            "panel": .string("primary"),
            "panels": .array([.string("primary")]),
        ]))
    }

    /// The bezel for a chrome id from `chrome(for:)`, written once.
    func chromeImage(id: String, name: String) async throws -> String? {
        guard name == "bezel", id.hasPrefix("x86sim-") else { return nil }
        let fields = id.dropFirst("x86sim-".count).split(separator: "-")
        let dims = fields.first?.split(separator: "x").compactMap { Double($0) } ?? []
        guard fields.count == 2, dims.count == 2, fields[1].hasPrefix("r"), let radius = Double(fields[1].dropFirst()),
              (1...4096).contains(dims[0]), (1...4096).contains(dims[1]), (0...512).contains(radius)
        else { return nil }
        let bezel = Self.bezel
        let w = dims[0] + 2 * bezel, h = dims[1] + 2 * bezel, r = radius + bezel
        let svg = """
        <svg xmlns="http://www.w3.org/2000/svg" width="\(w)" height="\(h)" viewBox="0 0 \(w) \(h)">\
        <rect x="1" y="1" width="\(w - 2)" height="\(h - 2)" rx="\(r - 1)" fill="#0b0b0c" stroke="#48484a" stroke-width="2"/>\
        </svg>
        """
        let path = Path.join(cache, "\(id).svg")
        if !FileManager.default.fileExists(atPath: path) {
            try FileManager.default.createDirectory(atPath: cache, withIntermediateDirectories: true)
            try Data(svg.utf8).write(to: URL(fileURLWithPath: path), options: .atomic)
        }
        return path
    }

    /// The screen's corners are rounded by the page (`cornerRadius`).
    func maskImage(udid: String, panel: String? = nil) async throws -> String? { nil }
}

/// Xcode 27's Device Hub; not on Linux.
enum InputSurface {
    static func shadowed(udid: String) async -> Bool { false }
    static func reclaim(udid: String) async throws {}
    static func healAfterBoot(udid: String) async {}
}

/// Foldables' 3D book; not on Linux.
enum DuoScene {
    static func prepare() {}
}
#endif
