// Filigrana: the control cage a .rendre carries as `rendre.filigrana` (the file format notes
// read as Rendre web's rtFiliRead / rtFiliBuildParts / rtFiliGround / rtFiliLineData read it. The block stays in the
// scene as written (Save keeps it whole, with `on` and the switches as they stand); everything here is derived from it on
// every pack and none of it is saved as geometry.
//
// Render parts, after the Floor in rt.parts order: the membrane (one part per heat level of 4, real flat triangles), then
// the stones (one part per body and heat level of 8). A stone is an analytic sphere; it also owns one degenerate
// placeholder triangle (its three corners at its centre) so its part, material and id resolve through the lean ranges as a
// triangle's do. Placeholders come last in the triangle order and stay out of the triangle structure.
import Foundation
import RendreDoc
import RendreShared

public struct Filigrana: Sendable {
    public struct Body: Sendable {
        public var name: String
        public var radius: Double
        public var meanEdge: Double
        public var points: [Float]
        public var heat: [Double]
        public var edges: [Int]
        public var cls: [Int]
        public var polys: [[Float]?]?
        public var faces: [[Int]]
        /// Each point's unlifted foot (spec §3.1), 3 per point; nil without settings.stems.
        public var stems: [Float]?
    }

    public struct Settings: Sendable {
        public var lines = true, creaseDashes = true, membrane = false, sizeByHeat = false
        public var sizeByHeatMax = 1.35, lineWidthPx = 1.4, dash = 1.0, dashK = 0.17, intensity = 0.4
        public var stems = false
        /// One alpha over the whole cage (spec 115 §3.2), 0…1; absent in the file means 1.
        public var opacity = 1.0
    }

    /// One part the cage stands in the trace as.
    public struct RenderPart: Sendable {
        public var name: String
        /// Membrane: triangle soup. Stones: one placeholder triangle per stone.
        public var positions: [Float]
        /// Stones only: (centre x, y, z, radius) per stone, in placeholder order.
        public var spheres: [Float]?
        public var record: [String: JSONValue]
    }

    public var on: Bool
    public var settings: Settings
    public var palette: [String: String]
    public var bodies: [Body]

    public static let levels = 8
    public static let goldF0: [Double] = [1.000, 0.782, 0.344]   // gold's measured n, k over the sRGB primaries (Real-Time Rendering 4th ed., Table 9.2)
    public static let diamondIOR = 2.417, diamondAbbe = 55.3
    public static let defaultGold = "#f2c25a"
    public static let clear: [Double] = [0.985, 0.99, 1.0]
    public static let defaultPalette = ["gold": defaultGold, "canary": "#ffd84a", "clear": "#dbebff", "lineHot": "#8a5cff", "lineCool": "#8a8f96"]
    /// Floats per line segment: a (3), b (3), heat at a and b, arc length at a and b, the edge's length, its class, the dash period.
    public static let segFloats = 13
    /// The class a stem segment carries (edge classes are 0…3).
    public static let stemClass: Float = 4

    /// The block of `doc`, or nil when it has none, it is a later version, or no body passes its checks.
    public init?(document doc: RendreDocument) { self.init(block: doc.scene["filigrana"]) }

