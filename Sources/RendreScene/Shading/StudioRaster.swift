// The parametric studio rasterizer: rendre.html's _hdriAmbientImage, rtHdriStrobeRaster and
// rtHdriComposite. Arithmetic runs in Double (JS numbers) and every image store rounds to Float32,
// as the web's Float32Arrays do. Direction convention: u → azimuth (u·2−1)·π, v → elevation (0.5−v)·π.
import Foundation
import RendreDoc
import RendreShared

public enum StudioRaster {
    /// One strobe as the web reads it: `x || default` for every field, so 0 and absent both take the default.
    public struct Strobe: Sendable, Equatable {
        public var kind: String
        public var azimuth, elevation: Double?
        public var sizeU, sizeV, intensity, edgeSoftness, falloff: Double?
        public var color: [Double]
        public var enabled: Bool

        public init(kind: String, azimuth: Double?, elevation: Double?, sizeU: Double?, sizeV: Double?, intensity: Double?,
                    color: [Double], edgeSoftness: Double?, falloff: Double?, enabled: Bool) {
            self.kind = kind; self.azimuth = azimuth; self.elevation = elevation; self.sizeU = sizeU; self.sizeV = sizeV
            self.intensity = intensity; self.color = color; self.edgeSoftness = edgeSoftness; self.falloff = falloff; self.enabled = enabled
        }

        /// A catalogued recipe strobe: the table carries no `enabled`, and the web stamps it true on instantiation.
        public init(_ s: RendreShared.Strobe) {
            func d(_ k: String) -> Double? { s.fields[k]?.double }
            self.init(kind: s.kind, azimuth: s.azimuth, elevation: s.elevation, sizeU: s.sizeU, sizeV: s.sizeV, intensity: s.intensity,
                      color: s.color, edgeSoftness: d("edgeSoftness"), falloff: d("falloff"), enabled: s.fields["enabled"].map { $0 != .bool(false) } ?? true)
        }

        /// A strobe saved in a .rendre's env.hdriRecipe; rtHdriComposite skips any whose `enabled` is not truthy.
        public init?(saved j: JSON) {
            guard let o = j.object else { return nil }
            func d(_ k: String) -> Double? { o[k]?.double }
            let en: Bool
            switch o["enabled"] {
            case .bool(let b)?: en = b
            case .number(let n, _)?: en = n != 0 && !n.isNaN
            case .string(let s)?: en = !s.isEmpty
            case .array?, .object?: en = true
            default: en = false
            }
            self.init(kind: o["kind"]?.string ?? "softbox", azimuth: d("azimuth"), elevation: d("elevation"), sizeU: d("sizeU"), sizeV: d("sizeV"),
                      intensity: d("intensity"), color: o["color"]?.doubles ?? [1, 1, 1], edgeSoftness: d("edgeSoftness"),
                      falloff: d("falloff"), enabled: en)
        }
    }

    public struct Recipe: Sendable {
        public let ambientKind: String
        public let ambientLevel: Double
        public let strobes: [Strobe]
    }

    /// The catalogued recipes by slug (HDRI_STUDIO_RECIPES).
    public static func recipes(_ lib: EnvironmentLibrary) -> [String: Recipe] {
        var out: [String: Recipe] = [:]
        for e in lib.environments {
            guard let r = e.recipe else { continue }
            out[e.slug] = Recipe(ambientKind: r.ambientKind, ambientLevel: r.ambientLevel, strobes: r.strobes.map(Strobe.init))
        }
        return out
    }

    @inline(__always) static func or(_ x: Double?, _ d: Double) -> Double {
        guard let x, x != 0, !x.isNaN else { return d }
        return x
    }
    @inline(__always) static func clamp01(_ x: Double) -> Double { max(0, min(1, x)) }

