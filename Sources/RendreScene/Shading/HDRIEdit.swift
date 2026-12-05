// HDRI Edit's model (rendre.html's rtHdri*): an editable dome is a base layer (the catalogued studio's ambient bed when
// its real recipe is loaded, else the dome's own pixels, frozen) under a list of parametric strobes. The recipe a
// session commits is the web's env.hdriRecipe { strobes, hasRealRecipe }; EnvPack.bake composites it on load. A dome
// exports as a scanline OpenEXR (FLOAT B, G, R, uncompressed) carrying the recipe in a `rendreRecipe` string attribute,
// the web's rtBuildEnvExr layout, and an import reads either edition's file back.
import Foundation
import RendreDoc
import RendreShared

public struct HDRIStrobe: Sendable, Equatable {
    public var id: String, name: String, kind: String
    public var azimuth: Double, elevation: Double, sizeU: Double, sizeV: Double
    public var intensity: Double, falloff: Double, edgeSoftness: Double
    public var color: [Double]
    public var enabled: Bool, userAdded: Bool

    /// rtHdriDefaultStrobe: a softbox 30° up, aimed at the model.
    public static func added(_ n: Int) -> HDRIStrobe {
        HDRIStrobe(id: "s\(n)", name: "Strobe \(n)", kind: "softbox", azimuth: 0, elevation: 30, sizeU: 15, sizeV: 12,
                   intensity: 3, falloff: 1.5, edgeSoftness: 0.18, color: [1, 1, 1], enabled: true, userAdded: true)
    }

    public init(id: String, name: String, kind: String, azimuth: Double, elevation: Double, sizeU: Double, sizeV: Double,
                intensity: Double, falloff: Double, edgeSoftness: Double, color: [Double], enabled: Bool, userAdded: Bool) {
        self.id = id; self.name = name; self.kind = kind; self.azimuth = azimuth; self.elevation = elevation
        self.sizeU = sizeU; self.sizeV = sizeV; self.intensity = intensity; self.falloff = falloff
        self.edgeSoftness = edgeSoftness; self.color = color; self.enabled = enabled; self.userAdded = userAdded
    }

    /// rtHdriInstantiateRecipe's copy of one catalogued light.
    public init(catalog s: RendreShared.Strobe, n: Int) {
        self.init(id: "s\(n)", name: s.name ?? "Light \(n)", kind: s.kind, azimuth: s.azimuth, elevation: s.elevation, sizeU: s.sizeU,
                  sizeV: s.sizeV, intensity: s.intensity, falloff: s.falloff, edgeSoftness: s.edgeSoftness, color: s.color,
                  enabled: true, userAdded: true)
    }

    /// One strobe of a saved recipe; absent fields take rtHdriDefaultStrobe's values.
    public init?(saved j: JSON, n: Int) {
        guard let o = j.object else { return nil }
        let d = HDRIStrobe.added(n)
        func num(_ k: String, _ v: Double) -> Double { o[k]?.double.flatMap { $0.isFinite ? $0 : nil } ?? v }
        let en: Bool = { if case .bool(let b)? = o["enabled"] { return b }; return o["enabled"]?.double.map { $0 != 0 } ?? true }()
        self.init(id: o["id"]?.string ?? d.id, name: o["name"]?.string ?? d.name, kind: o["kind"]?.string ?? "softbox",
                  azimuth: num("azimuth", 0), elevation: num("elevation", 0), sizeU: num("sizeU", d.sizeU), sizeV: num("sizeV", d.sizeV),
                  intensity: num("intensity", 0), falloff: num("falloff", 1), edgeSoftness: num("edgeSoftness", d.edgeSoftness),
                  color: (o["color"]?.doubles).flatMap { $0.count >= 3 ? Array($0.prefix(3)) : nil } ?? [1, 1, 1],
                  enabled: en, userAdded: o["userAdded"]?.bool ?? true)
    }

    public var json: JSON {
        var o = JSONObject()
        o["id"] = .string(id); o["name"] = .string(name); o["enabled"] = .bool(enabled); o["kind"] = .string(kind)
        for (k, v) in [("azimuth", azimuth), ("elevation", elevation), ("sizeU", sizeU), ("sizeV", sizeV), ("intensity", intensity),
                       ("falloff", falloff), ("edgeSoftness", edgeSoftness)] { o[k] = .num(v) }
        o["color"] = .array(color.map { .num($0) }); o["userAdded"] = .bool(userAdded)
        return .object(o)
    }

    public var raster: StudioRaster.Strobe {
        StudioRaster.Strobe(kind: kind, azimuth: azimuth, elevation: elevation, sizeU: sizeU, sizeV: sizeV, intensity: intensity,
                            color: color, edgeSoftness: edgeSoftness, falloff: falloff, enabled: enabled)
    }
}