    public init?(block: JSON?) {
        guard let o = block?.object, let bs = o["bodies"]?.array else { return nil }
        if let v = o["v"]?.double, v > 1 { return nil }
        let s = o["settings"]?.object ?? JSONObject()
        func flag(_ k: String, _ d: Bool) -> Bool {
            guard let j = s[k] else { return d }
            if let b = j.bool { return b }
            if let n = j.double { return n != 0 && !n.isNaN }
            return !j.isNull && j.string.map { !$0.isEmpty } ?? true
        }
        func num(_ k: String, _ d: Double) -> Double { s[k]?.double ?? d }
        var st = Settings()
        st.lines = flag("lines", true); st.creaseDashes = flag("creaseDashes", true); st.membrane = flag("membrane", false)
        st.sizeByHeat = flag("sizeByHeat", false); st.sizeByHeatMax = num("sizeByHeatMax", 1.35)
        st.lineWidthPx = num("lineWidthPx", 1.4); st.dash = num("dash", 1); st.dashK = num("dashK", 0.17); st.intensity = num("intensity", 0.4)
        st.stems = flag("stems", false) && (s["lift"]?.double ?? 0) > 0
        if let o = s["opacity"]?.double, o.isFinite { st.opacity = max(0, min(1, o)) }
        var pal = Self.defaultPalette
        if let p = o["palette"]?.object { for (k, v) in p.entries { if let x = v.string { pal[k] = x } } }
        var bodies: [Body] = []
        for bj in bs {
            guard let b = bj.object, let pa = b["points"]?.array, pa.count % 3 == 0, !pa.isEmpty else { continue }
            let pts = pa.map { Float($0.double ?? 0) }
            let n = pts.count / 3
            let ha = b["heat"]?.array
            let heat = ha.map { $0.count == n } == true ? ha!.map { max(0, min(1, $0.double ?? 0)) } : [Double](repeating: 0, count: n)
            func ints(_ a: [JSON]) -> [Int]? {
                var out: [Int] = []
                for j in a { guard let d = j.double, d == d.rounded(), d >= 0, d < Double(n) else { return nil }; out.append(Int(d)) }
                return out
            }
            let ea = b["edges"]?.array ?? []
            let edges = ea.count % 2 == 0 ? (ints(ea) ?? []) : []
            let ne = edges.count / 2
            let ca = b["cls"]?.array
            let cls = ca.map { $0.count == ne } == true ? ca!.map { c -> Int in let d = c.double ?? 0; return [0, 1, 2, 3].contains(d) ? Int(d) : 0 } : [Int](repeating: 0, count: ne)
            var polys: [[Float]?]? = nil
            if let pl = b["polys"]?.array, pl.count == ne {
                polys = pl.map { q in
                    guard let a = q.array, !a.isEmpty, a.count % 3 == 0 else { return nil }
                    return a.map { Float($0.double ?? 0) }
                }
            }
            let faces = (b["faces"]?.array ?? []).compactMap { f -> [Int]? in
                guard let a = f.array, a.count >= 3, let x = ints(a) else { return nil }
                return x
            }
            let r = (b["radius"]?.double ?? 0) > 0 ? b["radius"]!.double! : 0.01
            let me = (b["meanEdge"]?.double ?? 0) > 0 ? b["meanEdge"]!.double! : r / 0.07
            var stems: [Float]? = nil
            if st.stems, let sa = b["stems"]?.array, sa.count == pts.count { stems = sa.map { Float($0.double ?? 0) } }
            bodies.append(Body(name: b["name"]?.string ?? "Body", radius: r, meanEdge: me, points: pts, heat: heat, edges: edges,
                               cls: cls, polys: polys, faces: faces, stems: stems))
        }
        if bodies.isEmpty { return nil }
        on = o["on"]?.bool ?? true
        settings = st
        palette = pal
        self.bodies = bodies
    }

    // MARK: material

    public static func hexLinear(_ hex: String?) -> [Double] {
        let v = Int((hex ?? "#ffffff").replacingOccurrences(of: "#", with: ""), radix: 16) ?? 0
        return [(v >> 16) & 255, (v >> 8) & 255, v & 255].map { c in
            let x = Double(c) / 255
            return x <= 0.04045 ? x / 12.92 : pow((x + 0.055) / 1.055, 2.4)
        }
    }
    public static func smoothstep(_ a: Double, _ b: Double, _ x: Double) -> Double { let t = max(0, min(1, (x - a) / (b - a))); return t * t * (3 - 2 * t) }
    static func mix(_ a: [Double], _ b: [Double], _ t: Double) -> [Double] { zip(a, b).map { $0 + ($1 - $0) * t } }
    static func vec(_ a: [Double]) -> JSONValue { .array(a.map { .number($0) }) }

