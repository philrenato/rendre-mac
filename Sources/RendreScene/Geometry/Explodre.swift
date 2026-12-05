// Explodre: the exploded view's solve and motion, ported from rendre.html (rtExSolve, _rtEx*, rtExApply,
// _rtExTravel, rtExDisplacementAt). Pure: parts in (rest triangle soups and per-corner normals), per-part rigid
// transforms out. Arithmetic is double precision in the web's order so the solve lands on the web's numbers.
//
// The solve, in four passes:
//   1 anchor     the largest part resting on the ground does not move
//   2 depth      parts whose boxes intersect share an edge; depth is graph distance from the anchor
//   3 direction  scored against the parent's box, every part already placed, and the material swept through
//                (triangle crossings along the relative motion), with a nested part's own axis preferred, hinges
//                (a slender pin through two parts, or a line contact) and curved channels (the screw a contact
//                patch is invariant under) asked first
//   4 distance   clearance plus one standing gap (RT_EX_GAP of the assembly's diameter)
// A part every direction drives through material is trapped: it travels only as far as its slack. When every
// moving part is trapped and the touch graph is a chain, each run is laid out along a line (a closed loop as a
// racetrack) at the pitch its posed links bear at, centered on the bounds it replaced. Under Apart a trapped part whose
// way out is blocked only by free parts leaving the same way has them pushed further (make way), and one blocked by
// parts leaving another way waits for a later phase of the move. Whatever ends below the ground lifts the whole assembly.
import Foundation
import simd

public enum Explodre {
    public typealias V = SIMD3<Double>

    public struct Box: Equatable {
        public var mn: V, mx: V
        public init(mn: V, mx: V) { self.mn = mn; self.mx = mx }
        public var c: V { V((mn.x + mx.x) / 2, (mn.y + mx.y) / 2, (mn.z + mx.z) / 2) }
    }

    /// One part as the solve reads it: its rest triangle soup (x, y, z per corner) and per-corner normals.
    public struct Part {
        public var pos: [Float]
        public var nrm: [Float]
        public var ground: Bool
        /// Held by hand: "stay" keeps it in place; "move" lets a trapped part take its pick anyway.
        public var hold: String?
        /// Opens: nil auto, "on" swing, "off" slide.
        public var hinge: String?
        public init(pos: [Float], nrm: [Float], ground: Bool = false, hold: String? = nil, hinge: String? = nil) {
            self.pos = pos; self.nrm = nrm; self.ground = ground; self.hold = hold; self.hinge = hinge
        }
    }

    public enum Pattern: String, CaseIterable { case apart, outward, along
        public var label: String { ["Apart", "Outward", "Along"][Self.allCases.firstIndex(of: self)!] } }
    public enum Order: String, CaseIterable { case together, outside, one
        public var label: String { ["Together", "Outside-in", "One by one"][Self.allCases.firstIndex(of: self)!] }
        var overlap: Double { self == .together ? 1 : self == .outside ? 0.35 : 0 } }
    public enum Feel: String, CaseIterable { case mech, precise, loose
        public var label: String { ["Mechanical", "Precise", "Loose"][Self.allCases.firstIndex(of: self)!] } }

    public struct Hinge: Equatable { public var ax: V, piv: V, ang: Double, via: String, partner: Int }
    public struct Turn: Equatable { public var ax: V, ang: Double }

    public struct Entry {
        public var dir = V(0, 0, 0), own = 0.0, world = V(0, 0, 0)
        public var depth = 0, parent = -1
        public var turns = 0.0
        public var piv = V(0, 0, 0)
        public var hinge: Hinge?
        public var chain: Turn?
        public var trapped = false, held = false, authored = false, underFloor = false
        public var nested = 0
        public var perp = V(0, 0, 0), arc = 0.0
        public var thru = 0, nPts = 0
        public var taut = 0.0
        /// _rtExMakeWay's WAIT: the phase of the move this part takes (0 with everything else, 1+ after them).
        public var phase = 0
        /// The first eight scored ways out (rounded as the web keeps them: d to 2 places, esc to 3), for the make-way pass.
        var cands: [(d: V, esc: Double)] = []
    }

    public struct Run: Equatable { public var loop: Bool; public var ids: [Int] }

    public struct Solved {
        public var sol: [Int: Entry]
        /// sol's keys in insertion order (the web's Map order).
        public var keys: [Int]
        public var anchor: Int
        public var extent: Double, gap: Double
        public var maxDepth: Int
        public var ids: [Int]
        public var center: V
        public var runs: [Run]?
        public var floorLift: Double
        /// How many phases the move is cut into (1 + the latest part's phase).
        public var phases = 1
    }

    /// A part's rigid transform (p.xf): its own move (rotation `ang` about `ax` through `piv`, then `d`), then the
    /// optional global stage `g` that lifts and turns the whole assembly.
    public struct Xf: Equatable {
        public var d: V
        public var ax: V?
        public var ang: Double
        public var piv: V
        public var g: Global?
        public struct Global: Equatable {
            public var ax: V, ang: Double, piv: V, d: V
            public init(ax: V, ang: Double, piv: V, d: V) { self.ax = ax; self.ang = ang; self.piv = piv; self.d = d }
        }
        public init(d: V, ax: V?, ang: Double, piv: V, g: Global?) { self.d = d; self.ax = ax; self.ang = ang; self.piv = piv; self.g = g }
    }

    static let gapFrac = 0.12
    static let hingeMax = 105 * Double.pi / 180
    static let jointRMS = 0.01, jointUniq = 100.0, jointSpan = 0.92, jointMin = 5 * Double.pi / 180
    static let contactEps = 0.6
    static let marchPts = 240
    static let occDiv = 44.0
    static let backFrac = 0.04

    /// Gate-only red switches (_rtRed): exHeadOn, exWinding, exMakeWay; exPinFrac (Mac gate only) puts the hinge pin's
    /// volume fraction back to 0.08. Set by the app from its mutation list before a solve; read throughout the
    /// solve like the web's module-level flags.
    nonisolated(unsafe) public static var red: Set<String> = []
    nonisolated(unsafe) static var noHeadOn = false

    // MARK: geometry helpers

    /// Math.hypot as V8 computes it (math.tq): the largest magnitude scales a Kahan-compensated sum of squares. ⚠ Not
    /// the plain root: the solve compares a sweep's length against esc + gap, and one ulp there flips a part's tier.
    @inline(__always) static func hyp(_ x: Double, _ y: Double, _ z: Double) -> Double {
        let a = abs(x), b = abs(y), c = abs(z)
        if a == .infinity || b == .infinity || c == .infinity { return .infinity }
        if a.isNaN || b.isNaN || c.isNaN { return .nan }
        let mx = max(a, b, c)
        if mx == 0 { return 0 }
        var sum = 0.0, comp = 0.0
        @inline(__always) func add(_ v: Double) { let n = v / mx, summand = n * n - comp, pre = sum + summand; comp = (pre - sum) - summand; sum = pre }
        add(a); add(b); add(c)
        return sum.squareRoot() * mx
    }
    @inline(__always) static func hyp2(_ x: Double, _ y: Double) -> Double {
        let a = abs(x), b = abs(y)
        if a == .infinity || b == .infinity { return .infinity }
        if a.isNaN || b.isNaN { return .nan }
        let mx = max(a, b)
        if mx == 0 { return 0 }
        var sum = 0.0, comp = 0.0
        @inline(__always) func add(_ v: Double) { let n = v / mx, summand = n * n - comp, pre = sum + summand; comp = (pre - sum) - summand; sum = pre }
        add(a); add(b)
        return sum.squareRoot() * mx
    }
    @inline(__always) static func hyp(_ v: V) -> Double { hyp(v.x, v.y, v.z) }
    @inline(__always) static func dot(_ a: V, _ b: V) -> Double { a.x * b.x + a.y * b.y + a.z * b.z }
    @inline(__always) static func cross(_ a: V, _ b: V) -> V { V(a.y * b.z - a.z * b.y, a.z * b.x - a.x * b.z, a.x * b.y - a.y * b.x) }

    public static func bbox(_ a: [Float]) -> Box {
        var mn = V(1e30, 1e30, 1e30), mx = V(-1e30, -1e30, -1e30)
        var i = 0
        while i + 2 < a.count {
            for k in 0 ..< 3 { let v = Double(a[i + k]); if v < mn[k] { mn[k] = v }; if v > mx[k] { mx[k] = v } }
            i += 3
        }
        return Box(mn: mn, mx: mx)
    }

    /// _rtXfMat: the rotation by `ang` about `ax`, row-major; nil for none.
    public static func mat(_ ax: V?, _ ang: Double) -> [Double]? {
        guard let a = ax, ang != 0 else { return nil }
        let L = hyp(a); if L < 1e-12 { return nil }
        let x = a.x / L, y = a.y / L, z = a.z / L, c = cos(ang), s = sin(ang), t = 1 - c
        return [t * x * x + c, t * x * y - s * z, t * x * z + s * y,
                t * x * y + s * z, t * y * y + c, t * y * z - s * x,
                t * x * z - s * y, t * y * z + s * x, t * z * z + c]
    }
    @inline(__always) static func mul(_ M: [Double], _ v: V) -> V {
        V(M[0] * v.x + M[1] * v.y + M[2] * v.z, M[3] * v.x + M[4] * v.y + M[5] * v.z, M[6] * v.x + M[7] * v.y + M[8] * v.z)
    }

    /// _rtXfWrite for one point (and its normal): the part's own move, then the global stage.
    public static func apply(_ xf: Xf, point p: V, normal n: V?) -> (V, V?) {
        let M = mat(xf.ax, xf.ang)
        var x: V, nn = n
        if let M {
            let a = V(p.x - xf.piv.x, p.y - xf.piv.y, p.z - xf.piv.z)
            x = V(M[0] * a.x + M[1] * a.y + M[2] * a.z + xf.piv.x + xf.d.x,
                  M[3] * a.x + M[4] * a.y + M[5] * a.z + xf.piv.y + xf.d.y,
                  M[6] * a.x + M[7] * a.y + M[8] * a.z + xf.piv.z + xf.d.z)
            if let b = n { nn = mul(M, b) }
        } else { x = V(p.x + xf.d.x, p.y + xf.d.y, p.z + xf.d.z) }
        if let g = xf.g {
            if let G = mat(g.ax, g.ang) {
                let b = V(x.x - g.piv.x, x.y - g.piv.y, x.z - g.piv.z)
                x = V(G[0] * b.x + G[1] * b.y + G[2] * b.z + g.piv.x, G[3] * b.x + G[4] * b.y + G[5] * b.z + g.piv.y,
                      G[6] * b.x + G[7] * b.y + G[8] * b.z + g.piv.z)
                if let c = nn { nn = mul(G, c) }
            }
            x = V(x.x + g.d.x, x.y + g.d.y, x.z + g.d.z)
        }
        return (x, nn)
    }

    /// _rtPartBBox(p) under a transform: the rest box's 8 corners carried through it and re-bounded.
    public static func worldBox(_ b: Box, _ xf: Xf?) -> Box {
        guard let xf else { return b }
        var wn = V(1e30, 1e30, 1e30), wx = V(-1e30, -1e30, -1e30)
        for c in 0 ..< 8 {
            let v = V(c & 1 != 0 ? b.mx.x : b.mn.x, c & 2 != 0 ? b.mx.y : b.mn.y, c & 4 != 0 ? b.mx.z : b.mn.z)
            let o = apply(xf, point: v, normal: nil).0
            for k in 0 ..< 3 { if o[k] < wn[k] { wn[k] = o[k] }; if o[k] > wx[k] { wx[k] = o[k] } }
        }
        return Box(mn: wn, mx: wx)
    }

    static func meshVolume(_ pos: [Float]) -> Double {
        var vol = 0.0
        var t = 0
        while t + 8 < pos.count {
            let ax = Double(pos[t]), ay = Double(pos[t + 1]), az = Double(pos[t + 2])
            let bx = Double(pos[t + 3]), by = Double(pos[t + 4]), bz = Double(pos[t + 5])
            let cx = Double(pos[t + 6]), cy = Double(pos[t + 7]), cz = Double(pos[t + 8])
            vol += ax * (by * cz - bz * cy) - ay * (bx * cz - bz * cx) + az * (bx * cy - by * cx)
            t += 9
        }
        return abs(vol / 6) / 1000
    }

    struct Axis { var axis: V; var kind: String; var frame: [V]? }

