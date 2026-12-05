import Compression
import Foundation

/// The scene recipe a movie carries (the web's rtBuildMovieRecipe container): gzip'd JSON in a 'uuid' box whose
/// extended type is the 16 ASCII bytes RENDRE-MOVIE-v01, inside moov > udta. The web reads it back from the first
/// udta in moov, so the box joins an existing udta rather than adding a second.
public enum MovieRecipe {
    public static let uuid = Array("RENDRE-MOVIE-v01".utf8)

    // MARK: gzip

    private static let crcTable: [UInt32] = (0 ..< 256).map { n -> UInt32 in
        var c = UInt32(n)
        for _ in 0 ..< 8 { c = c & 1 != 0 ? 0xEDB8_8320 ^ (c >> 1) : c >> 1 }
        return c
    }
    static func crc32(_ d: Data) -> UInt32 {
        var c: UInt32 = 0xFFFF_FFFF
        for b in d { c = crcTable[Int((c ^ UInt32(b)) & 0xFF)] ^ (c >> 8) }
        return c ^ 0xFFFF_FFFF
    }

    /// RFC 1952: a 10-byte header, raw DEFLATE (NSData's .zlib is RFC 1951), CRC-32 and size, little-endian.
    public static func gzip(_ d: Data) throws -> Data {
        let body = try (d as NSData).compressed(using: .zlib) as Data
        var out = Data([0x1F, 0x8B, 8, 0, 0, 0, 0, 0, 0, 3])
        out.append(body)
        for v in [crc32(d), UInt32(truncatingIfNeeded: d.count)] { for i in 0 ..< 4 { out.append(UInt8((v >> (8 * UInt32(i))) & 0xFF)) } }
        return out
    }

    /// The recipe's JSON, at most this many bytes once inflated.
    public static let inflateLimit = 512 << 20

    /// RFC 1952, every optional header field bounded by the bytes before the 8-byte trailer; the inflated length must
    /// match the trailer's size and stay under inflateLimit.
    public static func gunzip(_ g: Data) throws -> Data {
        let b = [UInt8](g)
        guard b.count > 18, b[0] == 0x1F, b[1] == 0x8B, b[2] == 8 else { throw MovieError("not gzip") }
        let end = b.count - 8
        var p = 10
        let flg = b[3]
        func skipZero() throws { while p < end && b[p] != 0 { p += 1 }; guard p < end else { throw MovieError("gzip header runs past its data") }; p += 1 }
        if flg & 4 != 0 { guard p + 2 <= end else { throw MovieError("gzip header runs past its data") }; p += 2 + (Int(b[p]) | Int(b[p + 1]) << 8) }
        if flg & 8 != 0 { try skipZero() }
        if flg & 16 != 0 { try skipZero() }
        if flg & 2 != 0 { p += 2 }
        guard p <= end else { throw MovieError("gzip header runs past its data") }
        let size = (0 ..< 4).reduce(0) { $0 | Int(b[end + 4 + $1]) << (8 * $1) }
        guard size <= inflateLimit else { throw MovieError("recipe larger than Rendre reads") }
        let out = try inflate(Array(b[p ..< end]), limit: inflateLimit)
        guard out.count & 0xFFFF_FFFF == size else { throw MovieError("gzip size does not match its trailer") }
        return out
    }

    /// Raw DEFLATE, streamed: stops with an error past `limit` bytes instead of growing without bound.
    static func inflate(_ src: [UInt8], limit: Int) throws -> Data {
        var st = compression_stream(dst_ptr: UnsafeMutablePointer<UInt8>(bitPattern: 1)!, dst_size: 0,
                                    src_ptr: UnsafePointer<UInt8>(bitPattern: 1)!, src_size: 0, state: nil)
        guard compression_stream_init(&st, COMPRESSION_STREAM_DECODE, COMPRESSION_ZLIB) == COMPRESSION_STATUS_OK else { throw MovieError("inflate") }
        defer { compression_stream_destroy(&st) }
        var out = Data()
        let chunk = 1 << 16
        var buf = [UInt8](repeating: 0, count: chunk)
        return try src.withUnsafeBufferPointer { sp in
            st.src_ptr = sp.baseAddress ?? UnsafePointer<UInt8>(bitPattern: 1)!; st.src_size = sp.count
            while true {
                let status = buf.withUnsafeMutableBufferPointer { bp -> compression_status in
                    st.dst_ptr = bp.baseAddress!; st.dst_size = chunk
                    return compression_stream_process(&st, Int32(COMPRESSION_STREAM_FINALIZE.rawValue))
                }
                out.append(contentsOf: buf[0 ..< chunk - st.dst_size])
                guard out.count <= limit else { throw MovieError("recipe larger than Rendre reads") }
                switch status {
                case COMPRESSION_STATUS_END: return out
                case COMPRESSION_STATUS_OK: if st.src_size == 0 && st.dst_size == chunk { throw MovieError("gzip data ends early") }
                default: throw MovieError("gzip data is damaged")
                }
            }
        }
    }

