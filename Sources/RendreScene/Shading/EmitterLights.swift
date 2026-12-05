// Emitter lights: a part whose material has "Emits light" (emitsLight, with glow above 0) registered as an area light, so a
// glowing face lights its surroundings by next-event estimation and not only by the paths that land on it. The flat faces of
// the part are fitted with a rectangle or a disk (rtEmitFitPart); each becomes one rig light after the user's lights, coloured
// by color × glow, sampled one-sided on the face's outward normal and MIS-weighted against the BSDF hits on it (the kernel's
// emitMisWeight). A face that is neither a rectangle nor a disk is left to the BSDF hits, as before.
import Foundation
import simd
import RendreDoc

/// One fitted face: the kernel's emitter record (the gobo words reused: tangent, half sizes, part, shape).
public struct EmitFace: Equatable, Sendable {
    public var rect: Bool
    public var pos: SIMD3<Float>, nrm: SIMD3<Float>, t: SIMD3<Float>
    public var hu: Float, hv: Float, radius: Float
    public var part: Int
    public var area: Float, cover: Float
}

public enum EmitterLights {
    /// The fitted shape must hold this share of the face's area, or the face is left to BSDF hits.
    nonisolated(unsafe) public static var minCover: Double = 0.97
    public static let perPart = 4

    /// Flat faces of a triangle soup (9 floats a triangle) with per-corner normals (same layout).
    public static func fit(part: Int, positions tg: [Float], normals ng: [Float]) -> [EmitFace] {
        let nT = tg.count / 9
        guard nT > 0 else { return [] }
        var lo = SIMD3<Double>(repeating: 1e30), hi = SIMD3<Double>(repeating: -1e30)
        for i in 0 ..< nT * 3 {
            let v = SIMD3(Double(tg[i * 3]), Double(tg[i * 3 + 1]), Double(tg[i * 3 + 2]))
            lo = simd_min(lo, v); hi = simd_max(hi, v)
        }
        let ext = max(simd_length(hi - lo), 1e-12)
        struct Group { var tris: [Int] = []; var area = 0.0; var n = SIMD3<Double>(repeating: 0) }
        var groups: [String: Group] = [:]
        var total = 0.0
        func v3(_ a: [Float], _ i: Int) -> SIMD3<Double> { SIMD3(Double(a[i]), Double(a[i + 1]), Double(a[i + 2])) }
        for i in 0 ..< nT {
            let d = i * 9
            let a = v3(tg, d), b = v3(tg, d + 3), c = v3(tg, d + 6)
            let cr = simd_cross(b - a, c - a), l = simd_length(cr)
            if l < 1e-12 { continue }
            let area = l / 2
            var n = cr / l
            let sn = v3(ng, d) + v3(ng, d + 3) + v3(ng, d + 6)
            if simd_dot(n, sn) < 0 { n = -n }
            let cen = (a + b + c) / 3
            let key = "\(Int((n.x * 50).rounded())),\(Int((n.y * 50).rounded())),\(Int((n.z * 50).rounded())),\(Int((simd_dot(n, cen) / (ext * 0.004)).rounded()))"
            var g = groups[key] ?? Group()
            g.tris.append(i); g.area += area; g.n += n * area
            groups[key] = g; total += area
        }
        let gs = groups.values.filter { $0.area >= 0.05 * total }.sorted { $0.area > $1.area }.prefix(perPart)
        var out: [EmitFace] = []
        for g in gs {
            let nl = simd_length(g.n); if nl < 1e-9 { continue }
            let n = g.n / nl
            let s0 = n.z >= 0 ? 1.0 : -1.0, a0 = -1 / (s0 + n.z), b0 = n.x * n.y * a0
            let e1 = SIMD3(1 + s0 * n.x * n.x * a0, s0 * b0, -s0 * n.x), e2 = SIMD3(b0, s0 + n.y * n.y * a0, -n.y)
            var cen = SIMD3<Double>(repeating: 0), cw = 0.0
            for i in g.tris {
                let d = i * 9
                let a = v3(tg, d), b = v3(tg, d + 3), c = v3(tg, d + 6)
                let w = simd_length(simd_cross(b - a, c - a)) / 2
                cen += (a + b + c) / 3 * w; cw += w
            }
            cen /= cw
            var P: [Double] = []
            P.reserveCapacity(g.tris.count * 6)
            for i in g.tris {
                for k in 0 ..< 3 {
                    let q = v3(tg, i * 9 + k * 3) - cen
                    P.append(simd_dot(q, e1)); P.append(simd_dot(q, e2))
                }
            }
            // the smallest rectangle: each distinct triangle-edge direction is tried as an axis
            var seen = Set<Int>(), dirs: [Double] = []
            var k = 0
            while k < P.count && dirs.count < 96 {
                let k2 = (k % 6 == 4) ? k - 4 : k + 2
                let u = P[k2] - P[k], v = P[k2 + 1] - P[k + 1]
                if (u * u + v * v).squareRoot() >= 1e-9 {
                    var a = atan2(v, u)
                    let q2 = Double.pi / 2
                    a = ((a.truncatingRemainder(dividingBy: q2)) + q2).truncatingRemainder(dividingBy: q2)
                    let q = Int((a * 720 / Double.pi).rounded())
                    if !seen.contains(q) { seen.insert(q); dirs.append(a) }
                }
                k += 2
            }
            if dirs.isEmpty { dirs.append(0) }
            var best: (a: Double, ar: Double, u0: Double, u1: Double, v0: Double, v1: Double)?
            for a in dirs {
                let c = cos(a), s = sin(a)
                var u0 = 1e30, u1 = -1e30, v0 = 1e30, v1 = -1e30
                var j = 0
                while j < P.count {
                    let u = P[j] * c + P[j + 1] * s, v = -P[j] * s + P[j + 1] * c
                    if u < u0 { u0 = u }; if u > u1 { u1 = u }; if v < v0 { v0 = v }; if v > v1 { v1 = v }
                    j += 2
                }
                let ar = (u1 - u0) * (v1 - v0)
                if best == nil || ar < best!.ar { best = (a, ar, u0, u1, v0, v1) }
            }
            guard let bst = best else { continue }
            let cover = g.area / max(bst.ar, 1e-18)
            func f3(_ v: SIMD3<Double>) -> SIMD3<Float> { SIMD3(Float(v.x), Float(v.y), Float(v.z)) }
            if cover >= minCover {
                let c = cos(bst.a), s = sin(bst.a), mu = (bst.u0 + bst.u1) / 2, mv = (bst.v0 + bst.v1) / 2
                let t = e1 * c + e2 * s, b = -e1 * s + e2 * c
                out.append(EmitFace(rect: true, pos: f3(cen + t * mu + b * mv), nrm: f3(n), t: f3(t), hu: Float((bst.u1 - bst.u0) / 2),
                                    hv: Float((bst.v1 - bst.v0) / 2), radius: 0, part: part, area: Float(g.area), cover: Float(cover)))
                continue
            }
            var R = 0.0
            var j = 0
            while j < P.count { R = max(R, (P[j] * P[j] + P[j + 1] * P[j + 1]).squareRoot()); j += 2 }
            let dc = g.area / (Double.pi * R * R)
            if dc >= minCover {
                out.append(EmitFace(rect: false, pos: f3(cen), nrm: f3(n), t: .zero, hu: 0, hv: 0, radius: Float(R), part: part, area: Float(g.area), cover: Float(dc)))
            }
        }
        return out
    }