    /// _rtExAxis: the dominant direction of the vertex covariance, read as rod (its length), plate (its normal) or blob.
    static func axis(_ a: [Float]) -> Axis {
        let nV = a.count / 3
        if nV < 4 { return Axis(axis: V(0, 1, 0), kind: "blob", frame: nil) }
        let stride = max(1, nV / 4000) * 3
        var cx = 0.0, cy = 0.0, cz = 0.0, m = 0.0
        var i = 0
        while i + 2 < a.count { cx += Double(a[i]); cy += Double(a[i + 1]); cz += Double(a[i + 2]); m += 1; i += stride }
        cx /= m; cy /= m; cz /= m
        var xx = 0.0, xy = 0.0, xz = 0.0, yy = 0.0, yz = 0.0, zz = 0.0
        i = 0
        while i + 2 < a.count {
            let dx = Double(a[i]) - cx, dy = Double(a[i + 1]) - cy, dz = Double(a[i + 2]) - cz
            xx += dx * dx; xy += dx * dy; xz += dx * dz; yy += dy * dy; yz += dy * dz; zz += dz * dz
            i += stride
        }
        func mulC(_ v: V) -> V { V(xx * v.x + xy * v.y + xz * v.z, xy * v.x + yy * v.y + yz * v.z, xz * v.x + yz * v.y + zz * v.z) }
        func nrm(_ v: V) -> V? { let L = hyp(v); return L > 1e-12 ? V(v.x / L, v.y / L, v.z / L) : nil }
        func rayleigh(_ v: V) -> Double { let w = mulC(v); return v.x * w.x + v.y * w.y + v.z * w.z }
        func power(_ seed: V, _ reject: [V]) -> V? {
            var v = seed
            for _ in 0 ..< 40 {
                var w = mulC(v)
                for r in reject { let d = w.x * r.x + w.y * r.y + w.z * r.z; w = V(w.x - d * r.x, w.y - d * r.y, w.z - d * r.z) }
                guard let u = nrm(w) else { return nil }
                v = u
            }
            return v
        }
        guard let e1 = power(V(0.5773, 0.5774, 0.5775), []) else { return Axis(axis: V(0, 1, 0), kind: "blob", frame: nil) }
        let e2 = power(V(0.2673, 0.5345, 0.8018), [e1]) ?? V(0, 1, 0)
        let e3 = nrm(V(e1.y * e2.z - e1.z * e2.y, e1.z * e2.x - e1.x * e2.z, e1.x * e2.y - e1.y * e2.x)) ?? V(0, 0, 1)
        let l1 = max(rayleigh(e1), 1e-20), l2 = max(rayleigh(e2), 0), l3 = max(rayleigh(e3), 0)
        let rod = l2 / l1 < 0.5
        let plate = !rod && l3 / max(l2, 1e-20) < 0.5
        return Axis(axis: rod ? e1 : (plate ? e3 : e1), kind: rod ? "rod" : (plate ? "plate" : "blob"), frame: [e1, e2, e3])
    }

    static func contact(_ A: Box, _ B: Box) -> (kind: String, ov: V) {
        var thin = 0
        var ov = V(0, 0, 0)
        for k in 0 ..< 3 {
            ov[k] = min(A.mx[k], B.mx[k]) - max(A.mn[k], B.mn[k])
            let smaller = min(A.mx[k] - A.mn[k], B.mx[k] - B.mn[k])
            if ov[k] < 0.35 * max(smaller, 1e-9) { thin += 1 }
        }
        return (thin >= 2 ? "line" : thin == 1 ? "plane" : "volume", ov)
    }

    static func overlapVol(_ A: Box, _ B: Box) -> Double {
        var v = 1.0
        for k in 0 ..< 3 {
            let o = min(A.mx[k], B.mx[k]) - max(A.mn[k], B.mn[k])
            if o <= 0 { return 0 }
            v *= o
        }
        return v
    }

    /// _rtExEscape: the smallest t at which A, translating along d, is disjoint from B (infinity: never).
    static func escape(_ A: Box, _ B: Box, _ d: V) -> Double {
        var best = Double.infinity
        for k in 0 ..< 3 {
            let dk = d[k]
            if abs(dk) < 1e-9 {
                if A.mn[k] >= B.mx[k] || A.mx[k] <= B.mn[k] { return 0 }
                continue
            }
            let t = dk > 0 ? (B.mx[k] - A.mn[k]) / dk : (B.mn[k] - A.mx[k]) / dk
            if t < best { best = t }
        }
        return best > 0 ? best : 0
    }

    static func boxHit(_ A: Box, _ B: Box, _ e: Double = 0) -> Bool {
        for k in 0 ..< 3 where A.mn[k] > B.mx[k] + e || A.mx[k] < B.mn[k] - e { return false }
        return true
    }

    struct OBB { var c: V; var u: [V]; var e: V }

    static func obbAt(_ A: Box, _ ax: V, _ piv: V, _ ang: Double) -> OBB {
        let c0 = V((A.mn.x + A.mx.x) / 2, (A.mn.y + A.mx.y) / 2, (A.mn.z + A.mx.z) / 2)
        let e = V((A.mx.x - A.mn.x) / 2, (A.mx.y - A.mn.y) / 2, (A.mx.z - A.mn.z) / 2)
        guard let M = mat(ax, ang) else { return OBB(c: c0, u: [V(1, 0, 0), V(0, 1, 0), V(0, 0, 1)], e: e) }
        let r = V(c0.x - piv.x, c0.y - piv.y, c0.z - piv.z)
        let c = V(M[0] * r.x + M[1] * r.y + M[2] * r.z + piv.x, M[3] * r.x + M[4] * r.y + M[5] * r.z + piv.y,
                  M[6] * r.x + M[7] * r.y + M[8] * r.z + piv.z)
        return OBB(c: c, u: [V(M[0], M[3], M[6]), V(M[1], M[4], M[7]), V(M[2], M[5], M[8])], e: e)
    }

    static func obbHitBox(_ O: OBB, _ B: Box) -> Bool {
        let bc = V((B.mn.x + B.mx.x) / 2, (B.mn.y + B.mx.y) / 2, (B.mn.z + B.mx.z) / 2)
        let bf = V((B.mx.x - B.mn.x) / 2, (B.mx.y - B.mn.y) / 2, (B.mx.z - B.mn.z) / 2)
        let t = V(bc.x - O.c.x, bc.y - O.c.y, bc.z - O.c.z)
        var axes: [V] = [V(1, 0, 0), V(0, 1, 0), V(0, 0, 1)]
        for k in 0 ..< 3 { axes.append(O.u[k]) }
        for a in 0 ..< 3 {
            for b in 0 ..< 3 {
                var w = V(0, 0, 0); w[b] = 1
                let u = O.u[a]
                let c = V(u.y * w.z - u.z * w.y, u.z * w.x - u.x * w.z, u.x * w.y - u.y * w.x)
                if hyp(c) > 1e-8 { axes.append(c) }
            }
        }
        for L in axes {
            let n = hyp(L); if n < 1e-9 { continue }
            let l = V(L.x / n, L.y / n, L.z / n)
            var rO = 0.0
            for k in 0 ..< 3 { rO += O.e[k] * abs(O.u[k].x * l.x + O.u[k].y * l.y + O.u[k].z * l.z) }
            let rB = bf.x * abs(l.x) + bf.y * abs(l.y) + bf.z * abs(l.z)
            if abs(t.x * l.x + t.y * l.y + t.z * l.z) > rO + rB + 1e-9 { return false }
        }
        return true
    }

    static func rotBox(_ A: Box, _ ax: V, _ piv: V, _ ang: Double) -> Box {
        guard let M = mat(ax, ang) else { return Box(mn: A.mn, mx: A.mx) }
        var mn = V(1e30, 1e30, 1e30), mx = V(-1e30, -1e30, -1e30)
        for c in 0 ..< 8 {
            let x = (c & 1 != 0 ? A.mx : A.mn).x - piv.x, y = (c & 2 != 0 ? A.mx : A.mn).y - piv.y, z = (c & 4 != 0 ? A.mx : A.mn).z - piv.z
            let o = V(M[0] * x + M[1] * y + M[2] * z + piv.x, M[3] * x + M[4] * y + M[5] * z + piv.y, M[6] * x + M[7] * y + M[8] * z + piv.z)
            for k in 0 ..< 3 { if o[k] < mn[k] { mn[k] = o[k] }; if o[k] > mx[k] { mx[k] = o[k] } }
        }
        return Box(mn: mn, mx: mx)
    }

    // MARK: per-part caches (one solve)

    final class Cache {
        let part: Part
        var axisV: Axis?
        var vol: Double?
        var grid: (cell: Double, S: Set<Int>)?
        var tri: TriGrid?
        var pts: (cell: Double, P: [Double])?
        init(_ p: Part) { part = p }
        var ax: Axis { if let a = axisV { return a }; let a = Explodre.axis(part.pos); axisV = a; return a }
        var meshVol: Double { if let v = vol { return v }; let v = Explodre.meshVolume(part.pos); vol = v; return v }
    }

    final class TriGrid {
        let cell: Double, inv: Double
        var M: [Int: [Int]] = [:]
        var big: [Int] = []
        let a: [Float]
        /// The soup's bounds (corners), for _rtExInsideOf.
        var mn = V(.infinity, .infinity, .infinity), mx = V(-.infinity, -.infinity, -.infinity)
        init(cell: Double, inv: Double, a: [Float]) { self.cell = cell; self.inv = inv; self.a = a }
    }

    @inline(__always) static func key(_ x: Int, _ y: Int, _ z: Int) -> Int { (x + 4096) * 16_777_216 + (y + 4096) * 4096 + (z + 4096) }

    static func vertGrid(_ c: Cache, _ cell: Double) -> Set<Int> {
        if let g = c.grid, abs(g.cell - cell) < cell * 1e-6 { return g.S }
        let a = c.part.pos, inv = 1 / cell
        var S = Set<Int>()
        let N = a.count / 3, st = max(1, N / 300_000) * 3
        var i = 0
        while i + 2 < a.count {
            S.insert(key(Int(floor(Double(a[i]) * inv)), Int(floor(Double(a[i + 1]) * inv)), Int(floor(Double(a[i + 2]) * inv))))
            i += st
        }
        c.grid = (cell, S)
        return S
    }

    struct Patch { var P: [Double]; var Q: [Double]; var n: Int }

    static func patch(_ A: Cache, _ B: Cache, _ eps: Double, _ ns: Int) -> Patch? {
        let a = A.part.pos, nr = A.part.nrm
        guard !a.isEmpty, nr.count == a.count, !B.part.pos.isEmpty else { return nil }
        let S = vertGrid(B, eps)
        let N = a.count / 3, st = max(1, N / ns)
        var P: [Double] = [], Q: [Double] = []
        var i = 0
        while i < N {
            let x = Double(a[i * 3]), y = Double(a[i * 3 + 1]), z = Double(a[i * 3 + 2])
            let bi = Int(floor(x / eps)), bj = Int(floor(y / eps)), bk = Int(floor(z / eps))
            var near = false
            outer: for u in -1 ... 1 { for v in -1 ... 1 { for w in -1 ... 1 where S.contains(key(bi + u, bj + v, bk + w)) { near = true; break outer } } }
            if near {
                let nx = Double(nr[i * 3]), ny = Double(nr[i * 3 + 1]), nz = Double(nr[i * 3 + 2]), nl = hyp(nx, ny, nz)
                if nl >= 1e-9 { P += [x, y, z]; Q += [nx / nl, ny / nl, nz / nl] }
            }
            i += st
        }
        return Patch(P: P, Q: Q, n: P.count / 3)
    }

    static func eig6(_ M0: [[Double]]) -> [(l: Double, v: [Double])] {
        var A = M0
        var V6 = (0 ..< 6).map { i in (0 ..< 6).map { $0 == i ? 1.0 : 0.0 } }
        for _ in 0 ..< 80 {
            var off = 0.0
            for i in 0 ..< 6 { for j in i + 1 ..< 6 { off += A[i][j] * A[i][j] } }
            if off < 1e-26 { break }
            for p in 0 ..< 6 {
                for q in p + 1 ..< 6 {
                    if abs(A[p][q]) < 1e-20 { continue }
                    let th = (A[q][q] - A[p][p]) / (2 * A[p][q]), t = (th >= 0 ? 1.0 : -1.0) / (abs(th) + (th * th + 1).squareRoot())
                    let c = 1 / (t * t + 1).squareRoot(), s = t * c
                    for k in 0 ..< 6 { let u = A[k][p], w = A[k][q]; A[k][p] = c * u - s * w; A[k][q] = s * u + c * w }
                    for k in 0 ..< 6 { let u = A[p][k], w = A[q][k]; A[p][k] = c * u - s * w; A[q][k] = s * u + c * w }
                    for k in 0 ..< 6 { let u = V6[k][p], w = V6[k][q]; V6[k][p] = c * u - s * w; V6[k][q] = s * u + c * w }
                }
            }
        }
        var ev: [(l: Double, v: [Double])] = []
        for i in 0 ..< 6 { ev.append((A[i][i], V6.map { $0[i] })) }
        return stableSorted(ev) { $0.l < $1.l }
    }