public enum HDRIEdit {
    /// rtHighlightStrobeAngles: a strobe's azimuth (0 ..< 360) and elevation (degrees) for the world direction `r` on a
    /// dome turned by `rot` degrees (the kernel reads u = (atan2(d.z, d.x) + π) / 2π − rot / 360; a strobe at azimuth a
    /// sits at u = (a + π) / 2π).
    public static func strobeAngles(_ r: SIMD3<Double>, rot: Double) -> (azimuth: Double, elevation: Double) {
        let az = atan2(r.z, r.x) * 180 / .pi - rot
        let el = asin(max(-1, min(1, r.y))) * 180 / .pi
        return (((az.truncatingRemainder(dividingBy: 360)) + 360).truncatingRemainder(dividingBy: 360), max(-89, min(89, el)))
    }

    /// The live preview's cap (rtHdri.w/h: min(1024, w) × min(512, h)); the commit bakes at the dome's own size.
    public static let previewW = 1024, previewH = 512

    public static func recipe(_ strobes: [HDRIStrobe], real: Bool) -> JSON {
        var o = JSONObject()
        o["strobes"] = .array(strobes.map(\.json)); o["hasRealRecipe"] = .bool(real)
        return .object(o)
    }

    public static func strobes(_ recipe: JSON?) -> (strobes: [HDRIStrobe], real: Bool)? {
        guard let o = recipe?.object, let list = o["strobes"]?.array else { return nil }
        let real: Bool = { if case .bool(let b)? = o["hasRealRecipe"] { return b }; return o["hasRealRecipe"]?.double.map { $0 != 0 } ?? false }()
        return (list.enumerated().compactMap { HDRIStrobe(saved: $1, n: $0 + 1) }, real)
    }

    /// rtHdriComposite's base read: nearest texel of `img` at W × H.
    public static func resample(_ img: EnvImage, _ W: Int, _ H: Int) -> [Float] {
        if img.width == W && img.height == H { return img.rgb }
        var out = [Float](repeating: 0, count: W * H * 3)
        for y in 0 ..< H {
            let sy = min(img.height - 1, Int(Double(y) / Double(H) * Double(img.height)))
            for x in 0 ..< W {
                let sx = min(img.width - 1, Int(Double(x) / Double(W) * Double(img.width)))
                let s = (sy * img.width + sx) * 3, o = (y * W + x) * 3
                out[o] = img.rgb[s]; out[o + 1] = img.rgb[s + 1]; out[o + 2] = img.rgb[s + 2]
            }
        }
        return out
    }

    /// The dome at W × H: the ambient bed (a real recipe) or the frozen pixels, with every enabled strobe added.
    public static func compose(original: EnvImage, ambient: StudioRaster.Recipe?, strobes: [HDRIStrobe], width W: Int, height H: Int) -> EnvImage {
        let base = ambient.map { StudioRaster.ambient(kind: $0.ambientKind, level: $0.ambientLevel, width: W, height: H) } ?? resample(original, W, H)
        return EnvImage(width: W, height: H, rgb: StudioRaster.composite(base: base, strobes: strobes.map(\.raster), width: W, height: H))
    }

    // MARK: recipe EXR

    /// rtBuildEnvExr: FLOAT B, G, R planar per scanline, no compression, `rendreRecipe` (string) when a recipe is given.
    public static func exr(_ img: EnvImage, recipe: JSON?) -> Data {
        let W = img.width, H = img.height
        var h = Data([0x76, 0x2f, 0x31, 0x01, 2, 0, 0, 0])
        func le<T: FixedWidthInteger>(_ v: T) -> Data { withUnsafeBytes(of: v.littleEndian) { Data($0) } }
        func attr(_ name: String, _ type: String, _ v: Data) { h.append(Data(name.utf8) + [0] + Data(type.utf8) + [0]); h.append(le(Int32(v.count))); h.append(v) }
        var ch = Data()
        for c in ["B", "G", "R"] { ch.append(Data(c.utf8) + [0]); ch.append(le(Int32(2))); ch.append(Data(count: 4)); ch.append(le(Int32(1))); ch.append(le(Int32(1))) }
        ch.append(0)
        attr("channels", "chlist", ch)
        attr("compression", "compression", Data([0]))
        let box = le(Int32(0)) + le(Int32(0)) + le(Int32(W - 1)) + le(Int32(H - 1))
        attr("dataWindow", "box2i", box); attr("displayWindow", "box2i", box)
        attr("lineOrder", "lineOrder", Data([0]))
        attr("pixelAspectRatio", "float", le(Float(1).bitPattern))
        attr("screenWindowCenter", "v2f", Data(count: 8)); attr("screenWindowWidth", "float", le(Float(1).bitPattern))
        if let recipe { attr("rendreRecipe", "string", JSONCodec.serialize(recipe)) }
        h.append(0)
        let lineBytes = 8 + W * 12, first = h.count + H * 8
        for y in 0 ..< H { h.append(le(UInt64(first + y * lineBytes))) }
        var line = Data(capacity: lineBytes)
        for y in 0 ..< H {
            line.removeAll(keepingCapacity: true)
            line.append(le(Int32(y))); line.append(le(Int32(W * 12)))
            for c in [2, 1, 0] { for x in 0 ..< W { line.append(le(img.rgb[(y * W + x) * 3 + c].bitPattern)) } }
            h.append(line)
        }
        return h
    }