    // MARK: boxes

    struct Box { var type: String; var start: Int; var dataStart: Int; var end: Int }

    static func boxes(_ b: [UInt8], _ from: Int, _ to: Int) -> [Box] {
        var out: [Box] = [], p = from
        while p + 8 <= to {
            var size = Int(b[p]) << 24 | Int(b[p + 1]) << 16 | Int(b[p + 2]) << 8 | Int(b[p + 3])
            let type = String(bytes: b[p + 4 ..< p + 8], encoding: .ascii) ?? "????"
            var head = 8
            if size == 1, p + 16 <= to {
                let big = (0 ..< 8).reduce(UInt64(0)) { $0 << 8 | UInt64(b[p + 8 + $1]) }
                guard big <= UInt64(to - p) else { break }
                size = Int(big); head = 16
            }
            else if size == 0 { size = to - p }
            guard size >= head, size <= to - p else { break }
            out.append(Box(type: type, start: p, dataStart: p + head, end: p + size))
            p += size
        }
        return out
    }

    private static func put32(_ b: inout [UInt8], _ at: Int, _ v: Int) {
        b[at] = UInt8(v >> 24 & 255); b[at + 1] = UInt8(v >> 16 & 255); b[at + 2] = UInt8(v >> 8 & 255); b[at + 3] = UInt8(v & 255)
    }

    /// Every chunk offset (stco, co64) under moov moved by `by` when the media data sits after moov.
    private static func shiftOffsets(_ b: inout [UInt8], _ from: Int, _ to: Int, after: Int, by: Int) {
        for x in boxes(b, from, to) {
            switch x.type {
            case "trak", "mdia", "minf", "stbl": shiftOffsets(&b, x.dataStart, x.end, after: after, by: by)
            case "stco" where x.end - x.dataStart >= 8:
                let n = min(Int(b[x.dataStart + 4]) << 24 | Int(b[x.dataStart + 5]) << 16 | Int(b[x.dataStart + 6]) << 8 | Int(b[x.dataStart + 7]), (x.end - x.dataStart - 8) / 4)
                for i in 0 ..< n {
                    let at = x.dataStart + 8 + i * 4
                    let v = Int(b[at]) << 24 | Int(b[at + 1]) << 16 | Int(b[at + 2]) << 8 | Int(b[at + 3])
                    if v > after { put32(&b, at, v + by) }
                }
            case "co64" where x.end - x.dataStart >= 8:
                let n = min(Int(b[x.dataStart + 4]) << 24 | Int(b[x.dataStart + 5]) << 16 | Int(b[x.dataStart + 6]) << 8 | Int(b[x.dataStart + 7]), (x.end - x.dataStart - 8) / 8)
                for i in 0 ..< n {
                    let at = x.dataStart + 8 + i * 8
                    var v = 0
                    for k in 0 ..< 8 { v = v << 8 | Int(b[at + k]) }
                    if v > after { v += by; for k in 0 ..< 8 { b[at + k] = UInt8(v >> (8 * (7 - k)) & 255) } }
                }
            default: break
            }
        }
    }