    struct Screw { var rms: Double, uniq: Double, axis: V, piv: V, n: Int }

    static func screw(_ patch: Patch?) -> Screw? {
        guard let pt = patch, pt.n >= 200 else { return nil }
        let P = pt.P, Q = pt.Q, n = Double(pt.n)
        var cx = 0.0, cy = 0.0, cz = 0.0
        var i = 0
        while i < P.count { cx += P[i]; cy += P[i + 1]; cz += P[i + 2]; i += 3 }
        cx /= n; cy /= n; cz /= n
        var L = 0.0
        i = 0
        while i < P.count { let d = hyp(P[i] - cx, P[i + 1] - cy, P[i + 2] - cz); if d > L { L = d }; i += 3 }
        if L < 1e-9 { return nil }
        var M = [[Double]](repeating: [Double](repeating: 0, count: 6), count: 6)
        i = 0
        while i < P.count {
            let rx = (P[i] - cx) / L, ry = (P[i + 1] - cy) / L, rz = (P[i + 2] - cz) / L, nx = Q[i], ny = Q[i + 1], nz = Q[i + 2]
            let r = [ry * nz - rz * ny, rz * nx - rx * nz, rx * ny - ry * nx, nx, ny, nz]
            for a in 0 ..< 6 { for b in a ..< 6 { M[a][b] += r[a] * r[b] } }
            i += 3
        }
        for a in 0 ..< 6 { for b in 0 ..< a { M[a][b] = M[b][a] } }
        for a in 0 ..< 6 { for b in 0 ..< 6 { M[a][b] /= n } }
        let ev = eig6(M), v = ev[0].v, w = V(v[0], v[1], v[2]), t = V(v[3], v[4], v[5])
        let wl = hyp(w)
        if wl < 0.5 { return nil }
        let cr = V(w.y * t.z - w.z * t.y, w.z * t.x - w.x * t.z, w.x * t.y - w.y * t.x)
        return Screw(rms: max(ev[0].l, 0).squareRoot(), uniq: ev[1].l / max(ev[0].l, 1e-30), axis: V(w.x / wl, w.y / wl, w.z / wl),
                     piv: V(cx + cr.x / (wl * wl) * L, cy + cr.y / (wl * wl) * L, cz + cr.z / (wl * wl) * L), n: pt.n)
    }

    static func angSpan(_ pos: [Float], _ ax: V, _ piv: V) -> (lo: Double, hi: Double, width: Double)? {
        let u = abs(ax.y) > 0.9 ? V(1, 0, 0) : V(0, 1, 0)
        var e1 = V(u.y * ax.z - u.z * ax.y, u.z * ax.x - u.x * ax.z, u.x * ax.y - u.y * ax.x)
        let l = hyp(e1); if l < 1e-9 { return nil }
        e1 = V(e1.x / l, e1.y / l, e1.z / l)
        let e2 = V(ax.y * e1.z - ax.z * e1.y, ax.z * e1.x - ax.x * e1.z, ax.x * e1.y - ax.y * e1.x)
        let N = pos.count / 3, st = max(1, N / 3000)
        var a: [Double] = []
        var i = 0
        while i < N {
            let rx = Double(pos[i * 3]) - piv.x, ry = Double(pos[i * 3 + 1]) - piv.y, rz = Double(pos[i * 3 + 2]) - piv.z
            a.append(atan2(rx * e2.x + ry * e2.y + rz * e2.z, rx * e1.x + ry * e1.y + rz * e1.z))
            i += st
        }
        if a.count < 3 { return nil }
        a.sort()
        var gap = a[0] + 2 * .pi - a[a.count - 1], gi = a.count - 1
        for k in 1 ..< a.count { let g = a[k] - a[k - 1]; if g > gap { gap = g; gi = k - 1 } }
        return (a[(gi + 1) % a.count], a[gi], 2 * .pi - gap)
    }

    /// _rtExTriGrid: the part's triangles in a uniform grid, each shell's winding first turned outward (_rtExFixWinding).
    static func triGrid(_ c: Cache, _ cell: Double) -> TriGrid {
        if let g = c.tri, abs(g.cell - cell) < cell * 1e-6 { return g }
        let g0 = buildGrid(c.part.pos, cell)
        let fixed = red.contains("exWinding") ? nil : fixWinding(g0)
        let g = fixed.map { buildGrid($0, cell) } ?? g0
        c.tri = g
        return g
    }

    static func buildGrid(_ a: [Float], _ cell: Double) -> TriGrid {
        let inv = 1 / cell
        let g = TriGrid(cell: cell, inv: inv, a: a)
        var i = 0
        while i + 8 < a.count {
            var mnx = Double(a[i]), mny = Double(a[i + 1]), mnz = Double(a[i + 2]), mxx = mnx, mxy = mny, mxz = mnz
            for v in stride(from: 3, to: 9, by: 3) {
                let x = Double(a[i + v]), y = Double(a[i + v + 1]), z = Double(a[i + v + 2])
                if x < mnx { mnx = x } else if x > mxx { mxx = x }
                if y < mny { mny = y } else if y > mxy { mxy = y }
                if z < mnz { mnz = z } else if z > mxz { mxz = z }
            }
            let x0 = Int(floor(mnx * inv)), x1 = Int(floor(mxx * inv)), y0 = Int(floor(mny * inv)), y1 = Int(floor(mxy * inv))
            let z0 = Int(floor(mnz * inv)), z1 = Int(floor(mxz * inv))
            if (x1 - x0 + 1) * (y1 - y0 + 1) * (z1 - z0 + 1) > 512 { g.big.append(i); i += 9; continue }
            for iz in z0 ... z1 { for iy in y0 ... y1 { for ix in x0 ... x1 { g.M[key(ix, iy, iz), default: []].append(i) } } }
            i += 9
        }
        var bmn = V(.infinity, .infinity, .infinity), bmx = V(-.infinity, -.infinity, -.infinity)
        i = 0
        while i + 2 < a.count {
            for q in 0 ..< 3 { let v = Double(a[i + q]); if v < bmn[q] { bmn[q] = v }; if v > bmx[q] { bmx[q] = v } }
            i += 3
        }
        g.mn = bmn; g.mx = bmx
        return g
    }

    /// Math.round: the nearest integer, a half rounding up.
    @inline(__always) static func jsRound(_ x: Double) -> Double { let r = floor(x); return x - r >= 0.5 ? r + 1 : r }

    struct WeldKey: Hashable { var x, y, z: Double }

    /// _rtExFixWinding. ⚠ A face's winding is not which side the material is on, and the sweep's only notion of going
    /// into material is a face crossed against its winding (the meter's cell cavity faced into the body). Each shell
    /// (triangles sharing a welded corner) is tested just in front of up to five of its largest faces: a point inside
    /// the part (three skewed rays agreeing) is an inward vote. Three or more inward, and more than outward, turns
    /// the shell round. nil when nothing was turned.
    static func fixWinding(_ g: TriGrid) -> [Float]? {
        let a = g.a, nT = a.count / 9
        if nT < 4 || nT > 2_000_000 { return nil }
        let diag = hyp(g.mx.x - g.mn.x, g.mx.y - g.mn.y, g.mx.z - g.mn.z)
        if !(diag > 0) { return nil }
        let q = 1 / (diag * 1e-6)
        var vid: [WeldKey: Int] = [:]
        var par = [Int](0 ..< nT)
        func find(_ x0: Int) -> Int { var x = x0; while par[x] != x { par[x] = par[par[x]]; x = par[x] }; return x }
        for t in 0 ..< nT {
            for c in 0 ..< 3 {
                let i = t * 9 + c * 3
                let k = WeldKey(x: jsRound(Double(a[i]) * q), y: jsRound(Double(a[i + 1]) * q), z: jsRound(Double(a[i + 2]) * q))
                if let o = vid[k] { let r1 = find(o), r2 = find(t); if r1 != r2 { par[r1] = r2 } } else { vid[k] = t }
            }
        }
        var shellOrder: [Int] = []
        var shells: [Int: [(ar: Double, t: Int, n: V)]] = [:]
        for t in 0 ..< nT {
            let r = find(t), i = t * 9
            let e1 = V(Double(a[i + 3]) - Double(a[i]), Double(a[i + 4]) - Double(a[i + 1]), Double(a[i + 5]) - Double(a[i + 2]))
            let e2 = V(Double(a[i + 6]) - Double(a[i]), Double(a[i + 7]) - Double(a[i + 1]), Double(a[i + 8]) - Double(a[i + 2]))
            let n = V(e1.y * e2.z - e1.z * e2.y, e1.z * e2.x - e1.x * e2.z, e1.x * e2.y - e1.y * e2.x), ar = hyp(n.x, n.y, n.z)
            if shells[r] == nil { shells[r] = []; shellOrder.append(r) }
            shells[r]!.append((ar, t, n))
        }
        let step = diag * 1e-4
        var flip = Set<Int>()
        for r in shellOrder {
            let L = stableSorted(shells[r]!) { $0.ar > $1.ar }
            var inward = 0, outward = 0
            for (ar, t, n) in L.prefix(5) {
                if !(ar > 0) { continue }
                let i = t * 9
                let cx = (Double(a[i]) + Double(a[i + 3]) + Double(a[i + 6])) / 3
                let cy = (Double(a[i + 1]) + Double(a[i + 4]) + Double(a[i + 7])) / 3
                let cz = (Double(a[i + 2]) + Double(a[i + 5]) + Double(a[i + 8])) / 3
                let v = insideOf(g, cx + n.x / ar * step, cy + n.y / ar * step, cz + n.z / ar * step)
                if v == 1 { inward += 1 } else if v == 0 { outward += 1 }
            }
            if inward >= 3 && inward > outward { flip.insert(r) }
        }
        if flip.isEmpty { return nil }
        var out = a
        for t in 0 ..< nT where flip.contains(find(t)) {
            let i = t * 9
            for k in 0 ..< 3 { let s0 = out[i + 3 + k]; out[i + 3 + k] = out[i + 6 + k]; out[i + 6 + k] = s0 }
        }
        return out
    }

    /// RT_EX_PARITY_DIRS: three skewed rays (axis-aligned ones run along coplanar facets).
    static let parityDirs: [V] = [V(0.7133, 0.4331, 0.5501), V(-0.5219, 0.6491, 0.5531), V(0.3727, -0.7761, 0.5089)]

