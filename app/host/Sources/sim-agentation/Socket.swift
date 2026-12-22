import Foundation
#if canImport(Glibc)
import Glibc
let streamSocket = Int32(SOCK_STREAM.rawValue)
#else
let streamSocket = SOCK_STREAM
#endif

// Plain BSD sockets driven by dispatch sources. Network.framework's listener
// can't bind a port that still has connections in TIME_WAIT, whatever
// allowLocalEndpointReuse says, so restarting the server right after a
// browser was connected failed for half a minute. SO_REUSEADDR doesn't.

struct SocketError: Error, CustomStringConvertible {
    let code: Int32
    var description: String { String(cString: strerror(code)) }
}

final class Listener: @unchecked Sendable {
    private let fd: Int32
    private let source: DispatchSourceRead

    convenience init(port: UInt16, queue: DispatchQueue, accept: @escaping @Sendable (Connection) -> Void) throws {
        try self.init(family: AF_INET, queue: queue, accept: accept) { fd in
            var on: Int32 = 1
            setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &on, socklen_t(MemoryLayout<Int32>.size))
            var address = sockaddr_in()
            #if !os(Linux)
            address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            #endif
            address.sin_family = sa_family_t(AF_INET)
            address.sin_port = port.bigEndian
            address.sin_addr.s_addr = inet_addr("127.0.0.1")
            return withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
            }
        }
    }

    convenience init(ipv6Port: UInt16, queue: DispatchQueue, accept: @escaping @Sendable (Connection) -> Void) throws {
        try self.init(family: AF_INET6, queue: queue, accept: accept) { fd in
            var enabled: Int32 = 1
            let size = socklen_t(MemoryLayout<Int32>.size)
            guard setsockopt(fd, Int32(IPPROTO_IPV6), IPV6_V6ONLY, &enabled, size) == 0 else {
                throw SocketError(code: errno)
            }
            setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &enabled, size)
            var address = sockaddr_in6()
            #if !os(Linux)
            address.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
            #endif
            address.sin6_family = sa_family_t(AF_INET6)
            address.sin6_port = ipv6Port.bigEndian
            address.sin6_addr = in6addr_loopback
            return withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in6>.size)) }
            }
        }
    }

    convenience init(local: LocalAccess, queue: DispatchQueue, accept: @escaping @Sendable (Connection) -> Void) throws {
        try local.ensureDirectory(create: true)
        var previous = stat()
        if lstat(local.path, &previous) == 0 {
            guard previous.st_mode & mode_t(S_IFMT) == mode_t(S_IFSOCK), previous.st_uid == local.owner else {
                throw SocketError(code: EACCES)
            }
            guard unlink(local.path) == 0 else { throw SocketError(code: errno) }
        } else if errno != ENOENT {
            throw SocketError(code: errno)
        }
        try self.init(family: AF_UNIX, queue: queue, local: local, accept: accept) { fd in
            try local.withAddress { bind(fd, $0, $1) }
        }
    }

    private init(
        family: Int32, queue: DispatchQueue, local: LocalAccess? = nil,
        accept: @escaping @Sendable (Connection) -> Void, bindSocket: (Int32) throws -> Int32
    ) throws {
        let fd = socket(family, streamSocket, 0)
        guard fd >= 0 else { throw SocketError(code: errno) }
        do {
            guard try bindSocket(fd) == 0, listen(fd, SOMAXCONN) == 0 else {
                throw SocketError(code: errno)
            }
        } catch {
            close(fd)
            throw error
        }
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
        self.fd = fd
        source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        source.setEventHandler {
            while true {
                let client = acceptConnection(fd)
                guard client >= 0 else { break }
                if let local, !local.verifiedPeer(client) {
                    close(client)
                    continue
                }
                accept(Connection(fd: client, queue: queue))
            }
        }
        source.resume()
    }
}

/// One accepted TCP connection. Every callback runs on `queue`; the methods
/// may be called from any thread.
final class Connection: @unchecked Sendable {
    private let fd: Int32
    private let queue: DispatchQueue
    private let reader: DispatchSourceRead
    private let writer: DispatchSourceWrite
    private var reading = false // the reader is resumed
    private var writing = false // the writer is resumed
    private var onReceive: (@Sendable (Data?, Bool, Error?) -> Void)?
    private var maximumLength = 0
    private var outbox: [(data: Data, done: @Sendable (Error?) -> Void)] = []
    private var written = 0 // bytes of outbox[0] already sent
    private var closed = false

