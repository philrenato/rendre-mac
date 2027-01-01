// Indexed geometry for kernels/native/trace_lean.metal: the parts GeometryPack assembles, triangles in
// their original (gather) order, no BVH. Byte layouts are the kernel's (scripts/make_trace_lean.py):
//   positions  packed float3 per vertex (12 B), also the acceleration structure's vertex buffer
//   normals    packed float3 (12 B): one per vertex of a part with stored
//              normals, then one per triangle of a flat part (the web's flatNormals, in triangle order)
//   indices    uint32 per corner, 3 per triangle (also the structure's index buffer)
//   uv         the web's _rtPackUV half2 word per vertex of a part with uv
//   ranges     uint4 per part that owns triangles: first triangle, part | bit 31 uv | bit 30 flat,
//              normal offset (normal = normals[vertex + offset], flat: normals[triangle + offset],
//              mod 2^32), range count
//   partMats   as GeometryPack
//   spheres    the Filigrana stones (Filigrana.swift): float4 header (count, first placeholder triangle, end, 0, as uint
//              bits), then per stone (centre, radius) and (placeholder triangle as uint bits, 0, 0, 0). The placeholders
//              are the last triangles; the triangle structure holds the first `structureTriangles`.
// Vertices are numbered by class so each optional array is one contiguous run:
// [flat + uv][stored normals + uv][stored normals][flat]; uv covers the first two, vertex normals the middle two.
// Corners weld when every stored word is equal (positions bit-exact; normals and uv as stored) and they belong to the
// same part, so the kernel reads exactly the values an unwelded soup would give it and every vertex has one owner
// (a part's rigid move rewrites its own vertices only).
import Foundation
import RendreDoc
import RendreShared

public struct LeanPack: Sendable {
    public var positions: Data
    public var normals: Data
    public var indices: Data
    public var uv: Data
    public var ranges: Data
    public var partMats: Data
    public var triangleCount: Int
    public var vertexCount: Int
    /// Vertices before welding (3 per triangle).
    public var cornerCount: Int { triangleCount * 3 }
    public var weldSeconds: Double
    public var groundY: Double
    public var groundPart: Int
    public var materialRows: MaterialRows
    public var spheres: Data = Data(count: 16)
    public var sphereCount = 0
    public var structureTriangles = 0
    /// The stones' sphere boxes for the bounding-box structure: min x, y, z, max x, y, z (Float32) per stone.
    public var sphereBoxes: Data = Data()

    public static func build(document doc: RendreDocument, library: MaterialLibrary? = nil) throws -> LeanPack {
        let lib = try library ?? SharedData.materials()
        var rows = MaterialRows(library: lib)
        let parts = try GeometryPack.assemble(document: doc, rows: &rows, computeFlat: false)
        return pack(parts: parts, rows: rows)
    }

