// Environment inputs: envTex (binding 8, rgba16float equirect) and envAux (binding 7, importance-sampling
// tables), as parseHDR + rtUploadEnv build them.
import Foundation
import RendreDoc
import RendreShared

public struct EnvImage: Sendable {
    public let width: Int, height: Int
    /// Linear RGB, 3 Float32 per pixel, top row first.
    public let rgb: [Float]
    public init(width: Int, height: Int, rgb: [Float]) { self.width = width; self.height = height; self.rgb = rgb }
}

public enum EnvPackError: Error, CustomStringConvertible {
    case notRadiance, badSize, truncated, missingFile(String)
    public var description: String {
        switch self {
        case .notRadiance: return "not a Radiance .hdr"
        case .badSize: return "bad .hdr size"
        case .truncated: return ".hdr data ends early"
        case .missingFile(let f): return "environment file missing: \(f)"
        }
    }
}

public enum EnvPack {
    /// parseHDR: new-style RLE scanlines, else flat RGBE; value = byte · 2^(e−136), stored as Float32.
    public static func parseHDR(_ data: Data) throws -> EnvImage {
        let u8 = [UInt8](data)
        var pos = 0
        func line() -> String {
            var s = [UInt8]()
            while pos < u8.count { let c = u8[pos]; pos += 1; if c == 10 { break }; s.append(c) }
            return String(decoding: s, as: UTF8.self)
        }
        let magic = line()
        guard magic.contains("#?RADIANCE") || magic.contains("#?RGBE") else { throw EnvPackError.notRadiance }
        while true { if line().isEmpty { break }; if pos >= u8.count { throw EnvPackError.truncated } }
        let dim = line().split(whereSeparator: { $0 == " " || $0 == "\t" })
        guard dim.count >= 4, let H = Int(dim[1]), let W = Int(dim[3]), W > 0, H > 0 else { throw EnvPackError.badSize }
        func byte() throws -> UInt8 { guard pos < u8.count else { throw EnvPackError.truncated }; defer { pos += 1 }; return u8[pos] }
        var out = [Float](repeating: 0, count: W * H * 3)
        var row = [UInt8](repeating: 0, count: W * 4)
        for y in 0..<H {
            if pos + 3 < u8.count, u8[pos] == 2, u8[pos+1] == 2, (Int(u8[pos+2]) << 8 | Int(u8[pos+3])) == W {
                pos += 4
                for c in 0..<4 {
                    var x = 0
                    while x < W {
                        var n = Int(try byte())
                        if n > 128 {
                            n -= 128; let v = try byte()
                            while n > 0 { if x < W { row[x*4+c] = v }; x += 1; n -= 1 }
                        } else {
                            while n > 0 { let v = try byte(); if x < W { row[x*4+c] = v }; x += 1; n -= 1 }
                        }
                    }
                }
            } else {
                for x in 0..<W { for c in 0..<4 { row[x*4+c] = try byte() } }
            }
            for x in 0..<W {
                let e = row[x*4+3], o = (y*W + x) * 3
                if e != 0 {
                    let f = pow(2.0, Double(Int(e) - 136))
                    out[o] = Float(Double(row[x*4]) * f); out[o+1] = Float(Double(row[x*4+1]) * f); out[o+2] = Float(Double(row[x*4+2]) * f)
                }
            }
        }
        return EnvImage(width: W, height: H, rgb: out)
    }

    /// The image rtLoadEnv(slug) uploads: 'blank' is a 512×256 black dome, 'studio' the embedded RGBE
    /// payload, any other slug env/<slug>.hdr beside the app. A catalogued studio whose file is absent is
    /// rasterized from its recipe at the files' 2048×1024 (StudioRaster; within RGBE rounding of 25 of the
    /// 28 files, measured by gate envs).
    public static func image(slug: String, envDirectory: URL, recipes: [String: StudioRaster.Recipe] = [:]) throws -> EnvImage {
        if slug == "blank" { return EnvImage(width: 512, height: 256, rgb: [Float](repeating: 0, count: 512 * 256 * 3)) }
        if slug == "studio" {
            guard let d = Data(base64Encoded: DefaultStudioHDR.base64) else { throw EnvPackError.notRadiance }
            return try parseHDR(d)
        }
        let url = envDirectory.appendingPathComponent(slug + ".hdr")
        if let d = try? Data(contentsOf: url) { return try parseHDR(d) }
        if let r = recipes[slug] { return StudioRaster.image(r) }
        throw EnvPackError.missingFile(url.path)
    }

    /// rtHdriBakeRecipe on load: a saved HDRI Edit strobe list composited onto the dome at its own size,
    /// over the catalogued ambient bed when the recipe is the studio's real one, else over the loaded pixels.
    public static func bake(_ img: EnvImage, hdriRecipe: JSON?, slug: String, recipes: [String: StudioRaster.Recipe]) -> EnvImage {
        guard let o = hdriRecipe?.object, let list = o["strobes"]?.array, !list.isEmpty else { return img }
        let strobes = list.compactMap(StudioRaster.Strobe.init(saved:))
        let real: Bool = { if case .bool(let b)? = o["hasRealRecipe"] { return b }; if let n = o["hasRealRecipe"]?.double { return n != 0 }; return false }()
        let base: [Float]
        if real, let r = recipes[slug] {
            base = StudioRaster.ambient(kind: r.ambientKind, level: r.ambientLevel, width: img.width, height: img.height)
        } else { base = img.rgb }
        return EnvImage(width: img.width, height: img.height,
                        rgb: StudioRaster.composite(base: base, strobes: strobes, width: img.width, height: img.height))
    }

