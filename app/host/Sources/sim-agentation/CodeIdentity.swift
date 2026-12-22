#if os(macOS)
import Foundation
import Security

struct DifferentBuild: Error, CustomStringConvertible {
    let description = "The running host is a different build of SimAgentation. Stop it, then start it from the same installation as this command."
}

struct CodeIdentity: Sendable {
    private let requirement: String

    static func current() throws -> CodeIdentity {
        var code: SecCode?
        var file: SecStaticCode?
        var details: CFDictionary?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code,
              SecCodeCheckValidity(code, [], nil) == errSecSuccess,
              SecCodeCopyStaticCode(code, [], &file) == errSecSuccess, let file,
              SecCodeCopySigningInformation(file, [], &details) == errSecSuccess,
              let hash = (details as? [String: Any])?[kSecCodeInfoUnique as String] as? Data
        else { throw UnsignedBuild() }
        let hex = hash.map { String(format: "%02x", $0) }.joined()
        return CodeIdentity(requirement: "cdhash H\"\(hex)\"")
    }

    func verifyPeer(of socket: Int32) throws {
        var token = audit_token_t()
        var size = socklen_t(MemoryLayout<audit_token_t>.size)
        guard getsockopt(socket, SOL_LOCAL, LOCAL_PEERTOKEN, &token, &size) == 0 else { throw SocketError(code: errno) }
        let attributes = [kSecGuestAttributeAudit: withUnsafeBytes(of: &token) { Data($0) }] as CFDictionary
        var peer: SecCode?
        var sameBuild: SecRequirement?
        guard SecRequirementCreateWithString(requirement as CFString, [], &sameBuild) == errSecSuccess, let sameBuild,
              SecCodeCopyGuestWithAttributes(nil, attributes, [], &peer) == errSecSuccess, let peer,
              SecCodeCheckValidity(peer, [], sameBuild) == errSecSuccess
        else { throw DifferentBuild() }
    }

    private struct UnsignedBuild: Error, CustomStringConvertible {
        let description = "This SimAgentation binary has no valid code signature, or it was replaced while running. Build or install it again."
    }
}
#endif