    /// _rtExRayAll: every crossing of g by o + d·t, 0 < t <= far, either winding, unsorted.
    static func rayAll(_ g: TriGrid, _ ox: Double, _ oy: Double, _ oz: Double, _ dx: Double, _ dy: Double, _ dz: Double, _ far: Double) -> [Double] {
        let a = g.a, inv = g.inv
        var out: [Double] = []
        var seen = Set<Int>()
        func tri(_ i: Int) {
            if !seen.insert(i).inserted { return }
            let ax = Double(a[i]), ay = Double(a[i + 1]), az = Double(a[i + 2])
            let e1x = Double(a[i + 3]) - ax, e1y = Double(a[i + 4]) - ay, e1z = Double(a[i + 5]) - az
            let e2x = Double(a[i + 6]) - ax, e2y = Double(a[i + 7]) - ay, e2z = Double(a[i + 8]) - az
            let px = dy * e2z - dz * e2y, py = dz * e2x - dx * e2z, pz = dx * e2y - dy * e2x, det = e1x * px + e1y * py + e1z * pz
            if abs(det) < 1e-12 { return }
            let id = 1 / det, tx = ox - ax, ty = oy - ay, tz = oz - az
            let u = (tx * px + ty * py + tz * pz) * id; if u < 0 || u > 1 { return }
            let qx = ty * e1z - tz * e1y, qy = tz * e1x - tx * e1z, qz = tx * e1y - ty * e1x
            let v = (dx * qx + dy * qy + dz * qz) * id; if v < 0 || u + v > 1 { return }
            let t = (e2x * qx + e2y * qy + e2z * qz) * id; if t > 0 && t <= far { out.append(t) }
        }
        for i in g.big { tri(i) }
        var ix = Int(floor(ox * inv)), iy = Int(floor(oy * inv)), iz = Int(floor(oz * inv))
        let ex = Int(floor((ox + dx * far) * inv)), ey = Int(floor((oy + dy * far) * inv)), ez = Int(floor((oz + dz * far) * inv))
        let sx = dx > 0 ? 1 : -1, sy = dy > 0 ? 1 : -1, sz = dz > 0 ? 1 : -1, cell = g.cell
        let bx = abs(dx) > 1e-12, by = abs(dy) > 1e-12, bz = abs(dz) > 1e-12
        var tx = bx ? ((Double(dx > 0 ? ix + 1 : ix) * cell) - ox) / dx : .infinity
        var ty = by ? ((Double(dy > 0 ? iy + 1 : iy) * cell) - oy) / dy : .infinity
        var tz = bz ? ((Double(dz > 0 ? iz + 1 : iz) * cell) - oz) / dz : .infinity
        let ddx = bx ? abs(cell / dx) : .infinity, ddy = by ? abs(cell / dy) : .infinity, ddz = bz ? abs(cell / dz) : .infinity
        for _ in 0 ..< 8192 {
            if let L = g.M[key(ix, iy, iz)] { for i in L { tri(i) } }
            if ix == ex && iy == ey && iz == ez { break }
            if tx <= ty && tx <= tz { if tx > far { break }; ix += sx; tx += ddx }
            else if ty <= tz { if ty > far { break }; iy += sy; ty += ddy }
            else { if tz > far { break }; iz += sz; tz += ddz }
        }
        return out
    }

    /// _rtExDedupe: one crossing hit through a shared edge is still one.
    static func dedupe(_ ts: [Double], _ tol: Double) -> [Double] {
        var T: [Double] = []
        for t in ts.sorted() where T.isEmpty || t - T[T.count - 1] > tol { T.append(t) }
        return T
    }

    /// _rtExInsideOf: 1 inside g, 0 outside, -1 the three rays disagree (an open mesh).
    static func insideOf(_ g: TriGrid, _ x: Double, _ y: Double, _ z: Double) -> Int {
        if x < g.mn.x || x > g.mx.x || y < g.mn.y || y > g.mx.y || z < g.mn.z || z > g.mx.z { return 0 }
        let far = hyp(g.mx.x - g.mn.x, g.mx.y - g.mn.y, g.mx.z - g.mn.z) + g.cell
        var v = -2
        for d in parityDirs {
            let odd = dedupe(rayAll(g, x, y, z, d.x, d.y, d.z, far), g.cell * 1e-6).count & 1
            if v == -2 { v = odd } else if v != odd { return -1 }
        }
        return v
    }

    /// _rtExSegCross: the nearest entry crossing of the part's surface by o → o + d·dist past eps, or infinity.
    static func segCross(_ g: TriGrid, _ ox: Double, _ oy: Double, _ oz: Double, _ dx: Double, _ dy: Double, _ dz: Double,
                         _ dist: Double, _ eps: Double) -> Double {
        let a = g.a, inv = g.inv
        var best = Double.infinity
        func tri(_ i: Int) {
            let ax = Double(a[i]), ay = Double(a[i + 1]), az = Double(a[i + 2])
            let e1x = Double(a[i + 3]) - ax, e1y = Double(a[i + 4]) - ay, e1z = Double(a[i + 5]) - az
            let e2x = Double(a[i + 6]) - ax, e2y = Double(a[i + 7]) - ay, e2z = Double(a[i + 8]) - az
            let px = dy * e2z - dz * e2y, py = dz * e2x - dx * e2z, pz = dx * e2y - dy * e2x
            let det = e1x * px + e1y * py + e1z * pz
            if det < 1e-12 { return }
            let id = 1 / det, tx = ox - ax, ty = oy - ay, tz = oz - az
            let u = (tx * px + ty * py + tz * pz) * id; if u < 0 || u > 1 { return }
            let qx = ty * e1z - tz * e1y, qy = tz * e1x - tx * e1z, qz = tx * e1y - ty * e1x
            let v = (dx * qx + dy * qy + dz * qz) * id; if v < 0 || u + v > 1 { return }
            let t = (e2x * qx + e2y * qy + e2z * qz) * id
            // ⚠ the seating allowance is for grazing, not for driving in: inside eps only a near-tangent crossing is
            // forgiven; one more than ~45 degrees into the face counts (a block 2 mm above its tray's rising floor)
            if t < best && t <= dist && (t > eps || (t > 0 && !noHeadOn
                && det > 0.7 * hyp(e1y * e2z - e1z * e2y, e1z * e2x - e1x * e2z, e1x * e2y - e1y * e2x))) { best = t }
        }
        for i in g.big { tri(i) }
        var ix = Int(floor(ox * inv)), iy = Int(floor(oy * inv)), iz = Int(floor(oz * inv))
        let ex = Int(floor((ox + dx * dist) * inv)), ey = Int(floor((oy + dy * dist) * inv)), ez = Int(floor((oz + dz * dist) * inv))
        let sx = dx > 0 ? 1 : -1, sy = dy > 0 ? 1 : -1, sz = dz > 0 ? 1 : -1, cell = g.cell
        let bx = abs(dx) > 1e-12, by = abs(dy) > 1e-12, bz = abs(dz) > 1e-12
        var tx = bx ? ((Double(dx > 0 ? ix + 1 : ix) * cell) - ox) / dx : .infinity
        var ty = by ? ((Double(dy > 0 ? iy + 1 : iy) * cell) - oy) / dy : .infinity
        var tz = bz ? ((Double(dz > 0 ? iz + 1 : iz) * cell) - oz) / dz : .infinity
        let ddx = bx ? abs(cell / dx) : .infinity, ddy = by ? abs(cell / dy) : .infinity, ddz = bz ? abs(cell / dz) : .infinity
        var tEnter = 0.0
        for _ in 0 ..< 4096 {
            if tEnter > best { break }
            if let L = g.M[key(ix, iy, iz)] { for i in L { tri(i) } }
            if ix == ex && iy == ey && iz == ez { break }
            if tx <= ty && tx <= tz { if tx > dist { break }; tEnter = tx; ix += sx; tx += ddx }
            else if ty <= tz { if ty > dist { break }; tEnter = ty; iy += sy; ty += ddy }
            else { if tz > dist { break }; tEnter = tz; iz += sz; tz += ddz }
        }
        return best
    }

    static func marchPts(_ c: Cache, _ cell: Double, _ cap: Int) -> [Double] {
        if let p = c.pts, p.cell == cell { return p.P }
        let a = c.part.pos
        var P: [Double] = []
        let step = max(9, Int((Double(a.count) / 9 / Double(max(cap, 1))).rounded(.up)) * 9)
        var i = 0
        while i + 8 < a.count {
            P += [(Double(a[i]) + Double(a[i + 3]) + Double(a[i + 6])) / 3, (Double(a[i + 1]) + Double(a[i + 4]) + Double(a[i + 7])) / 3,
                  (Double(a[i + 2]) + Double(a[i + 5]) + Double(a[i + 8])) / 3]
            i += step
        }
        c.pts = (cell, P)
        return P
    }

    /// A neighbour for a sweep: its grid, its world travel `w`, and `o` when it already stands that far from rest.
    struct Blocker { var g: TriGrid; var w: V; var c: Cache; var o: V? = nil }

    /// _rtExSweep: how many of the part's surface samples cross a neighbor's material over its relative motion,
    /// and how far it gets before the first does (with the neighbors' own samples carried into it as the second role).
    static func sweep(_ p: Cache, _ blockers: [Blocker], _ wA: V, _ cell: Double) -> (thru: Int, taut: Double) {
        let P = marchPts(p, cell, marchPts), n = P.count / 3
        let len = hyp(wA)
        if !(len > 0) || n == 0 || blockers.isEmpty { return (0, len) }
        let eps = cell * contactEps
        struct Ray { var g: TriGrid; var c: Cache; var dx, dy, dz, L: Double; var o: V? }
        var rays: [Ray] = []
        for b in blockers {
            let rx = wA.x - b.w.x, ry = wA.y - b.w.y, rz = wA.z - b.w.z, L = hyp(rx, ry, rz)
            if L > eps { rays.append(Ray(g: b.g, c: b.c, dx: rx / L, dy: ry / L, dz: rz / L, L: L, o: b.o)) }
        }
        if rays.isEmpty { return (0, len) }
        var hits = 0, firstF = Double.infinity
        var q = 0
        while q + 2 < P.count {
            var bestF = Double.infinity
            for r in rays {
                let t = r.o.map { segCross(r.g, P[q] - $0.x, P[q + 1] - $0.y, P[q + 2] - $0.z, r.dx, r.dy, r.dz, r.L, eps) }
                    ?? segCross(r.g, P[q], P[q + 1], P[q + 2], r.dx, r.dy, r.dz, r.L, eps)
                if t < .infinity { let f = t / r.L; if f < bestF { bestF = f } }
            }
            if bestF < .infinity { hits += 1; if bestF < firstF { firstF = bestF } }
            q += 3
        }
        let gp = triGrid(p, cell)
        for r in rays {
            let Q = marchPts(r.c, cell, marchPts), m = Q.count / 3
            if m == 0 { continue }
            var bh = 0, bf = Double.infinity
            var k = 0
            while k + 2 < Q.count {
                let t = r.o.map { segCross(gp, Q[k] + $0.x, Q[k + 1] + $0.y, Q[k + 2] + $0.z, -r.dx, -r.dy, -r.dz, r.L, eps) }
                    ?? segCross(gp, Q[k], Q[k + 1], Q[k + 2], -r.dx, -r.dy, -r.dz, r.L, eps)
                if t < .infinity { bh += 1; let f = t / r.L; if f < bf { bf = f } }
                k += 3
            }
            let frac = Double(bh) / Double(m)
            if frac > backFrac && bf < firstF { firstF = bf }
        }
        return (hits, firstF < .infinity ? max(0, firstF * len - cell * 0.5) : len)
    }

    // MARK: hinge, swing, channel

    static func hingeOf(_ i: Int, _ idx: [Int], _ box: [Int: Box], _ extent: Double, _ depth: [Int: Int], _ forced: Bool,
                        _ cache: [Int: Cache]) -> Hinge? {
        let A = box[i]!
        func volOf(_ b: Box) -> Double { max(b.mx.x - b.mn.x, 1e-9) * max(b.mx.y - b.mn.y, 1e-9) * max(b.mx.z - b.mn.z, 1e-9) }
        func slender(_ b: Box) -> Double {
            let d = [b.mx.x - b.mn.x, b.mx.y - b.mn.y, b.mx.z - b.mn.z].sorted(by: >)
            return d[0] / max(d[1], 1e-9)
        }
        let pinSlender = 6.0, pinVolFrac = red.contains("exPinFrac") ? 0.08 : 0.15, pinSeated = 0.5   // 0.08 was tuned on the lighter (its pin is 2%); a headed door-hinge pin on a thin leaf is 10% of the leaf's box
        let volA = volOf(A)
        var best: (h: Hinge, score: Double)?
        for h in idx where h != i {
            let H = box[h]!, hv = volOf(H)
            if slender(H) < pinSlender { continue }
            if hv > pinVolFrac * volA { continue }
            if overlapVol(A, H) / hv < pinSeated { continue }
            var mate = -1, mateFrac = 0.0
            for j in idx where j != i && j != h {
                let Bj = box[j]!
                if hv > pinVolFrac * volOf(Bj) { continue }
                if (depth[j] ?? 0) > (depth[i] ?? 0) { continue }
                let f = overlapVol(H, Bj) / hv
                if f >= pinSeated && f > mateFrac { mateFrac = f; mate = j }
            }
            if mate < 0 { continue }
            let ah = cache[h]!.ax
            let score = min(overlapVol(A, H) / hv, mateFrac) * slender(H)
            if best == nil || score > best!.score { best = (Hinge(ax: ah.axis, piv: box[h]!.c, ang: 0, via: "pin", partner: mate), score) }
        }
        if let b = best { return b.h }
        var eng = -1, engV = 0.0
        for j in idx where j != i {
            if (depth[j] ?? 0) > (depth[i] ?? 0) { continue }
            let v = overlapVol(A, box[j]!); if v > engV { engV = v; eng = j }
        }
        if eng < 0 { return nil }
        let ct = contact(A, box[eng]!)
        if ct.kind != "line" && !forced { return nil }
        var k0 = 0
        for k in 1 ..< 3 where ct.ov[k] > ct.ov[k0] { k0 = k }
        if ct.ov[k0] < extent * 0.05 && !forced { return nil }
        let B = box[eng]!
        var piv = V(0, 0, 0)
        for k in 0 ..< 3 { piv[k] = (max(A.mn[k], B.mn[k]) + min(A.mx[k], B.mx[k])) / 2 }
        var ax = V(0, 0, 0); ax[k0] = 1
        return Hinge(ax: ax, piv: piv, ang: 0, via: "line", partner: eng)
    }