    /// _hdriAmbientImage: 'gray' brightens toward the zenith, anything else is the dark 'bay' with a cool glow below the horizon.
    public static func ambient(kind: String, level lvl: Double, width W: Int, height H: Int) -> [Float] {
        var rgb = [Float](repeating: 0, count: W * H * 3)
        for y in 0 ..< H {
            let v = (Double(y) + 0.5) / Double(H), elRad = (0.5 - v) * Double.pi
            let r: Float, g: Float, b: Float
            if kind == "gray" {
                let s = max(0, sin(elRad)), gv = lvl + lvl * 2.2 * pow(s, 1.4)
                r = Float(gv); g = r; b = r
            } else {
                let s = max(0, -sin(elRad)), gv = lvl + 0.05 * pow(s, 2.2)
                r = Float(gv); g = Float(gv * 0.98); b = Float(gv * 1.06)
            }
            for x in 0 ..< W { let o = (y * W + x) * 3; rgb[o] = r; rgb[o + 1] = g; rgb[o + 2] = b }
        }
        return rgb
    }

    @inline(__always) static func dir(azDeg: Double, elDeg: Double) -> SIMD3<Double> {
        let a = azDeg * Double.pi / 180, e = elDeg * Double.pi / 180, ce = cos(e)
        return SIMD3(ce * cos(a), sin(e), ce * sin(a))
    }

    /// _hdriFrame: tangent and bitangent about a direction.
    static func frame(_ d: SIMD3<Double>) -> (SIMD3<Double>, SIMD3<Double>) {
        let upX: Double = abs(d.y) < 0.93 ? 0 : 1, upY: Double = abs(d.y) < 0.93 ? 1 : 0
        var tx = upY * d.z, ty = -upX * d.z, tz = upX * d.y - upY * d.x
        var tl = hypot3(tx, ty, tz)
        if tl == 0 || tl.isNaN { tl = 1 }
        tx /= tl; ty /= tl; tz /= tl
        let bx = d.y * tz - d.z * ty, by = d.z * tx - d.x * tz, bz = d.x * ty - d.y * tx
        return (SIMD3(tx, ty, tz), SIMD3(bx, by, bz))
    }

    /// Math.hypot as V8 computes it: scaled by the largest magnitude, Kahan-compensated sum of squares.
    static func hypot3(_ a: Double, _ b: Double, _ c: Double) -> Double {
        let mx = max(abs(a), abs(b), abs(c))
        if mx == 0 { return 0 }
        if mx.isInfinite { return .infinity }
        var sum = 0.0, comp = 0.0
        for v in [a, b, c] {
            let n = v / mx, summand = n * n - comp, pre = sum + summand
            comp = (pre - sum) - summand; sum = pre
        }
        return sum.squareRoot() * mx
    }

    /// Per-strobe constants the raster reads at every pixel.
    struct Prepared {
        let s: Strobe
        let d: SIMD3<Double>, t: SIMD3<Double>, b: SIMD3<Double>
        let fall: Double, inten: Double
        init(_ s: Strobe) {
            self.s = s
            d = StudioRaster.dir(azDeg: s.azimuth ?? 0, elDeg: s.elevation ?? 0)
            (t, b) = StudioRaster.frame(d)
            fall = max(0.1, StudioRaster.or(s.falloff, 1)); inten = s.intensity ?? 0
        }
    }

