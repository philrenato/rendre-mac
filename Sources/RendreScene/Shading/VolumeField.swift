// Field media: the baked distance field (sdfTex, binding 16) and its 256 B placement uniform (volInfo,
// binding 17), as rtSdfGridFor, _sdfBakeCore, rtVolInfoData and rtFieldTime build them. One field medium
// is bound at a time: the first import whose material has medium.densitySource 'field' (rtBindSceneFields).
import Foundation
import RendreDoc
import RendreShared
import simd

public enum VolumeField {
    public static let timebases = ["TURBULENCE", "SWIRL", "RISE", "DISSOLVE", "EROSION"]
    public static let layerTypes: [String: Float] = ["fbm": 1, "ridged": 2, "curl": 3, "detail": 4]
    public static let quality: [String: Double] = ["coarse": 32, "default": 64, "fine": 128]
    static let padFrac = 0.35
    public static let maxVoxels = 24_000_000
    /// The bake pad, in units of R: the most the curl layers may displace in sum.
    public static let curlBudget = 0.35

    public struct Grid: Sendable, Equatable {
        public var ox, oy, oz, vs: Double
        public var nx, ny, nz: Int
        public var R: Double
        public var voxels: Int { nx * ny * nz }
    }

    public struct Bake: Sendable {
        public let grid: Grid
        /// r32float, x fastest then y then z: scene-unit distance, negative inside when `signed`.
        public let data: [Float]
        public let signed: Bool
        public let issues: String
    }

    /// rtSdfGridFor: voxel size R/quality, a constant 0.35R pad.
    public static func grid(_ pos: [Float], quality q: String = "default") -> Grid {
        var lo = [1e30, 1e30, 1e30], hi = [-1e30, -1e30, -1e30]
        var i = 0
        while i + 2 < pos.count {
            for k in 0 ..< 3 { let v = Double(pos[i + k]); if v < lo[k] { lo[k] = v }; if v > hi[k] { hi[k] = v } }
            i += 3
        }
        let ext = [hi[0] - lo[0], hi[1] - lo[1], hi[2] - lo[2]]
        var R = 0.5 * (ext[0] * ext[0] + ext[1] * ext[1] + ext[2] * ext[2]).squareRoot()
        if R == 0 || R.isNaN { R = 1e-3 }
        let vs = R / (quality[q] ?? 64)
        let pad = padFrac * R
        func n(_ k: Int) -> Int { max(2, Int(((ext[k] + 2 * pad) / vs).rounded(.up))) }
        return Grid(ox: lo[0] - pad, oy: lo[1] - pad, oz: lo[2] - pad, vs: vs, nx: n(0), ny: n(1), nz: n(2), R: R)
    }

    /// _rtWeldTriSoup + _rtManifoldCheck + _rtClosureIssues: "" when every edge has exactly two faces.
    public static func closureIssues(_ pos: [Float]) -> String {
        struct Key: Hashable { let x, y, z: Int64 }
        var ids: [Key: Int] = [:]
        var edges: [UInt64: Int] = [:]
        func vid(_ o: Int) -> Int {
            let k = Key(x: Int64((Double(pos[o]) * 1e4 + 0.5).rounded(.down)),
                        y: Int64((Double(pos[o + 1]) * 1e4 + 0.5).rounded(.down)),
                        z: Int64((Double(pos[o + 2]) * 1e4 + 0.5).rounded(.down)))
            if let v = ids[k] { return v }
            let v = ids.count; ids[k] = v; return v
        }
        var t = 0
        while t + 8 < pos.count {
            let f = [vid(t), vid(t + 3), vid(t + 6)]
            t += 9
            if f[0] == f[1] || f[1] == f[2] || f[0] == f[2] { continue }
            for e in 0 ..< 3 {
                let a = f[e], b = f[(e + 1) % 3]
                edges[UInt64(min(a, b)) << 32 | UInt64(max(a, b)), default: 0] += 1
            }
        }
        var boundary = 0, nonman = 0
        for v in edges.values { if v == 1 { boundary += 1 } else if v != 2 { nonman += 1 } }
        var bits: [String] = []
        if boundary > 0 { bits.append("\(boundary) open edge" + (boundary == 1 ? "" : "s")) }
        if nonman > 0 { bits.append("\(nonman) edge" + (nonman == 1 ? "" : "s") + " shared by more than two faces") }
        return bits.joined(separator: " and ")
    }

