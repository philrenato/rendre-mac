import Foundation
import Metal
import simd
import RendreGPU
import RendreScene

/// A scene's rest geometry and the structure built at load, kept from the first part move, with where each part's
/// words live (ExplodreLean).
final class MovedGeometry: @unchecked Sendable {
    let restPos: MTLBuffer, restNrm: MTLBuffer
    let restAccel: MTLAccelerationStructure, restSubs: [MTLAccelerationStructure]
    let layout: ExplodreLean
    /// The transforms the scene shows now, by part (empty: at rest).
    var current: [Int: Explodre.Xf] = [:]

    init(restPos: MTLBuffer, restNrm: MTLBuffer, restAccel: MTLAccelerationStructure, restSubs: [MTLAccelerationStructure], layout: ExplodreLean) {
        self.restPos = restPos; self.restNrm = restNrm; self.restAccel = restAccel; self.restSubs = restSubs; self.layout = layout
    }
}

extension GPUScene {
    private func layout() -> ExplodreLean? {
        guard let ib = buf["leanIdx"], let rb = buf["leanParts"], let n = logical["leanParts"] else { return nil }
        let key = ObjectIdentifier(ib as AnyObject)
        if let c = leanLayout, c.key == key, c.tris == triangleCount { return c.layout }
        let L = ExplodreLean(ranges: Data(bytes: rb.contents(), count: n), indices: ib.contents().bindMemory(to: UInt32.self, capacity: ib.length / 4),
                             triangleCount: triangleCount, partCount: partCount)
        leanLayout = (key, triangleCount, L)
        return L
    }

    private func movedGeometry() -> MovedGeometry? {
        if let m = moved { return m }
        guard let pb = buf["leanPos"], let nb = buf["leanNrm"], let L = layout() else { return nil }
        let m = MovedGeometry(restPos: pb, restNrm: nb, restAccel: accel, restSubs: subAccels, layout: L)
        moved = m
        return m
    }

    /// Rest positions as a soup (x, y, z per corner, gather order) and per-corner normals: what the web's p.pos and
    /// p.nrm hold, whatever the scene shows now.
    func restSoup(part: Int) -> (pos: [Float], nrm: [Float]) {
        if let s = solveRest[part], !Document.mutated("explodreOnViewCut") { return s }
        return drawnRestSoup(part: part)
    }

    /// The triangles drawn at rest, soup and normals, in the order paintCorners lists them.
    func drawnRestSoup(part: Int) -> (pos: [Float], nrm: [Float]) {
        let pb = moved?.restPos ?? buf["leanPos"], nb = moved?.restNrm ?? buf["leanNrm"]
        guard let pb, let nb, let ib = buf["leanIdx"], let L = moved?.layout ?? layout() else { return ([], []) }
        return L.soup(part: part, pos: pb.contents().bindMemory(to: Float.self, capacity: pb.length / 4),
                      nrm: nb.contents().bindMemory(to: Float.self, capacity: nb.length / 4),
                      indices: ib.contents().bindMemory(to: UInt32.self, capacity: ib.length / 4))
    }

    /// Puts each part where its transform says (absent: at rest), positions and normals rewritten in fresh buffers from
    /// the rest copy, the structure rebuilt over them; with no transform left, the rest buffers and the structure built
    /// at load come back.
    func setPartTransforms(_ xfs: [Int: Explodre.Xf]) throws {
        guard let m = movedGeometry() else { return }
        if xfs == m.current { return }
        if xfs.isEmpty {
            try adopt(positions: m.restPos, normals: m.restNrm, accel: m.restAccel, subAccels: m.restSubs)
            m.current = [:]
            return
        }
        let dev = kernels.ctx.device
        guard let pb = mallocBuffer(dev, length: m.restPos.length), let nb = mallocBuffer(dev, length: m.restNrm.length) else {
            throw GPUError.allocation("moved geometry \(m.restPos.length + m.restNrm.length) B")
        }
        memcpy(pb.contents(), m.restPos.contents(), m.restPos.length)
        memcpy(nb.contents(), m.restNrm.contents(), m.restNrm.length)
        m.layout.write(xfs, restPos: m.restPos.contents().bindMemory(to: Float.self, capacity: m.restPos.length / 4),
                       restNrm: m.restNrm.contents().bindMemory(to: Float.self, capacity: m.restNrm.length / 4),
                       pos: pb.contents().bindMemory(to: Float.self, capacity: pb.length / 4),
                       nrm: nb.contents().bindMemory(to: Float.self, capacity: nb.length / 4))
        try adopt(positions: pb, normals: nb, accel: nil, subAccels: [])
        m.current = xfs
    }