    /// The rig lights for one glowing part: a face's record with its fitted faces, coloured by color x glow. Empty unless the
    /// record says "Emits light" with a glow above 0.
    public static func lights(record rec: MatRecord, part: Int, positions: [Float], normals: [Float]) -> [SceneLight] {
        let es = rec.or("emisStr", 0)
        guard MatRecord.truthy(rec["emitsLight"]), es > 0, positions.count >= 9 else { return [] }
        let e = rec.vec("emis").map { $0.map { MatRecord.number($0) ?? 0 } } ?? [1, 1, 1]
        let rgb = (0 ..< 3).map { (e.count > $0 ? e[$0] : 1) * es }
        let mx = max(rgb[0], rgb[1], rgb[2], 1e-12)
        return fit(part: part, positions: positions, normals: normals).map { f in
            var l = SceneLight(az: 0, el: 0, dist: 0, radius: Double(f.radius), color: rgb.map { $0 / mx }, intensity: mx / LightRig.lightScale)
            l.emit = f
            return l
        }
    }

    /// The rig lights for a document's glowing parts, in part order (the soups are the file's own pose).
    public static func lights(document doc: RendreDocument, table: MaterialTable, limit: Int) -> [SceneLight] {
        guard limit > 0 else { return [] }
        var out: [SceneLight] = []
        let imports = doc.parts.filter { $0.src == "import" }
        for (k, p) in imports.enumerated() where k < table.partRows.count && p.visible {
            guard let mesh = p.mesh else { continue }
            out += lights(record: table.record(table.partRows[k]), part: k, positions: mesh.positions.values, normals: mesh.resolvedNormals)
            if out.count >= limit { return Array(out.prefix(limit)) }
        }
        return out
    }
}
