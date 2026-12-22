import Foundation

struct BrowserAccess: Sendable {
    let password: String
    let streamToken: String
    static let streamProtocol = "sim-agentation"

    static func makePassword() -> String {
        (0..<32).map { _ in String(format: "%02x", UInt8.random(in: .min ... .max)) }.joined()
    }

    func allows(_ authorization: String?) -> Bool {
        let expected = "Basic " + Data("sim-agentation:\(password)".utf8).base64EncodedString()
        return Self.matches(authorization, expected)
    }

    func allowsStream(_ protocols: String?) -> Bool {
        let offered = protocols?.split(separator: ",", omittingEmptySubsequences: false)
        guard offered?.count == 2, offered?[0].trimmingCharacters(in: .whitespaces) == Self.streamProtocol else {
            return false
        }
        return Self.matches(offered?[1].trimmingCharacters(in: .whitespaces), streamToken)
    }

    private static func matches(_ supplied: String?, _ expected: String) -> Bool {
        guard let supplied, supplied.utf8.count == expected.utf8.count else { return false }
        var mismatch: UInt8 = 0
        for (received, required) in zip(supplied.utf8, expected.utf8) {
            mismatch |= received ^ required
        }
        return mismatch == 0
    }

    static func challenge(pairCommand: String) -> HTTPServer.Response {
        var response = HTTPServer.Response.text(
            "To sign in, run this in your terminal, then reload this page and enter the username sim-agentation and the password it shows:\n\n\(pairCommand)",
            status: 401
        )
        response.headers["WWW-Authenticate"] = #"Basic realm="Sim Agentation""#
        response.headers["Cache-Control"] = "no-store"
        return response
    }
}

struct LocalAccess: Sendable {
    let directory: String
    let owner: uid_t
    let port: UInt16
    #if os(macOS)
    let build: CodeIdentity
    #endif

    var path: String { Path.join(directory, "\(port).s") }

    func ensureDirectory(create: Bool) throws {
        if create && mkdir(directory, 0o700) != 0 && errno != EEXIST {
            throw SocketError(code: errno)
        }
        var info = stat()
        guard lstat(directory, &info) == 0 else { throw SocketError(code: errno) }
        guard info.st_mode & mode_t(S_IFMT | 0o777) == mode_t(S_IFDIR | 0o700), info.st_uid == owner else {
            throw SocketError(code: EACCES)
        }
    }

    func verifiedPeer(_ fd: Int32) -> Bool {
        #if os(Linux)
        struct Credentials {
            var pid: pid_t = 0
            var uid: uid_t = 0
            var gid: gid_t = 0
        }
        var peer = Credentials()
        var size = socklen_t(MemoryLayout<Credentials>.size)
        return getsockopt(fd, SOL_SOCKET, SO_PEERCRED, &peer, &size) == 0
            && size == MemoryLayout<Credentials>.size && peer.uid == owner
        #else
        var uid: uid_t = 0
        var gid: gid_t = 0
        return getpeereid(fd, &uid, &gid) == 0 && uid == owner
        #endif
    }

    func withAddress<T>(_ body: (UnsafePointer<sockaddr>, socklen_t) -> T) throws -> T {
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        #if !os(Linux)
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        #endif
        let pathBytes = path.utf8CString
        guard pathBytes.count <= MemoryLayout.size(ofValue: address.sun_path) else {
            throw SocketError(code: ENAMETOOLONG)
        }
        withUnsafeMutableBytes(of: &address.sun_path) { target in
            pathBytes.withUnsafeBytes { target.copyBytes(from: $0) }
        }
        return withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                body($0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
    }

    func request(_ url: URL, method: String = "GET", body: Data? = nil, timeout: Int) async throws -> (Int, Data) {
        let target = url.path(percentEncoded: true) + (url.query(percentEncoded: true).map { "?\($0)" } ?? "")
        var request = Data("\(method) \(target) HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\nConnection: close\r\n".utf8)
        if let body {
            request.append(Data("Content-Type: application/json\r\nContent-Length: \(body.count)\r\n".utf8))
        }
        request.append(Data("\r\n".utf8))
        if let body { request.append(body) }
        let bytes = request
        return try await blocking { try exchange(bytes, timeout: timeout) }
    }

    private func exchange(_ request: Data, timeout: Int) throws -> (Int, Data) {
        try ensureDirectory(create: false)
        let fd = socket(AF_UNIX, streamSocket, 0)
        guard fd >= 0 else { throw SocketError(code: errno) }
        defer { close(fd) }
        var duration = timeval(tv_sec: timeout, tv_usec: 0)
        let size = socklen_t(MemoryLayout<timeval>.size)
        guard setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &duration, size) == 0,
              setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &duration, size) == 0 else {
            throw SocketError(code: errno)
        }
        #if os(Linux)
        let sendFlags = Int32(MSG_NOSIGNAL)
        #else
        let sendFlags: Int32 = 0
        var enabled: Int32 = 1
        guard setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &enabled, socklen_t(MemoryLayout<Int32>.size)) == 0 else {
            throw SocketError(code: errno)
        }
        #endif
        guard try withAddress({ connect(fd, $0, $1) }) == 0 else { throw SocketError(code: errno) }
        guard verifiedPeer(fd) else { throw SocketError(code: EACCES) }
        #if os(macOS)
        try build.verifyPeer(of: fd)
        #endif
        try request.withUnsafeBytes { bytes in
            var sent = 0
            while sent < bytes.count {
                let count = send(fd, bytes.baseAddress! + sent, bytes.count - sent, sendFlags)
                if count < 0 && errno == EINTR { continue }
                guard count > 0 else { throw SocketError(code: count == 0 ? EPIPE : errno) }
                sent += count
            }
        }
        var response = Data()
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        while true {
            let count = read(fd, &buffer, buffer.count)
            if count < 0 && errno == EINTR { continue }
            guard count >= 0 else { throw SocketError(code: errno) }
            if count == 0 { break }
            response.append(contentsOf: buffer[..<count])
        }
        guard let separator = response.range(of: Data("\r\n\r\n".utf8)),
              let head = String(data: response[..<separator.lowerBound], encoding: .utf8),
              let statusLine = head.components(separatedBy: "\r\n").first,
              let status = statusLine.split(separator: " ").dropFirst().first.flatMap({ Int($0) }) else {
            throw SocketError(code: EPROTO)
        }
        return (status, Data(response[separator.upperBound...]))
    }
}
