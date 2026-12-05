// AfterImage in a PNG, as rendre.html writes and reads it (rtBuildAfterimagePayload, rtEmbedAfterimage,
// rtReadAfterimageFromPng): tEXt chunks before IEND — `rendre-ai-b` the base pass, `rendre-ai-<i>` one RGB image per
// light, `rendre-ai-env` the environment layer, `rendre-ai-m` the background/floor/object mask (each a base64 PNG),
// and `rendre-afterimage` the gzipped base64url JSON meta (v 2). Every value is quantized through a sqrt curve to
// 8 bits: q = round(255·sqrt(min(v, ceil)/ceil) + dither), v = (q/255)²·ceil.
import Foundation
import ImageIO

public enum PNGText {
    private static let crcTable: [UInt32] = (0 ..< 256).map { n -> UInt32 in
        var c = UInt32(n)
        for _ in 0 ..< 8 { c = c & 1 != 0 ? 0xEDB8_8320 ^ (c >> 1) : c >> 1 }
        return c
    }
    static func crc(_ p: UnsafeRawBufferPointer, _ start: UInt32 = 0xFFFF_FFFF) -> UInt32 {
        var c = start
        for b in p { c = crcTable[Int((c ^ UInt32(b)) & 0xFF)] ^ (c >> 8) }
        return c
    }

    /// A chunk: 4-byte big-endian length, type, data, CRC over type + data.
    static func chunk(_ type: String, _ data: Data) -> Data {
        var out = Data(capacity: data.count + 12)
        let n = UInt32(data.count)
        out.append(contentsOf: [UInt8(n >> 24), UInt8(n >> 16 & 255), UInt8(n >> 8 & 255), UInt8(n & 255)])
        var body = Data(type.utf8); body.append(data)
        out.append(body)
        let c = body.withUnsafeBytes { crc($0) } ^ 0xFFFF_FFFF
        out.append(contentsOf: [UInt8(c >> 24), UInt8(c >> 16 & 255), UInt8(c >> 8 & 255), UInt8(c & 255)])
        return out
    }

    /// Every tEXt chunk's keyword and text, in file order (rtPngReadText scans the same way, stopping at IEND).
    public static func entries(_ png: Data) -> [(key: String, text: String)] {
        var out: [(String, String)] = []
        png.withUnsafeBytes { (b: UnsafeRawBufferPointer) in
            var p = 8
            while p + 12 <= b.count {
                let len = Int(b[p]) << 24 | Int(b[p + 1]) << 16 | Int(b[p + 2]) << 8 | Int(b[p + 3])
                let type = String(bytes: b[(p + 4) ..< (p + 8)], encoding: .ascii) ?? ""
                guard p + 12 + len <= b.count else { break }
                if type == "tEXt" {
                    let d = b[(p + 8) ..< (p + 8 + len)]
                    if let z = d.firstIndex(of: 0) {
                        out.append((String(decoding: d[d.startIndex ..< z], as: UTF8.self), String(decoding: d[(z + 1) ..< d.endIndex], as: UTF8.self)))
                    }
                }
                if type == "IEND" { break }
                p += 12 + len
            }
        }
        return out
    }

    public static func read(_ png: Data, _ key: String) -> String? { entries(png).first { $0.key == key }?.text }

    /// rtPngAddText for each entry, in order: inserted just before IEND (the last 12 bytes).
    public static func add(_ png: Data, _ items: [(key: String, text: String)]) -> Data {
        guard png.count >= 20 else { return png }
        var out = png.prefix(png.count - 12)
        for (k, t) in items { var d = Data(k.utf8); d.append(0); d.append(Data(t.utf8)); out.append(chunk("tEXt", d)) }
        out.append(png.suffix(12))
        return Data(out)
    }

