#if os(macOS)
import CryptoKit
import Foundation

actor BrowserSessions {
    enum Kind: String, Sendable { case saved, guest }

    struct Session: Sendable {
        let kind: Kind
        let browser: BrowserIdentity
    }

    static let cookieName = "sim-agentation"

    private struct Approval: Codable {
        let tokenHash: String
        let browser: BrowserIdentity
        let approvedAt: Date
    }

    private struct SavedApproval: Codable {
        let approval: Data
        let userApproval: ApprovalSignature
    }

    private static let lifetime: TimeInterval = 400 * 24 * 60 * 60
    private static let signedMessagePrefix = Data("sim-agentation browser sign-in 1\n".utf8)

    private let directory: String
    private let now: @Sendable () -> Date
    private var guests: [String: BrowserIdentity] = [:]
    private var verified: [String: (file: Data, approval: Approval)] = [:]

    init(directory: String, now: @escaping @Sendable () -> Date) {
        self.directory = directory
        self.now = now
    }

    func addGuest(_ browser: BrowserIdentity) -> String {
        let token = BrowserAccess.makePassword()
        guests[Self.hash(token)] = browser
        return Self.cookie(token, maxAge: nil)
    }

    func save(_ browser: BrowserIdentity, approve: @Sendable (Data) async throws -> ApprovalSignature) async throws -> String {
        let token = BrowserAccess.makePassword()
        let tokenHash = Self.hash(token)
        let approval = try JSONEncoder().encode(Approval(tokenHash: tokenHash, browser: browser, approvedAt: now()))
        let saved = SavedApproval(approval: approval, userApproval: try await approve(Self.signedMessagePrefix + approval))
        try FileManager.default.createDirectory(
            atPath: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]
        )
        try JSONEncoder().encode(saved).write(to: URL(fileURLWithPath: path(tokenHash)), options: .atomic)
        return Self.cookie(token, maxAge: Int(Self.lifetime))
    }

    func session(cookies: String?, browser: BrowserIdentity) -> Session? {
        for tokenHash in Self.tokenHashes(in: cookies) {
            if guests[tokenHash] == browser { return Session(kind: .guest, browser: browser) }
            if savedApproval(tokenHash)?.browser == browser { return Session(kind: .saved, browser: browser) }
        }
        return nil
    }

    func signOut(cookies: String?) throws -> String {
        for tokenHash in Self.tokenHashes(in: cookies) {
            guests[tokenHash] = nil
            verified[tokenHash] = nil
            if FileManager.default.fileExists(atPath: path(tokenHash)) {
                try FileManager.default.removeItem(atPath: path(tokenHash))
            }
        }
        return Self.cookie("", maxAge: 0)
    }

    static func signOutEverywhere(directory: String) throws {
        if FileManager.default.fileExists(atPath: directory) {
            try FileManager.default.removeItem(atPath: directory)
        }
    }

    private func savedApproval(_ tokenHash: String) -> Approval? {
        guard let file = FileManager.default.contents(atPath: path(tokenHash)) else {
            verified[tokenHash] = nil
            return nil
        }
        if let known = verified[tokenHash], known.file == file { return isCurrent(known.approval) ? known.approval : nil }
        guard let saved = try? JSONDecoder().decode(SavedApproval.self, from: file),
              let approval = try? JSONDecoder().decode(Approval.self, from: saved.approval),
              approval.tokenHash == tokenHash, isCurrent(approval),
              saved.userApproval.wasMadeByUser(for: Self.signedMessagePrefix + saved.approval)
        else { return nil }
        verified[tokenHash] = (file, approval)
        return approval
    }

    private func isCurrent(_ approval: Approval) -> Bool {
        let age = now().timeIntervalSince(approval.approvedAt)
        return age >= 0 && age < Self.lifetime
    }

    private func path(_ tokenHash: String) -> String {
        Path.join(directory, "\(tokenHash).json")
    }

    private static func tokenHashes(in cookies: String?) -> [String] {
        (cookies ?? "").split(separator: ";").compactMap { cookie in
            let pair = cookie.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            guard pair.count == 2, pair[0] == cookieName, pair[1].utf8.count == 64 else { return nil }
            return hash(pair[1])
        }
    }

    private static func hash(_ token: String) -> String {
        SHA256.hash(data: Data(token.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private static func cookie(_ token: String, maxAge: Int?) -> String {
        let expiry = maxAge.map { "; Max-Age=\($0)" } ?? ""
        return "\(cookieName)=\(token); Path=/; HttpOnly; SameSite=Lax\(expiry)"
    }
}
#endif
