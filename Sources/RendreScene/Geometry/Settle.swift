// Settle on Floor (rtSettle): a rigid body falls to the floor and tips until it rests. The body is one part, its group
// or the picked parts; its center of mass is the solid's (signed tetrahedra; the surface-area centroid when the mesh
// does not close). It falls straight down, then while the mass's shadow lies outside the contact patch it turns about
// the patch edge (or corner) nearest that shadow until the next point touches. The candidate points are each grid
// column's extreme vertices (48³, six directions), so a 4M-triangle body solves on ~30k points; the final height comes
// from every vertex.
import Foundation
import simd

public enum Settle {
    /// A fall (`dy`) or a tip of `angle` radians about a horizontal `axis` through `pivot` (right-handed).
    public enum Step: Equatable {
        case fall(Double)
        case tip(pivot: SIMD3<Double>, axis: SIMD3<Double>, angle: Double)

        public var matrix: simd_double4x4 { matrix(fraction: 1) }
        public func matrix(fraction f: Double) -> simd_double4x4 {
            switch self {
            case .fall(let dy): return Placement.translation(SIMD3(0, dy * f, 0))
            case .tip(let p, let a, let ang):
                return Placement.translation(p) * simd_double4x4(simd_quatd(angle: ang * f, axis: a)) * Placement.translation(-p)
            }
        }
    }

    public struct Mass { public var com: SIMD3<Double>, mn: SIMD3<Double>, mx: SIMD3<Double>, size: Double }

    /// `soups`: each part's triangles, 9 floats each.
    public static func mass(_ soups: [[Float]]) -> Mass {
        var mn = SIMD3<Double>(repeating: 1e30), mx = SIMD3<Double>(repeating: -1e30)
        for a in soups { var i = 0; while i + 2 < a.count { let q = SIMD3(Double(a[i]), Double(a[i + 1]), Double(a[i + 2])); mn = simd_min(mn, q); mx = simd_max(mx, q); i += 3 } }
        let o = (mn + mx) / 2
        var V = 0.0, C = SIMD3<Double>.zero, A = 0.0, AC = SIMD3<Double>.zero
        for a in soups {
            var i = 0
            while i + 8 < a.count {
                let p0 = SIMD3(Double(a[i]), Double(a[i + 1]), Double(a[i + 2])) - o
                let p1 = SIMD3(Double(a[i + 3]), Double(a[i + 4]), Double(a[i + 5])) - o
                let p2 = SIMD3(Double(a[i + 6]), Double(a[i + 7]), Double(a[i + 8])) - o
                let v = simd_dot(p0, simd_cross(p1, p2)) / 6
                V += v; C += v * (p0 + p1 + p2) / 4
                let ar = 0.5 * simd_length(simd_cross(p1 - p0, p2 - p0))
                A += ar; AC += ar * (p0 + p1 + p2) / 3
                i += 9
            }
        }
        let size = max(mx.x - mn.x, mx.y - mn.y, mx.z - mn.z, 1e-9)
        var com: SIMD3<Double>? = abs(V) > 1e-6 * size * size * size ? C / V + o : nil
        // an open or self-crossing shell can put the signed volume's centroid outside the body
        if let c = com, any(c .< mn) || any(c .> mx) { com = nil }
        return Mass(com: com ?? (A > 0 ? AC / A + o : o), mn: mn, mx: mx, size: size)
    }

    /// Each grid column's extreme vertices: min/max of y per (x, z), of x per (y, z), of z per (x, y).
    public static func candidates(_ soups: [[Float]], _ m: Mass) -> [SIMD3<Double>] {
        let G = 48, span = simd_max(m.mx - m.mn, SIMD3(repeating: 1e-9)), s = Double(G) / span
        var keep = [Int: (SIMD3<Double>, Double)]()
        func cl(_ v: Double) -> Int { v < 0 ? 0 : (v >= Double(G) ? G - 1 : Int(v)) }
        func put(_ key: Int, _ val: Double, _ less: Bool, _ q: SIMD3<Double>) {
            if let e = keep[key], less ? !(val < e.1) : !(val > e.1) { return }
            keep[key] = (q, val)
        }
        for a in soups {
            var i = 0
            while i + 2 < a.count {
                let q = SIMD3(Double(a[i]), Double(a[i + 1]), Double(a[i + 2]))
                let g = (q - m.mn) * s, gx = cl(g.x), gy = cl(g.y), gz = cl(g.z)
                let kxz = gx * G + gz, kyz = gy * G + gz, kxy = gx * G + gy, GG = G * G
                put(kxz, q.y, true, q); put(GG + kxz, q.y, false, q)
                put(2 * GG + kyz, q.x, true, q); put(3 * GG + kyz, q.x, false, q)
                put(4 * GG + kxy, q.z, true, q); put(5 * GG + kxy, q.z, false, q)
                i += 3
            }
        }
        return keep.values.map(\.0)
    }