    /// rtHdriStrobeRaster at (u, v) with the pixel's direction D precomputed; 0 = no contribution.
    @inline(__always) static func strobe(_ p: Prepared, u: Double, v: Double, D: SIMD3<Double>) -> Double {
        let s = p.s
        var m = 0.0
        if s.kind == "wash" {
            let azDeg = (u * 2 - 1) * 180
            var da = azDeg - (s.azimuth ?? 0)
            da = ((da + 180).truncatingRemainder(dividingBy: 360) + 360).truncatingRemainder(dividingBy: 360) - 180
            let span = max(1e-3, or(s.sizeU, 30))
            let ga = clamp01(1 - abs(da) / span)
            let elDeg = (0.5 - v) * 180
            let elLo = (s.elevation ?? 0) - or(s.sizeV, 30), elHi = (s.elevation ?? 0) + or(s.sizeV, 30)
            let soft = max(0.02, or(s.edgeSoftness, 0.35))
            let bandH = max((elHi - elLo) * soft, 1)
            let ge = clamp01((elDeg - elLo) / bandH) * clamp01((elHi - elDeg) / bandH)
            m = pow(ga, 1.6) * ge
            if m <= 0 { return 0 }
            return pow(m, p.fall) * p.inten
        }
        let d = p.d
        let dot = max(-1, min(1, D.x * d.x + D.y * d.y + D.z * d.z))
        if s.kind == "disc" {
            let ang = acos(dot) * 180 / Double.pi, rad = max(0.1, or(s.sizeU, 3))
            m = clamp01((rad - ang) / (rad * 0.45 + 0.15)); m = m * m
        } else if s.kind == "ring" {
            let ang = acos(dot) * 180 / Double.pi, rad = or(s.sizeU, 30), width = max(0.1, or(s.sizeV, 10))
            m = clamp01(1 - abs(ang - rad) / width); m = m * m
        } else {
            if dot <= 0 { return 0 }
            let t = p.t, b = p.b
            let pt = D.x * t.x + D.y * t.y + D.z * t.z, pb = D.x * b.x + D.y * b.y + D.z * b.z
            let xa = atan2(pt, max(dot, 1e-6)) * 180 / Double.pi
            let yb = atan2(pb, max(dot, 1e-6)) * 180 / Double.pi
            let wa = or(s.sizeU, 8), wb = or(s.sizeV, 8), soft = max(0.02, or(s.edgeSoftness, 0.18))
            let sa = max(wa * soft, 1.0), sb = max(wb * soft, 1.0)
            let ga = clamp01((wa - abs(xa)) / sa), gb = clamp01((wb - abs(yb)) / sb)
            m = (ga * ga * (3 - 2 * ga)) * (gb * gb * (3 - 2 * gb))
        }
        if m <= 0 { return 0 }
        return pow(m, p.fall) * p.inten
    }

    /// rtHdriComposite: `base` (W·H·3, already at this size) plus every enabled strobe, added in place.
    /// `rows` limits the work to a subset of rows (the gates sample sparse rows of a full-size dome).
    public static func composite(base: [Float], strobes: [Strobe], width W: Int, height H: Int, rows: [Int]? = nil) -> [Float] {
        var rgb = base
        let ys = rows ?? Array(0 ..< H)
        var cosAz = [Double](repeating: 0, count: W), sinAz = [Double](repeating: 0, count: W), us = [Double](repeating: 0, count: W)
        for x in 0 ..< W {
            let u = (Double(x) + 0.5) / Double(W), az = (u * 2 - 1) * Double.pi
            us[x] = u; cosAz[x] = cos(az); sinAz[x] = sin(az)
        }
        for s in strobes where s.enabled {
            let p = Prepared(s)
            let c0 = s.color.count > 0 ? s.color[0] : .nan, c1 = s.color.count > 1 ? s.color[1] : .nan, c2 = s.color.count > 2 ? s.color[2] : .nan
            for y in ys {
                let v = (Double(y) + 0.5) / Double(H), el = (0.5 - v) * Double.pi, ce = cos(el), se = sin(el)
                for x in 0 ..< W {
                    let D = SIMD3(ce * cosAz[x], se, ce * sinAz[x])
                    let m = strobe(p, u: us[x], v: v, D: D)
                    if m <= 0 { continue }
                    let o = (y * W + x) * 3
                    rgb[o] = Float(Double(rgb[o]) + m * c0); rgb[o + 1] = Float(Double(rgb[o + 1]) + m * c1)
                    rgb[o + 2] = Float(Double(rgb[o + 2]) + m * c2)
                }
            }
        }
        return rgb
    }

    /// A catalogued studio rasterized at W×H: its ambient bed plus its strobes.
    public static func image(_ r: Recipe, width W: Int = 2048, height H: Int = 1024) -> EnvImage {
        EnvImage(width: W, height: H, rgb: composite(base: ambient(kind: r.ambientKind, level: r.ambientLevel, width: W, height: H),
                                                     strobes: r.strobes, width: W, height: H))
    }
}
