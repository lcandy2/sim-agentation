#if os(Linux)
import CAVCodec
import Foundation

/// H.264 or HEVC from frame-ring frames, through libavcodec (see CAVCodec):
/// VA-API on the GPU when it has an encoder, else x264 or x265. What comes
/// out is what the page's VideoDecoder takes, as VideoToolbox gives it on
/// macOS: an avcC or hvcC description and length-prefixed NAL units.
///
/// SIM_AGENTATION_VAAPI=0 keeps it on the CPU; SIM_AGENTATION_VAAPI_DEVICE
/// names the render node (default: the first).
public final class VideoEncoder: @unchecked Sendable {
    public enum Codec: Sendable { case h264, hevc }

    public struct Encoded: Sendable {
        /// avcC or hvcC, when it changed (the first keyframe, a new size).
        public let description: Data?
        public let data: Data
        public let isKeyframe: Bool
    }

    public struct OpenError: Error, CustomStringConvertible {
        public let description: String
    }

    public let codec: Codec
    public let width: Int
    public let height: Int
    private let encoder: OpaquePointer
    private var parameterSets: [UInt8: [UInt8]] = [:]
    private var lastDescription: Data?

    /// The encoder libavcodec picked: "h264_vaapi", "libx264", …
    public var name: String { String(cString: cav_name(encoder)) }