    public struct EXRError: Error, CustomStringConvertible { public let description: String }

    /// rtParseEnvExr: a scanline, uncompressed OpenEXR of HALF or FLOAT channels (R, G, B; Y alone reads as gray), and
    /// its `rendreRecipe` if any. Every size and offset is checked against the file before it is read.
    public static func readEXR(_ d: Data) throws -> (image: EnvImage, recipe: JSON?) {
        let b = [UInt8](d)
        func bad(_ m: String) -> EXRError { EXRError(description: m) }
        guard b.count >= 8, b[0] == 0x76, b[1] == 0x2f, b[2] == 0x31, b[3] == 0x01 else { throw bad("not an OpenEXR file") }
        guard b[5] & 0x16 == 0 else { throw bad("a tiled, deep or multi-part EXR (Rendre reads scanline images)") }
        func i32(_ o: Int) throws -> Int { guard o >= 0, o + 4 <= b.count else { throw bad("the header runs past the file") }; return Int(Int32(bitPattern: UInt32(b[o]) | UInt32(b[o + 1]) << 8 | UInt32(b[o + 2]) << 16 | UInt32(b[o + 3]) << 24)) }
        func cstr(_ o: inout Int) throws -> String {
            let s = o
            while o < b.count && b[o] != 0 { o += 1 }
            guard o < b.count, o - s <= 255 else { throw bad("the header runs past the file") }
            defer { o += 1 }
            return String(decoding: b[s ..< o], as: UTF8.self)
        }
        var p = 8
        var channels: [(name: String, type: Int)] = [], compression = -1, win: (Int, Int, Int, Int)?, recipe: JSON?
        while true {
            guard p < b.count else { throw bad("the header runs past the file") }
            if b[p] == 0 { p += 1; break }
            let name = try cstr(&p), _ = try cstr(&p), n = try i32(p); p += 4
            guard n >= 0, p + n <= b.count else { throw bad("an attribute runs past the file") }
            switch name {
            case "channels":
                var q = p
                while q < p + n && b[q] != 0 {
                    let cn = try cstr(&q), t = try i32(q); q += 16
                    channels.append((cn, t))
                }
            case "compression": compression = Int(b[p])
            case "dataWindow": win = (try i32(p), try i32(p + 4), try i32(p + 8), try i32(p + 12))
            case "rendreRecipe": recipe = try? JSONCodec.parse(Data(b[p ..< p + n]))
            default: break
            }
            p += n
        }
        guard compression == 0 else { throw bad("a compressed EXR (Rendre reads uncompressed ones)") }
        guard let w = win else { throw bad("no dataWindow") }
        let W = w.2 - w.0 + 1, H = w.3 - w.1 + 1
        guard W > 0, H > 0, W <= 16384, H <= 8192 else { throw bad("an image \(W) × \(H) is outside what Rendre reads") }
        guard !channels.isEmpty, channels.allSatisfy({ $0.type == 1 || $0.type == 2 }) else { throw bad("channels other than HALF or FLOAT") }
        let sizes = channels.map { $0.type == 1 ? 2 : 4 }, lineData = sizes.reduce(0, +) * W
        func value(_ o: Int, _ t: Int) -> Float {
            if t == 2 { return Float(bitPattern: UInt32(b[o]) | UInt32(b[o + 1]) << 8 | UInt32(b[o + 2]) << 16 | UInt32(b[o + 3]) << 24) }
            return Half.float(UInt16(b[o]) | UInt16(b[o + 1]) << 8)
        }
        let slot: [String: Int] = ["R": 0, "G": 1, "B": 2]
        let gray = !channels.contains { slot[$0.name] != nil } && channels.contains { $0.name == "Y" }
        var rgb = [Float](repeating: 0, count: W * H * 3)
        for row in 0 ..< H {
            let off = p + row * 8
            guard off + 8 <= b.count else { throw bad("the line table runs past the file") }
            let lo = (0 ..< 8).reduce(UInt64(0)) { $0 | UInt64(b[off + $1]) << (8 * UInt64($1)) }
            guard lo <= UInt64(b.count) else { throw bad("a line offset points past the file") }
            let at = Int(lo)
            let y = try i32(at) - w.1, n = try i32(at + 4)
            guard y >= 0, y < H, n == lineData, at + 8 + n <= b.count else { throw bad("a scanline is damaged") }
            var q = at + 8
            for (k, c) in channels.enumerated() {
                let dst = gray && c.name == "Y" ? [0, 1, 2] : slot[c.name].map { [$0] } ?? []
                for x in 0 ..< W {
                    let v = value(q + x * sizes[k], c.type)
                    for s in dst { rgb[(y * W + x) * 3 + s] = v.isFinite ? max(0, v) : 0 }
                }
                q += W * sizes[k]
            }
        }
        return (EnvImage(width: W, height: H, rgb: rgb), recipe)
    }
}