    static func swing(_ i: Int, _ hinge: Hinge, _ box: [Int: Box], _ blockers: [Box]) -> Double {
        guard let A = box[i], let P = box[hinge.partner] else { return 0 }
        func probe(_ sgn: Double) -> Double { let o = obbAt(A, hinge.ax, hinge.piv, sgn * 0.35); return hyp(o.c.x - P.c.x, o.c.y - P.c.y, o.c.z - P.c.z) }
        let sgn: Double = probe(1) >= probe(-1) ? 1 : -1
        let rest = obbAt(A, hinge.ax, hinge.piv, 0)
        let obstacles = blockers.filter { !obbHitBox(rest, $0) }
        if obstacles.isEmpty { return sgn * hingeMax }
        let N = 24
        for k in stride(from: N, through: 1, by: -1) {
            let ang = sgn * hingeMax * (Double(k) / Double(N))
            var ok = true
            var q = 1
            while q <= N && ok {
                let o = obbAt(A, hinge.ax, hinge.piv, ang * (Double(q) / Double(N)))
                for b in obstacles where obbHitBox(o, b) { ok = false; break }
                q += 1
            }
            if ok { return ang }
        }
        return 0
    }

    static func channel(_ i: Int, _ eng: Int, _ box: [Int: Box], _ blockers: [Box], _ extent: Double, _ gap: Double,
                        _ cache: [Int: Cache]) -> Hinge? {
        guard let A = cache[i], let B = cache[eng] else { return nil }
        let eps = extent * 0.008
        var best: Screw?
        for (X, Y) in [(A, B), (B, A)] {
            if let s = screw(patch(X, Y, eps, 4000)), best == nil || s.rms < best!.rms { best = s }
        }
        guard let bs = best, bs.rms <= jointRMS, bs.uniq >= jointUniq else { return nil }
        let ax = bs.axis, piv = bs.piv
        guard let sa = angSpan(A.part.pos, ax, piv), let sb = angSpan(B.part.pos, ax, piv) else { return nil }
        if sa.width + sb.width > jointSpan * 2 * .pi { return nil }
        func wrap(_ a: Double) -> Double { var v = a; while v > 2 * .pi { v -= 2 * .pi }; while v < 0 { v += 2 * .pi }; return v }
        let ci = box[i]!.c
        let margin = gap / max(hyp(ci.x - piv.x, ci.y - piv.y, ci.z - piv.z), 1e-6)
        let escape = stableSorted([(sgn: 1.0, need: wrap(sb.hi - sa.lo) + margin), (sgn: -1.0, need: wrap(sa.hi - sb.lo) + margin)]) { $0.need < $1.need }
        let Abox = box[i]!
        let rest = obbAt(Abox, ax, piv, 0)
        let obstacles = blockers.filter { !obbHitBox(rest, $0) }
        for e in escape {
            let top = min(e.need, hingeMax)
            let N = max(12, Int((top / (2 * Double.pi / 180)).rounded(.up)))
            var ok = top
            for k in 1 ... N {
                let ang = e.sgn * top * Double(k) / Double(N)
                let o = obbAt(Abox, ax, piv, ang)
                var blocked = false
                for b in obstacles where obbHitBox(o, b) { blocked = true; break }
                if blocked { ok = top * Double(k - 1) / Double(N); break }
            }
            if ok >= jointMin { return Hinge(ax: ax, piv: piv, ang: e.sgn * ok, via: "channel", partner: eng) }
        }
        return nil
    }

    // MARK: chains

    /// The 26 directions of a 3×3×3 neighbourhood, unit length (RT_EX_DIRS26).
    static let dirs26: [V] = {
        var o: [V] = []
        for x in -1 ... 1 { for y in -1 ... 1 { for z in -1 ... 1 where x != 0 || y != 0 || z != 0 {
            let L = hyp(Double(x), Double(y), Double(z)); o.append(V(Double(x) / L, Double(y) / L, Double(z) / L))
        } } }
        return o
    }()

    /// _rtExLinked: two parts are linked when no straight move takes one off the other — moved alone against the
    /// other alone along each of 26 directions, far enough to clear both boxes, one clean way out and they are only
    /// near each other. Independent of a link's shape, twist or how tightly it was modelled.
    static func linked(_ a: Cache, _ b: Cache, _ A: Box, _ B: Box, _ cell: Double) -> Bool {
        let L = hyp(max(A.mx.x, B.mx.x) - min(A.mn.x, B.mn.x), max(A.mx.y, B.mx.y) - min(A.mn.y, B.mn.y), max(A.mx.z, B.mx.z) - min(A.mn.z, B.mn.z))
        let bl = [Blocker(g: triGrid(b, cell), w: V(0, 0, 0), c: b)]
        for d in dirs26 where sweep(a, bl, V(d.x * L, d.y * L, d.z * L), cell).taut >= L - cell { return false }
        return true
    }

    /// _rtExChainRuns. ⚠ A box is not a contact: world boxes of links at angles reach the link after next (a straight
    /// ten-link chain), so when the box graph branches only the pairs that are truly linked are kept.
    static func chainRuns(_ idx: [Int], _ box: [Int: Box], _ cache: [Int: Cache] = [:], _ cell: Double = 0) -> [Run]? {
        let n = idx.count; if n < 4 { return nil }
        let B = idx.map { box[$0]! }
        func hit(_ A: Box, _ C: Box) -> Bool {
            A.mn.x < C.mx.x && A.mx.x > C.mn.x && A.mn.y < C.mx.y && A.mx.y > C.mn.y && A.mn.z < C.mx.z && A.mx.z > C.mn.z
        }
        var adj = [[Int]](repeating: [], count: n)
        for a in 0 ..< n { for b in a + 1 ..< n where hit(B[a], B[b]) { adj[a].append(b); adj[b].append(a) } }
        if adj.contains(where: { $0.count > 2 }) && cell > 0 {
            var out = [[Int]](repeating: [], count: n)
            for a in 0 ..< n {
                for b in adj[a] where b > a {
                    guard let ca = cache[idx[a]], let cb = cache[idx[b]] else { continue }
                    if linked(ca, cb, B[a], B[b], cell) { out[a].append(b); out[b].append(a) }
                }
            }
            adj = out
        }
        if adj.contains(where: { $0.count > 2 }) { return nil }
        if adj.contains(where: { $0.isEmpty }) { return nil }
        var seen = [Bool](repeating: false, count: n)
        var runs: [Run] = []
        func walk(_ start: Int) -> [Int] {
            var out = [start]; seen[start] = true
            var prev = -1, cur = start
            while true {
                guard let nx = adj[cur].first(where: { $0 != prev && !seen[$0] }) else { break }
                seen[nx] = true; out.append(nx); prev = cur; cur = nx
            }
            return out
        }
        for a in 0 ..< n where !seen[a] && adj[a].count == 1 { runs.append(Run(loop: false, ids: walk(a).map { idx[$0] })) }
        for a in 0 ..< n where !seen[a] { runs.append(Run(loop: true, ids: walk(a).map { idx[$0] })) }
        return runs.isEmpty ? nil : runs
    }

    static func chainPath(_ run: Run, _ pitch: Double, _ u: V, _ v: V, _ origin: V) -> (Double) -> (p: V, t: V) {
        let N = Double(run.ids.count)
        if !run.loop { return { a in (V(origin.x + u.x * a, origin.y + u.y * a, origin.z + u.z * a), u) } }
        let total = N * pitch, r = max(pitch * 0.9, min(pitch * 1.6, total / 12)), L = max(pitch, (total - 2 * .pi * r) / 2)
        return { a0 in
            var a = a0
            func P(_ q: Double, _ w: Double) -> V { V(origin.x + u.x * q + v.x * w, origin.y + u.y * q + v.y * w, origin.z + u.z * q + v.z * w) }
            func T(_ cu: Double, _ cv: Double) -> V {
                let h = hyp2(cu, cv); let L2 = h == 0 ? 1 : h
                return V((u.x * cu + v.x * cv) / L2, (u.y * cu + v.y * cv) / L2, (u.z * cu + v.z * cv) / L2)
            }
            if a < L { return (P(a, 0), T(1, 0)) }
            a -= L
            if a < .pi * r { let th = a / r; return (P(L + r * sin(th), r - r * cos(th)), T(cos(th), sin(th))) }
            a -= .pi * r
            if a < L { return (P(L - a, 2 * r), T(-1, 0)) }
            a -= L
            let th = min(a / r, .pi)
            return (P(-r * sin(th), r + r * cos(th)), T(-cos(th), -sin(th)))
        }
    }

    static func align(_ from: V, _ to: V) -> Turn {
        let d = from.x * to.x + from.y * to.y + from.z * to.z
        if d > 1 - 1e-9 { return Turn(ax: V(0, 1, 0), ang: 0) }
        var ax = V(from.y * to.z - from.z * to.y, from.z * to.x - from.x * to.z, from.x * to.y - from.y * to.x)
        var L = hyp(ax)
        if L < 1e-9 {
            let t = abs(from.x) < 0.9 ? V(1, 0, 0) : V(0, 1, 0)
            ax = V(from.y * t.z - from.z * t.y, from.z * t.x - from.x * t.z, from.x * t.y - from.y * t.x)
            L = hyp(ax); if L == 0 { L = 1 }
        }
        return Turn(ax: V(ax.x / L, ax.y / L, ax.z / L), ang: acos(max(-1, min(1, d))))
    }

    // MARK: easing

    public static func ease(_ feel: Feel, _ u: Double) -> Double {
        if u <= 0 { return 0 }; if u >= 1 { return 1 }
        switch feel {
        case .precise: return u
        case .loose:
            let c1 = 1.024, c2 = c1 * 1.525
            return u < 0.5 ? (pow(2 * u, 2) * ((c2 + 1) * 2 * u - c2)) / 2 : (pow(2 * u - 2, 2) * ((c2 + 1) * (2 * u - 2) + c2) + 2) / 2
        case .mech: return u * u * (3 - 2 * u)
        }
    }
    static func easeMin(_ feel: Feel) -> Double {
        var m = 0.0
        for i in 0 ... 200 { let v = ease(feel, Double(i) / 200); if v < m { m = v } }
        return m
    }
    public static func seat(_ feel: Feel) -> Double { let m = easeMin(feel); return m < 0 ? -m / (1 - m) : 0 }

    // MARK: arc

    static func arcClear(_ sol: [Int: Entry], _ keys: [Int], _ box: [Int: Box]) -> Bool {
        let ids = keys.filter { box[$0] != nil }, N = 16
        func boxAt(_ i: Int, _ t: Double) -> Box {
            let s = sol[i]!, b = box[i]!, g = s.arc * sin(.pi * t)
            let d = V(s.world.x * t + s.perp.x * g, s.world.y * t + s.perp.y * g, s.world.z * t + s.perp.z * g)
            return Box(mn: b.mn + d, mx: b.mx + d)
        }
        for a in 0 ..< ids.count {
            for c in a + 1 ..< ids.count {
                var sep = false
                for k in 0 ... N {
                    let t = Double(k) / Double(N), A = boxAt(ids[a], t), B = boxAt(ids[c], t)
                    var hit = true
                    for q in 0 ..< 3 where A.mn[q] > B.mx[q] || A.mx[q] < B.mn[q] { hit = false }
                    if !hit { sep = true } else if sep { return false }
                }
            }
        }
        return true
    }