    /// The same, written over a file in place through a sibling temp file.
    public static func add(file url: URL, _ items: [(key: String, text: String)]) throws {
        let png = try Data(contentsOf: url, options: .alwaysMapped)
        let tmp = url.deletingLastPathComponent().appendingPathComponent(".\(url.lastPathComponent).\(getpid()).ai")
        try add(png, items).write(to: tmp)
        _ = try FileManager.default.replaceItemAt(url, withItemAt: tmp)
    }
}

/// An 8-bit RGBA PNG with no color chunks (so a browser's decode hands back the bytes as written), rows filtered Sub,
/// one zlib stream in 1 MiB IDAT chunks; and the raw decode of any PNG through ImageIO (no color matching).
public enum RawPNG {
    public static func encode(rgba: UnsafeRawBufferPointer, width w: Int, height h: Int) throws -> Data {
        let stride = w * 4
        var f = Data(count: (stride + 1) * h)
        f.withUnsafeMutableBytes { (o: UnsafeMutableRawBufferPointer) in
            for y in 0 ..< h {
                let src = rgba.baseAddress!.advanced(by: y * stride).assumingMemoryBound(to: UInt8.self)
                let dst = o.baseAddress!.advanced(by: y * (stride + 1)).assumingMemoryBound(to: UInt8.self)
                dst[0] = 1
                for x in 0 ..< 4 { dst[1 + x] = src[x] }
                for x in 4 ..< stride { dst[1 + x] = src[x] &- src[x - 4] }
            }
        }
        let deflate = try (f as NSData).compressed(using: .zlib) as Data
        var a: UInt32 = 1, b: UInt32 = 0
        f.withUnsafeBytes { (p: UnsafeRawBufferPointer) in
            var i = 0
            while i < p.count {
                let n = min(5552, p.count - i)
                for k in i ..< i + n { a &+= UInt32(p[k]); b &+= a }
                a %= 65521; b %= 65521; i += n
            }
        }
        var z = Data([0x78, 0x9C]); z.append(deflate)
        let ad = b << 16 | a
        z.append(contentsOf: [UInt8(ad >> 24), UInt8(ad >> 16 & 255), UInt8(ad >> 8 & 255), UInt8(ad & 255)])
        var out = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
        var ihdr = Data()
        for v in [UInt32(w), UInt32(h)] { ihdr.append(contentsOf: [UInt8(v >> 24), UInt8(v >> 16 & 255), UInt8(v >> 8 & 255), UInt8(v & 255)]) }
        ihdr.append(contentsOf: [8, 6, 0, 0, 0])
        out.append(PNGText.chunk("IHDR", ihdr))
        var p = 0
        while p < z.count { let n = min(1 << 20, z.count - p); out.append(PNGText.chunk("IDAT", z.subdata(in: p ..< p + n))); p += n }
        out.append(PNGText.chunk("IEND", Data()))
        return out
    }

    /// Width, height and the RGBA bytes as stored (RGB widened with alpha 255).
    public static func decode(_ png: Data) -> (w: Int, h: Int, rgba: [UInt8])? {
        guard let src = CGImageSourceCreateWithData(png as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              let img = CGImageSourceCreateImageAtIndex(src, 0, nil), img.bitsPerComponent == 8,
              let data = img.dataProvider?.data else { return nil }
        let w = img.width, h = img.height, bpr = img.bytesPerRow, bpp = img.bitsPerPixel / 8
        guard bpp == 3 || bpp == 4 || bpp == 1 else { return nil }
        let first = img.alphaInfo == .first || img.alphaInfo == .premultipliedFirst || img.alphaInfo == .noneSkipFirst
        var out = [UInt8](repeating: 255, count: w * h * 4)
        let p = CFDataGetBytePtr(data)!
        for y in 0 ..< h {
            for x in 0 ..< w {
                let s = p + y * bpr + x * bpp, o = (y * w + x) * 4
                switch bpp {
                case 1: out[o] = s[0]; out[o + 1] = s[0]; out[o + 2] = s[0]
                case 3: out[o] = s[0]; out[o + 1] = s[1]; out[o + 2] = s[2]
                default:
                    if first { out[o] = s[1]; out[o + 1] = s[2]; out[o + 2] = s[3]; out[o + 3] = s[0] }
                    else { out[o] = s[0]; out[o + 1] = s[1]; out[o + 2] = s[2]; out[o + 3] = s[3] }
                }
            }
        }
        return (w, h, out)
    }
}

public enum AfterImage {
    /// RT_AI_BASE_CEIL, RT_AI_LIGHT_CEIL, RT_AI_ENV_CEIL: the sqrt curve's top, linear units.
    public static let baseCeil: Float = 8, lightCeil: Float = 64, envCeil: Float = 8

