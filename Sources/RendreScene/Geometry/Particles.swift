// Particles suspended in a medium (specks floating in tea, dust in resin). A material setting: the medium record carries
//   medium.particles = { count, size (mm), sizeVar (0..1), color [r,g,b] linear, glint (0..1), seed }
// and nothing else is saved. Every edition regenerates the same specks from those numbers:
//   - rng = mulberry32(seed >>> 0); each candidate consumes exactly five draws: x, y, z inside the part's bounds, then u (size),
//     then g (glint). Diameter mm = size * (1 + sizeVar * (2u - 1)); radius in stage units = diameter / 2 / mm.perUnit.
//   - a candidate is kept when it lies inside the part's triangles (ray parity along +X) and at least one radius from every
//     triangle; candidates stop at `count` kept or after count * 100 + 1000 tries. A speck is a glint when g < glint.
// They render as analytic spheres through the path Filigrana's stones use (RenderPart.spheres), as two derived parts per
// medium part, "<part> · specks" and "<part> · glints", after the cage's parts. Never rows in the PARTS list, never saved.
// The specks are opaque (the path tracer's medium span does not nest: a refracting speck would invert the tea around it).
import Foundation
import simd
import RendreDoc
import RendreShared

public enum Particles {
    public struct Spec: Equatable, Sendable {
        public var count: Int
        public var size: Double
        public var sizeVar: Double
        public var color: [Double]
        public var glint: Double
        public var seed: UInt32
        /// 0 still … 1; default 0.3. driftSpeed multiplies the swirl's cycles per loop (each at least 1, whole numbers).
        public var drift: Double
        public var driftSpeed: Double
        public init(count: Int, size: Double, sizeVar: Double, color: [Double], glint: Double, seed: UInt32, drift: Double = 0.3, driftSpeed: Double = 1) {
            self.count = count; self.size = size; self.sizeVar = sizeVar; self.color = color; self.glint = glint; self.seed = seed
            self.drift = drift; self.driftSpeed = driftSpeed
        }
    }

    public static let maxCount = 50_000
    /// A gate's deliberate breakage (never set outside a gate): "anywhere" skips the inside test, "surface" the clearance, "seedless" ignores the seed.
    nonisolated(unsafe) public static var gateMutation: String? = nil
    public static let defaultColor = [0.12, 0.07, 0.04]
    public static let glintColor = [0.95, 0.80, 0.52]

    /// The record's particles, or nil when off (no key, count 0, a bad number).
    public static func spec(_ m: JSONObject?) -> Spec? {
        guard let p = m?["medium"]?.object?["particles"]?.object, let c = p["count"]?.double, c.isFinite, c >= 1 else { return nil }
        let size = p["size"]?.double ?? 0.5
        guard size.isFinite, size > 0 else { return nil }
        var col = defaultColor
        if let a = p["color"]?.doubles, a.count == 3, a.allSatisfy({ $0.isFinite }) { col = a }
        let sv = p["sizeVar"]?.double ?? 0.5, gl = p["glint"]?.double ?? 0.2, sd = p["seed"]?.double ?? 1
        return Spec(count: min(maxCount, Int(c)), size: size, sizeVar: max(0, min(1, sv.isFinite ? sv : 0.5)),
                    color: col, glint: max(0, min(1, gl.isFinite ? gl : 0.2)),
                    seed: UInt32(truncatingIfNeeded: Int64(sd.isFinite ? sd.rounded(.down) : 1)),
                    drift: max(0, min(1, p["drift"]?.double.flatMap { $0.isFinite ? $0 : nil } ?? 0.3)),
                    driftSpeed: max(0.25, min(8, p["driftSpeed"]?.double.flatMap { $0.isFinite ? $0 : nil } ?? 1)))
    }