    static func solveArc(_ sol: inout [Int: Entry], _ keys: [Int], _ box: [Int: Box], _ gap: Double) {
        for i in keys {
            var s = sol[i]!
            if s.own == 0 || s.nested > 0 { s.perp = V(0, 0, 0); s.arc = 0; sol[i] = s; continue }
            var p = V(-s.dir.z, 0, s.dir.x), L = hyp(p)
            if L < 1e-6 { p = V(1, 0, 0); L = 1 }
            s.perp = V(p.x / L, p.y / L, p.z / L)
            s.arc = gap * 0.9
            sol[i] = s
        }
        var ok = false
        for _ in 0 ..< 10 {
            if arcClear(sol, keys, box) { ok = true; break }
            for i in keys { sol[i]!.arc *= 0.55 }
        }
        if !ok { for i in keys { sol[i]!.arc = 0 } }
    }

    /// A sort that keeps equal elements in their input order (JavaScript's Array.prototype.sort).
    static func stableSorted<T>(_ a: [T], by less: (T, T) -> Bool) -> [T] {
        a.enumerated().sorted { less($0.element, $1.element) || (!less($1.element, $0.element) && $0.offset < $1.offset) }.map(\.element)
    }

    /// +x.toFixed(f): the decimal nearest x at f places (a half rounding away from zero), read back as a double.
    static func toFixed(_ x: Double, _ f: Int) -> Double {
        if !x.isFinite || abs(x) >= 1e21 { return x }
        let s = String(format: "%.90f", abs(x))   // the double's exact decimal expansion
        let dot = s.firstIndex(of: ".")!
        let frac = Array(s[s.index(after: dot)...])
        var dg = Array(s[..<dot]) + frac[0 ..< f]
        if frac[f] >= "5" {
            var k = dg.count - 1
            while k >= 0 { if dg[k] == "9" { dg[k] = "0"; k -= 1 } else { dg[k] = Character(String(dg[k].wholeNumberValue! + 1)); break } }
            if k < 0 { dg.insert("1", at: 0) }
        }
        var str = String(dg)
        if f > 0 { str.insert(".", at: str.index(str.endIndex, offsetBy: -f)) }
        let v = Double(str)!
        return x < 0 || (x == 0 && x.sign == .minus) ? -v : v
    }

    /// _rtExPosed: a part's rest soup turned by `turn` about `piv` and carried so piv lands on `to` (the layout's pose).
    static func posed(_ a: [Float], _ turn: Turn, _ piv: V, _ to: V) -> [Float] {
        var out = [Float](repeating: 0, count: a.count)
        var m: [Double]?
        if turn.ang != 0 && !turn.ang.isNaN {
            let ax = turn.ax, c = cos(turn.ang), s2 = sin(turn.ang), t2 = 1 - c
            m = [t2 * ax.x * ax.x + c, t2 * ax.x * ax.y - s2 * ax.z, t2 * ax.x * ax.z + s2 * ax.y,
                 t2 * ax.x * ax.y + s2 * ax.z, t2 * ax.y * ax.y + c, t2 * ax.y * ax.z - s2 * ax.x,
                 t2 * ax.x * ax.z - s2 * ax.y, t2 * ax.y * ax.z + s2 * ax.x, t2 * ax.z * ax.z + c]
        }
        var k = 0
        while k + 2 < a.count {
            let X = Double(a[k]) - piv.x, Y = Double(a[k + 1]) - piv.y, Z = Double(a[k + 2]) - piv.z
            if let m {
                out[k] = Float(m[0] * X + m[1] * Y + m[2] * Z + to.x)
                out[k + 1] = Float(m[3] * X + m[4] * Y + m[5] * Z + to.y)
                out[k + 2] = Float(m[6] * X + m[7] * Y + m[8] * Z + to.z)
            } else { out[k] = Float(X + to.x); out[k + 1] = Float(Y + to.y); out[k + 2] = Float(Z + to.z) }
            k += 3
        }
        return out
    }

    /// _rtExMakeWay. ⚠ A part behind a part that is leaving is not trapped, it is queued (a tray under a lid, a plate on
    /// a bolt). Only a part already judged trapped, only along one of its own scored ways out, only when every part in
    /// that way is a free part moving within 60 degrees of it: those are pushed further (cascading, a standing gap past
    /// each end, at most one extent further than they went), and the part is checked against the whole assembly at its
    /// new end. A part whose way is blocked by free parts leaving another way WAITS: it takes a later phase, its way
    /// out proved against every other part standing at its end.
    static func makeWay(_ sol: inout [Int: Entry], _ keys: [Int], _ idx: [Int], _ anchor: Int, _ extent: Double, _ gap: Double,
                        _ groundY: Double, _ box: [Int: Box], _ cache: [Int: Cache], _ parts: [Part]) {
        let cell = extent / occDiv, cap = extent * 2.5
        func rebuild() {
            let order = stableSorted(keys) { sol[$0]!.depth < sol[$1]!.depth }
            for k in order {
                let e = sol[k]!; if e.hinge != nil { continue }
                let pw = sol[e.parent]?.world ?? V(0, 0, 0)
                sol[k]!.world = V(pw.x + e.dir.x * e.own, pw.y + e.dir.y * e.own, pw.z + e.dir.z * e.own)
            }
        }
        func W(_ j: Int) -> V { sol[j]?.world ?? V(0, 0, 0) }
        func clear(_ i: Int, _ wi: V, _ js: [Int]) -> Bool {
            let L = hyp(wi); if !(L > 0) { return true }
            return sweep(cache[i]!, js.map { Blocker(g: triGrid(cache[$0]!, cell), w: W($0), c: cache[$0]!) }, wi, cell).taut >= L - cell
        }
        func free(_ j: Int) -> Bool { guard let e = sol[j] else { return false }; return j != anchor && !e.trapped && e.hinge == nil && e.own > 0 }
        for _ in 0 ..< 3 {
            var changed = false
            let stuck = stableSorted(idx.filter { i in sol[i].map { $0.trapped && $0.hinge == nil } ?? false && parts[i].hold != "stay" }) {
                sol[$0]!.depth < sol[$1]!.depth
            }
            for i in stuck {
                let e = sol[i]!, b0 = box[i]!
                func dl(_ d: V) -> Double { let L = hyp(d); return L == 0 ? 1 : L }
                func below(_ c: (d: V, esc: Double)) -> Bool { b0.mn.y + W(e.parent).y + c.d.y / dl(c.d) * (c.esc + gap) < groundY - extent * 1e-3 }
                func same(_ c: (d: V, esc: Double)) -> Bool { (c.d.x * e.dir.x + c.d.y * e.dir.y + c.d.z * e.dir.z) / dl(c.d) > 0.985 }
                func tierOf(_ c: (d: V, esc: Double)) -> Int { below(c) ? 2 : (same(c) ? 0 : 1) }
                let ax = cache[i]!.ax
                func al(_ c: (d: V, esc: Double)) -> Int {
                    if ax.kind == "blob" { return 0 }
                    return abs(c.d.x * ax.axis.x + c.d.y * ax.axis.y + c.d.z * ax.axis.z) / dl(c.d) > 0.95 ? 1 : 0
                }
                let keyed = e.cands.map { (c: $0, t: tierOf($0), a: al($0)) }
                let cands = stableSorted(keyed) { x, y in
                    x.t != y.t ? x.t < y.t : x.a != y.a ? x.a > y.a : x.c.esc < y.c.esc
                }.map(\.c)
                let others = idx.filter { $0 != i }
                for c in cands {
                    let L0 = hyp(c.d); if !(L0 > 0) { continue }
                    let d = V(c.d.x / L0, c.d.y / L0, c.d.z / L0), own = c.esc + gap
                    func wi() -> V { let pw = W(e.parent); return V(pw.x + d.x * own, pw.y + d.y * own, pw.z + d.z * own) }
                    let hit = others.filter { !clear(i, wi(), [$0]) }
                    // WAIT: what is in the way is leaving another way; go once it has gone, proved against every other
                    // part standing at its end
                    if !hit.isEmpty && hit.allSatisfy(free) {
                        let bl2 = others.map { Blocker(g: triGrid(cache[$0]!, cell), w: V(0, 0, 0), c: cache[$0]!, o: W($0)) }
                        let w2 = wi(), L2 = hyp(w2)
                        if L2 > 0 && sweep(cache[i]!, bl2, w2, cell).taut >= L2 - cell {
                            var ph = 0
                            for (_, v) in sol where v.phase > ph { ph = v.phase }
                            sol[i]!.dir = d; sol[i]!.own = own; sol[i]!.trapped = false; sol[i]!.phase = ph + 1
                            rebuild()
                            changed = true; break
                        }
                    }
                    if hit.contains(where: { j in !free(j) || (sol[j]!.dir.x * d.x + sol[j]!.dir.y * d.y + sol[j]!.dir.z * d.z) < 0.5 }) { continue }
                    var saved: [Int: (own: Double, world: V)] = [:]
                    for (k, v) in sol { saved[k] = (v.own, v.world) }
                    func ahead(_ w: V, _ dv: V) -> V { V(w.x + dv.x * gap, w.y + dv.y * gap, w.z + dv.z * gap) }
                    var pushed = hit, pushedSet = Set(hit)
                    var ok = true, settled = false
                    func inc(_ j: Int) { sol[j]!.own += gap * 0.5; if sol[j]!.own > min(cap, saved[j]!.own + extent) { ok = false } }
                    var it = 0
                    while it < 80 && ok {
                        var moved = false
                        for j in pushed where !clear(i, ahead(wi(), d), [j]) { inc(j); moved = true }
                        for j in pushed {
                            if !ok { break }
                            for k in idx {
                                if k == i || k == j { continue }
                                let ej0 = sol[j]!
                                if clear(j, ahead(W(j), ej0.dir), [k]) { continue }
                                if !pushedSet.contains(k) {
                                    if !free(k) { ok = false; break }
                                    let ek = sol[k]!, ej = sol[j]!
                                    if (ek.dir.x * ej.dir.x + ek.dir.y * ej.dir.y + ek.dir.z * ej.dir.z) < 0.5 { ok = false; break }
                                    pushed.append(k); pushedSet.insert(k)
                                }
                                inc(k); moved = true
                            }
                        }
                        rebuild()
                        if !moved { settled = true; break }
                        it += 1
                    }
                    if !settled { ok = false }
                    if ok && !clear(i, wi(), others) { ok = false }
                    if !ok {
                        for (k, v) in saved { sol[k]!.own = v.own; sol[k]!.world = v.world }
                        continue
                    }
                    sol[i]!.dir = d; sol[i]!.own = own; sol[i]!.trapped = false
                    rebuild()
                    changed = true; break
                }
            }
            if !changed { break }
        }
    }

    // MARK: the solve