    init(fd: Int32, queue: DispatchQueue) {
        self.fd = fd
        self.queue = queue
        #if os(Linux)
        // Linux has no SO_NOSIGPIPE: a write to a closed peer must fail, not kill us.
        signal(SIGPIPE, SIG_IGN)
        #else
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        #endif
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
        reader = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        writer = DispatchSource.makeWriteSource(fileDescriptor: fd, queue: queue)
        // The handlers keep the connection alive until it's cancelled, as
        // Network.framework does; the fd closes once both sources are done.
        let group = DispatchGroup()
        group.enter(); group.enter()
        reader.setCancelHandler { group.leave() }
        writer.setCancelHandler { group.leave() }
        group.notify(queue: queue) { close(fd) }
        reader.setEventHandler { self.readable() }
        writer.setEventHandler { self.flush() }
    }

    /// Calls `completion` once with the next bytes (up to `maximumLength`),
    /// or with `done` at the end of the stream.
    func receive(maximumLength: Int, completion: @escaping @Sendable (Data?, Bool, Error?) -> Void) {
        queue.async {
            guard !self.closed else { return }
            self.onReceive = completion
            self.maximumLength = maximumLength
            if !self.reading { self.reading = true; self.reader.resume() }
        }
    }

    /// Queues `data`; `completion` runs once it is all handed to the kernel.
    func send(_ data: Data, completion: @escaping @Sendable (Error?) -> Void = { _ in }) {
        queue.async {
            guard !self.closed else { return completion(SocketError(code: ECANCELED)) }
            self.outbox.append((data, completion))
            self.flush()
        }
    }

    var peerPort: UInt16? {
        var address = sockaddr_storage()
        var length = socklen_t(MemoryLayout<sockaddr_storage>.size)
        return withUnsafeMutablePointer(to: &address) { storage in
            let found = storage.withMemoryRebound(to: sockaddr.self, capacity: 1) { getpeername(fd, $0, &length) }
            guard found == 0 else { return nil }
            switch Int32(storage.pointee.ss_family) {
            case AF_INET: return storage.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { UInt16(bigEndian: $0.pointee.sin_port) }
            case AF_INET6: return storage.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { UInt16(bigEndian: $0.pointee.sin6_port) }
            default: return nil
            }
        }
    }

    /// Bytes in the kernel's send buffer: not sent yet, or sent and not yet
    /// acknowledged by the peer. On a connection slower than the stream it
    /// grows; on this Mac it drains as fast as it fills.
    var kernelQueued: Int {
        var count: Int32 = 0
        #if os(Linux)
        return ioctl(fd, UInt(TIOCOUTQ), &count) == 0 ? Int(count) : 0
        #else
        var length = socklen_t(MemoryLayout<Int32>.size)
        return getsockopt(fd, SOL_SOCKET, SO_NWRITE, &count, &length) == 0 ? Int(count) : 0
        #endif
    }

    /// Closes after whatever was already handed to the kernel is sent.
    func cancel() {
        queue.async {
            guard !self.closed else { return }
            self.closed = true
            self.onReceive = nil
            let pending = self.outbox
            self.outbox = []
            for item in pending { item.done(SocketError(code: ECANCELED)) }
            // A source must be resumed for its cancel handler to run.
            self.reader.cancel()
            if !self.reading { self.reader.resume() }
            self.writer.cancel()
            if !self.writing { self.writer.resume() }
        }
    }

    private func readable() {
        guard let completion = onReceive else { return }
        var buffer = [UInt8](repeating: 0, count: max(1, min(maximumLength, Int(reader.data))))
        let count = read(fd, &buffer, buffer.count)
        if count < 0 && (errno == EAGAIN || errno == EINTR) { return }
        onReceive = nil
        reading = false
        reader.suspend()
        if count > 0 {
            completion(Data(buffer[..<count]), false, nil)
        } else {
            completion(nil, true, count < 0 ? SocketError(code: errno) : nil)
        }
    }

    private func flush() {
        while let (data, done) = outbox.first {
            if data.isEmpty {
                outbox.removeFirst()
                done(nil)
                continue
            }
            let count = data.withUnsafeBytes { bytes in
                write(fd, bytes.baseAddress! + written, data.count - written)
            }
            if count < 0 {
                if errno == EAGAIN || errno == EINTR {
                    if !writing { writing = true; writer.resume() }
                    return
                }
                let error = SocketError(code: errno)
                let pending = outbox
                outbox = []
                written = 0
                for item in pending { item.done(error) }
                break
            }
            written += count
            if written == data.count {
                outbox.removeFirst()
                written = 0
                done(nil)
            }
        }
        if writing && !closed { writing = false; writer.suspend() }
    }
}

/// accept(2), which the platform module names differently.
private func acceptConnection(_ fd: Int32) -> Int32 {
    #if os(Linux)
    Glibc.accept(fd, nil, nil)
    #else
    Darwin.accept(fd, nil, nil)
    #endif
}