    /// mulberry32 exactly as the web's one-liner writes it (t ^= t + Math.imul(t ^ t>>>7, t|61)).
    public final class RNG {
        var a: UInt32
        public init(_ s: UInt32) { a = s }
        public func next() -> Double {
            a = a &+ 0x6D2B79F5
            var t = (a ^ (a >> 15)) &* (a | 1)
            t = t ^ (t &+ ((t ^ (t >> 7)) &* (t | 61)))
            return Double(t ^ (t >> 14)) / 4294967296.0
        }
    }

    /// (centre x, y, z, radius) per speck and whether it is a glint.
    public struct Speck: Equatable, Sendable {
        public var x: Float, y: Float, z: Float, r: Float, glint: Bool
        /// Drift: the farthest the swirl may carry it (stage units), each axis' two phases and base cycle count.
        public var budget: Float = 0
        public var pa = SIMD3<Float>(0, 0, 0), pb = SIMD3<Float>(0, 0, 0), cycles = SIMD3<Float>(1, 1, 1)
    }

    /// Where a speck stands a fraction `u` of the way round the loop (u 0 and 1 are the still position): per axis
    /// 0.65 sin(2 pi n u + a) + 0.35 sin(2 pi (n + 1) u + b), each minus its value at u = 0, scaled so the carry never
    /// passes `budget` (the clearance the generator found, so a speck never leaves the liquid). n = max(1, round(cycles * speed)).
    public static func position(_ k: Speck, u: Double, speed: Double) -> SIMD3<Float> {
        var d = SIMD3<Double>(0, 0, 0)
        for a in 0 ..< 3 {
            let n = max(1.0, (Double(k.cycles[a]) * speed).rounded()), pa = Double(k.pa[a]), pb = Double(k.pb[a])
            let w = 0.65 * (sin(2 * .pi * n * u + pa) - sin(pa)) + 0.35 * (sin(2 * .pi * (n + 1) * u + pb) - sin(pb))
            d[a] = w * Double(k.budget) / (2 * 3.0.squareRoot())
        }
        return SIMD3(Float(Double(k.x) + d.x), Float(Double(k.y) + d.y), Float(Double(k.z) + d.z))
    }

    /// A triangle grid over a soup (3 floats per vertex, 9 per triangle) answering "inside?" and "how far from the surface?".
    final class Grid {
        let tri: [Float]
        let n: Int
        let lo: SIMD3<Double>, cell: SIMD3<Double>
        let dims: SIMD3<Int>
        var cells: [[Int32]]
        var stamp: [Int32]
        var stampNow: Int32 = 0

        init(_ t: [Float]) {
            tri = t; n = t.count / 9
            var mn = SIMD3<Double>(repeating: .infinity), mx = SIMD3<Double>(repeating: -.infinity)
            for i in stride(from: 0, to: t.count, by: 3) {
                let p = SIMD3(Double(t[i]), Double(t[i + 1]), Double(t[i + 2]))
                mn = simd_min(mn, p); mx = simd_max(mx, p)
            }
            if n == 0 { mn = .zero; mx = .zero }
            lo = mn
            let ext = simd_max(mx - mn, SIMD3(repeating: 1e-9))
            let target = max(1.0, Double(n).squareRoot()), longest = max(ext.x, max(ext.y, ext.z))
            // about one cell per sqrt(n) of the longest span, at most 96 per axis, a cell never thinner than a hundredth of the span
            let side = max(longest / min(96, target * 2), longest / 100)
            var d = SIMD3<Int>(0, 0, 0)
            for k in 0 ..< 3 { d[k] = max(1, min(96, Int((ext[k] / side).rounded(.up)))) }
            dims = d
            cell = SIMD3(ext.x / Double(d.x), ext.y / Double(d.y), ext.z / Double(d.z))
            cells = [[Int32]](repeating: [], count: d.x * d.y * d.z)
            stamp = [Int32](repeating: 0, count: n)
            for i in 0 ..< n {
                let a = v(i, 0), b = v(i, 1), c = v(i, 2)
                let tmin = simd_min(a, simd_min(b, c)), tmax = simd_max(a, simd_max(b, c))
                let c0 = cellIndex(tmin), c1 = cellIndex(tmax)
                for z in c0.z ... c1.z { for y in c0.y ... c1.y { for x in c0.x ... c1.x { cells[(z * d.y + y) * d.x + x].append(Int32(i)) } } }
            }
        }

