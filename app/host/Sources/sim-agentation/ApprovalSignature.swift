#if os(macOS)
import CryptoKit
import Foundation
import LocalAuthentication
import Security
import Synchronization

struct ApprovalSignature: Codable, Sendable {
    let key: Data
    let signature: Data

    struct Unavailable: Error, CustomStringConvertible {
        let description = "This Mac can't save a sign-in, because it has no Secure Enclave or no account password."
    }

    static func byUser(for message: Data, with context: LAContext) throws -> ApprovalSignature {
        guard SecureEnclave.isAvailable, let access = userPresence() else { throw Unavailable() }
        let key = try SecureEnclave.P256.Signing.PrivateKey(accessControl: access, authenticationContext: context)
        return ApprovalSignature(key: key.dataRepresentation, signature: try key.signature(for: message).rawRepresentation)
    }

    func wasMadeByUser(for message: Data) -> Bool {
        guard let layout = KeyLayout(key), let expected = Self.userPresenceLayout,
              layout.accessRules == expected.accessRules, layout.fields == expected.fields,
              let publicKey = try? P256.Signing.PublicKey(x963Representation: layout.publicKey),
              let signature = try? P256.Signing.ECDSASignature(rawRepresentation: signature),
              publicKey.isValidSignature(signature, for: message)
        else { return false }
        return Self.signingNeedsUser(key)
    }

    private static func signingNeedsUser(_ key: Data) -> Bool {
        let context = LAContext()
        context.interactionNotAllowed = true
        do {
            let key = try SecureEnclave.P256.Signing.PrivateKey(dataRepresentation: key, authenticationContext: context)
            _ = try key.signature(for: Data())
            return false
        } catch let error as LAError {
            return error.code == .notInteractive
        } catch {
            return false
        }
    }

    private static func userPresence() -> SecAccessControl? {
        SecAccessControlCreateWithFlags(nil, kSecAttrAccessibleWhenUnlockedThisDeviceOnly, [.privateKeyUsage, .userPresence], nil)
    }

    private static let cachedLayout = Mutex<KeyLayout?>(nil)

    private static var userPresenceLayout: KeyLayout? {
        cachedLayout.withLock { layout in
            if let layout { return layout }
            guard SecureEnclave.isAvailable, let access = userPresence(),
                  let key = try? SecureEnclave.P256.Signing.PrivateKey(accessControl: access),
                  let expected = KeyLayout(key.dataRepresentation)
            else { return nil }
            layout = expected
            return expected
        }
    }
}

private struct KeyLayout {
    struct Field: Equatable {
        let name: String
        let tag: UInt8
    }

    let fields: [Field]
    let publicKey: Data
    let accessRules: Data

    init?(_ key: Data) {
        guard let wrapper = Element.only(in: key, tag: Element.octetString),
              let set = Element.only(in: wrapper.contents, tag: Element.set),
              let parts = Element.all(in: set.contents), parts.count == 2,
              let (keyName, keyValue) = parts[0].namedValue, keyName == "rk", keyValue.tag == Element.set,
              let (rulesName, _) = parts[1].namedValue, rulesName == "ed",
              let entries = Element.all(in: keyValue.contents)
        else { return nil }
        let values = entries.compactMap(\.namedValue)
        let publicKeys = values.filter { $0.name == "pub" }
        guard values.count == entries.count, publicKeys.count == 1 else { return nil }
        fields = values.map { Field(name: $0.name, tag: $0.value.tag) }
        publicKey = publicKeys[0].value.contents
        accessRules = parts[1].encoded
    }

    private struct Element {
        static let octetString: UInt8 = 0x04
        static let utf8String: UInt8 = 0x0C
        static let sequence: UInt8 = 0x30
        static let set: UInt8 = 0x31

        let tag: UInt8
        let contents: Data
        let encoded: Data

        var namedValue: (name: String, value: Element)? {
            guard tag == Self.sequence, let pair = Self.all(in: contents), pair.count == 2, pair[0].tag == Self.utf8String,
                  let name = String(data: pair[0].contents, encoding: .utf8)
            else { return nil }
            return (name, pair[1])
        }

        static func only(in data: Data, tag: UInt8) -> Element? {
            guard let elements = all(in: data), elements.count == 1, elements[0].tag == tag else { return nil }
            return elements[0]
        }

        static func all(in data: Data) -> [Element]? {
            let bytes = [UInt8](data)
            var elements: [Element] = []
            var start = 0
            while start < bytes.count {
                guard start + 2 <= bytes.count else { return nil }
                var length = Int(bytes[start + 1])
                var contentsStart = start + 2
                if length >= 0x80 {
                    let lengthBytes = length - 0x80
                    guard (1...2).contains(lengthBytes), contentsStart + lengthBytes <= bytes.count else { return nil }
                    length = bytes[contentsStart..<contentsStart + lengthBytes].reduce(0) { $0 << 8 | Int($1) }
                    contentsStart += lengthBytes
                    let shortestLengthBytes = length < 0x80 ? 0 : length < 0x100 ? 1 : 2
                    guard lengthBytes == shortestLengthBytes else { return nil }
                }
                let end = contentsStart + length
                guard end <= bytes.count else { return nil }
                elements.append(Element(tag: bytes[start], contents: Data(bytes[contentsStart..<end]), encoded: Data(bytes[start..<end])))
                start = end
            }
            return elements
        }
    }
}
#endif
