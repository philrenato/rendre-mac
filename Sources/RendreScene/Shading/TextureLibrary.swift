// The scene's image textures (the web's rt.texLib): each picture kept as the data URL the .rendre file carries,
// resampled to one 1024² layer of matTex (rgba8unorm-srgb, t20) with its mip chain. _rtTexPixels and _rtTexMips,
// in the same arithmetic: linear-light averaging when shrinking, bilinear when enlarging, alpha 255.
import Foundation
import CoreGraphics
import ImageIO
import RendreDoc

public struct TextureEntry: Sendable {
    public let id: String
    public let name: String
    /// The picture as it arrived, a data: URL.
    public let data: String
    public let aspect: Double
    /// Level 0 is size² RGBA; each next level halves to 1×1.
    public let mips: [[UInt8]]
    /// A roughness or normal map: data, resampled and mipped on its stored values (a picture is in linear light).
    public let map: Bool

    public init(id: String, name: String, data: String, aspect: Double, mips: [[UInt8]], map: Bool = false) {
        self.id = id; self.name = name; self.data = data; self.aspect = aspect; self.mips = mips; self.map = map
    }

    /// rtTexSerialize's record, with `map` when it is one (the web reads past it).
    public var json: JSON {
        var o = JSONObject()
        o["id"] = .string(id); o["name"] = .string(name); o["data"] = .string(data); o["aspect"] = .num(aspect)
        if map { o["map"] = .bool(true) }
        return .object(o)
    }
}

public enum TextureLibrary {
    public static let size = 1024
    public static var mipCount: Int { Int(log2(Double(size))) + 1 }