        @inline(__always) func v(_ i: Int, _ k: Int) -> SIMD3<Double> {
            let o = i * 9 + k * 3
            return SIMD3(Double(tri[o]), Double(tri[o + 1]), Double(tri[o + 2]))
        }
        func cellIndex(_ p: SIMD3<Double>) -> SIMD3<Int> {
            var c = SIMD3<Int>(0, 0, 0)
            for k in 0 ..< 3 { c[k] = max(0, min(dims[k] - 1, Int(((p[k] - lo[k]) / cell[k]).rounded(.down)))) }
            return c
        }

        /// Ray parity from p along +X.
        func inside(_ p: SIMD3<Double>) -> Bool {
            let c = cellIndex(p)
            stampNow &+= 1
            var hits = 0
            for x in c.x ..< dims.x {
                for ti in cells[(c.z * dims.y + c.y) * dims.x + x] {
                    let i = Int(ti)
                    if stamp[i] == stampNow { continue }
                    stamp[i] = stampNow
                    let a = v(i, 0), b = v(i, 1), cc = v(i, 2)
                    // project on (y, z): is (p.y, p.z) inside the triangle, and is the plane's x ahead of p?
                    let e1 = SIMD2(b.y - a.y, b.z - a.z), e2 = SIMD2(cc.y - a.y, cc.z - a.z), q = SIMD2(p.y - a.y, p.z - a.z)
                    let det = e1.x * e2.y - e1.y * e2.x
                    if abs(det) < 1e-18 { continue }
                    let s = (q.x * e2.y - q.y * e2.x) / det, t = (e1.x * q.y - e1.y * q.x) / det
                    if s < 0 || t < 0 || s + t >= 1 { continue }
                    let xh = a.x + s * (b.x - a.x) + t * (cc.x - a.x)
                    if xh > p.x { hits += 1 }
                }
            }
            return hits & 1 == 1
        }

        /// The distance from p to the nearest triangle, or `cap` when none is nearer.
        func nearest(_ p: SIMD3<Double>, cap: Double) -> Double {
            let c0 = cellIndex(p - SIMD3(repeating: cap)), c1 = cellIndex(p + SIMD3(repeating: cap))
            stampNow &+= 1
            var best = cap * cap
            for z in c0.z ... c1.z { for y in c0.y ... c1.y { for x in c0.x ... c1.x {
                for ti in cells[(z * dims.y + y) * dims.x + x] {
                    let i = Int(ti)
                    if stamp[i] == stampNow { continue }
                    stamp[i] = stampNow
                    best = min(best, Self.dist2(p, v(i, 0), v(i, 1), v(i, 2)))
                }
            } } }
            return best.squareRoot()
        }

        /// Is every triangle at least r from p?
        func clear(_ p: SIMD3<Double>, _ r: Double) -> Bool {
            let c0 = cellIndex(p - SIMD3(repeating: r)), c1 = cellIndex(p + SIMD3(repeating: r))
            stampNow &+= 1
            for z in c0.z ... c1.z { for y in c0.y ... c1.y { for x in c0.x ... c1.x {
                for ti in cells[(z * dims.y + y) * dims.x + x] {
                    let i = Int(ti)
                    if stamp[i] == stampNow { continue }
                    stamp[i] = stampNow
                    if Self.dist2(p, v(i, 0), v(i, 1), v(i, 2)) < r * r { return false }
                }
            } } }
            return true
        }