    /// _rtAiQ with a ±0.5 LSB dither before rounding (`d` in −0.5…0.5).
    @inline(__always) public static func q(_ v: Float, _ ceil: Float, _ d: Float) -> UInt8 {
        let t = (max(0, min(v, ceil)) / ceil).squareRoot()
        return UInt8(max(0, min(255, (255 * t + d).rounded())))
    }
    /// _rtAiDeq.
    @inline(__always) public static func deq(_ q: UInt8, _ ceil: Float) -> Float { let t = Float(q) / 255; return t * t * ceil }
    /// _rtAiAutoCeil: 5% over the peak, or the fallback for a layer with nothing in it.
    public static func autoCeil(peak: Float, fallback: Float) -> Float { peak > 1e-6 ? peak * 1.05 : fallback }
    /// A deterministic dither in −0.5…0.5 per pixel and channel (the web draws Math.random()).
    @inline(__always) public static func dither(_ i: Int, _ c: Int, _ salt: UInt32) -> Float {
        var x = UInt32(truncatingIfNeeded: i) &* 0x9E37_79B1 ^ UInt32(c) &* 0x85EB_CA77 ^ salt &* 0xC2B2_AE3D
        x ^= x >> 15; x = x &* 0x2C1B_3C6D; x ^= x >> 12; x = x &* 0x297A_2D39; x ^= x >> 15
        return Float(x >> 8) / Float(1 << 24) - 0.5
    }

    public static func b64url(_ d: Data) -> String {
        d.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }
    public static func unb64url(_ s: String) -> Data? {
        var t = s.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while t.count % 4 != 0 { t += "=" }
        return Data(base64Encoded: t)
    }

    /// The images and meta a PNG carries (nil without a `rendre-afterimage` chunk and a base image).
    public struct Payload {
        public var meta: [String: Any]
        public var base: Data
        public var lights: [Data]
        public var env: Data?
        public var mask: Data?
        public var w: Int { meta["w"] as? Int ?? 0 }
        public var h: Int { meta["h"] as? Int ?? 0 }
        public var n: Int { meta["n"] as? Int ?? lights.count }
        public var version: Int { meta["v"] as? Int ?? 1 }
        public var lightRecords: [[String: Any]] { meta["lights"] as? [[String: Any]] ?? [] }
        public func ceil(light i: Int) -> Float {
            Float((i < lightRecords.count ? lightRecords[i]["qCeil"] as? Double : nil) ?? meta["lightC"] as? Double ?? Double(AfterImage.lightCeil))
        }
        public var baseC: Float { Float(meta["baseC"] as? Double ?? Double(AfterImage.baseCeil)) }
        public var envQCeil: Float { Float(meta["envQCeil"] as? Double ?? meta["envC"] as? Double ?? Double(AfterImage.envCeil)) }
        public init(meta: [String: Any], base: Data, lights: [Data], env: Data?, mask: Data?) {
            self.meta = meta; self.base = base; self.lights = lights; self.env = env; self.mask = mask
        }
    }