    /// Monotone chain over (x, z) pairs: the counter-clockwise hull.
    static func hull(_ pts: [SIMD2<Double>]) -> [SIMD2<Double>] {
        let p = pts.sorted { $0.x != $1.x ? $0.x < $1.x : $0.y < $1.y }
        func cr(_ o: SIMD2<Double>, _ a: SIMD2<Double>, _ b: SIMD2<Double>) -> Double { (a.x - o.x) * (b.y - o.y) - (a.y - o.y) * (b.x - o.x) }
        var lo: [SIMD2<Double>] = [], up: [SIMD2<Double>] = []
        for q in p { while lo.count >= 2 && cr(lo[lo.count - 2], lo[lo.count - 1], q) <= 0 { lo.removeLast() }; lo.append(q) }
        for q in p.reversed() { while up.count >= 2 && cr(up[up.count - 2], up[up.count - 1], q) <= 0 { up.removeLast() }; up.append(q) }
        if !lo.isEmpty { lo.removeLast() }
        if !up.isEmpty { up.removeLast() }
        return lo + up
    }

    /// The fall and the tips that bring the candidates to rest on the floor at `floorY`.
    public static func solve(_ points: [SIMD3<Double>], com: SIMD3<Double>, floorY: Double, size: Double) -> [Step] {
        var P = points, c = com
        let eps = size * 2e-3
        var steps: [Step] = []
        let dy0 = floorY - (P.map(\.y).min() ?? floorY)
        for i in P.indices { P[i].y += dy0 }
        c.y += dy0
        steps.append(.fall(dy0))
        for _ in 0 ..< 64 {
            let H = hull(P.filter { $0.y < floorY + eps }.map { SIMD2($0.x, $0.z) })
            let q = SIMD2(c.x, c.z)
            if H.count >= 3 {
                var inside = true
                for i in H.indices {
                    let a = H[i], b = H[(i + 1) % H.count]
                    if (b.x - a.x) * (q.y - a.y) - (b.y - a.y) * (q.x - a.x) < -1e-9 * size * size { inside = false; break }
                }
                if inside { break }
            }
            guard !H.isEmpty else { break }
            var piv = H[0]
            if H.count > 1 {
                var best = 1e30
                let segs = H.count == 2 ? [(H[0], H[1])] : H.indices.map { (H[$0], H[($0 + 1) % H.count]) }
                for (a, b) in segs {
                    let e = b - a, L2 = simd_length_squared(e) == 0 ? 1e-30 : simd_length_squared(e)
                    let t = max(0, min(1, simd_dot(q - a, e) / L2)), pt = a + e * t, dd = simd_length(q - pt)
                    if dd < best { best = dd; piv = pt }
                }
                if H.count == 2 && best < 1e-6 * size { break }   // balanced on a line with the mass right above it
            }
            var d = q - piv
            let dl = simd_length(d)
            if dl < 1e-6 * size { break }
            d /= dl
            let pv = SIMD3(piv.x, floorY, piv.y), axis = SIMD3(d.y, 0, -d.x)   // up × d: a positive turn carries d downward
            var th = Double.pi
            for p in P {
                let r = p - pv
                if r.y <= eps * 0.5 { continue }
                let t = .pi / 2 - atan2(r.x * d.x + r.z * d.y, r.y)
                if t > 1e-5 && t < th { th = t }
            }
            let st = Step.tip(pivot: pv, axis: axis, angle: th), M = st.matrix
            for i in P.indices { P[i] = Placement.point(M, P[i]) }
            c = Placement.point(M, c)
            steps.append(st)
        }
        return steps
    }

    /// Steps [0, upto) whole and step `upto` at `fraction` of its motion.
    public static func matrix(_ steps: [Step], upto: Int, fraction: Double) -> simd_double4x4 {
        var M = matrix_identity_double4x4
        for i in 0 ..< max(0, min(upto + 1, steps.count)) { M = steps[i].matrix(fraction: i < upto ? 1 : fraction) * M }
        return M
    }
}
