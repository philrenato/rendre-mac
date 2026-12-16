// A part with `gen: {type: "threads"}` carries thread CENTERLINES in place of triangles: `curves` and `fibers`, base64
// float32. They are tubed here as the web's rtExpandThreads does: two twisted plies a stitch (or one plain tube), thin
// flyaway fibers, and the thread's direction in `uv` as an octahedral code for the fiber sheen. A save writes triangles.
//   curves: [count, half width, half height, seed, (x, y, z, scale) × count] a stitch
//   fibers: [count, radius, (x, y, z) × count] a fiber
// A run that names fewer than two points, or more than the array holds, ends the list, as on the web.
import Foundation

enum GenThreads {
    /// What a scene may come to once threads are added: the Windows edition's limit.
    static let maxTriangles = Int(Int32.max) / 48

    private typealias V = SIMD3<Double>
    private struct Run { var at: Int; var count: Int; var first: Int; var triangles: Int }
    /// Closed ends: rings shrinking to a point past the first and last station (offset, size).
    private static let cap: [(Double, Double)] = [(-1, 0), (-0.85, 0.5), (-0.4, 0.917)]

    /// The part's mesh; nil when the record is not generated threads or the part already has positions.
    static func mesh(_ raw: JSONObject, label: String, room: Int) throws -> RendreMesh? {
        guard let g = raw["gen"]?.object, g["type"]?.string == "threads" else { return nil }
        func floats(_ k: String) throws -> [Float] {
            guard let j = raw[k], !j.isNull else { return [] }
            guard let v = RendreGeometry.decode(j)?.values else { throw RendreDocError.badGeometry(part: label, field: k) }
            return v
        }
        let curves = try floats("curves"), fibers = try floats("fibers")
        let asked = whole(g["sides"]?.double ?? 0)
        let sides = min(32, max(3, asked == 0 ? 8 : asked))
        let plain = g["mode"]?.string == "tube"
        let twist = g["twist"]?.double.flatMap { $0 > 0 ? $0 : nil } ?? 0.07
        let off = g["off"]?.double.flatMap { $0 >= 0 ? $0 : nil } ?? 0.18

        // what it comes to, before anything is sized by it
        var total = 0
        let stitches = runs(curves, head: 4, stride: 4, total: &total) { (plain ? 1 : 2) * ($0 + 5) * sides * 2 }
        let strays = runs(fibers, head: 2, stride: 3, total: &total) { ($0 - 1) * 6 }
        guard total <= max(room, 0) else {
            throw RendreDocError.badIndex(part: label, reason: "its threads come to \(total) triangles, past the \(maxTriangles) a scene can hold")
        }
        // a small file can name a very large mesh. Measured on the whole app: without hardware ray tracing (an Intel Mac) a
        // triangle takes about 600 bytes while the scene is prepared
        #if arch(x86_64)
        let holds = Int(ProcessInfo.processInfo.physicalMemory / 2) / 600
        #else
        let holds = Int(ProcessInfo.processInfo.physicalMemory / 4) / 96
        #endif
        guard maxTriangles - room + total <= holds else {
            throw RendreDocError.badIndex(part: label, reason: "its threads come to \(total) triangles, more than this Mac's memory can hold")
        }
        var pos = [Float](repeating: 0, count: total * 9), nrm = pos, uv = [Float](repeating: 0, count: total * 6)
        pos.withUnsafeMutableBufferPointer { p in nrm.withUnsafeMutableBufferPointer { n in uv.withUnsafeMutableBufferPointer { u in
            // each run writes only its own triangles
            nonisolated(unsafe) let p = p, n = n, u = u
            let block = 64
            DispatchQueue.concurrentPerform(iterations: (stitches.count + block - 1) / block) { b in
                for r in stitches[(b * block)..<min(stitches.count, (b + 1) * block)] {
                    var o = Out(p: p, n: n, u: u, t: r.first)
                    stitch(&o, curves, r, sides: sides, plain: plain, twist: twist, off: off)
                }
            }
            for r in strays { var o = Out(p: p, n: n, u: u, t: r.first); fiber(&o, fibers, r) }
        } } }
        return RendreMesh(positions: RendreGeometry(values: pos), normals: RendreGeometry(values: nrm), uv: RendreGeometry(values: uv))
    }

    /// JavaScript's `v | 0` for the numbers a real file holds; anything outside int32 is 0.
    private static func whole(_ v: Double) -> Int { abs(v) < 2147483648 ? Int(v) : 0 }

