#if DEBUG
import Foundation

struct InspectorCredentials: Encodable, Sendable {
    let request: String
    let response: String

    static func generate() -> InspectorCredentials {
        InspectorCredentials(request: makeToken(), response: makeToken())
    }

    func allows(_ authorization: String?) -> Bool {
        let expected = "Bearer \(request)"
        guard let authorization, authorization.utf8.count == expected.utf8.count else { return false }
        return zip(authorization.utf8, expected.utf8).reduce(UInt8(0)) { $0 | ($1.0 ^ $1.1) } == 0
    }

    func publish(port: UInt16, homeDirectory: String) throws {
        let directory = URL(fileURLWithPath: homeDirectory, isDirectory: true)
            .appendingPathComponent("Library/Caches/sim-agentation/sdk", isDirectory: true)
        let ownerOnly: [FileAttributeKey: Any] = [.posixPermissions: 0o700]
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: ownerOnly)
        try FileManager.default.setAttributes(ownerOnly, ofItemAtPath: directory.path)
        try JSONEncoder().encode(self).write(to: directory.appendingPathComponent("\(port).json"), options: .atomic)
    }

    private static func makeToken() -> String {
        (0..<32).map { _ in String(format: "%02x", UInt8.random(in: .min ... .max)) }.joined()
    }
}
#endif