    /// rtFiliMaterial: one family whose metal/dielectric mix and absorption tint move with heat q. Diamond's index on the
    /// dielectric side at every heat; Beer-Lambert absorb so a path through the diameter transmits the gem colour^1.5.
    public func stoneRecord(_ q: Double, radius: Double) -> [String: JSONValue] {
        let metal = Self.smoothstep(0.6, 0.85, q), tint = Self.smoothstep(0.08, 0.5, q)
        let gold = (palette["gold"] ?? "").lowercased() == Self.defaultGold ? Self.goldF0 : Self.hexLinear(palette["gold"])
        let gem = Self.mix(Self.clear, Self.hexLinear(palette["canary"]), tint)
        return ["name": .string("Filigrana \(Int((q * 100).rounded()))"), "cat": .string("Filigrana"), "base": Self.vec(Self.mix(gem, gold, metal)),
                "metallic": .number(metal), "rough": .number(0.02), "ior": .number(Self.diamondIOR), "abbe": .number(Self.diamondAbbe),
                "trans": .number(1), "coat": .number(0), "coatRough": .number(0), "sheen": .number(0), "emis": Self.vec([0, 0, 0]),
                "emisStr": .number(0), "isolate": .number(1), "absorb": .number(0.75 / max(radius, 1e-6))]
    }

    /// rtFiliFilm: a non-refracting ghost film, faint face-on and stronger at grazing angles.
    public func filmRecord(_ q: Double) -> [String: JSONValue] {
        let tint = Self.smoothstep(0.08, 0.5, q), metal = Self.smoothstep(0.6, 0.85, q)
        let base = Self.mix(Self.mix([0.85, 0.9, 1.0], Self.hexLinear(palette["canary"]), tint), Self.hexLinear(palette["gold"]), metal)
        let k = 0.5 + max(0, min(1, settings.intensity))
        return ["name": .string("Filigrana film \(Int((q * 100).rounded()))"), "cat": .string("Filigrana"), "base": Self.vec(base),
                "metallic": .number(0), "rough": .number(0.05), "ior": .number(1.5), "trans": .number(0), "coat": .number(0),
                "coatRough": .number(0), "sheen": .number(0), "emis": Self.vec([0, 0, 0]), "emisStr": .number(0), "phantom": .number(1),
                "frontOp": .number(0.05 * k), "edgeOp": .number(0.4 * k), "falloff": .number(2.5)]
    }

    public func radius(_ b: Body, _ i: Int) -> Double {
        b.radius * (settings.sizeByHeat ? 1 + (max(1, settings.sizeByHeatMax) - 1) * b.heat[i] : 1)
    }

    /// JS Math.round for the non-negative values heat levels take.
    static func jsRound(_ x: Double) -> Int { Int((x + 0.5).rounded(.down)) }

    // MARK: parts

    /// The parts the cage adds while it is on: the membrane's levels (with settings.membrane), then each body's stone levels.
    public func renderParts() -> [RenderPart] {
        guard on else { return [] }
        var out: [RenderPart] = []
        if settings.membrane {
            let lv = 4
            var tri: [Int: [Float]] = [:]
            for b in bodies {
                for fc in b.faces {
                    var h = 0.0
                    for i in fc { h += b.heat[i] }
                    let L = Self.jsRound(h / Double(fc.count) * Double(lv))
                    func P(_ i: Int) -> [Float] { [b.points[i * 3], b.points[i * 3 + 1], b.points[i * 3 + 2]] }
                    var k = 1
                    while k + 1 < fc.count { tri[L, default: []] += P(fc[0]) + P(fc[k]) + P(fc[k + 1]); k += 1 }
                }
            }
            for L in tri.keys.sorted() {
                out.append(RenderPart(name: "Filigrana · film · \(Int((Double(L) / Double(lv) * 100).rounded()))", positions: tri[L]!, spheres: nil,
                                      record: filmRecord(Double(L) / Double(lv))))
            }
        }
        for b in bodies {
            var byLevel: [Int: [Int]] = [:]
            for i in 0 ..< b.heat.count { byLevel[Self.jsRound(b.heat[i] * Double(Self.levels)), default: []].append(i) }
            for L in byLevel.keys.sorted() {
                let ids = byLevel[L]!
                var pos = [Float](), sph = [Float]()
                pos.reserveCapacity(ids.count * 9); sph.reserveCapacity(ids.count * 4)
                for i in ids {
                    let c = [b.points[i * 3], b.points[i * 3 + 1], b.points[i * 3 + 2]]
                    pos += c + c + c
                    sph += c + [Float(radius(b, i))]
                }
                let q = Double(L) / Double(Self.levels)
                out.append(RenderPart(name: "Filigrana · \(b.name) · \(Int((q * 100).rounded()))", positions: pos, spheres: sph,
                                      record: stoneRecord(q, radius: b.radius)))
            }
        }
        return out
    }