    public static func read(_ png: Data) -> Payload? {
        let t = Dictionary(PNGText.entries(png).map { ($0.key, $0.text) }, uniquingKeysWith: { a, _ in a })
        guard let gz = t["rendre-afterimage"], let z = unb64url(gz), let js = try? MovieRecipe.gunzip(z),
              let meta = try? JSONSerialization.jsonObject(with: js) as? [String: Any],
              let b = t["rendre-ai-b"].flatMap({ Data(base64Encoded: $0) }) else { return nil }
        guard valid(meta) else { return nil }
        let n = meta["n"] as? Int ?? 0, v = meta["v"] as? Int ?? 1
        let count = v < 2 ? (n + 3) / 4 : n
        var lights: [Data] = []
        // as the web reads them: the layers up to the first missing one
        for i in 0 ..< count { guard let d = t["rendre-ai-\(i)"].flatMap({ Data(base64Encoded: $0) }) else { break }; lights.append(d) }
        return Payload(meta: meta, base: b, lights: lights, env: t["rendre-ai-env"].flatMap { Data(base64Encoded: $0) },
                       mask: t["rendre-ai-m"].flatMap { Data(base64Encoded: $0) })
    }

    /// Lights per image and the image's side: the meta is refused past these before anything is counted or allocated.
    public static let maxLights = 64, maxSide = 16384

    /// The meta read checks: version 1 or 2, n in 0…maxLights, w and h in 1…maxSide, a light record's color array three
    /// or more numbers, every number finite (nesting past 8 refused).
    static func valid(_ meta: [String: Any]) -> Bool {
        func int(_ k: String, _ r: ClosedRange<Int>, required: Bool) -> Bool {
            guard let x = meta[k] else { return !required }
            guard let d = (x as? NSNumber)?.doubleValue, d.rounded() == d, let i = Int(exactly: d) else { return false }
            return r.contains(i)
        }
        func finite(_ x: Any, _ depth: Int) -> Bool {
            if depth > 8 { return false }
            if let a = x as? [Any] { return a.allSatisfy { finite($0, depth + 1) } }
            if let o = x as? [String: Any] { return o.values.allSatisfy { finite($0, depth + 1) } }
            if let d = x as? NSNumber { return d.doubleValue.isFinite }
            return true
        }
        guard int("v", 1 ... 2, required: false), int("n", 0 ... maxLights, required: false),
              int("w", 1 ... maxSide, required: true), int("h", 1 ... maxSide, required: true), finite(meta, 0) else { return false }
        if let ls = meta["lights"] {
            guard let recs = ls as? [[String: Any]], recs.count <= maxLights else { return false }
            for r in recs { if let c = r["color"] as? [Any], c.count < 3 || !c.allSatisfy({ $0 is NSNumber }) { return false } }
        }
        return true
    }

    /// rtEmbedAfterimage's chunks, in its order: base, each light, the environment layer, the mask, then the meta.
    public static func chunks(_ p: Payload) throws -> [(key: String, text: String)] {
        var out: [(String, String)] = [("rendre-ai-b", p.base.base64EncodedString())]
        for (i, d) in p.lights.enumerated() { out.append(("rendre-ai-\(i)", d.base64EncodedString())) }
        if let e = p.env { out.append(("rendre-ai-env", e.base64EncodedString())) }
        if let m = p.mask { out.append(("rendre-ai-m", m.base64EncodedString())) }
        out.append(("rendre-afterimage", b64url(try MovieRecipe.gzip(try JSONSerialization.data(withJSONObject: p.meta)))))
        return out
    }

    /// _rtAiCarryForward: the source's embedded images onto a new PNG, the meta's lights (and environment) set to the
    /// current mix.
    public static func carryForward(_ newPNG: Data, source: Payload, lights: [(color: [Double], intensity: Double, on: Bool)],
                                    env: (on: Bool, intensity: Double)?) throws -> Data {
        var p = source
        var recs = p.lightRecords
        for i in recs.indices where i < lights.count {
            recs[i]["color"] = lights[i].color; recs[i]["intensity"] = lights[i].intensity; recs[i]["on"] = lights[i].on
        }
        p.meta["lights"] = recs
        if let e = env { p.meta["env"] = ["on": e.on, "intensity": e.intensity] }
        return PNGText.add(newPNG, try chunks(p))
    }
}
