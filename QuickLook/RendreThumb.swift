import Foundation
import ImageIO

/// The picture a saved .rendre carries for Finder and Quick Look: scene key `thumb`, a PNG data URL the app writes on
/// Save. Found by scanning the file's bytes (a scene can be hundreds of MB of geometry; nothing is parsed): the scene's
/// own key (depth 1, or 2 under a wrapping `rendre`), not a queued render's `thumb` deeper in.
enum RendreThumb {
    static let marker = Array("\"thumb\":\"data:image/png;base64,".utf8)

    static func png(_ url: URL) -> Data? {
        guard let d = try? Data(contentsOf: url, options: .alwaysMapped) else { return nil }
        if RendreGzip.isGzip(d) { return gzipped(d) }
        guard let r = sceneMarker(d) else { return nil }
        let start = r
        guard let end = d[start...].firstIndex(of: UInt8(ascii: "\"")), end - start < 64 << 20 else { return nil }
        return Data(base64Encoded: d.subdata(in: start ..< end), options: .ignoreUnknownCharacters)
    }

    /// A gzipped file's picture: inflated a chunk at a time through `Scan`, stopping at the picture's closing quote.
    static func gzipped(_ d: Data) -> Data? {
        var scan = Scan()
        _ = try? RendreGzip.inflate(d) { chunk in chunk.withUnsafeBytes { !scan.feed($0.bindMemory(to: UInt8.self)) } }
        guard scan.done, let b = scan.picture else { return nil }
        return Data(base64Encoded: Data(b), options: .ignoreUnknownCharacters)
    }

    /// sceneMarker's walk one byte at a time, for input that arrives in pieces: strings skipped (escapes honored),
    /// depth counted outside them, the marker matched from a quote opening at depth 2 or less; then the picture's
    /// bytes to its closing quote.
    struct Scan {
        var depth = 0, inString = false, backslashes = 0, match = -1
        var picture: [UInt8]?
        var done = false

        /// true once the picture is complete, or the file is not worth reading further
        mutating func feed(_ b: UnsafeBufferPointer<UInt8>) -> Bool {
            let m = RendreThumb.marker, q = UInt8(ascii: "\""), bs = UInt8(ascii: "\\")
            for c in b {
                if picture != nil {
                    if c == q { done = true; return true }
                    picture!.append(c)
                    if picture!.count >= 64 << 20 { picture = nil; return true }
                    continue
                }
                if match >= 0 {
                    if c == m[match] { match += 1; if match == m.count { picture = []; match = -1; continue } } else { match = -1 }
                }
                if inString {
                    if c == bs { backslashes += 1 } else { if c == q && backslashes % 2 == 0 { inString = false }; backslashes = 0 }
                } else if c == q {
                    inString = true; backslashes = 0
                    if depth <= 2 && match < 0 { match = 1 }
                } else if c == UInt8(ascii: "{") || c == UInt8(ascii: "[") { depth += 1 }
                else if c == UInt8(ascii: "}") || c == UInt8(ascii: "]") { depth -= 1 }
            }
            return false
        }
    }

    /// The index just past the scene-level marker, or nil. Strings are skipped whole (escapes honored), so a `{` or `[`
    /// inside one does not count.
    static func sceneMarker(_ d: Data) -> Int? {
        let m = marker, q = UInt8(ascii: "\""), bs = UInt8(ascii: "\\")
        return d.withUnsafeBytes { (raw: UnsafeRawBufferPointer) -> Int? in
            guard let p = raw.bindMemory(to: UInt8.self).baseAddress else { return nil }
            let n = raw.count
            var i = 0, depth = 0
            while i < n {
                let c = p[i]
                if c == q {
                    if depth <= 2, i + m.count <= n, memcmp(p + i, m, m.count) == 0 { return i + m.count }
                    // to the closing quote: the next one not escaped (an odd run of backslashes before it escapes it)
                    var j = i + 1
                    while j < n {
                        guard let hit = memchr(p + j, Int32(q), n - j) else { return nil }
                        let k = p.distance(to: hit.assumingMemoryBound(to: UInt8.self))
                        var b = 0
                        while k - 1 - b > i, p[k - 1 - b] == bs { b += 1 }
                        j = k + 1
                        if b % 2 == 0 { break }
                    }
                    i = j
                    continue
                }
                if c == UInt8(ascii: "{") || c == UInt8(ascii: "[") { depth += 1 }
                else if c == UInt8(ascii: "}") || c == UInt8(ascii: "]") { depth -= 1 }
                i += 1
            }
            return nil
        }
    }

    /// The picture decoded no larger than `maxPixel` on its long side; a header claiming more than 8192 on a side is
    /// refused (Save writes ≤ 1024).
    static func image(_ png: Data, maxPixel: Int) -> CGImage? {
        guard let src = CGImageSourceCreateWithData(png as CFData, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
              let w = props[kCGImagePropertyPixelWidth] as? Int, let h = props[kCGImagePropertyPixelHeight] as? Int,
              w > 0, h > 0, w <= 8192, h <= 8192 else { return nil }
        let opts: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceThumbnailMaxPixelSize: min(maxPixel, max(w, h)),
                                     kCGImageSourceCreateThumbnailWithTransform: true]
        return CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary)
    }
}