    /// The movie with `payload` in moov > udta > uuid; every box and offset after the insertion moved by its size.
    public static func inject(_ movie: Data, payload: Data) throws -> Data {
        var b = [UInt8](movie)
        guard let moov = boxes(b, 0, b.count).first(where: { $0.type == "moov" }) else { throw MovieError("no moov box") }
        var u = [UInt8](repeating: 0, count: 8)
        put32(&u, 0, 8 + 16 + payload.count)
        u.replaceSubrange(4 ..< 8, with: Array("uuid".utf8))
        u += uuid + [UInt8](payload)
        let udta = boxes(b, moov.dataStart, moov.end).first { $0.type == "udta" }
        let insert: [UInt8], at: Int
        if let udta {
            insert = u; at = udta.end
            put32(&b, udta.start, udta.end - udta.start + u.count)
        } else {
            var head = [UInt8](repeating: 0, count: 8)
            put32(&head, 0, 8 + u.count)
            head.replaceSubrange(4 ..< 8, with: Array("udta".utf8))
            insert = head + u; at = moov.end
        }
        put32(&b, moov.start, moov.end - moov.start + insert.count)
        shiftOffsets(&b, moov.dataStart, moov.end, after: at, by: insert.count)
        b.insert(contentsOf: insert, at: at)
        return Data(b)
    }

    /// The payload a movie carries in either container, the hinted one tried first (a renamed file still reads).
    public static func read(_ movie: Data, webmFirst: Bool) -> Data? {
        webmFirst ? (readWebM(movie) ?? read(movie)) : (read(movie) ?? readWebM(movie))
    }

    static let webmName = Array("rendre-recipe.json.gz".utf8)

    /// The web's WebM home (_rtWebmReadRecipe): a top-level Attachments element (1941A469) appended after the muxed
    /// stream and running exactly to the end of the file, holding one AttachedFile named rendre-recipe.json.gz; its
    /// FileData is the payload. Scanned from the end, so a match inside compressed video data that does not run to
    /// the end is passed over.
    public static func readWebM(_ movie: Data) -> Data? {
        let b = [UInt8](movie), n = b.count
        guard n >= 5 else { return nil }
        func vint(_ at: Int) -> (len: Int, value: Int)? {
            guard at < n else { return nil }
            let first = b[at]; var len = 1, m: UInt8 = 0x80
            while m > 0 && first & m == 0 { m >>= 1; len += 1 }
            guard len <= 8, at + len <= n else { return nil }
            var v = Int(first & (0xFF >> UInt8(len)))
            for k in 1 ..< len { v = v << 8 | Int(b[at + k]) }
            return (len, v)
        }
        func children(_ from: Int, _ to: Int) -> [(id: [UInt8], data: Range<Int>)] {
            var out: [([UInt8], Range<Int>)] = [], p = from
            while p < to {
                var idLen = 1, m: UInt8 = 0x80
                while m > 0 && b[p] & m == 0 { m >>= 1; idLen += 1 }
                guard idLen <= 4, p + idLen < to, let s = vint(p + idLen) else { break }
                let start = p + idLen + s.len, end = start + s.value
                guard end <= to else { break }
                out.append((Array(b[p ..< p + idLen]), start ..< end)); p = end
            }
            return out
        }
        var i = n - 5
        while i >= 0 {
            defer { i -= 1 }
            guard b[i] == 0x19, b[i + 1] == 0x41, b[i + 2] == 0xA4, b[i + 3] == 0x69, let s = vint(i + 4), i + 4 + s.len + s.value == n else { continue }
            for af in children(i + 4 + s.len, n) where af.id == [0x61, 0xA7] {
                let kids = children(af.data.lowerBound, af.data.upperBound)
                guard let fn = kids.first(where: { $0.id == [0x46, 0x6E] }), Array(b[fn.data]) == webmName,
                      let fd = kids.first(where: { $0.id == [0x46, 0x5C] }) else { continue }
                return Data(b[fd.data])
            }
        }
        return nil
    }

    /// The payload an MP4 or QuickTime movie carries, nil when it carries none.
    public static func read(_ movie: Data) -> Data? {
        let b = [UInt8](movie)
        guard let moov = boxes(b, 0, b.count).first(where: { $0.type == "moov" }) else { return nil }
        for udta in boxes(b, moov.dataStart, moov.end) where udta.type == "udta" {
            for x in boxes(b, udta.dataStart, udta.end) where x.type == "uuid" && x.end - x.dataStart >= 16 && Array(b[x.dataStart ..< x.dataStart + 16]) == uuid {
                return Data(b[x.dataStart + 16 ..< x.end])
            }
        }
        return nil
    }
}
