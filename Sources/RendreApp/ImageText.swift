import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Text carried inside a JPEG or TIFF still (the recipe, as a PNG carries it in a tEXt chunk): a JPEG COM segment
/// placed after SOI and any APPn segments, and a TIFF's ImageDescription (tag 270).
enum ImageText {
    struct Failure: Error, CustomStringConvertible { let description: String }

    /// A COM segment holds at most 65533 bytes; longer text is split across consecutive COM segments, each starting
    /// with `prefix` (a reader strips it from each and joins them in order).
    static func addJPEGComment(file url: URL, prefix: String, _ text: String) throws {
        var d = try Data(contentsOf: url)
        guard d.count > 4, d[0] == 0xFF, d[1] == 0xD8 else { throw Failure(description: "not a JPEG") }
        var p = 2
        while p + 4 <= d.count, d[p] == 0xFF, (0xE0 ... 0xEF).contains(d[p + 1]) {
            p += 2 + (Int(d[p + 2]) << 8 | Int(d[p + 3]))
        }
        var seg = Data()
        let bytes = Array(text.utf8), head = Array(prefix.utf8), room = 65533 - head.count
        var i = 0
        while i < bytes.count {
            let n = min(room, bytes.count - i), len = head.count + n + 2
            seg.append(contentsOf: [0xFF, 0xFE, UInt8(len >> 8), UInt8(len & 0xFF)])
            seg.append(contentsOf: head)
            seg.append(contentsOf: bytes[i ..< i + n])
            i += n
        }
        d.insert(contentsOf: seg, at: p)
        try d.write(to: url, options: .atomic)
    }

    /// Every COM segment's text, joined in file order.
    static func jpegComment(_ d: Data) -> String {
        var out = Data(), p = 2
        while p + 4 <= d.count, d[p] == 0xFF {
            let m = d[p + 1]
            if m == 0xDA || m == 0xD9 { break }
            let len = Int(d[p + 2]) << 8 | Int(d[p + 3])
            if m == 0xFE, p + 2 + len <= d.count { out.append(d[(p + 4) ..< (p + 2 + len)]) }
            p += 2 + len
        }
        return String(decoding: out, as: UTF8.self)
    }

    /// The TIFF rewritten with its ImageDescription set, the pixels copied untouched.
    static func setTIFFDescription(file url: URL, _ text: String) throws {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil), let type = CGImageSourceGetType(src) else { throw Failure(description: "unreadable TIFF") }
        let meta = CGImageSourceCopyMetadataAtIndex(src, 0, nil).flatMap { CGImageMetadataCreateMutableCopy($0) } ?? CGImageMetadataCreateMutable()
        guard CGImageMetadataSetValueMatchingImageProperty(meta, kCGImagePropertyTIFFDictionary, kCGImagePropertyTIFFImageDescription, text as CFString) else {
            throw Failure(description: "no TIFF description")
        }
        let tmp = url.deletingLastPathComponent().appendingPathComponent(".\(url.lastPathComponent).\(getpid()).part")
        guard let dst = CGImageDestinationCreateWithURL(tmp as CFURL, type, 1, nil) else { throw Failure(description: "no TIFF writer") }
        let opts: [CFString: Any] = [kCGImageDestinationMetadata: meta, kCGImageDestinationMergeMetadata: true]
        var err: Unmanaged<CFError>?
        guard CGImageDestinationCopyImageSource(dst, src, opts as CFDictionary, &err) else {
            try? FileManager.default.removeItem(at: tmp)
            throw Failure(description: "the TIFF could not take its description")
        }
        _ = try FileManager.default.replaceItemAt(url, withItemAt: tmp)
    }

    static func tiffDescription(_ url: URL) -> String? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let p = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
              let t = p[kCGImagePropertyTIFFDictionary] as? [CFString: Any] else { return nil }
        return t[kCGImagePropertyTIFFImageDescription] as? String
    }
}