    /// rtExSolve over `indices` (nil: every part), the floor at `groundY`. nil when fewer than two parts can move.
    public static func solve(parts: [Part], indices: [Int]? = nil, groundY: Double, pattern P: Pattern = .apart,
                             alongAxis: V = V(0, 1, 0)) -> Solved? {
        noHeadOn = red.contains("exHeadOn")
        let idx = (indices.flatMap { $0.isEmpty ? nil : $0 } ?? Array(parts.indices))
            .filter { $0 >= 0 && $0 < parts.count && !parts[$0].ground && !parts[$0].pos.isEmpty }
        if idx.count < 2 { return nil }
        var cache: [Int: Cache] = [:]
        for i in idx { cache[i] = Cache(parts[i]) }
        var box: [Int: Box] = [:]
        for i in idx { box[i] = bbox(parts[i].pos) }
        func boxVol(_ i: Int) -> Double { let b = box[i]!; return max(b.mx.x - b.mn.x, 1e-6) * max(b.mx.y - b.mn.y, 1e-6) * max(b.mx.z - b.mn.z, 1e-6) }
        var mvMax = 0.0, bvMax = 0.0
        for i in idx { let m = cache[i]!.meshVol; if m > mvMax { mvMax = m }; let b = boxVol(i); if b > bvMax { bvMax = b } }
        func vol(_ i: Int) -> Double { (mvMax > 0 && cache[i]!.meshVol > mvMax * 1e-4) ? cache[i]!.meshVol / mvMax : boxVol(i) / (bvMax == 0 ? 1 : bvMax) }

        var setMn = V(1e30, 1e30, 1e30), setMx = V(-1e30, -1e30, -1e30)
        for i in idx { let b = box[i]!; for k in 0 ..< 3 { if b.mn[k] < setMn[k] { setMn[k] = b.mn[k] }; if b.mx[k] > setMx[k] { setMx[k] = b.mx[k] } } }
        // the diameter, from up to 200 vertices per part sampled by index
        var D: [Double] = []
        for i in idx {
            let a = parts[i].pos; if a.isEmpty { continue }
            let st = max(1, a.count / 3 / 200) * 3
            var k = 0
            while k + 2 < a.count { D += [Double(a[k]), Double(a[k + 1]), Double(a[k + 2])]; k += st }
        }
        var d2 = 0.0
        let nD = D.count / 3
        for x in 0 ..< nD {
            for y in x + 1 ..< nD {
                let dx = D[x * 3] - D[y * 3], dy = D[x * 3 + 1] - D[y * 3 + 1], dz = D[x * 3 + 2] - D[y * 3 + 2], q = dx * dx + dy * dy + dz * dz
                if q > d2 { d2 = q }
            }
        }
        let extent = max(d2.squareRoot(), 1e-4)
        let setC = V((setMn.x + setMx.x) / 2, (setMn.y + setMx.y) / 2, (setMn.z + setMx.z) / 2)
        let gap = gapFrac * extent
        let eps = extent * 1e-3

        // 1 anchor
        let grounded = idx.filter { box[$0]!.mn.y <= groundY + extent * 0.02 }
        let anchorPool = grounded.isEmpty ? idx : grounded
        var anchor = anchorPool[0]
        for i in anchorPool where vol(i) > vol(anchor) { anchor = i }

        // 2 depth
        var adj: [Int: [Int]] = [:]
        for i in idx { adj[i] = [] }
        for a in 0 ..< idx.count {
            for b in a + 1 ..< idx.count where boxHit(box[idx[a]]!, box[idx[b]]!, eps) { adj[idx[a]]!.append(idx[b]); adj[idx[b]]!.append(idx[a]) }
        }
        var depth: [Int: Int] = [anchor: 0], parent: [Int: Int] = [anchor: -1]
        var bq = [anchor]
        var h = 0
        while h < bq.count {
            let cur = bq[h]
            for nb in adj[cur]! where depth[nb] == nil { depth[nb] = depth[cur]! + 1; parent[nb] = cur; bq.append(nb) }
            h += 1
        }
        for i in idx where depth[i] == nil { depth[i] = 1; parent[i] = anchor }

        // 3 + 4
        let order = stableSorted(idx) { depth[$0]! < depth[$1]! }
        var sol: [Int: Entry] = [:]
        var keys: [Int] = []
        func put(_ i: Int, _ e: Entry) { if sol[i] == nil { keys.append(i) }; sol[i] = e }
        var freed: [Int: V] = [:]
        var pass = 0
        while true {
            sol = [:]; keys = []
            var placed: [Int: [Box]] = [:]
            var placedAll: [Box] = []
            for i in order {
                if i == anchor { var e = Entry(); e.piv = box[i]!.c; put(i, e); continue }
                let par = parent[i]!
                if parts[i].hold == "stay" {
                    var e = Entry()
                    e.world = sol[par]?.world ?? V(0, 0, 0); e.depth = depth[i]!; e.parent = par; e.piv = box[i]!.c; e.held = true
                    put(i, e)
                    placed[par, default: []].append(box[i]!); placedAll.append(box[i]!)
                    continue
                }
                let A = box[i]!, B = box[par] ?? box[anchor]!
                let sibs = placed[par] ?? []
                var nested = 0
                if P == .apart && parts[i].hinge != "off" {
                    if var hj = hingeOf(i, idx, box, extent, depth, parts[i].hinge == "on", cache) {
                        let ang = swing(i, hj, box, placedAll)
                        if ang != 0 {
                            hj.ang = ang
                            var e = Entry()
                            e.world = sol[par]?.world ?? V(0, 0, 0); e.depth = depth[i]!; e.parent = par; e.piv = A.c; e.hinge = hj
                            put(i, e)
                            let swept = rotBox(A, hj.ax, hj.piv, ang)
                            placed[par, default: []].append(swept); placedAll.append(swept)
                            continue
                        }
                    }
                }
                let away = V(A.c.x - setC.x, A.c.y - setC.y, A.c.z - setC.z)
                var aL = hyp(away); if aL == 0 { aL = 1 }
                let radial = V(away.x / aL, away.y / aL, away.z / aL)
                var cands: [V]
                func named() -> [V] {
                    let o = cache[i]!.ax
                    var f: [V] = []
                    if o.kind != "blob" { f += [o.axis, -o.axis] }
                    return f + [V(1, 0, 0), V(-1, 0, 0), V(0, 1, 0), V(0, -1, 0), V(0, 0, 1), V(0, 0, -1)]
                }
                var channelled = false
                if P == .outward { cands = [radial] }
                else if P == .along { cands = [alongAxis] }
                else {
                    cands = [V(1, 0, 0), V(-1, 0, 0), V(0, 1, 0), V(0, -1, 0), V(0, 0, 1), V(0, 0, -1), radial]
                    let oa = cache[i]!.ax
                    if oa.kind != "blob" { cands += [oa.axis, V(-oa.axis.x, -oa.axis.y, -oa.axis.z)] }
                    func volOf(_ bx: Box) -> Double { max(bx.mx.x - bx.mn.x, 1e-9) * max(bx.mx.y - bx.mn.y, 1e-9) * max(bx.mx.z - bx.mn.z, 1e-9) }
                    let volA = volOf(A)
                    var eng = -1, engFrac = 0.0
                    for j in idx where j != i {
                        let Bj = box[j]!, v = overlapVol(A, Bj); if v <= 0 { continue }
                        if contact(A, Bj).kind != "volume" { continue }
                        let mine = v / volA, theirs = v / volOf(Bj)
                        if mine < theirs { continue }
                        if mine > engFrac { engFrac = mine; eng = j }
                    }
                    if eng >= 0 {
                        if parts[i].hinge != "off", var ch = channel(i, eng, box, placedAll, extent, gap, cache) {
                            ch.partner = eng
                            var e = Entry()
                            e.world = sol[par]?.world ?? V(0, 0, 0); e.depth = depth[i]!; e.parent = par; e.piv = A.c; e.hinge = ch
                            put(i, e)
                            let cs = rotBox(A, ch.ax, ch.piv, ch.ang)
                            placed[par, default: []].append(cs); placedAll.append(cs)
                            channelled = true
                        }
                        if !channelled {
                            let ai = cache[i]!.ax
                            let src = ai.kind != "blob" ? ai : cache[eng]!.ax
                            if src.kind != "blob" { let ax = src.axis; cands = [ax, V(-ax.x, -ax.y, -ax.z)] + cands; nested = 2 }
                        }
                    }
                }
                if channelled { continue }
                func costOf(_ d: V) -> Double {
                    var e = escape(A, B, d)
                    for sb in sibs { let q = escape(A, sb, d); if q > e { e = q } }
                    for pb in placedAll { let q = escape(A, pb, d); if q > e { e = q } }
                    return e
                }
                let pw = sol[par]?.world ?? V(0, 0, 0)
                let baseY = A.mn.y + pw.y
                func underFloor(_ d: V, _ own: Double) -> Bool { baseY >= groundY - eps && (baseY + d.y * own) < groundY - eps }
                let occCell = extent / occDiv
                var blockers: [Blocker] = []
                for j in idx where j != i {
                    let Bj = box[j]!
                    if Bj.mn.x > A.mx.x + extent || Bj.mx.x < A.mn.x - extent || Bj.mn.y > A.mx.y + extent || Bj.mx.y < A.mn.y - extent
                        || Bj.mn.z > A.mx.z + extent || Bj.mx.z < A.mn.z - extent { continue }
                    blockers.append(Blocker(g: triGrid(cache[j]!, occCell), w: freed[j] ?? V(0, 0, 0), c: cache[j]!))
                }
                let nPtsC0 = marchPts(cache[i]!, occCell, marchPts).count / 3
                let nPtsC = nPtsC0 == 0 ? 1 : nPtsC0
                struct Cand { var d: V; var esc: Double; var floor: Bool; var constrained: Bool; var thru: Int; var taut: Double }
                func badly(_ c: Cand) -> Bool { c.taut < c.esc + gap }
                func scoreCands(_ list: [V], _ off: Int) -> [Cand] {
                    var s2: [Cand] = []
                    for (ci, d) in list.enumerated() {
                        if abs(d.x) + abs(d.y) + abs(d.z) < 1e-9 { continue }
                        let e = costOf(d), fin = e.isFinite ? e : extent * 0.5, o = fin + gap
                        let sw = sweep(cache[i]!, blockers, V(d.x * o, d.y * o, d.z * o), occCell)
                        s2.append(Cand(d: d, esc: fin, floor: underFloor(d, o), constrained: ci + off < nested, thru: sw.thru, taut: sw.taut))
                    }
                    return s2
                }
                var scored = scoreCands(cands, 0)
                if P != .apart && (scored.isEmpty || scored.allSatisfy(badly)) { scored += scoreCands(named(), cands.count) }
                if scored.isEmpty { scored.append(Cand(d: V(0, 1, 0), esc: gap, floor: false, constrained: false, thru: nPtsC, taut: 0)) }
                let ownAx = cache[i]!.ax, useAx = ownAx.kind != "blob"
                func alignOf(_ c: Cand) -> Double { useAx ? abs(c.d.x * ownAx.axis.x + c.d.y * ownAx.axis.y + c.d.z * ownAx.axis.z) : 0 }
                func bucket(_ c: Cand) -> Double { floor(c.esc / max(occCell * 0.2, 1e-9) + 0.5) }
                func byEsc(_ a2: Cand, _ b2: Cand) -> Double {
                    let x = bucket(a2) - bucket(b2); if x != 0 { return x }
                    let y = alignOf(b2) - alignOf(a2); if y != 0 { return y }
                    return a2.esc - b2.esc
                }
                func tier(_ c: Cand) -> Int { badly(c) ? 2 : (c.floor ? 1 : 0) }
                let tmin = scored.map(tier).min()!
                let best = scored.filter { tier($0) == tmin }
                let prim2 = best.filter(\.constrained)
                var pick: Cand
                if badly(best[0]) && parts[i].hinge != "off" && parts[i].hold != "move" {
                    pick = best[0]
                    for c in best.dropFirst() where c.taut > pick.taut { pick = c }
                } else {
                    let list = prim2.isEmpty ? best : prim2
                    pick = list[0]
                    for c in list.dropFirst() where byEsc(c, pick) < 0 { pick = c }
                }
                let trapped = badly(pick) && parts[i].hinge != "off" && parts[i].hold != "move"
                let dir = pick.d, esc = pick.esc
                let own = trapped ? max(0, min(pick.taut, esc + gap)) : esc + gap
                var e = Entry()
                e.dir = dir; e.own = own; e.world = V(pw.x + dir.x * own, pw.y + dir.y * own, pw.z + dir.z * own)
                e.depth = depth[i]!; e.parent = par; e.piv = A.c; e.underFloor = pick.floor; e.nested = nested; e.trapped = trapped
                e.thru = pick.thru; e.nPts = nPtsC; e.taut = pick.taut
                e.cands = scored.prefix(8).map { (V(toFixed($0.d.x, 2), toFixed($0.d.y, 2), toFixed($0.d.z, 2)), toFixed($0.esc, 3)) }
                put(i, e)
                let fb = Box(mn: V(A.mn.x + dir.x * own, A.mn.y + dir.y * own, A.mn.z + dir.z * own),
                             mx: V(A.mx.x + dir.x * own, A.mx.y + dir.y * own, A.mx.z + dir.z * own))
                placed[par, default: []].append(fb); placedAll.append(fb)
            }
            var stuck = 0
            var next: [Int: V] = [:]
            for k in keys {
                let v = sol[k]!
                if v.trapped { stuck += 1; continue }
                if v.hinge != nil || !(v.own > 0) { continue }
                next[k] = v.world
            }
            if stuck == 0 || pass >= 2 { break }
            var same = next.count == freed.count
            if same {
                for (k, v) in next {
                    guard let f = freed[k], abs(f.x - v.x) + abs(f.y - v.y) + abs(f.z - v.z) <= gap * 1e-3 else { same = false; break }
                }
            }
            if same { break }
            freed = next
            pass += 1
        }

        if !red.contains("exMakeWay") && P == .apart {   // Apart only: a named Pattern is a request, not a queue
            makeWay(&sol, keys, idx, anchor, extent, gap, groundY, box, cache, parts)
        }
        let allStuck = idx.allSatisfy { $0 == anchor || (sol[$0]?.trapped ?? false) }
        let runs = allStuck ? chainRuns(idx, box, cache, extent / occDiv) : nil
        if let runs {
            var gaps: [Double] = []
            for r in runs {
                for k in 0 ..< max(0, r.ids.count - 1) {
                    let a = box[r.ids[k]]!.c, b = box[r.ids[k + 1]]!.c
                    let d = hyp(b.x - a.x, b.y - a.y, b.z - a.z)
                    if d > 0 { gaps.append(d) }
                }
            }
            gaps.sort()
            var pitch = gaps.isEmpty ? 0 : gaps[gaps.count >> 1]
            if pitch > 0 {
                let u = V(1, 0, 0), v = V(0, 0, 1)
                struct Plan { var i: Int; var b: Box; var run: Int; var k: Int; var t: V; var turn: Turn; var p: V }
                // ⚠ at the rest spacing a chain is lined up, not drawn taut: pose consecutive links exactly as the layout
                // will (their turn, on the path) and slide the second along the path until it bears on the first; the
                // tightest pair sets the pitch
                func layout(_ Pp: Double) -> [Plan] {
                    var plan: [Plan] = []
                    var lane = 0.0
                    for (ri, r) in runs.enumerated() {
                        let N = r.ids.count
                        let path = chainPath(r, Pp, u, v, V(0, setC.y, lane * Pp * 2.2))
                        let cen = r.ids.map { box[$0]!.c }
                        for k in 0 ..< N {
                            let i = r.ids[k], b = box[i]!, at = path(Double(k) * Pp)
                            let a2 = cen[max(0, k - 1)], b2 = cen[min(N - 1, k + 1)]
                            var rd = V(b2.x - a2.x, b2.y - a2.y, b2.z - a2.z)
                            var rl = hyp(rd)
                            if !(rl > 1e-9) { rd = at.t; rl = 1 }
                            plan.append(Plan(i: i, b: b, run: ri, k: k, t: at.t, turn: align(V(rd.x / rl, rd.y / rl, rd.z / rl), at.t), p: at.p))
                        }
                        lane += 1
                    }
                    return plan
                }
                do {
                    let P0 = layout(pitch)
                    var slack = Double.infinity
                    var pairs: [Int] = []
                    for q in 0 ..< max(0, P0.count - 1) where P0[q].run == P0[q + 1].run { pairs.append(q) }
                    let pick = pairs.count <= 8 ? pairs : (0 ..< 8).map { pairs[Int(jsRound(Double($0 * (pairs.count - 1)) / 7))] }
                    for q in pick {
                        let A = P0[q], B = P0[q + 1]
                        let pa = Cache(Part(pos: posed(parts[A.i].pos, A.turn, A.b.c, A.p), nrm: []))
                        let pb = Cache(Part(pos: posed(parts[B.i].pos, B.turn, B.b.c, B.p), nrm: []))
                        let dg = hyp(A.b.mx.x - A.b.mn.x, A.b.mx.y - A.b.mn.y, A.b.mx.z - A.b.mn.z), c2 = dg / 60
                        let sw = sweep(pb, [Blocker(g: triGrid(pa, c2), w: V(0, 0, 0), c: pa)], V(A.t.x * pitch, A.t.y * pitch, A.t.z * pitch), c2)
                        if sw.taut < slack { slack = sw.taut }
                    }
                    if slack.isFinite && slack > 0 && slack < pitch { pitch += slack * 0.9 }
                }
                let plan = layout(pitch)
                var lo = V(1e30, 1e30, 1e30), hi = V(-1e30, -1e30, -1e30)
                for q in plan {
                    let b = q.b
                    let half = hyp(b.mx.x - b.mn.x, b.mx.y - b.mn.y, b.mx.z - b.mn.z) / 2
                    for c in 0 ..< 3 { if q.p[c] - half < lo[c] { lo[c] = q.p[c] - half }; if q.p[c] + half > hi[c] { hi[c] = q.p[c] + half } }
                }
                let shift = V(setC.x - (lo.x + hi.x) / 2, setC.y - (lo.y + hi.y) / 2, setC.z - (lo.z + hi.z) / 2)
                for q in plan {
                    let tgt = V(q.p.x + shift.x, q.p.y + shift.y, q.p.z + shift.z)
                    let bc = q.b.c
                    let wv = V(tgt.x - bc.x, tgt.y - bc.y, tgt.z - bc.z)
                    let wl = hyp(wv)
                    let old = sol[q.i]
                    var e = Entry()
                    e.dir = wl > 1e-9 ? V(wv.x / wl, wv.y / wl, wv.z / wl) : V(0, 1, 0); e.own = wl; e.world = wv
                    e.depth = 0; e.parent = anchor; e.piv = bc; e.trapped = true; e.chain = q.turn
                    e.thru = old?.thru ?? 0; e.nPts = old?.nPts ?? 0
                    put(q.i, e)
                }
                for i in idx where sol[i] != nil { sol[i]!.perp = V(0, 0, 0) }
            }
        }
        var floorLift = 0.0
        for i in idx {
            guard let e = sol[i] else { continue }
            let b = box[i]!
            let low: Double
            if let hg = e.hinge { low = rotBox(b, hg.ax, hg.piv, hg.ang).mn.y + e.world.y }
            else if e.chain != nil { low = b.c.y + e.world.y - hyp(b.mx.x - b.mn.x, b.mx.y - b.mn.y, b.mx.z - b.mn.z) / 2 }
            else { low = b.mn.y + e.world.y }
            let need = groundY - low
            if need > floorLift { floorLift = need }
        }
        let maxDepth = idx.map { depth[$0]! }.max()!
        if runs == nil { solveArc(&sol, keys, box, gap) }
        var phases = 1
        for (_, v) in sol where v.phase + 1 > phases { phases = v.phase + 1 }
        return Solved(sol: sol, keys: keys, anchor: anchor, extent: extent, gap: gap, maxDepth: maxDepth, ids: idx, center: setC,
                      runs: runs, floorLift: floorLift, phases: phases)
    }

