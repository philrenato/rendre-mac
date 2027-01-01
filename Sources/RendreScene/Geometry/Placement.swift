// A part's placement: the affine transform from its source points to where it stands (the gumball, Drop to Floor,
// Settle on Floor, Rotate, Resize). The look carries it per part as `place` (16 numbers, column-major); a written file
// has it baked into the points and no `place` key, as the web's moved parts are.
import Foundation
import simd
import RendreDoc

public enum Placement {
    public static let key = "place"

    public static func json(_ m: simd_double4x4) -> JSON {
        .array((0 ..< 4).flatMap { c in (0 ..< 4).map { r in JSON.num(m[c][r]) } })
    }

    public static func matrix(_ j: JSON?) -> simd_double4x4? {
        guard let v = j?.doubles, v.count == 16, v.allSatisfy(\.isFinite) else { return nil }
        return simd_double4x4((0 ..< 4).map { c in SIMD4(v[c * 4], v[c * 4 + 1], v[c * 4 + 2], v[c * 4 + 3]) })
    }

    public static func isIdentity(_ m: simd_double4x4) -> Bool {
        let d = m - matrix_identity_double4x4
        return (0 ..< 4).allSatisfy { c in simd_reduce_max(simd_abs(d[c])) < 1e-12 }
    }

    /// Normals go through the inverse transpose of the linear part (a resize along one axis tilts them the other way).
    public static func normalMatrix(_ m: simd_double4x4) -> simd_double3x3 {
        let a = simd_double3x3(SIMD3(m[0].x, m[0].y, m[0].z), SIMD3(m[1].x, m[1].y, m[1].z), SIMD3(m[2].x, m[2].y, m[2].z))
        return a.inverse.transpose
    }

    public static func linearDeterminant(_ m: simd_double4x4) -> Double {
        simd_double3x3(SIMD3(m[0].x, m[0].y, m[0].z), SIMD3(m[1].x, m[1].y, m[1].z), SIMD3(m[2].x, m[2].y, m[2].z)).determinant
    }

    @inline(__always) public static func point(_ m: simd_double4x4, _ p: SIMD3<Double>) -> SIMD3<Double> {
        let q = m * SIMD4(p, 1)
        return SIMD3(q.x, q.y, q.z)
    }

    public static func translation(_ d: SIMD3<Double>) -> simd_double4x4 {
        var m = matrix_identity_double4x4
        m[3] = SIMD4(d, 1)
        return m
    }

    /// A turn of `degrees` about `axis` through `pivot`.
    public static func rotation(axis: SIMD3<Double>, degrees: Double, pivot: SIMD3<Double>) -> simd_double4x4 {
        let q = simd_quatd(angle: degrees * .pi / 180, axis: simd_normalize(axis))
        return translation(pivot) * simd_double4x4(q) * translation(-pivot)
    }

    /// A resize by `s` per axis about `pivot` (a negative factor mirrors that axis).
    public static func scale(_ s: SIMD3<Double>, pivot: SIMD3<Double>) -> simd_double4x4 {
        translation(pivot) * simd_double4x4(diagonal: SIMD4(s, 1)) * translation(-pivot)
    }

    /// The part's `place` written into its points and normals, the key removed. A mirror turns the winding inside out,
    /// so a part whose normals came from its winding (nrmFlat) keeps the normals it had, turned.
    public static func bake(_ p: inout RendrePart) {
        guard let m = matrix(p.raw[key]) else { p.raw[key] = nil; return }
        p.raw[key] = nil
        guard var mesh = p.mesh, !isIdentity(m) else { return }
        composeExactXf(&p, m)
        if let skin = RigRecord.composed(p.raw[RigRecord.key], edit: m) { p.raw[RigRecord.key] = skin }   // a rig's frames land where its edited pose does
        if let clip = RigRecord.composed(p.raw[ClipRecord.key], edit: m) { p.raw[ClipRecord.key] = clip }   // and an Alembic part's
        if mesh.normals == nil, linearDeterminant(m) < 0 {
            mesh.normals = RendreGeometry(values: mesh.resolvedNormals, encoding: mesh.positions.encoding)
            p.nrmFlat = false
        }
        var pos = mesh.positions.values
        var i = 0
        while i + 2 < pos.count {
            let q = point(m, SIMD3(Double(pos[i]), Double(pos[i + 1]), Double(pos[i + 2])))
            pos[i] = Float(q.x); pos[i + 1] = Float(q.y); pos[i + 2] = Float(q.z)
            i += 3
        }
        mesh.positions.values = pos
        if var n = mesh.normals?.values {
            let nm = normalMatrix(m)
            var j = 0
            while j + 2 < n.count {
                let r = nm * SIMD3(Double(n[j]), Double(n[j + 1]), Double(n[j + 2])), l = simd_length(r)
                if l > 0 { n[j] = Float(r.x / l); n[j + 1] = Float(r.y / l); n[j + 2] = Float(r.z / l) }
                j += 3
            }
            mesh.normals!.values = n
        }
        p.mesh = mesh
    }

    /// An exact part's `exact.xf` (12 numbers, column-major 3×4: its import cut to its points) followed by `m`, so a
    /// later cut from its surfaces stands where the baked points do.
    public static func composeExactXf(_ p: inout RendrePart, _ m: simd_double4x4) {
        guard var e = p.raw["exact"]?.object else { return }
        var x = matrix_identity_double4x4
        if let v = e["xf"]?.doubles, v.count == 12 {
            x = simd_double4x4(SIMD4(v[0], v[1], v[2], 0), SIMD4(v[3], v[4], v[5], 0), SIMD4(v[6], v[7], v[8], 0), SIMD4(v[9], v[10], v[11], 1))
        }
        let y = m * x
        e["xf"] = .array((0 ..< 4).flatMap { c in (0 ..< 3).map { r in JSON.num(y[c][r]) } })
        p.raw["exact"] = .object(e)
    }

    /// Every part's `place` baked (the file Save writes, and the scene an import or a clear starts from).
    public static func bake(_ doc: RendreDocument) {
        guard doc.parts.contains(where: { $0.raw[key] != nil }) else { return }
        var parts = doc.parts
        for k in parts.indices where parts[k].raw[key] != nil { bake(&parts[k]) }
        doc.parts = parts
    }
}

extension ExplodreLean {
    /// Part `part`'s vertices and normals rewritten in place under `m` (positions as points, normals through the
    /// inverse transpose, renormalized).
    public func place(part: Int, _ m: simd_double4x4, pos: UnsafeMutablePointer<Float>, nrm: UnsafeMutablePointer<Float>) {
        guard part >= 0, part < verts.count else { return }
        for v in verts[part] {
            let q = Placement.point(m, SIMD3(Double(pos[v * 3]), Double(pos[v * 3 + 1]), Double(pos[v * 3 + 2])))
            pos[v * 3] = Float(q.x); pos[v * 3 + 1] = Float(q.y); pos[v * 3 + 2] = Float(q.z)
        }
        let nm = Placement.normalMatrix(m)
        for ni in normals[part] {
            let r = nm * SIMD3(Double(nrm[ni * 3]), Double(nrm[ni * 3 + 1]), Double(nrm[ni * 3 + 2])), l = simd_length(r)
            guard l > 0 else { continue }
            nrm[ni * 3] = Float(r.x / l); nrm[ni * 3 + 1] = Float(r.y / l); nrm[ni * 3 + 2] = Float(r.z / l)
        }
    }
}