    /// Parts placed anew (the gumball, Drop to Floor, Settle, Rotate): each one's rest vertices and normals rewritten
    /// under its delta in fresh buffers, the structure rebuilt over them. An explode's moved copy is let go first; the
    /// placed rest is what the next solve reads.
    func place(_ deltas: [Int: simd_double4x4]) throws {
        if let m = moved, !m.current.isEmpty { try adopt(positions: m.restPos, normals: m.restNrm, accel: m.restAccel, subAccels: m.restSubs) }
        moved = nil
        guard !deltas.isEmpty, let pb0 = buf["leanPos"], let nb0 = buf["leanNrm"], let L = layout() else { return }
        let dev = kernels.ctx.device
        guard let pb = mallocBuffer(dev, length: pb0.length), let nb = mallocBuffer(dev, length: nb0.length) else {
            throw GPUError.allocation("placed geometry \(pb0.length + nb0.length) B")
        }
        memcpy(pb.contents(), pb0.contents(), pb0.length)
        memcpy(nb.contents(), nb0.contents(), nb0.length)
        let P = pb.contents().bindMemory(to: Float.self, capacity: pb.length / 4), N = nb.contents().bindMemory(to: Float.self, capacity: nb.length / 4)
        for (part, d) in deltas {
            L.place(part: part, d, pos: P, nrm: N)
            if let s = solveRest[part] { solveRest[part] = Self.placed(s, d) }
        }
        try adopt(positions: pb, normals: nb, accel: nil, subAccels: [])
    }

    /// A rigged part's frame: each listed part's vertices and normals written from its soup (x, y, z per corner and a
    /// normal per corner, in the order paintCorners lists the part's triangles) into fresh buffers, the structure rebuilt.
    /// Corners that share a vertex take the last one's point. An explode's moved copy is let go first.
    func posePart(_ soups: [Int: (pos: [Float], nrm: [Float])]) throws {
        guard !soups.isEmpty, let pb0 = buf["leanPos"], let nb0 = buf["leanNrm"], let ib = buf["leanIdx"], let L = layout() else { return }
        for (part, s) in soups {
            let corners = L.ranges.reduce(0) { $0 + ($1.part == part ? ($1.end - $1.first) * 3 : 0) }
            guard corners > 0, s.pos.count == corners * 3, s.nrm.count == corners * 3 else {
                throw GPUError.allocation("the frame of part \(part) has \(s.pos.count / 3) corners, the scene holds \(corners)")
            }
        }
        if let m = moved, !m.current.isEmpty { try adopt(positions: m.restPos, normals: m.restNrm, accel: m.restAccel, subAccels: m.restSubs) }
        moved = nil
        let dev = kernels.ctx.device
        guard let pb = mallocBuffer(dev, length: pb0.length), let nb = mallocBuffer(dev, length: nb0.length) else {
            throw GPUError.allocation("posed geometry \(pb0.length + nb0.length) B")
        }
        memcpy(pb.contents(), pb0.contents(), pb0.length)
        memcpy(nb.contents(), nb0.contents(), nb0.length)
        let P = pb.contents().bindMemory(to: Float.self, capacity: pb.length / 4), N = nb.contents().bindMemory(to: Float.self, capacity: nb.length / 4)
        let I = ib.contents().bindMemory(to: UInt32.self, capacity: ib.length / 4)
        for (part, s) in soups {
            var k = 0
            for r in L.ranges where r.part == part {
                for t in r.first ..< r.end {
                    for c in 0 ..< 3 {
                        let v = Int(I[t * 3 + c])
                        P[v * 3] = s.pos[k * 3]; P[v * 3 + 1] = s.pos[k * 3 + 1]; P[v * 3 + 2] = s.pos[k * 3 + 2]
                        if !r.flat || c == 0 {
                            let ni = ((r.flat ? t : v) + r.offset) * 3
                            N[ni] = s.nrm[k * 3]; N[ni + 1] = s.nrm[k * 3 + 1]; N[ni + 2] = s.nrm[k * 3 + 2]
                        }
                        k += 1
                    }
                }
            }
            if solveRest[part] != nil { solveRest[part] = s }
        }
        try adopt(positions: pb, normals: nb, accel: nil, subAccels: [])
    }

    /// Part i's shown vertices, gathered (x, y, z each): what Settle and the gumball's pivot read.
    func shownPoints(part i: Int) -> [Float] {
        guard let L = moved?.layout ?? layout(), i >= 0, i < L.verts.count, let pb = buf["leanPos"] else { return [] }
        let p = pb.contents().bindMemory(to: Float.self, capacity: pb.length / 4)
        var out = [Float](); out.reserveCapacity(L.verts[i].count * 3)
        for v in L.verts[i] { out.append(p[v * 3]); out.append(p[v * 3 + 1]); out.append(p[v * 3 + 2]) }
        return out
    }