    private static func runs(_ a: [Float], head: Int, stride: Int, total: inout Int, _ triangles: (Int) -> Int) -> [Run] {
        var out: [Run] = [], o = 0
        while o + head <= a.count {
            let n = whole(Double(a[o])); o += head
            if n < 2 || o + n * stride > a.count { break }
            out.append(Run(at: o, count: n, first: total, triangles: triangles(n)))
            total += triangles(n); o += n * stride
        }
        return out
    }

    private static func dot(_ a: V, _ b: V) -> Double { a.x * b.x + a.y * b.y + a.z * b.z }
    private static func cross(_ a: V, _ b: V) -> V { V(a.y * b.z - a.z * b.y, a.z * b.x - a.x * b.z, a.x * b.y - a.y * b.x) }
    private static func unit(_ v: V) -> V { let l = dot(v, v).squareRoot(); return l > 0 ? v / l : v }

    private struct Corner { var p: V, n: V, t: V }

    private struct Out {
        let p: UnsafeMutableBufferPointer<Float>, n: UnsafeMutableBufferPointer<Float>, u: UnsafeMutableBufferPointer<Float>
        var t: Int

        /// One triangle, wound to agree with its normals.
        mutating func tri(_ a: Corner, _ b: Corner, _ c: Corner) {
            let flip = dot(cross(b.p - a.p, c.p - a.p), a.n + b.n + c.n) < 0
            put(0, a); put(1, flip ? c : b); put(2, flip ? b : c)
            t += 1
        }
        private func put(_ k: Int, _ c: Corner) {
            let q = t * 9 + k * 3, w = t * 6 + k * 2
            p[q] = Float(c.p.x); p[q + 1] = Float(c.p.y); p[q + 2] = Float(c.p.z)
            n[q] = Float(c.n.x); n[q + 1] = Float(c.n.y); n[q + 2] = Float(c.n.z)
            let s = abs(c.t.x) + abs(c.t.y) + abs(c.t.z), l = s == 0 ? 1 : s
            var x = c.t.x / l, y = c.t.y / l
            if c.t.z < 0 { (x, y) = ((1 - abs(y)) * (x >= 0 ? 1 : -1), (1 - abs(x)) * (y >= 0 ? 1 : -1)) }
            u[w] = Float(x); u[w + 1] = Float(y)
        }
        mutating func skin(_ rings: [Corner], sides: Int) {
            for i in 0..<(rings.count / sides - 1) {
                for j in 0..<sides {
                    let k = (j + 1) % sides, a = rings[i * sides + j], b = rings[(i + 1) * sides + j]
                    let a1 = rings[i * sides + k], b1 = rings[(i + 1) * sides + k]
                    tri(a, b, a1); tri(b, b1, a1)
                }
            }
        }
    }

    /// The stations of a tube with its closed ends: (station, offset along the thread, size).
    private static func stations(_ n: Int, _ d: Double) -> [(i: Int, off: Double, k: Double)] {
        cap.map { (0, $0.0 * d, $0.1) } + (0..<n).map { ($0, 0, 1) } + cap.reversed().map { (n - 1, -$0.0 * d, $0.1) }
    }

