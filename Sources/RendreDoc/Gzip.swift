// gzip (RFC 1952) over the Compression framework's raw deflate. A .rendre whose JSON reaches `threshold` is written
// gzipped; every reader takes either form by its first two bytes (1f 8b). Also compiled into the Quick Look
// extensions (scripts/make_app.sh), which read a gzipped file's picture by inflating in chunks.
import Compression
import Foundation

public enum RendreGzip {
    /// The JSON size at which Save writes a .rendre gzipped (the web's RT_GZIP_MIN).
    public static let threshold = 8 << 20

    public struct Corrupt: Error, CustomStringConvertible {
        public let reason: String
        public var description: String { "the gzipped scene is damaged: \(reason)" }
    }

    public static func isGzip(_ d: Data) -> Bool {
        d.count >= 18 && d[d.startIndex] == 0x1f && d[d.startIndex + 1] == 0x8b
    }

    /// One gzip member: header (no name, no time), deflate, CRC-32 and size.
    public static func compress(_ d: Data) -> Data {
        var out = Data([0x1f, 0x8b, 8, 0, 0, 0, 0, 0, 0, 3])
        out.append((try? (d as NSData).compressed(using: .zlib) as Data) ?? Data())
        var t = [UInt8](repeating: 0, count: 8)
        let c = crc32(d), n = UInt32(truncatingIfNeeded: d.count)
        for k in 0 ..< 4 { t[k] = UInt8(truncatingIfNeeded: c >> (8 * k)); t[4 + k] = UInt8(truncatingIfNeeded: n >> (8 * k)) }
        out.append(contentsOf: t)
        return out
    }

    /// Half this computer's memory: the JSON is parsed beside its own text, so a scene past this could not open anyway.
    public static let openLimit = Int(clamping: ProcessInfo.processInfo.physicalMemory / 2)

    /// The whole member inflated, its CRC-32 and size checked; refused once it passes `limit` bytes (a small file can
    /// inflate to a thousand times its size).
    public static func decompress(_ d: Data, limit: Int = openLimit) throws -> Data {
        var out = Data()
        out.reserveCapacity(min(d.count * 6, 1 << 30))
        let r = try inflate(d) {
            guard out.count + $0.count <= limit else { throw Corrupt(reason: "it is larger than this computer can open") }
            out.append($0); return true
        }
        guard r.complete else { throw Corrupt(reason: "it ends early") }
        guard r.crc == r.trailerCRC, UInt32(truncatingIfNeeded: out.count) == r.trailerSize else { throw Corrupt(reason: "its checksum does not match") }
        return out
    }

    /// Inflates in chunks of `chunk` bytes, handing each to `body` until it returns false. `complete` is whether the
    /// deflate stream ended (false when `body` stopped it); `crc` covers what was produced.
    @discardableResult
    public static func inflate(_ d: Data, chunk: Int = 1 << 20, _ body: (Data) throws -> Bool) throws
        -> (complete: Bool, crc: UInt32, trailerCRC: UInt32, trailerSize: UInt32) {
        try d.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            let p = raw.bindMemory(to: UInt8.self)
            let n = p.count
            guard n >= 18, p[0] == 0x1f, p[1] == 0x8b, p[2] == 8 else { throw Corrupt(reason: "it is not gzip") }
            let flg = p[3]
            var i = 10
            if flg & 4 != 0 { guard i + 2 <= n else { throw Corrupt(reason: "its header is cut short") }; i += 2 + Int(p[i]) + Int(p[i + 1]) << 8 }
            for bit in [UInt8(8), 16] where flg & bit != 0 {
                while i < n, p[i] != 0 { i += 1 }
                i += 1
            }
            if flg & 2 != 0 { i += 2 }
            // one member: its CRC-32 and size are the file's last 8 bytes (the inflater would read past the deflate end)
            guard i + 8 < n else { throw Corrupt(reason: "its header is cut short") }
            var s = compression_stream(dst_ptr: UnsafeMutablePointer<UInt8>(bitPattern: 1)!, dst_size: 0,
                                       src_ptr: UnsafePointer<UInt8>(bitPattern: 1)!, src_size: 0, state: nil)
            guard compression_stream_init(&s, COMPRESSION_STREAM_DECODE, COMPRESSION_ZLIB) == COMPRESSION_STATUS_OK else {
                throw Corrupt(reason: "no inflater")
            }
            defer { compression_stream_destroy(&s) }
            let buf = UnsafeMutablePointer<UInt8>.allocate(capacity: chunk)
            defer { buf.deallocate() }
            s.src_ptr = p.baseAddress! + i
            s.src_size = n - i - 8
            var crc: UInt32 = 0xffff_ffff
            while true {
                s.dst_ptr = buf
                s.dst_size = chunk
                let st = compression_stream_process(&s, Int32(COMPRESSION_STREAM_FINALIZE.rawValue))
                guard st != COMPRESSION_STATUS_ERROR else { throw Corrupt(reason: "its deflate data is invalid") }
                let made = chunk - s.dst_size
                if made > 0 {
                    crc = crc32Update(crc, UnsafeBufferPointer(start: buf, count: made))
                    if try !body(Data(bytes: buf, count: made)) { return (false, ~crc, 0, 0) }
                }
                if st == COMPRESSION_STATUS_END { break }
                if made == 0 && s.src_size == 0 { return (false, ~crc, 0, 0) }
            }
            func le(_ k: Int) -> UInt32 { (0 ..< 4).reduce(UInt32(0)) { $0 | UInt32(p[k + $1]) << (8 * $1) } }
            return (true, ~crc, le(n - 8), le(n - 4))
        }
    }

    private static let table: [UInt32] = (0 ..< 256).map { i -> UInt32 in
        var c = UInt32(i)
        for _ in 0 ..< 8 { c = c & 1 != 0 ? 0xedb8_8320 ^ (c >> 1) : c >> 1 }
        return c
    }

    public static func crc32(_ d: Data) -> UInt32 {
        d.withUnsafeBytes { ~crc32Update(0xffff_ffff, $0.bindMemory(to: UInt8.self)) }
    }

    private static func crc32Update(_ c0: UInt32, _ b: UnsafeBufferPointer<UInt8>) -> UInt32 {
        var c = c0
        table.withUnsafeBufferPointer { t in
            for x in b { c = t[Int((c ^ UInt32(x)) & 0xff)] ^ (c >> 8) }
        }
        return c
    }
}