    /// rtFiliGround: the floor while the cage is shown, below its lowest stone (and lowest membrane corner), never above `base`.
    public func ground(base: Double) -> Double {
        guard on else { return base }
        var lo = Double.infinity
        for b in bodies { for i in 0 ..< b.heat.count { lo = min(lo, Double(b.points[i * 3 + 1]) - radius(b, i)) } }
        if settings.membrane { for b in bodies { for fc in b.faces { for i in fc { lo = min(lo, Double(b.points[i * 3 + 1])) } } } }
        return lo - 1e-4 < base ? lo - 1e-4 : base
    }

    /// rtFiliLineData: one record per drawn sub-segment (segFloats each); stems (settings.stems) follow as class-4 segments.
    public func lineSegments() -> [Float] {
        guard on, settings.lines else { return [] }
        var out: [Float] = []
        for b in bodies {
            let period = (settings.dashK != 0 ? settings.dashK : 0.17) * b.meanEdge
            func P(_ i: Int) -> [Float] { [b.points[i * 3], b.points[i * 3 + 1], b.points[i * 3 + 2]] }
            for e in 0 ..< b.edges.count / 2 {
                let ia = b.edges[e * 2], ib = b.edges[e * 2 + 1]
                var poly = [P(ia)]
                if let inner = b.polys?[e] { var k = 0; while k + 2 < inner.count { poly.append([inner[k], inner[k + 1], inner[k + 2]]); k += 3 } }
                poly.append(P(ib))
                var d: [Double] = [], L = 0.0
                for k in 1 ..< poly.count {
                    let s = sqrt(pow(Double(poly[k][0]) - Double(poly[k - 1][0]), 2) + pow(Double(poly[k][1]) - Double(poly[k - 1][1]), 2)
                                 + pow(Double(poly[k][2]) - Double(poly[k - 1][2]), 2))
                    d.append(s); L += s
                }
                if !(L > 0) { continue }
                var s = 0.0
                for k in 1 ..< poly.count {
                    if d[k - 1] > 0 {
                        out += poly[k - 1] + poly[k]
                        out += [Float(b.heat[ia]), Float(b.heat[ib]), Float(s), Float(s + d[k - 1]), Float(L), Float(b.cls[e]), Float(period)]
                    }
                    s += d[k - 1]
                }
            }
            if let st = b.stems {
                for i in 0 ..< b.heat.count {
                    let f = [st[i * 3], st[i * 3 + 1], st[i * 3 + 2]], p = P(i)
                    if f == p { continue }
                    let L = sqrt(pow(Double(p[0] - f[0]), 2) + pow(Double(p[1] - f[1]), 2) + pow(Double(p[2] - f[2]), 2))
                    out += f + p + [0, 0, 0, Float(L), Float(L), Self.stemClass, Float(period)]
                }
            }
        }
        return out
    }

    /// The block with `on`, the three switches and the opacity as given, every other key as written. An opacity of 1 or
    /// more removes the key, as Unreason writes it (present only below 1).
    public static func block(_ block: JSON?, on: Bool? = nil, lines: Bool? = nil, creaseDashes: Bool? = nil, membrane: Bool? = nil,
                             opacity: Double? = nil) -> JSON? {
        guard var o = block?.object else { return block }
        if let on { o["on"] = .bool(on) }
        var s = o["settings"]?.object ?? JSONObject()
        if let lines { s["lines"] = .bool(lines) }
        if let creaseDashes { s["creaseDashes"] = .bool(creaseDashes) }
        if let membrane { s["membrane"] = .bool(membrane) }
        if let opacity, opacity.isFinite { if opacity >= 1 { s["opacity"] = nil } else { s["opacity"] = .num(max(0, opacity)) } }
        if lines != nil || creaseDashes != nil || membrane != nil || opacity != nil { o["settings"] = .object(s) }
        return .object(o)
    }
}
