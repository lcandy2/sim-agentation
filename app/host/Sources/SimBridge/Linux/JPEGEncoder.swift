#if os(Linux)
import Foundation
import Glibc

/// JPEG from BGRA frames with libjpeg-turbo's TurboJPEG library, loaded at
/// runtime as the macOS side loads Apple's frameworks: no build dependency,
/// only the runtime package (Debian and Ubuntu: `libturbojpeg0`; Fedora:
/// `turbojpeg`). SIM_AGENTATION_TURBOJPEG names the library when it's
/// somewhere else.
public final class JPEGEncoder: @unchecked Sendable {
    private typealias Init = @convention(c) () -> OpaquePointer?
    private typealias Compress = @convention(c) (
        OpaquePointer?, UnsafePointer<UInt8>?, Int32, Int32, Int32, Int32,
        UnsafeMutablePointer<UnsafeMutablePointer<UInt8>?>?, UnsafeMutablePointer<UInt>?, Int32, Int32, Int32
    ) -> Int32
    private typealias Free = @convention(c) (UnsafeMutablePointer<UInt8>?) -> Void
    private typealias Destroy = @convention(c) (OpaquePointer?) -> Int32
    private typealias ErrorString = @convention(c) (OpaquePointer?) -> UnsafeMutablePointer<CChar>?

    private struct Library: @unchecked Sendable {
        let initCompress: Init
        let compress: Compress
        let free: Free
        let destroy: Destroy
        let errorString: ErrorString?
    }

    private static let library: Library? = {
        var names = ["libturbojpeg.so.0", "libturbojpeg.so"]
        if let path = ProcessInfo.processInfo.environment["SIM_AGENTATION_TURBOJPEG"], !path.isEmpty { names.insert(path, at: 0) }
        guard let handle = names.lazy.compactMap({ dlopen($0, RTLD_NOW) }).first else { return nil }
        func symbol<T>(_ name: String, _: T.Type) -> T? {
            dlsym(handle, name).map { unsafeBitCast($0, to: T.self) }
        }
        guard let initCompress = symbol("tjInitCompress", Init.self),
              let compress = symbol("tjCompress2", Compress.self),
              let free = symbol("tjFree", Free.self),
              let destroy = symbol("tjDestroy", Destroy.self)
        else { return nil }
        return Library(initCompress: initCompress, compress: compress, free: free, destroy: destroy,
                       errorString: symbol("tjGetErrorStr2", ErrorString.self))
    }()

    /// Why there is no encoder, or nil when there is one.
    public static var unavailable: String? {
        library == nil ? "libturbojpeg isn't installed (Debian and Ubuntu: apt install libturbojpeg0)" : nil
    }

    private let quality: Int32
    private let lock = NSLock()
    private var handle: OpaquePointer?

    /// `quality` from 0 to 1, as on macOS.
    public init(quality: Double) {
        self.quality = Int32(max(1, min(100, (quality * 100).rounded())))
    }

    deinit {
        if let handle, let library = Self.library { _ = library.destroy(handle) }
    }

    /// One frame of BGRA rows `stride` bytes apart, as a JPEG.
    public func encode(_ pixels: Data, width: Int, height: Int, stride: Int) -> Data? {
        guard let library = Self.library else { return nil }
        return lock.withLock {
            if handle == nil { handle = library.initCompress() }
            guard let handle else { return nil }
            var output: UnsafeMutablePointer<UInt8>?
            var size: UInt = 0
            let status = pixels.withUnsafeBytes { raw in
                library.compress(handle, raw.bindMemory(to: UInt8.self).baseAddress, Int32(width), Int32(stride), Int32(height),
                                 3 /* TJPF_BGRX */, &output, &size, 2 /* TJSAMP_420 */, quality, 2048 /* TJFLAG_FASTDCT */)
            }
            defer { if let output { library.free(output) } }
            guard status == 0, let output else {
                if let message = library.errorString?(handle) {
                    FileHandle.standardError.write(Data("sim-agentation: jpeg: \(String(cString: message))\n".utf8))
                }
                return nil
            }
            return Data(bytes: output, count: Int(size))
        }
    }
}

/// Frames made smaller by a whole number: each pixel the mean of a
/// `factor` × `factor` block, the stream's `set_scale`.
public enum FrameScaler {
    public static func scale(_ frame: RingFrame, by factor: Int) -> (pixels: Data, width: Int, height: Int, stride: Int) {
        guard factor > 1 else { return (frame.pixels, frame.width, frame.height, frame.stride) }
        let width = frame.width / factor, height = frame.height / factor
        let stride = width * 4
        var out = Data(count: stride * height)
        let n = UInt32(factor * factor)
        frame.pixels.withUnsafeBytes { src in
            out.withUnsafeMutableBytes { dst in
                let s = src.bindMemory(to: UInt8.self).baseAddress!
                let d = dst.bindMemory(to: UInt8.self).baseAddress!
                for y in 0..<height {
                    for x in 0..<width {
                        var b: UInt32 = 0, g: UInt32 = 0, r: UInt32 = 0
                        for dy in 0..<factor {
                            var p = s + (y * factor + dy) * frame.stride + x * factor * 4
                            for _ in 0..<factor {
                                b += UInt32(p[0]); g += UInt32(p[1]); r += UInt32(p[2])
                                p += 4
                            }
                        }
                        let q = d + y * stride + x * 4
                        q[0] = UInt8(b / n); q[1] = UInt8(g / n); q[2] = UInt8(r / n); q[3] = 255
                    }
                }
            }
        }
        return (out, width, height, stride)
    }
}
#endif