        /// Squared distance from p to triangle abc (Ericson, Real-Time Collision Detection 5.1.5).
        static func dist2(_ p: SIMD3<Double>, _ a: SIMD3<Double>, _ b: SIMD3<Double>, _ c: SIMD3<Double>) -> Double {
            let ab = b - a, ac = c - a, ap = p - a
            let d1 = simd_dot(ab, ap), d2 = simd_dot(ac, ap)
            if d1 <= 0 && d2 <= 0 { return simd_length_squared(ap) }
            let bp = p - b, d3 = simd_dot(ab, bp), d4 = simd_dot(ac, bp)
            if d3 >= 0 && d4 <= d3 { return simd_length_squared(bp) }
            let vc = d1 * d4 - d3 * d2
            if vc <= 0 && d1 >= 0 && d3 <= 0 { let t = d1 / (d1 - d3); return simd_length_squared(p - (a + ab * t)) }
            let cp = p - c, d5 = simd_dot(ab, cp), d6 = simd_dot(ac, cp)
            if d6 >= 0 && d5 <= d6 { return simd_length_squared(cp) }
            let vb = d5 * d2 - d1 * d6
            if vb <= 0 && d2 >= 0 && d6 <= 0 { let t = d2 / (d2 - d6); return simd_length_squared(p - (a + ac * t)) }
            let va = d3 * d6 - d5 * d4
            if va <= 0 && (d4 - d3) >= 0 && (d5 - d6) >= 0 {
                let t = (d4 - d3) / ((d4 - d3) + (d5 - d6)); return simd_length_squared(p - (b + (c - b) * t))
            }
            let den = 1 / (va + vb + vc), vv = vb * den, ww = vc * den
            return simd_length_squared(p - (a + ab * vv + ac * ww))
        }
    }

    /// The specks of one part: `positions` is its triangle soup in stage units, `perUnit` the file's mm per stage unit.
    public static func generate(positions: [Float], spec s: Spec, perUnit: Double) -> [Speck] {
        guard positions.count >= 9, perUnit > 0, perUnit.isFinite else { return [] }
        let g = Grid(positions)
        let mn = g.lo, ext = SIMD3(g.cell.x * Double(g.dims.x), g.cell.y * Double(g.dims.y), g.cell.z * Double(g.dims.z))
        let rng = RNG(gateMutation == "seedless" ? 0 : s.seed)
        var out: [Speck] = []
        out.reserveCapacity(s.count)
        var tries = 0
        let limit = s.count * 100 + 1000
        let rng2 = RNG(gateMutation == "seedless" ? 0 : s.seed ^ 0x9E37_79B9)   // drift draws come from their own stream: drift never moves a still position
        let amp = s.drift * 6 * s.size / perUnit
        while out.count < s.count && tries < limit {
            tries += 1
            let x = mn.x + rng.next() * ext.x, y = mn.y + rng.next() * ext.y, z = mn.z + rng.next() * ext.z
            let u = rng.next(), gl = rng.next()
            let r = s.size * (1 + s.sizeVar * (2 * u - 1)) / 2 / perUnit
            let p = SIMD3(x, y, z)
            guard r > 0, gateMutation == "anywhere" || g.inside(p) else { continue }
            let near = g.nearest(p, cap: r + amp)
            guard gateMutation == "surface" || near >= r else { continue }
            var k = Speck(x: Float(x), y: Float(y), z: Float(z), r: Float(r), glint: gl < s.glint)
            k.budget = gateMutation == "driftEscapes" ? Float(amp) : Float(max(0, min(amp, near - r)))
            for a in 0 ..< 3 {
                k.cycles[a] = Float(1 + Int(rng2.next() * 2)); k.pa[a] = Float(rng2.next() * 2 * .pi); k.pb[a] = Float(rng2.next() * 2 * .pi)
            }
            out.append(k)
        }
        return out
    }

    // MARK: render parts