    /// Part i's triangles as paint reads them: each one's index in the lean order (the paint buffer's order), in the
    /// part's own (file) order, with its three corners' shown positions and normals (x, y, z each, 9 per triangle).
    func paintCorners(part i: Int) -> (tris: [Int], pos: [Float], nrm: [Float]) {
        guard let L = moved?.layout ?? layout(), let pb = buf["leanPos"], let nb = buf["leanNrm"], let ib = buf["leanIdx"] else { return ([], [], []) }
        let P = pb.contents().bindMemory(to: Float.self, capacity: pb.length / 4), N = nb.contents().bindMemory(to: Float.self, capacity: nb.length / 4)
        let I = ib.contents().bindMemory(to: UInt32.self, capacity: ib.length / 4)
        var tris: [Int] = [], pos: [Float] = [], nrm: [Float] = []
        for r in L.ranges where r.part == i {
            tris.reserveCapacity(tris.count + r.end - r.first)
            for t in r.first ..< r.end {
                tris.append(t)
                for c in 0 ..< 3 {
                    let v = Int(I[t * 3 + c]), ni = ((r.flat ? t : v) + r.offset) * 3
                    pos += [P[v * 3], P[v * 3 + 1], P[v * 3 + 2]]
                    nrm += [N[ni], N[ni + 1], N[ni + 2]]
                }
            }
        }
        return (tris, pos, nrm)
    }

    /// A soup under a placement: points, and normals through the inverse transpose, renormalized.
    static func placed(_ s: (pos: [Float], nrm: [Float]), _ m: simd_double4x4) -> (pos: [Float], nrm: [Float]) {
        var p = s.pos, n = s.nrm
        let nm = Placement.normalMatrix(m)
        var i = 0
        while i + 2 < p.count {
            let q = Placement.point(m, SIMD3(Double(p[i]), Double(p[i + 1]), Double(p[i + 2])))
            p[i] = Float(q.x); p[i + 1] = Float(q.y); p[i + 2] = Float(q.z)
            if i + 2 < n.count {
                let r = nm * SIMD3(Double(n[i]), Double(n[i + 1]), Double(n[i + 2])), l = simd_length(r)
                if l > 0 { n[i] = Float(r.x / l); n[i + 1] = Float(r.y / l); n[i + 2] = Float(r.z / l) }
            }
            i += 3
        }
        return (p, n)
    }

    /// The corners labels anchor to: a view-cut part's solve cut, else what is drawn.
    func anchorCorners(part i: Int) -> [Float] { solveRest[i]?.pos ?? paintCorners(part: i).pos }

    /// Corners of part i, by index into its file-order corner list, where they show now; nil when one is past the end.
    /// A view-cut part's corners are its solve cut's, under the part's explode transform.
    func shownCorners(part i: Int, _ corners: [Int]) -> [SIMD3<Double>]? {
        if let s = solveRest[i] {
            var out: [SIMD3<Double>] = []
            let xf = moved?.current[i]
            for k in corners {
                guard k >= 0, k * 3 + 2 < s.pos.count else { return nil }
                let q = SIMD3(Double(s.pos[k * 3]), Double(s.pos[k * 3 + 1]), Double(s.pos[k * 3 + 2]))
                out.append(xf.map { Explodre.apply($0, point: q, normal: nil).0 } ?? q)
            }
            return out
        }
        guard let L = moved?.layout ?? layout(), let pb = buf["leanPos"], let ib = buf["leanIdx"] else { return nil }
        let P = pb.contents().bindMemory(to: Float.self, capacity: pb.length / 4), I = ib.contents().bindMemory(to: UInt32.self, capacity: ib.length / 4)
        var out: [SIMD3<Double>] = []
        for k in corners {
            var t = k / 3, found: Int?
            for r in L.ranges where r.part == i {
                let n = r.end - r.first
                if t < n { found = r.first + t; break }
                t -= n
            }
            guard k >= 0, let tri = found else { return nil }
            let v = Int(I[tri * 3 + k % 3])
            out.append(SIMD3(Double(P[v * 3]), Double(P[v * 3 + 1]), Double(P[v * 3 + 2])))
        }
        return out
    }

    /// The transform part i shows now, if any.
    func partTransform(_ i: Int) -> Explodre.Xf? { moved?.current[i] }

    /// Part i's vertices as the scene shows them now: their float bounds (the web's transformed p.pos, bounded).
    func shownBounds(part i: Int) -> (mn: [Float], mx: [Float])? {
        guard let L = moved?.layout ?? layout(), i < L.verts.count, !L.verts[i].isEmpty, let pb = buf["leanPos"] else { return nil }
        let p = pb.contents().bindMemory(to: Float.self, capacity: pb.length / 4)
        var mn: [Float] = [.infinity, .infinity, .infinity], mx: [Float] = [-.infinity, -.infinity, -.infinity]
        for v in L.verts[i] { for k in 0 ..< 3 { mn[k] = min(mn[k], p[v * 3 + k]); mx[k] = max(mx[k], p[v * 3 + k]) } }
        return (mn, mx)
    }
}
