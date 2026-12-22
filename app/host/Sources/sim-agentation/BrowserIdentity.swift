#if os(macOS)
import Darwin
import Foundation
import Security

struct BrowserIdentity: Codable, Equatable, Sendable {
    let name: String
    let identifier: String
    let team: String?
    let userDataDirectory: String?
}

struct UnrecognizedBrowser: Error, CustomStringConvertible {
    let description: String

    static let program = UnrecognizedBrowser(description: "This browser can't be recognized, so it can't stay signed in.")

    static func launchOptions(_ name: String) -> UnrecognizedBrowser {
        UnrecognizedBrowser(description: "\(name) was opened with extra options that let other programs control it. Quit it, open it normally, then try again.")
    }
}

final class BrowserInspector: @unchecked Sendable {
    private let serverPort: UInt16
    private let lock = NSLock()
    private var signatures: [RunningProcess: Signature] = [:]

    init(serverPort: UInt16) {
        self.serverPort = serverPort
    }

    func browser(onClientPort clientPort: UInt16) throws -> BrowserIdentity {
        let holders = RunningProcess.all().compactMap { process in
            process.socket(from: clientPort, to: serverPort).map { (process: process, socket: $0) }
        }
        guard holders.count == 1, let (network, socket) = holders.first,
              let app = network.responsibleProcess, app != network,
              let networkSignature = signature(of: network), let appSignature = signature(of: app)
        else { throw UnrecognizedBrowser.program }

        if appSignature.isApple, appSignature.identifier == "com.apple.Safari" {
            guard networkSignature.isApple, networkSignature.identifier == "com.apple.WebKit.Networking", socket.closesOnExec else {
                throw UnrecognizedBrowser.program
            }
            return BrowserIdentity(name: "Safari", identifier: appSignature.identifier, team: nil, userDataDirectory: nil)
        }

        guard let team = appSignature.team, networkSignature.team == team, network.parent == app.id,
              appSignature.opensWebPages, appSignature.resistsInjection, networkSignature.resistsInjection,
              let userDataDirectory = Self.chromiumUserDataDirectory(of: network)
        else { throw UnrecognizedBrowser.program }
        guard let arguments = app.arguments, !arguments.dropFirst().contains(where: { $0.hasPrefix("-") && $0 != "--restart" }) else {
            throw UnrecognizedBrowser.launchOptions(appSignature.name)
        }
        return BrowserIdentity(
            name: appSignature.name, identifier: appSignature.identifier, team: team, userDataDirectory: userDataDirectory
        )
    }

    private static func chromiumUserDataDirectory(of network: RunningProcess) -> String? {
        let directories = Set(network.openFiles().filter { $0.closesOnExec && $0.path.hasSuffix("/Cookies") }.map { file in
            let profile = (file.path as NSString).deletingLastPathComponent
            return (profile as NSString).deletingLastPathComponent
        })
        return directories.count == 1 ? directories.first : nil
    }

    private func signature(of process: RunningProcess) -> Signature? {
        if let known = lock.withLock({ signatures[process] }) { return known }
        guard let signature = Signature(of: process.id), RunningProcess(id: process.id) == process else { return nil }
        lock.withLock { signatures[process] = signature }
        return signature
    }
}

private struct Signature {
    let identifier: String
    let team: String?
    let name: String
    let isApple: Bool
    let opensWebPages: Bool
    let resistsInjection: Bool

    init?(of pid: pid_t) {
        var guest: SecCode?
        var file: SecStaticCode?
        var details: CFDictionary?
        guard SecCodeCopyGuestWithAttributes(nil, [kSecGuestAttributePid: pid] as CFDictionary, [], &guest) == errSecSuccess,
              let guest, Self.satisfies(guest, "anchor apple generic"),
              SecCodeCopyStaticCode(guest, [], &file) == errSecSuccess, let file,
              SecCodeCopySigningInformation(file, SecCSFlags(rawValue: kSecCSSigningInformation | kSecCSRequirementInformation), &details) == errSecSuccess,
              let signing = details as? [String: Any], let identifier = signing[kSecCodeInfoIdentifier as String] as? String
        else { return nil }
        self.identifier = identifier
        team = signing[kSecCodeInfoTeamIdentifier as String] as? String
        isApple = Self.satisfies(guest, "anchor apple")

        let info = signing[kSecCodeInfoPList as String] as? [String: Any] ?? [:]
        name = info["CFBundleDisplayName"] as? String ?? info["CFBundleName"] as? String ?? identifier
        let urlTypes = info["CFBundleURLTypes"] as? [[String: Any]] ?? []
        opensWebPages = urlTypes.contains { ($0["CFBundleURLSchemes"] as? [String])?.contains("https") == true }

        let hardenedRuntime: UInt32 = 0x10000
        let flags = signing[kSecCodeInfoFlags as String] as? UInt32 ?? 0
        let entitlements = signing[kSecCodeInfoEntitlementsDict as String] as? [String: Any] ?? [:]
        let openings = ["com.apple.security.get-task-allow", "com.apple.security.cs.allow-dyld-environment-variables"]
        resistsInjection = flags & hardenedRuntime != 0 && !openings.contains { entitlements[$0] as? Bool == true }
    }