    public init(codec: Codec, width: Int, height: Int, fps: Int, bitrate: Int) throws {
        let env = ProcessInfo.processInfo.environment
        let hardware: Int32 = env["SIM_AGENTATION_VAAPI"] == "0" ? 0 : 1
        let device = env["SIM_AGENTATION_VAAPI_DEVICE"].flatMap { $0.isEmpty ? nil : $0 }
        var error = [CChar](repeating: 0, count: 512)
        let opened: OpaquePointer? = error.withUnsafeMutableBufferPointer { buffer in
            if let device {
                return device.withCString {
                    cav_open(codec == .hevc ? 1 : 0, Int32(width), Int32(height), Int32(fps), Int32(bitrate), hardware, $0,
                             buffer.baseAddress, Int32(buffer.count))
                }
            }
            return cav_open(codec == .hevc ? 1 : 0, Int32(width), Int32(height), Int32(fps), Int32(bitrate), hardware, nil,
                            buffer.baseAddress, Int32(buffer.count))
        }
        guard let opened else {
            let message = error.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }
            throw OpenError(description: String(decoding: message, as: UTF8.self))
        }
        self.codec = codec
        self.width = width
        self.height = height
        self.encoder = opened
    }

    deinit { cav_close(encoder) }

    public struct EncodeError: Error {}

    /// The frame scaled to this encoder's size, or nil when the encoder is
    /// still holding it.
    public func encode(_ frame: RingFrame, keyframe: Bool) throws -> Encoded? {
        var out: UnsafePointer<UInt8>?
        var size: Int32 = 0
        var isKey: Int32 = 0
        let status = frame.pixels.withUnsafeBytes { raw in
            cav_encode(encoder, raw.bindMemory(to: UInt8.self).baseAddress, Int32(frame.width), Int32(frame.height),
                       Int32(frame.stride), keyframe ? 1 : 0, &out, &size, &isKey)
        }
        if status < 0 { throw EncodeError() }
        guard status == 1, let out else { return nil }
        return package(UnsafeBufferPointer(start: out, count: Int(size)), isKeyframe: isKey != 0)
    }

    // MARK: - Annex B to length-prefixed

    private func package(_ annexB: UnsafeBufferPointer<UInt8>, isKeyframe: Bool) -> Encoded {
        var data = Data(capacity: annexB.count + 16)
        for nal in Self.units(annexB) {
            guard let type = nalType(nal) else { continue }
            if isParameterSet(type) {
                parameterSets[type] = codec == .hevc && type == 33 ? Self.cropped(Array(nal), width: width, height: height) : Array(nal)
                continue
            }
            if isDelimiter(type) { continue }
            var length = UInt32(nal.count).bigEndian
            withUnsafeBytes(of: &length) { data.append(contentsOf: $0) }
            data.append(contentsOf: nal)
        }
        var description: Data?
        if let record = record(), record != lastDescription {
            lastDescription = record
            description = record
        }
        return Encoded(description: description, data: data, isKeyframe: isKeyframe)
    }

    /// The NAL units between start codes.
    private static func units(_ bytes: UnsafeBufferPointer<UInt8>) -> [ArraySlice<UInt8>] {
        var starts: [(code: Int, payload: Int)] = []
        var i = 0
        while i + 2 < bytes.count {
            if bytes[i] == 0, bytes[i + 1] == 0, bytes[i + 2] == 1 {
                let code = i > 0 && bytes[i - 1] == 0 ? i - 1 : i
                starts.append((code, i + 3))
                i += 3
            } else {
                i += 1
            }
        }
        let array = Array(bytes)
        return starts.enumerated().map { n, start in
            let end = n + 1 < starts.count ? starts[n + 1].code : array.count
            return array[start.payload..<max(start.payload, end)]
        }.filter { !$0.isEmpty }
    }

    private func nalType(_ nal: ArraySlice<UInt8>) -> UInt8? {
        guard let first = nal.first else { return nil }
        return codec == .h264 ? first & 0x1F : (first >> 1) & 0x3F
    }

    private func isParameterSet(_ type: UInt8) -> Bool {
        codec == .h264 ? type == 7 || type == 8 : type == 32 || type == 33 || type == 34
    }

    private func isDelimiter(_ type: UInt8) -> Bool { codec == .h264 ? type == 9 : type == 35 }

    private func record() -> Data? {
        codec == .h264 ? avcC() : hvcC()
    }

    /// AVCDecoderConfigurationRecord (ISO/IEC 14496-15 5.3.3).
    private func avcC() -> Data? {
        guard let sps = parameterSets[7], let pps = parameterSets[8], sps.count >= 4 else { return nil }
        var out: [UInt8] = [1, sps[1], sps[2], sps[3], 0xFF, 0xE1]
        out += Self.u16(sps.count) + sps
        out += [1] + Self.u16(pps.count) + pps
        return Data(out)
    }

    /// HEVCDecoderConfigurationRecord (ISO/IEC 14496-15 8.3.3), its profile,
    /// tier, level, chroma format and bit depths read from the SPS.
    private func hvcC() -> Data? {
        guard let vps = parameterSets[32], let sps = parameterSets[33], let pps = parameterSets[34] else { return nil }
        let rbsp = Self.unescape(sps)
        // 2 bytes of NAL header, 1 of ids and sub-layer count, then 12 of
        // general profile_tier_level.
        guard rbsp.count >= 15 else { return nil }
        let ptl = Array(rbsp[3..<15])
        var chroma = 1, lumaDepth = 0, chromaDepth = 0
        if (rbsp[2] >> 1) & 0x07 == 0 { // no sub-layers: the fields follow directly
            var bits = BitReader(Array(rbsp[15...]))
            _ = bits.ue() // sps_seq_parameter_set_id
            chroma = bits.ue()
            if chroma == 3 { _ = bits.bit() }
            _ = bits.ue(); _ = bits.ue() // width, height
            if bits.bit() == 1 { for _ in 0..<4 { _ = bits.ue() } } // conformance window
            lumaDepth = bits.ue()
            chromaDepth = bits.ue()
        }
        var out: [UInt8] = [1]
        out += ptl[0..<12] // profile space, tier, profile; compatibility; constraints; level
        out += [0xF0, 0x00, 0xFC]
        out += [0xFC | UInt8(chroma & 3), 0xF8 | UInt8(lumaDepth & 7), 0xF8 | UInt8(chromaDepth & 7)]
        out += [0, 0, 0x0F, 3] // frame rate unknown; one temporal layer, nested; 4-byte lengths; 3 arrays
        for (type, nal) in [(UInt8(32), vps), (33, sps), (34, pps)] {
            out += [0x80 | type] + Self.u16(1) + Self.u16(nal.count) + nal
        }
        return Data(out)
    }

    /// The HEVC SPS with a conformance window that crops the picture to
    /// `width` x `height`. Mesa's VA-API encoder (radeonsi, with ffmpeg 7.1)
    /// codes the picture 64 wide and 16 high but crops it as if it were 8 by
    /// 8, so 804 x 1748 decodes as 828 x 1756 with padding on the right. The
    /// frames carry no SPS of their own (they go in the description), so
    /// this one is what the decoder uses. Unchanged when it is right already
    /// or has sub-layers.
    static func cropped(_ sps: [UInt8], width: Int, height: Int) -> [UInt8] {
        let rbsp = unescape(sps)
        guard rbsp.count > 15, (rbsp[2] >> 1) & 0x07 == 0 else { return sps }
        var bits = BitReader(rbsp)
        var out = BitWriter()
        for _ in 0..<(15 * 8) { out.put(bits.bit()) } // NAL header, ids, profile_tier_level
        let id = bits.ue(), chroma = bits.ue()
        out.ue(id); out.ue(chroma)
        if chroma == 3 { out.put(bits.bit()) }
        let codedWidth = bits.ue(), codedHeight = bits.ue()
        var window = [0, 0, 0, 0]
        if bits.bit() == 1 { window = (0..<4).map { _ in bits.ue() } }
        let (subWidth, subHeight) = chroma == 1 ? (2, 2) : chroma == 2 ? (2, 1) : (1, 1)
        let shown = (codedWidth - (window[0] + window[1]) * subWidth, codedHeight - (window[2] + window[3]) * subHeight)
        let right = codedWidth - width, bottom = codedHeight - height
        guard shown != (width, height), right >= 0, bottom >= 0, right % subWidth == 0, bottom % subHeight == 0 else { return sps }
        out.ue(codedWidth); out.ue(codedHeight)
        out.put(1)
        for offset in [0, right / subWidth, 0, bottom / subHeight] { out.ue(offset) }
        // The rest as it was, up to the stop bit.
        let end = rbsp.count * 8 - (rbsp.last.map { $0.trailingZeroBitCount + 1 } ?? 0)
        while bits.position < end { out.put(bits.bit()) }
        out.put(1)
        while out.count % 8 != 0 { out.put(0) }
        return escape(out.bytes)
    }

    /// Emulation prevention bytes put back.
    private static func escape(_ rbsp: [UInt8]) -> [UInt8] {
        var out: [UInt8] = []
        out.reserveCapacity(rbsp.count + 8)
        var zeros = 0
        for byte in rbsp {
            if zeros >= 2 && byte <= 3 { out.append(3); zeros = 0 }
            zeros = byte == 0 ? zeros + 1 : 0
            out.append(byte)
        }
        return out
    }

    private struct BitWriter {
        var bytes: [UInt8] = []
        var count = 0

        mutating func put(_ bit: Int) {
            if count % 8 == 0 { bytes.append(0) }
            if bit != 0 { bytes[bytes.count - 1] |= 0x80 >> UInt8(count % 8) }
            count += 1
        }

        /// Exp-Golomb, unsigned.
        mutating func ue(_ value: Int) {
            let code = value + 1
            let length = Int.bitWidth - code.leadingZeroBitCount
            for _ in 0..<(length - 1) { put(0) }
            for i in stride(from: length - 1, through: 0, by: -1) { put((code >> i) & 1) }
        }
    }

    private static func u16(_ n: Int) -> [UInt8] { [UInt8((n >> 8) & 0xFF), UInt8(n & 0xFF)] }

    /// RBSP: emulation prevention bytes (00 00 03) dropped.
    private static func unescape(_ nal: [UInt8]) -> [UInt8] {
        var out: [UInt8] = []
        out.reserveCapacity(nal.count)
        var zeros = 0
        for byte in nal {
            if zeros >= 2 && byte == 3 { zeros = 0; continue }
            zeros = byte == 0 ? zeros + 1 : 0
            out.append(byte)
        }
        return out
    }

    private struct BitReader {
        let bytes: [UInt8]
        var position = 0
        init(_ bytes: [UInt8]) { self.bytes = bytes }

        mutating func bit() -> Int {
            guard position / 8 < bytes.count else { return 0 }
            let value = Int(bytes[position / 8] >> (7 - UInt8(position % 8))) & 1
            position += 1
            return value
        }

        /// Exp-Golomb, unsigned.
        mutating func ue() -> Int {
            var zeros = 0
            while bit() == 0 && zeros < 32 && position / 8 < bytes.count { zeros += 1 }
            var value = 0
            for _ in 0..<zeros { value = value << 1 | bit() }
            return (1 << zeros) - 1 + value
        }
    }
}
#endif
