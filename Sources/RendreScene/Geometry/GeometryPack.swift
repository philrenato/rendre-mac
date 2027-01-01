// The geometry inputs of the trace kernel, built from a loaded document the way the web builds them:
// rtApplyFile (~27546) → rtBuildScene → _rtGatherGeom (~14785) → buildBVH → _rtReorderToGPU (~14815)
// + _rtPackUV (~14831) → _rtUploadGeom (paint zeroed) → rtUploadPartMats (~15416).
//
// Bindings: nodes b3 (32 B/node), tris b4 (48 B/tri), norms b5 (48 B/tri),
// partMats b10 (u32/part, buffer ≥ 64 B, tail zero), paintBuf b14 (48 B/tri, buffer ≥ 64 B).
//
// Part list on load: generated (sculpt/grow) parts first, then every `src == "import"` part in file
// order, then the Floor, appended by rtBuildScene with no triangles. Hidden parts keep their triangles;
// visibility is bit 31 of their partMats word. rtApplyFile applies no placement of its own: a saved
// part's vertices are already where the import put them (rtPlaceImport's normalization ran then), and
// no per-part transform is saved (Explodre's xf is re-solved after load, see `unsupported`).
import Foundation
import RendreDoc
import RendreShared

public enum GeometryPackError: Error, CustomStringConvertible {
    case unsupported(String)
    public var description: String {
        switch self { case .unsupported(let s): return "geometry pack: \(s)" }
    }
}

public struct GeometryPack: Sendable {
    public var nodes: Data
    public var tris: Data
    public var norms: Data
    public var partMats: Data
    public var paint: Data
    public var triangleCount: Int
    public var nodeCount: Int
    /// rt.groundY: lowest vertex Y over all parts − 1e-4 (0 − 1e-4 with no vertices), before any
    /// saved look.groundY overrides it.
    public var groundY: Double
    /// Index of the Floor part (the analytic plane), as written to u.groundPart.
    public var groundPart: Int
    /// The material rows partMats refers to, in rtMats order (library, then session rows).
    public var materialRows: MaterialRows

    /// One part as assembled for the tracer.
    public struct Part: Sendable {
        public var name: String?
        public var positions: [Float]
        public var normals: [Float]
        public var uv: [Float]?
        public var materialRow: Int
        public var overrideRow: Int?
        public var visible: Bool
        public var ground: Bool
        /// The document stores no normals; `normals` holds flatNormals(positions) unless assembled
        /// with `computeFlat: false`, which leaves it empty.
        public var flat: Bool = false
        /// A Filigrana part (after the Floor): no part of the floor height. Stones carry (centre, radius) per placeholder.
        public var fili: Bool = false
        public var spheres: [Float]? = nil
        /// A part whose mesh changes shape (an Alembic clip): every corner keeps its own vertex, so a later frame
        /// cannot be bound by two corners that met in this one.
        public var loose = false
    }

    public static func build(document doc: RendreDocument, library: MaterialLibrary? = nil) throws -> GeometryPack {
        let lib = try library ?? SharedData.materials()
        var rows = MaterialRows(library: lib)
        let parts = try assemble(document: doc, rows: &rows)
        return pack(parts: parts, rows: rows)
    }

