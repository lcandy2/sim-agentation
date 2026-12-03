#if os(Linux)
import Foundation

/// The accessibility tree of an x86Sim phone, from `agent-sim snapshot
/// --json`, in the shape the macOS Accessibility.swift gives: nodes with an
/// AX role, label, value, identifier, a frame in points and children.
///
/// agent-sim lists the elements flat; each is nested here under the
/// smallest element whose frame holds it, so a hit's path reads as it
/// would on a Mac.
public enum Accessibility {
    public static func describe(udid: String) -> [String: Any]? {
        guard let phone = X86Sim.phone(udid: udid),
              let out = try? X86Sim.agentSim(["snapshot", "--json", "-d", phone.name]),
              let snapshot = try? JSONSerialization.jsonObject(with: Data(out.utf8)) as? [String: Any]
        else { return nil }
        return tree(snapshot, width: phone.pointWidth, height: phone.pointHeight)
    }

    /// The smallest element under a point, without children.
    public static func describe(udid: String, at point: CGPoint) -> [String: Any]? {
        guard let root = describe(udid: udid) else { return nil }
        var best: [String: Any]?
        var bestArea = Double.infinity
        func walk(_ node: [String: Any]) {
            if let f = node["frame"] as? [String: Double], let x = f["x"], let y = f["y"], let w = f["width"], let h = f["height"],
               Double(point.x) >= x, Double(point.y) >= y, Double(point.x) <= x + w, Double(point.y) <= y + h, w * h < bestArea {
                best = node
                bestArea = w * h
            }
            for child in node["children"] as? [[String: Any]] ?? [] { walk(child) }
        }
        for child in root["children"] as? [[String: Any]] ?? [] { walk(child) }
        guard var hit = best else { return nil }
        hit["children"] = [[String: Any]]()
        return hit
    }

    static func tree(_ snapshot: [String: Any], width: Double, height: Double) -> [String: Any] {
        final class Node {
            var fields: [String: Any]
            let x, y, w, h: Double
            var children: [Node] = []
            init(_ fields: [String: Any], _ x: Double, _ y: Double, _ w: Double, _ h: Double) {
                self.fields = fields; self.x = x; self.y = y; self.w = w; self.h = h
            }
            func holds(_ o: Node) -> Bool { o.x >= x && o.y >= y && o.x + o.w <= x + w && o.y + o.h <= y + h }
            var json: [String: Any] {
                var out = fields
                out["children"] = children.map(\.json)
                return out
            }
        }
        var nodes: [Node] = []
        for element in snapshot["elements"] as? [[String: Any]] ?? [] {
            let frame = (element["frame"] as? [Any])?.compactMap { ($0 as? NSNumber)?.doubleValue } ?? []
            guard frame.count == 4 else { continue }
            let label = element["label"] as? String
            nodes.append(Node([
                "role": role(element["role"] as? String),
                "subrole": NSNull(),
                "label": label ?? NSNull(),
                "value": element["value"] as? String ?? NSNull(),
                "identifier": element["id"] as? String ?? NSNull(),
                "title": NSNull(),
                "help": NSNull(),
                "frame": ["x": frame[0], "y": frame[1], "width": frame[2], "height": frame[3]],
                "enabled": true,
                "focused": false,
                "hidden": false,
            ], frame[0], frame[1], frame[2], frame[3]))
        }
        // Largest first, so a parent is placed before what it holds; ties keep
        // agent-sim's order.
        let ordered = nodes.enumerated().sorted { a, b in
            a.element.w * a.element.h != b.element.w * b.element.h ? a.element.w * a.element.h > b.element.w * b.element.h : a.offset < b.offset
        }.map(\.element)
        var placed: [Node] = []
        var top: [Node] = []
        for node in ordered {
            if let parent = placed.filter({ $0.holds(node) }).min(by: { $0.w * $0.h < $1.w * $1.h }) {
                parent.children.append(node)
            } else {
                top.append(node)
            }
            placed.append(node)
        }
        // Children in reading order, as an accessibility tree lists them.
        func sort(_ list: inout [Node]) {
            list.sort { abs($0.y - $1.y) > 1 ? $0.y < $1.y : $0.x < $1.x }
            for node in list { sort(&node.children) }
        }
        sort(&top)
        let app: String? = (snapshot["app"] as? String)
            ?? ((snapshot["app"] as? [String: Any])?["name"] as? String)
            ?? (snapshot["elements"] as? [[String: Any]])?.first?["owner"] as? String
        return [
            "role": "AXApplication",
            "subrole": NSNull(),
            "label": app ?? NSNull(),
            "value": NSNull(),
            "identifier": NSNull(),
            "title": NSNull(),
            "help": NSNull(),
            "frame": ["x": 0.0, "y": 0.0, "width": width, "height": height],
            "enabled": true,
            "focused": false,
            "hidden": false,
            "children": top.map(\.json),
        ]
    }

    /// agent-sim's roles as the AX roles a Mac reports.
    private static func role(_ name: String?) -> String {
        guard let name, !name.isEmpty else { return "AXElement" }
        let known: [String: String] = [
            "button": "AXButton", "text": "AXStaticText", "statictext": "AXStaticText", "heading": "AXHeading",
            "image": "AXImage", "link": "AXLink", "textfield": "AXTextField", "field": "AXTextField",
            "securetextfield": "AXSecureTextField", "searchfield": "AXSearchField", "switch": "AXSwitch",
            "toggle": "AXSwitch", "slider": "AXSlider", "cell": "AXCell", "tab": "AXTab", "tabbar": "AXTabBar",
            "app": "AXButton", "icon": "AXButton", "keyboard": "AXKeyboard", "key": "AXKey", "window": "AXWindow",
            "navigationbar": "AXNavigationBar", "toolbar": "AXToolbar", "table": "AXTable", "list": "AXList",
            "scrollview": "AXScrollView", "picker": "AXPicker", "progress": "AXProgressIndicator",
        ]
        if let role = known[name.lowercased()] { return role }
        return "AX" + name.prefix(1).uppercased() + name.dropFirst()
    }
}
#endif
