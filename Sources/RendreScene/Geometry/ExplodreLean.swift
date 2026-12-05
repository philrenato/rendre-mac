// Explodre on LeanPack's indexed layout: each part's rest soup (what the solve reads) and its vertices and normals
// rewritten under a rigid transform (_rtXfWrite: doubles, stored as float). Every vertex has one owner (LeanPack welds
// within a part only); a part with stored normals reads normals[vertex + offset], a flat part normals[triangle + offset].
import Foundation
import simd

public struct ExplodreLean {
    public struct Range { public var first: Int, end: Int, part: Int, flat: Bool, offset: Int }
    public let ranges: [Range]
    /// Per part: its vertex indices and normal indices.
    public let verts: [[Int]], normals: [[Int]]

    public init(ranges rd: Data, indices: UnsafePointer<UInt32>, triangleCount: Int, partCount: Int) {
        let rg = rd.withUnsafeBytes { Array($0.bindMemory(to: UInt32.self)) }
        let nR = rg.count / 4
        ranges = (0 ..< nR).map { r in
            Range(first: Int(rg[r * 4]), end: r + 1 < nR ? Int(rg[(r + 1) * 4]) : triangleCount, part: Int(rg[r * 4 + 1] & 0x3fff_ffff),
                  flat: rg[r * 4 + 1] & 0x4000_0000 != 0, offset: Int(Int32(bitPattern: rg[r * 4 + 2])))
        }
        var v = [[Int]](repeating: [], count: partCount), n = [[Int]](repeating: [], count: partCount)
        for r in ranges where r.part < partCount {
            var seen = Set<Int>(), vs: [Int] = []
            for t in r.first ..< r.end { for c in 0 ..< 3 { let k = Int(indices[t * 3 + c]); if seen.insert(k).inserted { vs.append(k) } } }
            v[r.part] += vs
            n[r.part] += r.flat ? (r.first ..< r.end).map { $0 + r.offset } : vs.map { $0 + r.offset }
        }
        verts = v; normals = n
    }

    /// Part `part`'s soup (x, y, z per corner, gather order) and per-corner normals.
    public func soup(part: Int, pos: UnsafePointer<Float>, nrm: UnsafePointer<Float>, indices: UnsafePointer<UInt32>) -> (pos: [Float], nrm: [Float]) {
        var P: [Float] = [], N: [Float] = []
        for r in ranges where r.part == part {
            P.reserveCapacity(P.count + (r.end - r.first) * 9); N.reserveCapacity(N.count + (r.end - r.first) * 9)
            for t in r.first ..< r.end {
                for c in 0 ..< 3 {
                    let v = Int(indices[t * 3 + c]), k = v * 3, ni = ((r.flat ? t : v) + r.offset) * 3
                    P += [pos[k], pos[k + 1], pos[k + 2]]
                    N += [nrm[ni], nrm[ni + 1], nrm[ni + 2]]
                }
            }
        }
        return (P, N)
    }

    /// Writes each transformed part's vertices and normals from the rest arrays into the output arrays (which start as
    /// copies of the rest ones).
    public func write(_ xfs: [Int: Explodre.Xf], restPos: UnsafePointer<Float>, restNrm: UnsafePointer<Float>,
                      pos: UnsafeMutablePointer<Float>, nrm: UnsafeMutablePointer<Float>) {
        for (part, xf) in xfs where part >= 0 && part < verts.count {
            for v in verts[part] {
                let q = Explodre.apply(xf, point: SIMD3(Double(restPos[v * 3]), Double(restPos[v * 3 + 1]), Double(restPos[v * 3 + 2])), normal: nil).0
                pos[v * 3] = Float(q.x); pos[v * 3 + 1] = Float(q.y); pos[v * 3 + 2] = Float(q.z)
            }
            guard Explodre.mat(xf.ax, xf.ang) != nil || (xf.g.map { Explodre.mat($0.ax, $0.ang) != nil } ?? false) else { continue }
            for ni in normals[part] {
                let r = Explodre.apply(xf, point: .zero, normal: SIMD3(Double(restNrm[ni * 3]), Double(restNrm[ni * 3 + 1]), Double(restNrm[ni * 3 + 2]))).1!
                nrm[ni * 3] = Float(r.x); nrm[ni * 3 + 1] = Float(r.y); nrm[ni * 3 + 2] = Float(r.z)
            }
        }
    }

    /// A LeanPack's parts as the solve reads them, the ground marked.
    public static func parts(_ lp: LeanPack, partCount: Int) -> [Explodre.Part] {
        lp.indices.withUnsafeBytes { ib in
            lp.positions.withUnsafeBytes { pb in
                lp.normals.withUnsafeBytes { nb in
                    let idx = ib.bindMemory(to: UInt32.self).baseAddress!
                    let L = ExplodreLean(ranges: lp.ranges, indices: idx, triangleCount: lp.triangleCount, partCount: partCount)
                    return (0 ..< partCount).map { i in
                        if i == lp.groundPart { return Explodre.Part(pos: [], nrm: [], ground: true) }
                        let s = L.soup(part: i, pos: pb.bindMemory(to: Float.self).baseAddress!, nrm: nb.bindMemory(to: Float.self).baseAddress!, indices: idx)
                        return Explodre.Part(pos: s.pos, nrm: s.nrm)
                    }
                }
            }
        }
    }

    /// A LeanPack with the transforms written into its positions and normals.
    public static func moved(_ lp: LeanPack, partCount: Int, _ xfs: [Int: Explodre.Xf]) -> LeanPack {
        var out = lp
        var P = lp.positions, N = lp.normals
        lp.indices.withUnsafeBytes { ib in
            lp.positions.withUnsafeBytes { rp in
                lp.normals.withUnsafeBytes { rn in
                    P.withUnsafeMutableBytes { pp in
                        N.withUnsafeMutableBytes { nn in
                            let idx = ib.bindMemory(to: UInt32.self).baseAddress!
                            let L = ExplodreLean(ranges: lp.ranges, indices: idx, triangleCount: lp.triangleCount, partCount: partCount)
                            L.write(xfs, restPos: rp.bindMemory(to: Float.self).baseAddress!, restNrm: rn.bindMemory(to: Float.self).baseAddress!,
                                    pos: pp.bindMemory(to: Float.self).baseAddress!, nrm: nn.bindMemory(to: Float.self).baseAddress!)
                        }
                    }
                }
            }
        }
        out.positions = P; out.normals = N
        return out
    }
}