    /// rtBakeSDF at a quality; nil past maxVoxels (the web refuses rather than wedge). `progress` gets the fraction of
    /// z slices done, from the bake's worker threads.
    public static func bake(_ pos: [Float], quality q: String = "default", progress: (@Sendable (Double) -> Void)? = nil) -> Bake? {
        let g = grid(pos, quality: q)
        guard g.voxels <= maxVoxels, pos.count >= 9 else { return nil }
        let issues = closureIssues(pos)
        return Bake(grid: g, data: bakeCore(pos, g, signed: issues.isEmpty, progress: progress), signed: issues.isEmpty, issues: issues)
    }

    /// _sdfBakeCore: the nearest triangle per voxel center through a median-split tree (exact: the minimum does not
    /// depend on the tree), the sign from one +X ray per row with every crossing sorted, toggled along the row.
    static func bakeCore(_ pos: [Float], _ g: Grid, signed: Bool, progress: (@Sendable (Double) -> Void)? = nil) -> [Float] {
        let nT = pos.count / 9
        var bmin = [Float](repeating: 0, count: nT * 3), bmax = bmin, cen = bmin
        for i in 0 ..< nT {
            let o = i * 9
            for k in 0 ..< 3 {
                let a = pos[o + k], b = pos[o + 3 + k], c = pos[o + 6 + k]
                let lo = min(a, b, c), hi = max(a, b, c)
                bmin[i * 3 + k] = lo; bmax[i * 3 + k] = hi; cen[i * 3 + k] = Float((Double(lo) + Double(hi)) * 0.5)
            }
        }
        struct Node { var lo: SIMD3<Double>, hi: SIMD3<Double>, start: Int, count: Int, l: Int, r: Int }
        var order = Array(0 ..< nT)
        var tree: [Node] = []
        func build(_ start: Int, _ count: Int) -> Int {
            var lo = SIMD3<Double>(repeating: 1e30), hi = SIMD3<Double>(repeating: -1e30)
            for i in start ..< start + count {
                let t = order[i]
                for k in 0 ..< 3 { lo[k] = min(lo[k], Double(bmin[t * 3 + k])); hi[k] = max(hi[k], Double(bmax[t * 3 + k])) }
            }
            let me = tree.count
            tree.append(Node(lo: lo, hi: hi, start: start, count: count, l: -1, r: -1))
            if count <= 4 { return me }
            let ex = hi - lo
            var ax = ex[1] > ex[0] ? 1 : 0
            if ex[2] > ex[ax] { ax = 2 }
            order[start ..< start + count].sort { cen[$0 * 3 + ax] < cen[$1 * 3 + ax] }
            let half = count >> 1
            let l = build(start, half), r = build(start + half, count - half)
            tree[me].l = l; tree[me].r = r
            return me
        }
        if nT > 0 { _ = build(0, nT) }
        let idx = order, nodes = tree

        let P = pos.map(Double.init)
        @Sendable func boxD2(_ n: Node, _ p: SIMD3<Double>) -> Double {
            let d = simd_max(simd_max(n.lo - p, p - n.hi), SIMD3<Double>(repeating: 0))
            return d.x * d.x + d.y * d.y + d.z * d.z
        }
        // Ericson's closest point on a triangle, the web's branch order and arithmetic.
        @Sendable func triD2(_ t: Int, _ px: Double, _ py: Double, _ pz: Double) -> Double {
            let o = t * 9
            let ax = P[o], ay = P[o + 1], az = P[o + 2], bx = P[o + 3], by = P[o + 4], bz = P[o + 5], cx = P[o + 6], cy = P[o + 7], cz = P[o + 8]
            let abx = bx - ax, aby = by - ay, abz = bz - az, acx = cx - ax, acy = cy - ay, acz = cz - az
            let apx = px - ax, apy = py - ay, apz = pz - az
            let d1 = abx * apx + aby * apy + abz * apz, d2 = acx * apx + acy * apy + acz * apz
            var qx: Double, qy: Double, qz: Double
            if d1 <= 0 && d2 <= 0 { qx = ax; qy = ay; qz = az }
            else {
                let bpx = px - bx, bpy = py - by, bpz = pz - bz
                let d3 = abx * bpx + aby * bpy + abz * bpz, d4 = acx * bpx + acy * bpy + acz * bpz
                if d3 >= 0 && d4 <= d3 { qx = bx; qy = by; qz = bz }
                else {
                    let vc = d1 * d4 - d3 * d2
                    if vc <= 0 && d1 >= 0 && d3 <= 0 { let v = d1 / (d1 - d3); qx = ax + abx * v; qy = ay + aby * v; qz = az + abz * v }
                    else {
                        let cpx = px - cx, cpy = py - cy, cpz = pz - cz
                        let d5 = abx * cpx + aby * cpy + abz * cpz, d6 = acx * cpx + acy * cpy + acz * cpz
                        if d6 >= 0 && d5 <= d6 { qx = cx; qy = cy; qz = cz }
                        else {
                            let vb = d5 * d2 - d1 * d6
                            if vb <= 0 && d2 >= 0 && d6 <= 0 { let w = d2 / (d2 - d6); qx = ax + acx * w; qy = ay + acy * w; qz = az + acz * w }
                            else {
                                let va = d3 * d6 - d5 * d4
                                if va <= 0 && (d4 - d3) >= 0 && (d5 - d6) >= 0 {
                                    let w = (d4 - d3) / ((d4 - d3) + (d5 - d6)); qx = bx + (cx - bx) * w; qy = by + (cy - by) * w; qz = bz + (cz - bz) * w
                                } else {
                                    let den = 1 / (va + vb + vc), v = vb * den, w = vc * den
                                    qx = ax + abx * v + acx * w; qy = ay + aby * v + acy * w; qz = az + abz * v + acz * w
                                }
                            }
                        }
                    }
                }
            }
            let dx = px - qx, dy = py - qy, dz = pz - qz
            return dx * dx + dy * dy + dz * dz
        }
        let (nx, ny, nz) = (g.nx, g.ny, g.nz)
        var out = [Float](repeating: 0, count: nx * ny * nz)
        let doneLock = NSLock()
        nonisolated(unsafe) var done = 0
        out.withUnsafeMutableBufferPointer { ob in
            let base = ob.baseAddress!
            nonisolated(unsafe) let outp = base
            DispatchQueue.concurrentPerform(iterations: nz) { k in
                var stack = [Int](repeating: 0, count: 128)
                let pz = g.oz + (Double(k) + 0.5) * g.vs
                for j in 0 ..< ny {
                    let py = g.oy + (Double(j) + 0.5) * g.vs
                    var xs: [Double] = []
                    if signed {
                        for t in 0 ..< nT {
                            let o = t * 9
                            let ay = P[o + 1], az = P[o + 2], by = P[o + 4], bz = P[o + 5], cy = P[o + 7], cz = P[o + 8]
                            if py < min(ay, by, cy) || py > max(ay, by, cy) { continue }
                            if pz < min(az, bz, cz) || pz > max(az, bz, cz) { continue }
                            let e1y = by - ay, e1z = bz - az, e2y = cy - ay, e2z = cz - az
                            let det = e1y * e2z - e1z * e2y
                            if abs(det) < 1e-14 { continue }
                            let inv = 1 / det, ty = py - ay, tz = pz - az
                            let u = (ty * e2z - tz * e2y) * inv; if u < 0 || u > 1 { continue }
                            let v = (tz * e1y - ty * e1z) * inv; if v < 0 || u + v > 1 { continue }
                            let e1x = P[o + 3] - P[o], e2x = P[o + 6] - P[o]
                            xs.append(P[o] + e1x * u + e2x * v)
                        }
                        xs.sort()
                    }
                    var cross = 0
                    for i in 0 ..< nx {
                        let px = g.ox + (Double(i) + 0.5) * g.vs
                        let p = SIMD3(px, py, pz)
                        var best = Double.infinity, sp = 0
                        if !nodes.isEmpty { stack[0] = 0; sp = 1 }
                        while sp > 0 {
                            sp -= 1
                            let n = nodes[stack[sp]]
                            if boxD2(n, p) >= best { continue }
                            if n.l < 0 {
                                for q in n.start ..< n.start + n.count { let d2 = triD2(idx[q], px, py, pz); if d2 < best { best = d2 } }
                            } else {
                                let da = boxD2(nodes[n.l], p), db = boxD2(nodes[n.r], p)
                                if da < db { if db < best { stack[sp] = n.r; sp += 1 }; if da < best { stack[sp] = n.l; sp += 1 } }
                                else { if da < best { stack[sp] = n.l; sp += 1 }; if db < best { stack[sp] = n.r; sp += 1 } }
                            }
                        }
                        var d = best.squareRoot()
                        if signed {
                            while cross < xs.count && xs[cross] < px { cross += 1 }
                            if cross & 1 == 1 { d = -d }
                        }
                        outp[(k * ny + j) * nx + i] = Float(d)
                    }
                }
                if let progress {
                    doneLock.lock(); done += 1; let f = Double(done) / Double(nz); doneLock.unlock()
                    progress(f)
                }
            }
        }
        return out
    }