    /// rtApplyFile's part list and material resolution.
    static func assemble(document doc: RendreDocument, rows: inout MaterialRows, computeFlat: Bool = true) throws -> [Part] {
        if doc.parts.contains(where: { $0.src == "sculpt" || $0.src == "grow" }) {
            throw GeometryPackError.unsupported("sculpt/grow parts are regenerated from the modeler scene, which is not ported")
        }
        // an explodre record packs the rest geometry: the solve re-derives the parts' transforms after load (Explodre)
        // importParts: each mat resolved as the part is read
        let imports = doc.parts.filter { $0.src == "import" }
        var out: [Part] = []
        for p in imports {
            let row = rows.resolve(p.material)
            let pos = p.mesh?.positions.values ?? []
            let nT = pos.count / 9
            var nrm: [Float]
            var flat = false
            if let n = p.mesh?.normals?.values { nrm = n }
            else if pos.count >= 9 { flat = true; nrm = computeFlat ? flatNormals(pos) : [] }
            else { nrm = [] }
            if !(flat && !computeFlat) && nrm.count != pos.count {   // Float32Array.set copies what it is given into a zeroed array
                var f = [Float](repeating: 0, count: pos.count)
                for i in 0..<min(nrm.count, pos.count) { f[i] = nrm[i] }
                nrm = f
            }
            let uv = p.mesh?.uv?.values
            out.append(Part(name: p.name, positions: pos, normals: nrm,
                            uv: (uv != nil && uv!.count == nT * 6) ? uv : nil,
                            materialRow: row, overrideRow: nil, visible: p.visible, ground: false, flat: flat,
                            loose: p.raw[ClipRecord.key] != nil))
        }
        // finish(): prune session rows, ensure the ground row, then re-resolve each part from its saved record
        rows.pruneSession()
        rows.ensureGround()
        for (k, p) in imports.enumerated() { out[k].materialRow = rows.resolve(p.material) }
        // rtBuildScene appends the Floor; the saved ground part then restyles it
        var floor = Part(name: "Floor", positions: [], normals: [], uv: nil,
                         materialRow: rows.groundRow ?? 0, overrideRow: nil, visible: true, ground: true)
        if let wg = doc.parts.first(where: { $0.isGround }) {
            floor.materialRow = rows.resolve(wg.material, ground: true)
            floor.visible = wg.visible
        }
        out.append(floor)
        // rtUploadMats: one hidden row per overridden part, after every rtMats row, in part order
        var k = 0
        for (i, p) in imports.enumerated() where p.matOverride != nil {
            out[i].overrideRow = rows.count + k; k += 1
        }
        // rtFiliRebuild: the cage's parts after every other part, each on its own override row
        for fp in Filigrana(document: doc)?.renderParts() ?? [] {
            let flat = !computeFlat ? [] : fp.spheres == nil ? flatNormals(fp.positions) : [Float](repeating: 0, count: fp.positions.count)
            out.append(Part(name: fp.name, positions: fp.positions, normals: flat, uv: nil, materialRow: rows.defaultRow,
                            overrideRow: rows.count + k, visible: true, ground: false, flat: true, fili: true, spheres: fp.spheres))
            k += 1
        }
        // particles in a medium: derived spheres after the cage's parts, each on its own override row (MaterialTable, same order)
        for d in Particles.derive(document: doc) {
            let fp = d.part
            out.append(Part(name: fp.name, positions: fp.positions, normals: [Float](repeating: 0, count: fp.positions.count), uv: nil, materialRow: rows.defaultRow,
                            overrideRow: rows.count + k, visible: d.visible, ground: false, flat: true, fili: true, spheres: fp.spheres))
            k += 1
        }
        return out
    }

    static func pack(parts: [Part], rows: MaterialRows) -> GeometryPack {
        // _rtGatherGeom
        var nT = 0
        for p in parts { nT += p.positions.count / 9 }
        let groundIndex = parts.firstIndex(where: { $0.ground }) ?? -1
        var pos: [Float], nrm: [Float], mp: [UInt32]
        var uv: [Float]? = nil, hasUV: [UInt8]? = nil
        if nT == 0 {
            // one degenerate, never-hit triangle carrying the floor's part index
            nT = 1
            pos = [Float](repeating: 0, count: 9); nrm = pos
            mp = [UInt32(groundIndex >= 0 ? groundIndex : 0)]
        } else {
            pos = []; pos.reserveCapacity(nT * 9)
            nrm = []; nrm.reserveCapacity(nT * 9)
            mp = []; mp.reserveCapacity(nT)
            var t = 0
            for (pi, p) in parts.enumerated() {
                let n = p.positions.count / 9
                pos.append(contentsOf: p.positions.prefix(n * 9))
                nrm.append(contentsOf: p.normals.prefix(n * 9))
                mp.append(contentsOf: repeatElement(UInt32(pi), count: n))
                if let puv = p.uv {
                    if uv == nil { uv = [Float](repeating: 0, count: nT * 6); hasUV = [UInt8](repeating: 0, count: nT) }
                    for i in 0..<(n * 6) { uv![t * 6 + i] = puv[i] }
                    for i in t..<(t + n) { hasUV![i] = 1 }
                }
                t += n
            }
        }
        // rtBuildScene's groundY: min over every stored Y (positions are 3 floats per vertex)
        var minY = 1e30
        for p in parts where !p.fili { var i = 1; while i < p.positions.count { let y = Double(p.positions[i]); if y < minY { minY = y }; i += 3 } }
        if minY == 1e30 { minY = 0 }

        let bvh = BVH.build(positions: pos, triangleCount: nT)
        let order = bvh.order

        // _rtReorderToGPU: tris = v0|part, v1|0, v2|0; norms = n0|0, n1|0, n2|0
        var tu = [UInt32](repeating: 0, count: nT * 12)
        var nu = [UInt32](repeating: 0, count: nT * 12)
        for i in 0..<nT {
            let s = Int(order[i]), so = s * 9, d = i * 12
            for v in 0..<3 {
                for k in 0..<3 {
                    tu[d + v*4 + k] = pos[so + v*3 + k].bitPattern
                    nu[d + v*4 + k] = nrm[so + v*3 + k].bitPattern
                }
            }
            tu[d + 3] = mp[s]
        }
        // _rtPackUV: uv0 → norms[0].w, uv1 → tris[1].w, uv2 → tris[2].w, norms[1].w = 1.0
        if let uv, let hasUV {
            for i in 0..<nT {
                let s = Int(order[i]); if hasUV[s] == 0 { continue }
                let d = i * 12, o = s * 6
                nu[d + 3]  = half(uv[o])     | (half(uv[o + 1]) << 16)
                tu[d + 7]  = half(uv[o + 2]) | (half(uv[o + 3]) << 16)
                tu[d + 11] = half(uv[o + 4]) | (half(uv[o + 5]) << 16)
                nu[d + 7] = Float(1).bitPattern
            }
        }

        let pm = partMatsWords(parts)

        let paintBytes = max(nT * 48, 64)
        return GeometryPack(
            nodes: words(bvh.nodeWords), tris: words(tu), norms: words(nu),
            partMats: words(pm), paint: Data(count: paintBytes),
            triangleCount: nT, nodeCount: bvh.nodeCount,
            groundY: minY - 1e-4, groundPart: groundIndex, materialRows: rows)
    }