    private static func stitch(_ o: inout Out, _ a: [Float], _ r: Run, sides: Int, plain: Bool, twist: Double, off: Double) {
        let n = r.count, half = Double(a[r.at - 3]), high = Double(a[r.at - 2]), seed = Double(a[r.at - 1])
        var C = [V](), sc = [Double]()
        C.reserveCapacity(n); sc.reserveCapacity(n)
        for i in 0..<n {
            let q = r.at + i * 4
            C.append(V(Double(a[q]), Double(a[q + 1]), Double(a[q + 2]))); sc.append(Double(a[q + 3]))
        }
        // rotation-minimizing frames by double reflection: T along, S across, N = T × S, s the length so far
        var T = [V](), S = [V](), N = [V](), s = [0.0]
        for i in 0..<n {
            T.append(unit(C[min(n - 1, i + 1)] - C[max(0, i - 1)]))
            if i > 0 { let d = C[i] - C[i - 1]; s.append(s[i - 1] + dot(d, d).squareRoot()) }
        }
        let cx = C[n - 1].x - C[0].x, cz = C[n - 1].z - C[0].z, cl = (cx * cx + cz * cz).squareRoot()
        var S0 = cl > 1e-12 ? V(cz / cl, 0, -cx / cl) : V(1, 0, 0)
        for i in 0..<n {
            if i > 0 {
                let v1 = C[i] - C[i - 1], c1 = dot(v1, v1)
                if c1 > 1e-24 {
                    let rL = S0 - v1 * (dot(v1, S0) * 2 / c1), tL = T[i - 1] - v1 * (dot(v1, T[i - 1]) * 2 / c1)
                    let v2 = T[i] - tL, c2 = dot(v2, v2)
                    S0 = c2 > 1e-24 ? rL - v2 * (dot(v2, rL) * 2 / c2) : rL
                }
            }
            S0 = unit(S0 - T[i] * dot(S0, T[i]))
            S.append(S0); N.append(cross(T[i], S0))
        }
        let turn = (0..<sides).map { j -> (Double, Double) in let th = Double(j) / Double(sides) * (Double.pi * 2); return (cos(th), sin(th)) }
        var rings = [Corner]()
        rings.reserveCapacity((n + 6) * sides)
        if plain {
            for e in stations(n, high) {
                let i = e.i, ca = half * (0.55 + 0.45 * sc[i]), a = ca * e.k, b = high * (0.9 + 0.1 * sc[i]) * e.k
                let m = max(high, 0.6 * half), cb = m == 0 ? 1e-9 : m, c0 = C[i] + T[i] * e.off
                for (c, sn) in turn {
                    rings.append(Corner(p: c0 + S[i] * a * c + N[i] * b * sn,
                                        n: unit(S[i] * c * 0.5 / ca + N[i] * sn * 0.5 / cb + T[i] * e.off * 20), t: T[i]))
                }
            }
            o.skin(rings, sides: sides)
            return
        }
        let ph0 = seed * (Double.pi * 2), om = Double.pi * 2 / twist
        for k in 0..<2 {
            var P = [V](), R = [(Double, Double)]()
            for i in 0..<n {
                let a = half * (0.55 + 0.45 * sc[i]), b = high * (0.9 + 0.1 * sc[i]), bunch = 1 - sc[i]
                let oa = a * (off + 0.1 * bunch), ob = b * (off + 0.1 * bunch), ph = om * s[i] + ph0 + Double(k) * Double.pi
                R.append((a - oa, b - ob))
                P.append(C[i] + S[i] * oa * cos(ph) + N[i] * ob * sin(ph))
            }
            rings.removeAll(keepingCapacity: true)
            for e in stations(n, high * 0.8) {
                let i = e.i, t = unit(P[min(n - 1, i + 1)] - P[max(0, i - 1)])
                let u = unit(S[i] - t * dot(S[i], t)), w = cross(t, u), c0 = P[i] + t * e.off
                let ra = R[i].0 * e.k, rb = R[i].1 * e.k
                let ra0 = R[i].0 == 0 ? 1e-9 : R[i].0, m = max(R[i].1, 0.7 * ra0), rb0 = m == 0 ? 1e-9 : m
                for (c, sn) in turn {
                    rings.append(Corner(p: c0 + u * ra * c + w * rb * sn, n: unit(u * c / ra0 + w * sn / rb0 + t * e.off * 60), t: t))
                }
            }
            o.skin(rings, sides: sides)
        }
    }

    /// A flyaway fiber: three sides, thinning to its tip.
    private static func fiber(_ o: inout Out, _ a: [Float], _ r: Run) {
        let m = r.count, radius = Double(a[r.at - 1])
        let P = (0..<m).map { V(Double(a[r.at + $0 * 3]), Double(a[r.at + $0 * 3 + 1]), Double(a[r.at + $0 * 3 + 2])) }
        var rings = [Corner]()
        for k in 0..<m {
            let t = unit(P[min(m - 1, k + 1)] - P[max(0, k - 1)])
            let u = unit(cross(t, abs(t.y) < 0.9 ? V(0, 1, 0) : V(1, 0, 0))), w = cross(t, u)
            let al = Double(k) / Double(max(1, m - 1)), rr = radius * (1 - 0.85 * al * al)
            for j in 0..<3 {
                let th = Double(j) / 3 * (Double.pi * 2) + 0.5, d = u * cos(th) + w * sin(th)
                rings.append(Corner(p: P[k] + d * rr, n: d, t: t))
            }
        }
        o.skin(rings, sides: 3)
    }
}