    // MARK: motion

    /// The panel's state (rt.ex): the amount, the three selects, the shots' global lift and turn.
    public struct Motion: Equatable {
        public var spread = 0.0
        public var feel = Feel.mech
        public var order = Order.together
        /// Shots' global stage: lift in assembly extents, turn in degrees.
        public var lift = 0.0, gturn = 0.0
        public init() {}
    }

    /// _rtExWindow: a part that waits (_rtExMakeWay) moves in a later phase; the whole window is cut into equal phases
    /// and each part's own window is laid inside its phase's slice.
    static func window(_ s: Entry, _ M: Motion, _ S: Solved) -> (Double, Double) {
        let (a, b) = window0(s, M, S), nP = S.phases
        if nP <= 1 { return (a, b) }
        let ph = Double(min(nP - 1, s.phase))
        return ((ph + a) / Double(nP), (ph + b) / Double(nP))
    }

    static func window0(_ s: Entry, _ M: Motion, _ S: Solved) -> (Double, Double) {
        let ov = M.order.overlap
        if ov >= 1 { return (0, 1) }
        let n = Double(max(1, S.maxDepth))
        let len = 1 / ((n - 1) * (1 - ov) + 1), strd = len * (1 - ov)
        let rank = Double(max(0, min(Int(n) - 1, s.depth - 1)))
        let st = rank * strd
        return (st, min(1, st + len))
    }

    /// _rtExTravel: the eased fraction of a part's full displacement at `spread`.
    public static func travel(_ s: Entry, _ M: Motion, _ S: Solved, _ spread0: Double) -> Double {
        // a chain laid out taut has no further to go: past 1 the links would be pulled through each other
        let spread = s.chain != nil && spread0 > 1 ? 1 : spread0
        // spread 0 is the assembled product, exactly, whatever the feel; the seat (the room a wind-up needs) fades in over the
        // first 2% of the slider, so Loose leaves the assembled pose at the first touch and not by a jump
        let wound = red.contains("exSeatAtZero")
        if spread <= 0 && !wound { return 0 }
        let sv = seat(M.feel) * (wound ? 1 : min(1, spread / 0.02)), (w0, w1) = window(s, M, S)
        let E = spread > 1 ? spread : ease(M.feel, w1 > w0 ? (spread - w0) / (w1 - w0) : spread)
        return sv + (1 - sv) * E
    }

    /// rtExDisplacementAt: where part i's center has moved at `spread` (a swing reported by its turned box's center).
    public static func displacement(_ i: Int, _ S: Solved, _ M: Motion, spread: Double, restBox: Box) -> V {
        guard let s = S.sol[i], s.own != 0 || s.hinge != nil else { return V(0, 0, 0) }
        let t = travel(s, M, S, spread)
        if let h = s.hinge {
            let r = rotBox(restBox, h.ax, h.piv, h.ang * min(t, 1)), c = restBox.c
            return V((r.mn.x + r.mx.x) / 2 - c.x + s.world.x * t, (r.mn.y + r.mx.y) / 2 - c.y + s.world.y * t, (r.mn.z + r.mx.z) / 2 - c.z + s.world.z * t)
        }
        return V(s.world.x * t, s.world.y * t, s.world.z * t)
    }

    /// rtExApply: every solved part's transform at the motion's spread (nil: rest); parts the solve does not hold get
    /// the global stage alone when there is one. `boxes` are the solved parts' rest boxes. A stage that lowers the
    /// assembly (negative lift) stops at the floor: the parts are placed at the asked lift, and if the lowest of them
    /// is under `groundY` the whole assembly is raised by that deficit and no more. Only a negative lift pays the
    /// second placement.
    public static func transforms(_ S: Solved, _ M: Motion, groundY: Double, boxes: [Int: Box] = [:]) -> [Int: Xf?] {
        var lift = M.lift * S.extent + S.floorLift * max(0, min(M.spread, 1))
        var out = place(S, M, groundY: groundY, lift: lift)
        guard M.lift < 0, !red.contains("exLiftBelowFloor") else { return out }
        var low = Double.infinity
        for i in S.keys { if let b = boxes[i] { low = min(low, worldBox(b, out[i] ?? nil).mn.y) } }
        guard low < groundY - 1e-6 else { return out }
        lift += groundY - low
        out = place(S, M, groundY: groundY, lift: lift)
        return out
    }

    /// The parts' transforms with the global stage lifted by `lift` (rtExPlace).
    static func place(_ S: Solved, _ M: Motion, groundY: Double, lift: Double) -> [Int: Xf?] {
        let g = M.spread
        let C = S.center
        let G: Xf.Global? = (lift != 0 || M.gturn != 0) ? Xf.Global(ax: V(0, 1, 0), ang: M.gturn * .pi / 180, piv: V(C.x, groundY, C.z), d: V(0, lift, 0)) : nil
        let arcOn = M.feel == .loose
        var out: [Int: Xf?] = [:]
        for i in S.keys {
            let s = S.sol[i]!
            if s.own == 0 && s.hinge == nil && s.chain == nil {
                out[i] = G.map { Xf(d: V(0, 0, 0), ax: nil, ang: 0, piv: V(0, 0, 0), g: $0) } ?? nil
                continue
            }
            let t = travel(s, M, S, g)
            if let h = s.hinge {
                out[i] = Xf(d: s.world * t, ax: h.ax, ang: h.ang * min(t, 1) + s.turns * .pi * 2 * t, piv: h.piv, g: G)
                continue
            }
            if let ch = s.chain { out[i] = Xf(d: s.world * t, ax: ch.ax, ang: ch.ang * t, piv: s.piv, g: G); continue }
            let b = (arcOn && s.arc != 0 && t > 0 && t < 1) ? s.arc * sin(.pi * t) : 0
            let d = V(s.world.x * t + s.perp.x * b, s.world.y * t + s.perp.y * b, s.world.z * t + s.perp.z * b)
            out[i] = (d.x != 0 || d.y != 0 || d.z != 0 || s.turns != 0 || G != nil) ? Xf(d: d, ax: s.dir, ang: s.turns * .pi * 2 * t, piv: s.piv, g: G) : nil
        }
        return out
    }

    /// rtExRebuildWorld: a part's world travel is its parent's plus its own, shallowest first.
    public static func rebuildWorld(_ S: inout Solved) {
        if S.runs != nil { return }
        let order = stableSorted(S.keys) { S.sol[$0]!.depth < S.sol[$1]!.depth }
        for i in order {
            var s = S.sol[i]!
            let pw = S.sol[s.parent]?.world ?? V(0, 0, 0)
            s.world = V(pw.x + s.dir.x * s.own, pw.y + s.dir.y * s.own, pw.z + s.dir.z * s.own)
            S.sol[i] = s
        }
    }
}