    private static func satisfies(_ code: SecCode, _ text: String) -> Bool {
        var requirement: SecRequirement?
        return SecRequirementCreateWithString(text as CFString, [], &requirement) == errSecSuccess
            && SecCodeCheckValidity(code, [], requirement) == errSecSuccess
    }
}

private struct RunningProcess: Hashable {
    struct OpenFile {
        let path: String
        let closesOnExec: Bool
    }

    struct Socket {
        let closesOnExec: Bool
    }

    let id: pid_t
    let parent: pid_t
    private let startedSeconds: UInt64
    private let startedMicroseconds: UInt64

    init?(id: pid_t) {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(id, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
        self.id = id
        parent = pid_t(info.pbi_ppid)
        startedSeconds = info.pbi_start_tvsec
        startedMicroseconds = info.pbi_start_tvusec
    }

    static func all() -> [RunningProcess] {
        let spare = 64
        var ids = [pid_t](repeating: 0, count: Int(max(proc_listallpids(nil, 0), 0)) + spare)
        let count = proc_listallpids(&ids, Int32(ids.count * MemoryLayout<pid_t>.stride))
        return ids.prefix(Int(max(count, 0))).compactMap(RunningProcess.init)
    }

    var responsibleProcess: RunningProcess? {
        typealias Lookup = @convention(c) (pid_t) -> pid_t
        let everyLoadedLibrary = UnsafeMutableRawPointer(bitPattern: -2)
        guard let symbol = dlsym(everyLoadedLibrary, "responsibility_get_pid_responsible_for_pid") else { return nil }
        return RunningProcess(id: unsafeBitCast(symbol, to: Lookup.self)(id))
    }

    var arguments: [String]? {
        var name = [CTL_KERN, KERN_PROCARGS2, id]
        var size = 0
        guard sysctl(&name, 3, nil, &size, nil, 0) == 0, size > 4 else { return nil }
        var bytes = [UInt8](repeating: 0, count: size)
        guard sysctl(&name, 3, &bytes, &size, nil, 0) == 0, size > 4 else { return nil }
        let count = Int(bytes.withUnsafeBytes { $0.loadUnaligned(as: Int32.self) })
        let afterPath = bytes[4..<size].drop { $0 != 0 }.drop { $0 == 0 }
        let arguments = afterPath.split(separator: 0, maxSplits: max(count, 0), omittingEmptySubsequences: false).prefix(max(count, 0))
        guard count > 0, arguments.count == count else { return nil }
        return arguments.map { String(decoding: $0, as: UTF8.self) }
    }

    func socket(from clientPort: UInt16, to serverPort: UInt16) -> Socket? {
        for descriptor in descriptors(ofType: PROX_FDTYPE_SOCKET) {
            var info = socket_fdinfo()
            let size = Int32(MemoryLayout<socket_fdinfo>.size)
            guard proc_pidfdinfo(id, descriptor, PROC_PIDFDSOCKETINFO, &info, size) == size, info.psi.soi_kind == SOCKINFO_TCP else { continue }
            let connection = info.psi.soi_proto.pri_tcp.tcpsi_ini
            let local = UInt16(bigEndian: UInt16(truncatingIfNeeded: connection.insi_lport))
            let remote = UInt16(bigEndian: UInt16(truncatingIfNeeded: connection.insi_fport))
            if local == clientPort, remote == serverPort { return Socket(closesOnExec: Self.closesOnExec(info.pfi)) }
        }
        return nil
    }

    func openFiles() -> [OpenFile] {
        descriptors(ofType: PROX_FDTYPE_VNODE).compactMap { descriptor in
            var info = vnode_fdinfowithpath()
            let size = Int32(MemoryLayout<vnode_fdinfowithpath>.size)
            guard proc_pidfdinfo(id, descriptor, PROC_PIDFDVNODEPATHINFO, &info, size) == size else { return nil }
            let path = withUnsafeBytes(of: &info.pvip.vip_path) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
            return OpenFile(path: path, closesOnExec: Self.closesOnExec(info.pfi))
        }
    }

    private static func closesOnExec(_ info: proc_fileinfo) -> Bool {
        info.fi_status & UInt32(PROC_FP_CLEXEC) != 0
    }

    private func descriptors(ofType type: Int32) -> [Int32] {
        let needed = proc_pidinfo(id, PROC_PIDLISTFDS, 0, nil, 0)
        guard needed > 0 else { return [] }
        let spare = 32
        let stride = MemoryLayout<proc_fdinfo>.stride
        var list = [proc_fdinfo](repeating: proc_fdinfo(), count: Int(needed) / stride + spare)
        let filled = proc_pidinfo(id, PROC_PIDLISTFDS, 0, &list, Int32(list.count * stride))
        return list.prefix(Int(max(filled, 0)) / stride).filter { $0.proc_fdtype == UInt32(type) }.map(\.proc_fd)
    }
}
#endif