    static func pack(parts inParts: [GeometryPack.Part], rows: MaterialRows) -> LeanPack {
        var parts = inParts
        let groundIndex = parts.firstIndex(where: { $0.ground }) ?? -1
        var nT = parts.reduce(0) { $0 + $1.positions.count / 9 }
        var minY = 1e30
        for p in parts where !p.fili { var i = 1; while i < p.positions.count { let y = Double(p.positions[i]); if y < minY { minY = y }; i += 3 } }
        if minY == 1e30 { minY = 0 }
        var empty = false
        if nT == 0 {
            // one degenerate, never-hit triangle carrying the floor's part index (as GeometryPack)
            empty = true
            nT = 1
        }
        // first triangle of each part, gather order
        var base = [Int](repeating: 0, count: parts.count)
        var t = 0
        for (i, p) in parts.enumerated() { base[i] = t; t += p.positions.count / 9 }
        if empty {
            let g = max(groundIndex, 0)
            parts[g].positions = [Float](repeating: 0, count: 9); parts[g].flat = true; parts[g].uv = nil
        }
        let nC = nT * 3

        let posW = UnsafeMutablePointer<UInt32>.allocate(capacity: nC * 3)
        let owner = UnsafeMutablePointer<UInt32>.allocate(capacity: nC)
        defer { owner.deallocate() }
        let nrmW = UnsafeMutablePointer<UInt32>.allocate(capacity: nC * 3)
        let uvW = UnsafeMutablePointer<UInt32>.allocate(capacity: nC)
        let idx = UnsafeMutablePointer<UInt32>.allocate(capacity: nC)
        defer { posW.deallocate(); nrmW.deallocate(); uvW.deallocate(); idx.deallocate() }

        func cls(_ p: GeometryPack.Part) -> Int {
            let uv = p.uv != nil
            return p.flat ? (uv ? 0 : 3) : (uv ? 1 : 2)
        }
        var nV = 0, nUV = 0, nrmBase = 0, nNrm = 0
        let nFlat = parts.reduce(0) { $0 + ($1.flat ? $1.positions.count / 9 : 0) }
        let t0 = Date()
        for c in 0 ..< 4 {
            if c == 1 { nrmBase = nV }
            let members = parts.indices.filter { parts[$0].positions.count >= 9 && cls(parts[$0]) == c }
            let corners = members.reduce(0) { $0 + parts[$1].positions.count / 9 * 3 }
            if corners == 0 { continue }
            let hasUV = c <= 1, hasN = c == 1 || c == 2
            var cap = 1
            while cap < corners * 2 { cap <<= 1 }
            let mask = cap - 1
            let table = UnsafeMutablePointer<UInt32>.allocate(capacity: cap)
            table.initialize(repeating: 0, count: cap)
            defer { table.deallocate() }
            let classBase = nV
            for pi in members {
                let p = parts[pi]
                let n = p.positions.count / 9
                p.positions.withUnsafeBufferPointer { pp in
                p.normals.withUnsafeBufferPointer { np in
                (p.uv ?? []).withUnsafeBufferPointer { up in
                    for k in 0 ..< n * 3 {
                        let x = pp[k * 3].bitPattern, y = pp[k * 3 + 1].bitPattern, z = pp[k * 3 + 2].bitPattern
                        var h: UInt64 = 0x243F_6A88_85A3_08D3
                        @inline(__always) func mix(_ w: UInt32) { h = (h ^ UInt64(w)) &* 0x9E37_79B9_7F4A_7C15; h ^= h >> 29 }
                        mix(x); mix(y); mix(z); mix(UInt32(pi))
                        var n0: UInt32 = 0, n1: UInt32 = 0, n2: UInt32 = 0, uw: UInt32 = 0
                        if hasN {
                            n0 = np[k * 3].bitPattern; n1 = np[k * 3 + 1].bitPattern; n2 = np[k * 3 + 2].bitPattern
                            mix(n0); mix(n1); mix(n2)
                        }
                        if hasUV {
                            uw = GeometryPack.half(up[k * 2]) | (GeometryPack.half(up[k * 2 + 1]) << 16)
                            mix(uw)
                        }
                        h ^= h >> 32
                        var s = Int(truncatingIfNeeded: h) & mask
                        var v = -1
                        while !p.loose && table[s] != 0 {
                            let q = classBase + Int(table[s]) - 1
                            if posW[q * 3] == x && posW[q * 3 + 1] == y && posW[q * 3 + 2] == z && owner[q] == UInt32(pi) {
                                var same = true
                                if hasN {
                                    let m = q - nrmBase
                                    same = nrmW[m * 3] == n0 && nrmW[m * 3 + 1] == n1 && nrmW[m * 3 + 2] == n2
                                }
                                if same && hasUV { same = uvW[q] == uw }
                                if same { v = q; break }
                            }
                            s = (s + 1) & mask
                        }
                        if v < 0 {
                            v = nV; nV += 1
                            if !p.loose { table[s] = UInt32(v - classBase + 1) }
                            posW[v * 3] = x; posW[v * 3 + 1] = y; posW[v * 3 + 2] = z
                            owner[v] = UInt32(pi)
                            if hasN {
                                let m = v - nrmBase
                                nrmW[m * 3] = n0; nrmW[m * 3 + 1] = n1; nrmW[m * 3 + 2] = n2
                                nNrm = m + 1
                            }
                            if hasUV { uvW[v] = uw; nUV = v + 1 }
                        }
                        idx[base[pi] * 3 + k] = UInt32(v)
                    }
                }
                }
                }
            }
        }
        let weld = Date().timeIntervalSince(t0)

        // flat parts: one normal per triangle after the vertex normals
        let nN = nNrm + nFlat
        var rg: [UInt32] = []
        var f = nNrm
        for (i, p) in parts.enumerated() where p.positions.count >= 9 {
            let n = p.positions.count / 9
            var offset = -nrmBase
            if p.flat {
                offset = f - base[i]
                for t in 0 ..< n {
                    let (x, y, z) = GeometryPack.flatNormal(p.positions, t * 9)
                    nrmW[f * 3] = x.bitPattern; nrmW[f * 3 + 1] = y.bitPattern; nrmW[f * 3 + 2] = z.bitPattern
                    f += 1
                }
            }
            rg += [UInt32(base[i]), UInt32(i) | (p.uv != nil ? 0x8000_0000 : 0) | (p.flat ? 0x4000_0000 : 0),
                   UInt32(truncatingIfNeeded: offset), 0]
        }
        let nR = rg.count / 4
        for r in 0 ..< nR { rg[r * 4 + 3] = UInt32(nR) }

        var sph: [UInt32] = [0, 0, 0, 0], boxes: [Float] = []
        var sphFirst = nT
        for (i, p) in parts.enumerated() {
            guard let s = p.spheres else { continue }
            sphFirst = min(sphFirst, base[i])
            for k in 0 ..< s.count / 4 {
                let c = SIMD3(s[k * 4], s[k * 4 + 1], s[k * 4 + 2]), r = s[k * 4 + 3]
                sph += [c.x.bitPattern, c.y.bitPattern, c.z.bitPattern, r.bitPattern, UInt32(base[i] + k), 0, 0, 0]
                boxes += [c.x - r, c.y - r, c.z - r, c.x + r, c.y + r, c.z + r]
            }
        }
        let nS = boxes.count / 6
        sph[0] = UInt32(nS); sph[1] = UInt32(sphFirst); sph[2] = UInt32(sphFirst + nS)

        var out = LeanPack(
            positions: Data(bytes: posW, count: nV * 12),
            normals: Data(bytes: nrmW, count: nN * 12),
            indices: Data(bytes: idx, count: nC * 4),
            uv: Data(bytes: uvW, count: nUV * 4),
            ranges: GeometryPack.words(rg),
            partMats: GeometryPack.words(GeometryPack.partMatsWords(parts)),
            triangleCount: nT, vertexCount: nV, weldSeconds: weld,
            groundY: minY - 1e-4, groundPart: groundIndex, materialRows: rows)
        out.spheres = GeometryPack.words(sph); out.sphereCount = nS
        out.sphereBoxes = boxes.withUnsafeBytes { Data($0) }
        out.structureTriangles = nS > 0 ? max(1, nT - nS) : nT
        return out
    }
}