    /// rtFieldTime: a frozen clock holds tFrozen; a running one is T·speed + offset + resume.
    public static func time(_ fd: MatRecord?, _ id: String?, T: Double, resume: [String: Double] = [:]) -> Double {
        guard let id, let tb = fd?.sub("timebases")?.sub(id) else { return T }
        if MatRecord.truthy(tb["frozen"]) { return tb.or("tFrozen", 0) }
        return T * tb.num("speed", 1) + tb.or("offset", 0) + (resume[id] ?? 0)
    }

    /// rtFieldMaxDisplacement: only curl layers displace.
    public static func maxDisplacement(_ fd: MatRecord?) -> Double {
        guard let ls = fd?["layers"]?.array else { return 0 }
        return ls.reduce(0) { s, l in
            let L = MatRecord(fields: l.object ?? [:])
            return L.string("type") == "curl" ? s + abs(L.or("amplitude", 0)) : s
        }
    }

    /// rtVolInfoData(grid, med, part): nil grid is the inert record (part −1).
    public static func volInfo(grid g: Grid?, field fd: MatRecord?, part: Int?, T: Double = 0, resume: [String: Double] = [:]) -> [Float] {
        var f = [Float](repeating: 0, count: 64)
        f[0] = Float(g?.ox ?? 0); f[1] = Float(g?.oy ?? 0); f[2] = Float(g?.oz ?? 0); f[3] = Float(g?.vs ?? 1)
        f[4] = Float(g?.nx ?? 1); f[5] = Float(g?.ny ?? 1); f[6] = Float(g?.nz ?? 1)
        f[7] = (part != nil && g != nil) ? Float(part!) : -1
        f[8] = fd.map { Float($0.num("skinInner", -0.12)) } ?? -0.12
        f[9] = fd.map { Float($0.num("skinOuter", 0)) } ?? 0
        f[10] = fd.map { Float($0.num("dissolve", 0)) } ?? 0
        let R = g?.R ?? 1
        f[11] = Float(R)
        let layers = fd?["layers"]?.array ?? []
        let n = min(layers.count, 4)
        f[12] = Float(n)
        // The stack is authored in bounding-sphere units (frequency per R; speed, curl amplitude, displacement in R)
        // and the kernel works in world units, so they are scaled here, as rtVolInfoData does. Fbm and ridged
        // amplitudes offset F (already distance / R) and a detail amplitude is a share: neither is a length.
        f[13] = Float(maxDisplacement(fd) * R)
        for i in 0 ..< n {
            let L = MatRecord(fields: layers[i].object ?? [:]), o = 16 + i * 12
            let amp = L.num("amplitude", 0)
            f[o] = Float(L.num("frequency", 1) / R)
            f[o + 1] = Float(L.string("type") == "curl" ? amp * R : amp)
            f[o + 2] = Float(L.num("octaves", 3))
            f[o + 3] = layerTypes[L.string("type") ?? ""] ?? 0
            let dr = L.vec("drift") ?? [.number(0), .number(0), .number(0)]
            f[o + 4] = Float(MatRecord.at(dr, 0)); f[o + 5] = Float(MatRecord.at(dr, 1)); f[o + 6] = Float(MatRecord.at(dr, 2))
            f[o + 7] = Float(L.num("speed", 1) * R)
            f[o + 8] = Float(L.or("seed", 0))
            f[o + 9] = Float(time(fd, L.string("timebase"), T: T, resume: resume))
        }
        return f
    }