    public static func speckRecord(_ s: Spec, name: String) -> [String: JSONValue] {
        ["name": .string(name), "cat": .string("Particles"), "base": .array(s.color.map { .number($0) }),
         "metallic": .number(0), "rough": .number(0.6), "ior": .number(1.5), "trans": .number(0), "coat": .number(0),
         "coatRough": .number(0), "sheen": .number(0), "emis": .array([.number(0), .number(0), .number(0)]), "emisStr": .number(0)]
    }
    public static func glintRecord(name: String) -> [String: JSONValue] {
        ["name": .string(name), "cat": .string("Particles"), "base": .array(glintColor.map { .number($0) }),
         "metallic": .number(1), "rough": .number(0.25), "ior": .number(1.5), "trans": .number(0), "coat": .number(0),
         "coatRough": .number(0), "sheen": .number(0), "emis": .array([.number(0), .number(0), .number(0)]), "emisStr": .number(0)]
    }

    /// One derived part: its owner is the import's index among the document's imports (the part index the stage uses).
    public struct Derived: Sendable {
        public var part: Filigrana.RenderPart; public var owner: Int; public var visible: Bool
        /// The specks in the sphere order of `part`, and the spec's drift speed (for `position`).
        public var specks: [Speck]; public var speed: Double; public var drift: Double
    }

    /// The parts the document's particle materials add, after the Filigrana cage's: per medium part (in part order) a specks
    /// part, then a glints part, each only when it has specks. A hidden part's specks are made too (marked hidden), so
    /// showing it needs no rebuild. The record carries `owner` so the app can hide them with their part.
    public static func derive(document doc: RendreDocument) -> [Derived] {
        // the pack, the material table and the scene load each ask: one generation per distinct input
        var key = "\(ImportScale.mmPerUnit(doc))"
        for p in doc.parts where p.src == "import" {
            guard let sp = spec(p.effectiveMaterial), let pos = p.mesh?.positions.values else { key += "|-"; continue }
            var h = Hasher(); h.combine(pos.count)
            for i in stride(from: 0, to: pos.count, by: max(1, pos.count / 4096)) { h.combine(pos[i]) }
            key += "|\(sp)|\(p.name ?? "")|\(p.visible)|\(h.finalize())"
        }
        key += "|\(gateMutation ?? "")"
        memoLock.lock(); defer { memoLock.unlock() }
        if let m = memo, m.key == key { return m.value }
        let v = deriveUncached(doc)
        memo = (key, v)
        return v
    }
    nonisolated(unsafe) private static var memo: (key: String, value: [Derived])?
    private static let memoLock = NSLock()

    static func deriveUncached(_ doc: RendreDocument) -> [Derived] {
        var out: [Derived] = []
        let per = ImportScale.mmPerUnit(doc)
        for (k, p) in doc.parts.filter({ $0.src == "import" }).enumerated() {
            guard let s = spec(p.effectiveMaterial), let pos = p.mesh?.positions.values else { continue }
            let ks = generate(positions: pos, spec: s, perUnit: per)
            let name = p.name ?? "Part"
            for glint in [false, true] {
                let mine = ks.filter { $0.glint == glint }
                if mine.isEmpty { continue }
                var position = [Float](), sph = [Float]()
                position.reserveCapacity(mine.count * 9); sph.reserveCapacity(mine.count * 4)
                for q in mine { position += [q.x, q.y, q.z, q.x, q.y, q.z, q.x, q.y, q.z]; sph += [q.x, q.y, q.z, q.r] }
                let nm = name + (glint ? " · glints" : " · specks")
                var rec = glint ? glintRecord(name: nm) : speckRecord(s, name: nm)
                rec["owner"] = .number(Double(k))
                out.append(Derived(part: Filigrana.RenderPart(name: nm, positions: position, spheres: sph, record: rec), owner: k, visible: p.visible,
                                   specks: mine, speed: s.driftSpeed, drift: s.drift))
            }
        }
        return out
    }

    public static func renderParts(document doc: RendreDocument) -> [Filigrana.RenderPart] { derive(document: doc).map(\.part) }

    /// The part's particle numbers as one comparable string (the editor rebuilds the scene when it changes).
    public static func signature(_ m: JSONObject?) -> String {
        guard let s = spec(m) else { return "" }
        return "\(s.count)|\(s.size)|\(s.sizeVar)|\(s.color)|\(s.glint)|\(s.seed)"
    }
}