    /// rtUploadPartMats: one word per part (material row, bit 31 hidden), at least 16 words.
    static func partMatsWords(_ parts: [Part]) -> [UInt32] {
        var pm = [UInt32](repeating: 0, count: max(parts.count, 16))
        for (i, p) in parts.enumerated() {
            pm[i] = UInt32(truncatingIfNeeded: p.overrideRow ?? p.materialRow) | (p.visible ? 0 : 0x8000_0000)
        }
        return pm
    }

    static func words(_ a: [UInt32]) -> Data {
        #if _endian(big)
        return a.map { $0.littleEndian }.withUnsafeBytes { Data($0) }
        #else
        return a.withUnsafeBytes { Data($0) }
        #endif
    }

    /// The web's _rtHalf: float → binary16 bits. The rounded mantissa is OR'd in, so a rounding carry
    /// out of the mantissa sets bit 10 without incrementing the exponent; subnormals flush to ±0,
    /// overflow (and NaN) give ±inf.
    public static func half(_ v: Float) -> UInt32 {
        let x = v.bitPattern
        let sgn = (x >> 16) & 0x8000
        let e = Int((x >> 23) & 0xff) - 127 + 15, m = x & 0x7f_ffff
        if e <= 0 { return sgn }
        if e >= 31 { return sgn | 0x7c00 }
        return sgn | (UInt32(e) << 10) | ((m + 0x1000) >> 13)
    }

    /// The web's flatNormals (~21761): the cross product and length in double, Math.hypot as V8
    /// computes it, each component divided in double and rounded once on store.
    static func flatNormals(_ pos: [Float]) -> [Float] {
        var n = [Float](repeating: 0, count: pos.count)
        var i = 0
        while i + 9 <= pos.count {
            let (nx, ny, nz) = flatNormal(pos, i)
            for v in 0..<3 { n[i+v*3] = nx; n[i+v*3+1] = ny; n[i+v*3+2] = nz }
            i += 9
        }
        return n
    }

    /// flatNormals' face normal of the triangle whose first float is pos[i].
    @inline(__always)
    static func flatNormal(_ pos: [Float], _ i: Int) -> (Float, Float, Float) {
        let ux = Double(pos[i+3]) - Double(pos[i]), uy = Double(pos[i+4]) - Double(pos[i+1]), uz = Double(pos[i+5]) - Double(pos[i+2])
        let vx = Double(pos[i+6]) - Double(pos[i]), vy = Double(pos[i+7]) - Double(pos[i+1]), vz = Double(pos[i+8]) - Double(pos[i+2])
        var nx = uy*vz - uz*vy, ny = uz*vx - ux*vz, nz = ux*vy - uy*vx
        var l = v8Hypot3(nx, ny, nz); if l == 0 || l.isNaN { l = 1 }
        nx /= l; ny /= l; nz /= l
        return (Float(nx), Float(ny), Float(nz))
    }

    /// v8Hypot of three values, the same operations in the same order without the argument array.
    @inline(__always)
    static func v8Hypot3(_ a0: Double, _ b0: Double, _ c0: Double) -> Double {
        let a = Swift.abs(a0), b = Swift.abs(b0), c = Swift.abs(c0)
        if a.isNaN || b.isNaN || c.isNaN {
            return (a == .infinity || b == .infinity || c == .infinity) ? .infinity : .nan
        }
        var mx = 0.0
        if a > mx { mx = a }; if b > mx { mx = b }; if c > mx { mx = c }
        if mx == .infinity { return .infinity }
        if mx == 0 { return 0 }
        var sum = 0.0, comp = 0.0
        @inline(__always) func add(_ v: Double) {
            let n = v / mx
            let summand = n * n - comp
            let pre = sum + summand
            comp = (pre - sum) - summand
            sum = pre
        }
        add(a); add(b); add(c)
        return sum.squareRoot() * mx
    }