    /// _rtS2L: Float32 per sRGB byte.
    static let s2l: [Float] = (0 ..< 256).map { i in
        let c = Double(i) / 255
        return Float(c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4))
    }
    static func l2s(_ v: Double) -> UInt8 {
        let c = v <= 0.0031308 ? v * 12.92 : 1.055 * pow(v, 1 / 2.4) - 0.055
        return UInt8(max(0, min(255, (c * 255).rounded(.toNearestOrAwayFromZero))))
    }

    /// The image's bytes from a data: URL (base64 or percent-encoded).
    public static func bytes(dataURL s: String) -> Data? {
        guard s.hasPrefix("data:"), let comma = s.firstIndex(of: ",") else { return nil }
        let head = s[..<comma], body = String(s[s.index(after: comma)...])
        if head.hasSuffix(";base64") { return Data(base64Encoded: body, options: .ignoreUnknownCharacters) }
        return body.removingPercentEncoding.map { Data($0.utf8) }
    }

    /// FileReader.readAsDataURL's string for an image file's bytes.
    public static func dataURL(_ d: Data, mime: String? = nil) -> String {
        "data:" + (mime ?? sniffMime(d)) + ";base64," + d.base64EncodedString()
    }

    static func sniffMime(_ d: Data) -> String {
        let b = [UInt8](d.prefix(12))
        if b.starts(with: [0x89, 0x50, 0x4E, 0x47]) { return "image/png" }
        if b.starts(with: [0xFF, 0xD8]) { return "image/jpeg" }
        if b.starts(with: [0x47, 0x49, 0x46]) { return "image/gif" }
        if b.count >= 12, b[8 ..< 12].elementsEqual([0x57, 0x45, 0x42, 0x50]) { return "image/webp" }
        return "image/png"
    }

    /// rtTexAdd's id: 'tx' + a session sequence + '-' + the time in base 36.
    nonisolated(unsafe) static var seq = 1
    public static func newId() -> String {
        defer { seq += 1 }
        return "tx\(seq)-" + String(Int(Date().timeIntervalSince1970 * 1000), radix: 36)
    }

    /// width / height of a picture's bytes, nil when they are not an image.
    public static func aspect(_ d: Data) -> Double? {
        guard let src = CGImageSourceCreateWithData(d as CFData, nil),
              let p = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
              let w = (p[kCGImagePropertyPixelWidth] as? NSNumber)?.doubleValue, let h = (p[kCGImagePropertyPixelHeight] as? NSNumber)?.doubleValue,
              w > 0, h > 0 else { return nil }
        return w / max(1, h)
    }

    /// The decoded picture as straight sRGB RGBA bytes (getImageData's view of it).
    public static func rgba(_ d: Data) -> (px: [UInt8], w: Int, h: Int)? {
        guard let src = CGImageSourceCreateWithData(d as CFData, nil), let im = CGImageSourceCreateImageAtIndex(src, 0, nil) else { return nil }
        let w = im.width, h = im.height
        guard w > 0, h > 0, let cs = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        var px = [UInt8](repeating: 0, count: w * h * 4)
        let ok = px.withUnsafeMutableBytes { p -> Bool in
            guard let ctx = CGContext(data: p.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4, space: cs,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            ctx.interpolationQuality = .none
            ctx.draw(im, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        guard ok else { return nil }
        var i = 0
        while i < px.count {   // straight alpha, as getImageData returns it
            let a = Int(px[i + 3])
            if a > 0 && a < 255 { for k in 0 ..< 3 { px[i + k] = UInt8(min(255, (Int(px[i + k]) * 255 + a / 2) / a)) } }
            i += 4
        }
        return (px, w, h)
    }

    /// _rtTexPixels: any picture → size² RGBA, stretched to the square; filtered in linear light, or on the stored
    /// values themselves for a map (`raw`).
    public static func pixels(_ d: Data, raw: Bool = false) -> (px: [UInt8], aspect: Double)? {
        guard let (sp, W, H) = rgba(d) else { return nil }
        let N = size
        let dec: (UInt8) -> Float = raw ? { Float($0) / 255 } : { s2l[Int($0)] }
        let enc: (Double) -> UInt8 = raw ? { UInt8(max(0, min(255, ($0 * 255).rounded()))) } : { l2s($0) }
        var lin = [Float](repeating: 0, count: W * H * 3)
        for j in 0 ..< W * H { lin[j * 3] = dec(sp[j * 4]); lin[j * 3 + 1] = dec(sp[j * 4 + 1]); lin[j * 3 + 2] = dec(sp[j * 4 + 2]) }
        var px = [UInt8](repeating: 0, count: N * N * 4)
        let fx = Double(W) / Double(N), fy = Double(H) / Double(N)
        lin.withUnsafeBufferPointer { L in
            for y in 0 ..< N {
                for x in 0 ..< N {
                    let o = (y * N + x) * 4
                    var r = 0.0, g = 0.0, b = 0.0
                    if fx > 1 || fy > 1 {
                        let x0 = Int((Double(x) * fx).rounded(.down)), x1 = max(x0 + 1, Int((Double(x + 1) * fx).rounded(.down)))
                        let y0 = Int((Double(y) * fy).rounded(.down)), y1 = max(y0 + 1, Int((Double(y + 1) * fy).rounded(.down)))
                        var n = 0.0
                        var yy = y0
                        while yy < y1 && yy < H {
                            var xx = x0
                            while xx < x1 && xx < W { let j = (yy * W + xx) * 3; r += Double(L[j]); g += Double(L[j + 1]); b += Double(L[j + 2]); n += 1; xx += 1 }
                            yy += 1
                        }
                        r /= n; g /= n; b /= n
                    } else {
                        let sx = max(0, (Double(x) + 0.5) * fx - 0.5), sy = max(0, (Double(y) + 0.5) * fy - 0.5)
                        let ix = min(W - 1, Int(sx.rounded(.down))), iy = min(H - 1, Int(sy.rounded(.down)))
                        let ax = sx - Double(ix), ay = sy - Double(iy), jx = min(W - 1, ix + 1), jy = min(H - 1, iy + 1)
                        func P(_ xx: Int, _ yy: Int, _ k: Int) -> Double { Double(L[(yy * W + xx) * 3 + k]) }
                        func v(_ k: Int) -> Double { (P(ix, iy, k) * (1 - ax) + P(jx, iy, k) * ax) * (1 - ay) + (P(ix, jy, k) * (1 - ax) + P(jx, jy, k) * ax) * ay }
                        r = v(0); g = v(1); b = v(2)
                    }
                    px[o] = enc(r); px[o + 1] = enc(g); px[o + 2] = enc(b); px[o + 3] = 255
                }
            }
        }
        return (px, Double(W) / Double(max(1, H)))
    }

    /// _rtTexMips: each level the 2×2 box average of the one above, in linear light (a map's: of its values).
    public static func mips(_ px: [UInt8], raw: Bool = false) -> [[UInt8]] {
        var out = [px], src = px, sz = size
        while sz > 1 {
            let h = sz >> 1
            var dst = [UInt8](repeating: 0, count: h * h * 4)
            for y in 0 ..< h {
                for x in 0 ..< h {
                    let o = (y * h + x) * 4, a = ((2 * y) * sz + 2 * x) * 4, b = a + 4, c = a + sz * 4, d = c + 4
                    for k in 0 ..< 3 {
                        if raw { dst[o + k] = UInt8((Int(src[a + k]) + Int(src[b + k]) + Int(src[c + k]) + Int(src[d + k]) + 2) >> 2); continue }
                        let s = Double(s2l[Int(src[a + k])]) + Double(s2l[Int(src[b + k])]) + Double(s2l[Int(src[c + k])]) + Double(s2l[Int(src[d + k])])
                        dst[o + k] = l2s(s * 0.25)
                    }
                    dst[o + 3] = UInt8((Int(src[a + 3]) + Int(src[b + 3]) + Int(src[c + 3]) + Int(src[d + 3])) >> 2)
                }
            }
            out.append(dst); src = dst; sz = h
        }
        return out
    }

    /// rtTexAdd's entry for a picture's bytes, nil when it does not decode.
    public static func entry(id: String, name: String, data: String, map: Bool = false) -> TextureEntry? {
        guard let d = bytes(dataURL: data), let (px, aspect) = pixels(d, raw: map) else { return nil }
        return TextureEntry(id: id, name: name, data: data, aspect: aspect, mips: mips(px, raw: map), map: map)
    }

    /// rtTexRestore: the file's `textures`, each rebuilt from its data URL; one that does not decode is left out. A
    /// picture is a map when its record says so or, in a file written before that, when a material names it as one.
    public static func restore(_ list: JSON?, mapIds: Set<String> = []) -> [TextureEntry] {
        (list?.array ?? []).compactMap { t -> TextureEntry? in
            guard let o = t.object, let id = o["id"]?.string, let data = o["data"]?.string,
                  let e = entry(id: id, name: o["name"]?.string ?? "image", data: data, map: o["map"]?.bool ?? mapIds.contains(id)) else { return nil }
            return TextureEntry(id: e.id, name: e.name, data: e.data, aspect: o["aspect"]?.double ?? 1, mips: e.mips, map: e.map)
        }
    }

    /// The ids any material in `scene` names as a roughness or normal map (a `tex` object's rough or normal).
    public static func mapIds(in scene: JSONObject) -> Set<String> {
        var out = Set<String>()
        func walk(_ j: JSON, _ depth: Int) {
            guard depth < 12 else { return }
            if case .object(let o) = j {
                if case .object(let t)? = o["tex"] { for k in ["rough", "normal"] { if let s = t[k]?.string { out.insert(s) } } }
                for (k, v) in o.entries where k != "textures" && k != "pos" && k != "nrm" && k != "uv" { walk(v, depth + 1) }
            } else if case .array(let a) = j { for v in a { walk(v, depth + 1) } }
        }
        walk(.object(scene), 0)
        return out
    }

    /// rtTexUpload's texture: max(1, entries) layers; level l holds every layer's bytes in layer order. An empty
    /// library binds one layer never written (zeros).
    public static func levels(_ entries: [TextureEntry]) -> (layers: Int, levels: [Data]) {
        let n = max(1, entries.count)
        let levels = (0 ..< mipCount).map { l -> Data in
            let s = max(1, size >> l), bytes = s * s * 4
            if entries.isEmpty { return Data(count: bytes) }
            var d = Data(capacity: bytes * n)
            for e in entries { e.mips[l].withUnsafeBytes { d.append(contentsOf: $0) } }
            return d
        }
        return (n, levels)
    }
}
