import Foundation
import SimBridge

// sim-agentation: the browser UI's server and the MCP server, in one binary.
//
//   sim-agentation serve [--port 38470] [--open]
//   sim-agentation mcp
//   sim-agentation version

let arguments = Array(CommandLine.arguments.dropFirst())
// No command means serve.
let command = arguments.first.flatMap { $0.hasPrefix("-") ? nil : $0 } ?? "serve"

func option(_ name: String) -> String? {
    guard let i = arguments.firstIndex(of: name), i + 1 < arguments.count else { return nil }
    return arguments[i + 1]
}

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data("\(message)\n".utf8))
    exit(1)
}

func localAccess() -> LocalAccess {
    var port = Config.defaultPort
    if let value = option("--port") {
        guard let parsed = UInt16(value) else { fail("sim-agentation: bad --port \(value)") }
        port = parsed
    }
    let owner = geteuid()
    #if os(macOS)
    var path = [CChar](repeating: 0, count: Int(PATH_MAX))
    let length = confstr(_CS_DARWIN_USER_TEMP_DIR, &path, path.count)
    guard length > 1, length <= path.count else {
        fail("sim-agentation: could not locate the user temporary directory")
    }
    let bytes = path.prefix(length - 1).map(UInt8.init(bitPattern:))
    guard let temporaryDirectory = String(validating: bytes, as: UTF8.self) else {
        fail("sim-agentation: could not locate the user temporary directory")
    }
    #else
    let temporaryDirectory = "/tmp"
    #endif
    let directory = Path.join(temporaryDirectory, "sa-\(owner)")
    #if os(macOS)
    do {
        return LocalAccess(directory: directory, owner: owner, port: port, build: try CodeIdentity.current())
    } catch {
        fail("sim-agentation: \(error)")
    }
    #else
    return LocalAccess(directory: directory, owner: owner, port: port)
    #endif
}

switch command {
case "serve":
    let local = localAccess()
    let port = local.port
    let browserAccess = BrowserAccess(password: BrowserAccess.makePassword(), streamToken: BrowserAccess.makePassword())
    let store = Store(home: Config.home)
    // Served per request, so `pnpm build` (or `pnpm dev`) shows up on reload.
    let dist = Config.webDirectory.map { Path.join($0, "dist") }
    let app = AppServer(
        port: port, store: store, chrome: ChromeService(cache: Path.join(Config.cacheDirectory, "chrome")),
        dist: dist, browserAccess: browserAccess, pairing: PairingApproval(owner: local.owner),
        savedBrowsers: Config.savedBrowsersDirectory
    )
    let server = HTTPServer(local: local) { request, privatePeer in
        await app.handle(request, privatePeer: privatePeer)
    }
    do {
        try server.start()
    } catch {
        fail("sim-agentation: could not start the host listeners (\(error))")
    }
    if Config.webDirectory == nil {
        FileHandle.standardError.write(Data("sim-agentation: no web/ directory found; set SIM_AGENTATION_WEB\n".utf8))
    } else if let dist, !FileManager.default.fileExists(atPath: Path.join(dist, "index.html")) {
        FileHandle.standardError.write(Data("sim-agentation: the UI isn't built; run `pnpm build` in the repo\n".utf8))
    }
    FileHandle.standardError.write(Data("sim-agentation: http://localhost:\(port)  (data in \(store.home))\n".utf8))
    #if os(Linux)
    FileHandle.standardError.write(Data("To sign in as sim-agentation, run \(Config.pairCommand(port: port))\n".utf8))
    #endif
    if arguments.contains("--open") {
        let open = Process()
        #if os(Linux)
        open.executableURL = URL(fileURLWithPath: "/usr/bin/xdg-open")
        #else
        open.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        #endif
        open.arguments = ["http://localhost:\(port)"]
        try? open.run()
    }
    // Accessibility (DeviceSession) runs on the main queue, which top-level
    // async code keeps serviced while it sleeps here.
    while true { try await Task.sleep(for: .seconds(3600)) }

case "pair":
    let local = localAccess()
    let url = URL(string: "http://127.0.0.1:\(local.port)/pair")!
    #if os(macOS)
    FileHandle.standardError.write(Data("Approve the request on your Mac to see the password.\n".utf8))
    #endif
    do {
        let (status, body) = try await local.request(url, timeout: 70)
        let answer = String(decoding: body, as: UTF8.self)
        guard status == 200 else { fail("sim-agentation: \(answer)") }
        print(answer)
    } catch {
        fail("sim-agentation: could not get a password from the local host (\(error))")
    }

#if os(macOS)
case "sign-out":
    do {
        try BrowserSessions.signOutEverywhere(directory: Config.savedBrowsersDirectory)
        print("Every saved browser is signed out.")
    } catch {
        fail("sim-agentation: could not sign out the saved browsers (\(error))")
    }
#endif

case "mcp":
    await MCPServer(local: localAccess()).run()
    exit(0)

case "version":
    print(Config.version)

default:
    fail("""
    Usage:
      sim-agentation serve [--port N] [--open]   Start the browser UI on http://localhost:\(Config.defaultPort)
      sim-agentation pair [--port N]             Show the password for the running host
      sim-agentation sign-out                    Sign out every browser that stays signed in (Mac)
      sim-agentation mcp                         Run the MCP server over stdio (for Claude Code, Codex, …)
      sim-agentation version                     Print the version
    """)
}
