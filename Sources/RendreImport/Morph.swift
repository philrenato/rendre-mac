// glTF morph targets (shape keys), the web's rules in the web's numerics: point = base + sum weight * target, normal =
// base normal + sum weight * target normal, made unit length again; before the skin on a rig, before the node's
// transform otherwise. Weights come from the animation's 'weights' channel at the exact time (LINEAR, STEP, CUBICSPLINE
// as a Hermite spline); a clip without one holds the node's weights, else the mesh's, else zero. A mesh no animation
// drives takes those defaults once, at import.
import Foundation

public struct MorphChannel: Sendable {
    /// 0 linear, 1 step, 2 cubic spline (in-tangent, value, out-tangent per key).
    public var mode: Int
    public var t: [Float]
    public var v: [Float]
}

/// A primitive's shape keys and what drives them on one node.
public struct MorphData: @unchecked Sendable {
    public var nT: Int, nV: Int
    /// nT x nV x 3; dN nil when no target moves a normal.
    public var dP: [Float], dN: [Float]?
    public var def: [Float]
    /// One per animation of the file, with that animation's first key time and length.
    public var spans: [(t0: Double, dur: Double)]
    public var ch: [MorphChannel?]

    /// Per mesh, and points times targets per file: past these the mesh comes in without its shape keys, and says so.
    public static let maxTargets = 256, maxCells = 16_000_000

    /// A gate's broken rule (RENDRE_GATE_MUTATION, read only in a test script's run).
    static let red: Set<Substring> = {
        let e = ProcessInfo.processInfo.environment
        guard e["RENDRE_TEST_SCRIPT"] != nil, let v = e["RENDRE_GATE_MUTATION"] else { return [] }
        return Set(v.split(separator: ","))
    }()

    /// The weights of clip `ai` at `time` seconds from its start.
    public func weights(_ ai: Int, _ time: Double) -> [Double] {
        var out = def.map(Double.init)
        guard ai >= 0, ai < ch.count, ai < spans.count, let c = ch[ai], !c.t.isEmpty, !Self.red.contains("morphHeld") else { return out }
        let t = c.t, v = c.v, n = nT, last = t.count - 1, per = c.mode == 2 ? 3 * n : n, mid = c.mode == 2 ? n : 0
        let tm = spans[ai].t0 + max(0, min(spans[ai].dur, time))
        if tm <= Double(t[0]) || last == 0 { for k in 0 ..< n { out[k] = Double(v[mid + k]) }; return out }
        if tm >= Double(t[last]) { for k in 0 ..< n { out[k] = Double(v[last * per + mid + k]) }; return out }
        var lo = 0, hi = last
        while hi - lo > 1 { let m = (lo + hi) >> 1; if Double(t[m]) <= tm { lo = m } else { hi = m } }
        if c.mode == 1 { for k in 0 ..< n { out[k] = Double(v[lo * per + k]) }; return out }
        let d = Double(t[hi]) - Double(t[lo]), f = (tm - Double(t[lo])) / max(1e-12, d)
        if c.mode == 0 || Self.red.contains("morphCubicLinear") { for k in 0 ..< n { let p = Double(v[lo * per + mid + k]); out[k] = p + (Double(v[hi * per + mid + k]) - p) * f }; return out }
        let f2 = f * f, f3 = f2 * f, h0 = 2 * f3 - 3 * f2 + 1, h1 = d * (f3 - 2 * f2 + f), h2 = -2 * f3 + 3 * f2, h3 = d * (f3 - f2)
        for k in 0 ..< n {
            let a = h0 * Double(v[lo * per + n + k]) + h1 * Double(v[lo * per + 2 * n + k])
            out[k] = a + h2 * Double(v[hi * per + n + k]) + h3 * Double(v[hi * per + k])
        }
        return out
    }

    /// The base points and normals moved by weights `w`; the base ones as they are when every weight is zero.
    public func apply(_ w: [Double], _ base: [Float], _ baseN: [Float]?) -> (P: [Float], N: [Float]?) {
        let on = (0 ..< nT).filter { w[$0] != 0 }
        if on.isEmpty { return (base, baseN) }
        let n3 = nV * 3
        var P = [Float](repeating: 0, count: n3)
        for i in 0 ..< n3 {
            var x = Double(base[i])
            for k in on { x += w[k] * Double(dP[k * n3 + i]) }
            P[i] = Float(x)
        }
        guard let baseN else { return (P, nil) }
        guard let dN, !Self.red.contains("morphNoNormals") else { return (P, Array(baseN.prefix(n3))) }
        var N = [Float](repeating: 0, count: n3)
        var i = 0
        while i < n3 {
            var x = Double(baseN[i]), y = Double(baseN[i + 1]), z = Double(baseN[i + 2])
            for k in on { let o = k * n3 + i, a = w[k]; x += a * Double(dN[o]); y += a * Double(dN[o + 1]); z += a * Double(dN[o + 2]) }
            var l = v8hypot(x, y, z); if l == 0 { l = 1 }
            N[i] = Float(x / l); N[i + 1] = Float(y / l); N[i + 2] = Float(z / l)
            i += 3
        }
        return (P, N)
    }
}