    /// The environment inputs the trace kernel binds: envTex texels and envAux tables.
    public struct Packed: Sendable {
        public let width: Int, height: Int
        /// rgba16float bit patterns, width × height × 4.
        public let texels: [UInt16]
        public let aux: Aux
        public init(width: Int, height: Int, texels: [UInt16], aux: Aux) { self.width = width; self.height = height; self.texels = texels; self.aux = aux }
    }

    /// Loads (or rasterizes), bakes a saved recipe and packs one environment.
    public static func packed(slug: String, hdriRecipe: JSON?, envDirectory: URL, recipes: [String: StudioRaster.Recipe]) throws -> Packed {
        let img = bake(try image(slug: slug, envDirectory: envDirectory, recipes: recipes), hdriRecipe: hdriRecipe, slug: slug, recipes: recipes)
        return Packed(width: img.width, height: img.height, texels: halfTexels(img), aux: aux(img))
    }

    /// rgba16float texels, alpha 1. Half.bits rounds to nearest even, as Float16Array assignment of a
    /// Float32-exact value does.
    public static func halfTexels(_ img: EnvImage) -> [UInt16] {
        let n = img.width * img.height
        var h = [UInt16](repeating: 0, count: n * 4)
        let one = Half.bits(1)
        for i in 0..<n {
            h[i*4] = Half.bits(img.rgb[i*3])
            h[i*4+1] = Half.bits(img.rgb[i*3+1])
            h[i*4+2] = Half.bits(img.rgb[i*3+2])
            h[i*4+3] = one
        }
        return h
    }

    public struct Aux: Sendable {
        public let cw: Int, ch: Int
        /// [marg (ch+1)] [cond ch·(cw+1)] [pdf ch·cw]
        public let floats: [Float]
        public init(cw: Int, ch: Int, floats: [Float]) { self.cw = cw; self.ch = ch; self.floats = floats }
    }

    /// rtUploadEnv's tables. Sums run in Double (JS numbers); every array store rounds to Float32, and
    /// later passes read the rounded value back, exactly as the Float32Arrays do.
    public static func aux(_ img: EnvImage) -> Aux {
        let W = img.width, H = img.height
        var cw = W, ch = H
        var src = img.rgb
        if W > 1024 {
            cw = 1024; ch = 512
            src = [Float](repeating: 0, count: cw * ch * 3)
            for y in 0..<ch { for x in 0..<cw {
                let sx = Int((Double(x * W) / Double(cw)).rounded(.down)), sy = Int((Double(y * H) / Double(ch)).rounded(.down))
                let si = (sy * W + sx) * 3, di = (y * cw + x) * 3
                src[di] = img.rgb[si]; src[di+1] = img.rgb[si+1]; src[di+2] = img.rgb[si+2]
            } }
        }
        var cond = [Float](repeating: 0, count: ch * (cw + 1))
        var marg = [Float](repeating: 0, count: ch + 1)
        var pdf = [Float](repeating: 0, count: ch * cw)
        var total = 0.0
        for y in 0..<ch {
            let sinT = sin(Double.pi * (Double(y) + 0.5) / Double(ch))
            var rs = 0.0
            for x in 0..<cw {
                let i = (y * cw + x) * 3
                let L = (0.2126 * Double(src[i]) + 0.7152 * Double(src[i+1]) + 0.0722 * Double(src[i+2])) * sinT + 1e-7
                rs += L
                cond[y*(cw+1) + x + 1] = Float(rs)
                pdf[y*cw + x] = Float(L)
            }
            for x in 1...cw { cond[y*(cw+1) + x] = Float(Double(cond[y*(cw+1) + x]) / rs) }
            marg[y+1] = Float(Double(marg[y]) + rs)
            total += rs
        }
        for y in 1...ch { marg[y] = Float(Double(marg[y]) / total) }
        for y in 0..<ch { for x in 0..<cw {
            pdf[y*cw + x] = Float(Double(pdf[y*cw + x]) * Double(cw) * Double(ch) / total)
        } }
        return Aux(cw: cw, ch: ch, floats: marg + cond + pdf)
    }
}

/// The scene's environment as rt.env holds it and a .rendre's `env` saves it.
public struct EnvironmentState: Sendable, Equatable {
    public var slug: String
    /// Degrees.
    public var rot: Double
    public var intensity: Double
    /// true = 'flat' (the background color alone, no floor); false = 'surround' (the infinity cove).
    public var visible: Bool
    public var height: Double
    /// A committed HDRI Edit strobe list; it belongs to the dome it was baked for.
    public var hdriRecipe: JSON?

    public init(slug: String = "studio", rot: Double = 0, intensity: Double = 1, visible: Bool = false, height: Double = 0, hdriRecipe: JSON? = nil) {
        self.slug = slug; self.rot = rot; self.intensity = intensity; self.visible = visible; self.height = height; self.hdriRecipe = hdriRecipe
    }

    /// What decides the pixels of envTex: two states with equal keys share one packed image.
    public var imageKey: String {
        hdriRecipe.map { slug + "\u{1}" + String(decoding: JSONCodec.serialize($0), as: UTF8.self) } ?? slug
    }

    /// Writes the environment's uniform words: envRot (turns), envInt, envVis, cdfW, cdfH, condOff, pdfOff, envH.
    public func write(into u: inout [UInt32], cdfWidth cw: Int, cdfHeight ch: Int) {
        u[18] = Float(rot / 360).bitPattern; u[19] = Float(intensity).bitPattern
        u[20] = visible ? 1 : 0; u[21] = UInt32(cw); u[22] = UInt32(ch)
        u[30] = UInt32(ch + 1); u[31] = UInt32((ch + 1) + ch * (cw + 1))
        u[33] = Float(height).bitPattern
    }
}