    /// V8's Math.hypot (math.tq): scale by the largest magnitude, Kahan-compensated sum of squares.
    static func v8Hypot(_ a: Double...) -> Double {
        var mx = 0.0
        var oneNaN = false
        let abs = a.map { Swift.abs($0) }
        for v in abs {
            if v.isNaN { oneNaN = true } else if v > mx { mx = v }
        }
        if mx == .infinity { return .infinity }
        if oneNaN { return .nan }
        if mx == 0 { return 0 }
        var sum = 0.0, comp = 0.0
        for v in abs {
            let n = v / mx
            let summand = n * n - comp
            let pre = sum + summand
            comp = (pre - sum) - summand
            sum = pre
        }
        return sum.squareRoot() * mx
    }
}

/// rtMats as it stands while a file loads: the library in rtInitMats order, then the session rows
/// pushed since. The web boots through rtSceneFromSculpt/rtEmptyScene, both of which have already
/// pushed a fresh 'Studio Floor' (cat 'scene-ground') before any file opens, so the model starts there.
public struct MaterialRows: Sendable {
    public struct Row: Sendable { public var name: String; public var cat: String?; public var record: JSONObject? }
    public private(set) var rows: [Row]
    public private(set) var groundRow: Int?
    public let defaultRow: Int
    public var count: Int { rows.count }
    private let renamed: [String: String]
    private let libraryCount: Int

    public init(library: MaterialLibrary) {
        rows = library.materials.map { Row(name: $0.name, cat: $0.cat, record: nil) }
        renamed = library.renamed; libraryCount = library.materials.count
        // rt.defaultMatIdx: 'Chrome Mirrored', else the first plain gray/white/default, else 0
        if let i = rows.firstIndex(where: { $0.name == "Chrome Mirrored" }) { defaultRow = i }
        else {
            defaultRow = max(0, rows.firstIndex(where: {
                $0.name.range(of: "plain gray|plain white|default", options: [.regularExpression, .caseInsensitive]) != nil
            }) ?? -1)
        }
        ensureGround()
    }

    /// rtResolveMat: first row with the same name, else (a library record) the library row its old name was renamed
    /// to (rtSavedMatIndex), else the record is pushed as a session row.
    /// A matched 'scene'/'scene-ground' row takes the saved record's fields (document state).
    ///
    /// The floor's row is the floor's alone: a part other than the floor never resolves to a 'scene-ground' row, and a
    /// part that saved the floor's record (a copy of the floor's material) wears it as its own 'scene' row.
    public mutating func resolve(_ saved: JSONObject?, ground: Bool = false) -> Int {
        guard var mat = saved else { return defaultRow }
        if !ground, mat["cat"]?.string == "scene-ground" { mat["cat"] = .string("scene") }
        let name = mat["name"]?.string, cat = mat["cat"]?.string
        if let i = rows.firstIndex(where: { $0.name == name && (ground || !Self.isFloorRow($0.cat)) }) ?? renamedRow(name, cat: cat) {
            if cat == "scene" || cat == "scene-ground" { rows[i].record = mat; rows[i].cat = cat }
            return i
        }
        rows.append(Row(name: name ?? "", cat: cat, record: mat))
        return rows.count - 1
    }

    /// A row only the floor may wear.
    public static func isFloorRow(_ cat: String?) -> Bool { cat == "scene-ground" }

    private func renamedRow(_ name: String?, cat: String?) -> Int? {
        guard cat != "scene", cat != "scene-ground", let n = name, let to = renamed[n] else { return nil }
        return rows.prefix(libraryCount).firstIndex { $0.name == to }
    }

    /// rtPruneSessionMats: drop 'scene' rows, re-find the ground row.
    public mutating func pruneSession() {
        rows.removeAll { $0.cat == "scene" }
        groundRow = rows.firstIndex(where: { $0.cat == "scene-ground" })
    }

    /// rtEnsureGroundMat: push a fresh floor row unless the ground row still is one.
    public mutating func ensureGround() {
        if let g = groundRow, g < rows.count, rows[g].cat == "scene-ground" { return }
        rows.append(Row(name: "Studio Floor", cat: "scene-ground", record: nil))
        groundRow = rows.count - 1
    }
}
