#if os(macOS)
import Foundation

struct BrowserSignIn: Sendable {
    typealias Request = HTTPServer.Request
    typealias Response = HTTPServer.Response

    let sessions: BrowserSessions
    let inspector: BrowserInspector
    let approval: PairingApproval

    func session(for request: Request) async -> BrowserSessions.Session? {
        guard request.header("cookie")?.contains(BrowserSessions.cookieName) == true, let browser = try? await browser(of: request) else {
            return nil
        }
        return await sessions.session(cookies: request.header("cookie"), browser: browser)
    }

    func options(for request: Request) async -> Response {
        do {
            return AppServer.json(JSONObject(["browser": .string(try await browser(of: request).name)]))
        } catch {
            return AppServer.json(JSONObject(["problem": .string(AppServer.message(error))]))
        }
    }

    func signIn(_ request: Request) async -> Response {
        guard request.header("sec-fetch-site") == "same-origin", let origin = request.header("origin"), !origin.isEmpty else {
            return refusal("Sign in from the SimAgentation page.", status: 403)
        }
        let browser: BrowserIdentity
        let staysSignedIn: Bool
        do {
            staysSignedIn = JS.truthy(try AppServer.parseBody(request.body)["staySignedIn"])
            browser = try await self.browser(of: request)
        } catch {
            return refusal(AppServer.message(error), status: 409)
        }
        do {
            let cookie = staysSignedIn ? try await save(browser) : try await admitGuest(browser)
            return signedIn(cookie)
        } catch let refused as Refused {
            return refusal(refused.message, status: refused.status)
        } catch {
            return refusal("The sign-in couldn't be saved: \(AppServer.message(error))", status: 500)
        }
    }

    func signOut(_ request: Request) async throws -> Response {
        signedIn(try await sessions.signOut(cookies: request.header("cookie")))
    }

    private func browser(of request: Request) async throws -> BrowserIdentity {
        guard let port = request.clientPort else { throw UnrecognizedBrowser.program }
        return try await blocking { try inspector.browser(onClientPort: port) }
    }

    private func save(_ browser: BrowserIdentity) async throws -> String {
        try await sessions.save(browser) { message in
            switch await approval.sign(message, reason: "keep \(browser.name) signed in to SimAgentation on this Mac") {
            case .signed(let signature): return signature
            case .refused(let outcome): throw Refused(outcome)
            }
        }
    }

    private func admitGuest(_ browser: BrowserIdentity) async throws -> String {
        let outcome = await approval.request(reason: "sign \(browser.name) in to SimAgentation this time")
        guard case .approved = outcome else { throw Refused(outcome) }
        return await sessions.addGuest(browser)
    }

    private struct Refused: Error {
        let message: String
        let status: Int

        init(_ outcome: PairingApproval.Outcome) {
            switch outcome {
            case .approved, .declined: (message, status) = ("You didn't approve the sign-in.", 403)
            case .busy: (message, status) = ("Another request is waiting for approval on this Mac. If you didn't start it, cancel it.", 409)
            case .unavailable(let reason): (message, status) = ("This Mac can't ask for your approval: \(reason)", 503)
            }
        }
    }

    private func signedIn(_ cookie: String) -> Response {
        var response = AppServer.json(JSONObject(["ok": .bool(true)]))
        response.headers["Set-Cookie"] = cookie
        response.headers["Cache-Control"] = "no-store"
        return response
    }

    private func refusal(_ message: String, status: Int) -> Response {
        AppServer.json(JSONObject(["error": .string(message)]), status: status)
    }
}
#endif