    /// The medium's field record when the material is a field medium.
    public static func fieldRecord(_ m: MatRecord?) -> MatRecord? {
        guard let md = m?.sub("medium"), md.string("densitySource") == "field" else { return nil }
        return md.sub("field") ?? MatRecord(fields: [:])
    }

    /// rtFieldLayer / rtFieldRecord: the canonical field record with every default filled.
    public static func canonical(_ o: [String: JSONValue]) -> [String: JSONValue] {
        let r = MatRecord(fields: o)
        var tbs: [String: JSONValue] = [:]
        for id in timebases {
            let t = r.sub("timebases")?.sub(id) ?? MatRecord(fields: [:])
            tbs[id] = .object(["frozen": .bool(MatRecord.truthy(t["frozen"])), "tFrozen": .number(t.or("tFrozen", 0)),
                               "speed": .number(t.num("speed", 1)), "offset": .number(t.or("offset", 0))])
        }
        let layers: [JSONValue] = (r["layers"]?.array ?? []).prefix(4).map { lv in
            let l = MatRecord(fields: lv.object ?? [:])
            let dr = l.vec("drift").map { Array($0.prefix(3)) } ?? [.number(0), .number(0), .number(0)]
            return .object(["type": .string(l.string("type").flatMap { $0.isEmpty ? nil : $0 } ?? "fbm"),
                            "frequency": .number(l.num("frequency", 2)), "amplitude": .number(l.num("amplitude", 0.1)),
                            "octaves": .number(l.num("octaves", 3)),
                            "timebase": .string(l.string("timebase").flatMap { $0.isEmpty ? nil : $0 } ?? "TURBULENCE"),
                            "speed": .number(l.num("speed", 1)), "drift": .array(dr), "seed": .number(l.or("seed", 0))])
        }
        return ["seed": .number(r.or("seed", 0)), "skinInner": .number(r.num("skinInner", -0.12)),
                "skinOuter": .number(r.num("skinOuter", 0)), "dissolve": .number(r.num("dissolve", 0)),
                "timebases": .object(tbs), "layers": .array(layers)]
    }

    /// _pbrMedSource('field')'s starting stack when the medium has no layers yet.
    public static let seededLayers: [JSONValue] = ([
        ["fbm", 2.6, 0.22, 4, "TURBULENCE", 0.5, 11], ["detail", 9.0, 0.95, 5, "TURBULENCE", 1.4, 31],
        ["detail", 22.0, 0.70, 3, "EROSION", 2.6, 47],
    ] as [[Any]]).map { a in
        .object(["type": .string(a[0] as! String), "frequency": .number(a[1] as! Double), "amplitude": .number(a[2] as! Double),
                 "octaves": .number(Double(a[3] as! Int)), "timebase": .string(a[4] as! String), "speed": .number(a[5] as! Double),
                 "drift": .array([.number(0), .number(1), .number(0)]), "seed": .number(Double(a[6] as! Int))])
    }
}
