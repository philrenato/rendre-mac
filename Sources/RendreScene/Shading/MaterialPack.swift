// Material table (binding 6): row order, index assignment and the 13-vec4 record, as rtInitMats,
// rtResolveMat, rtEnsureGroundMat and rtPackMatInto / rtPackMediumInto build them.
import Foundation
import RendreDoc
import RendreShared

/// One material record read the way the web's packer reads a JS object: `num` follows `a != null ? a : d`,
/// `or` follows `a || d` (0, NaN, null and absent all fall through).
public struct MatRecord: Sendable, Equatable {
    public var fields: [String: JSONValue]
    public init(fields: [String: JSONValue]) { self.fields = fields }

    public subscript(_ k: String) -> JSONValue? {
        guard let v = fields[k] else { return nil }
        if case .null = v { return nil }
        return v
    }
    /// Number(v) for the scalar kinds a material carries; nil for null/absent.
    public static func number(_ v: JSONValue?) -> Double? {
        switch v {
        case .number(let n)?: return n
        case .bool(let b)?: return b ? 1 : 0
        case .string(let s)?: return Double(s.trimmingCharacters(in: .whitespaces)) ?? .nan
        default: return nil
        }
    }
    public static func truthy(_ v: JSONValue?) -> Bool {
        switch v {
        case nil, .null?: return false
        case .bool(let b)?: return b
        case .number(let n)?: return n != 0 && !n.isNaN
        case .string(let s)?: return !s.isEmpty
        default: return true
        }
    }
    public func num(_ k: String, _ d: Double) -> Double { MatRecord.number(self[k]) ?? d }
    public func or(_ k: String, _ d: Double) -> Double {
        let v = self[k]
        return MatRecord.truthy(v) ? (MatRecord.number(v) ?? .nan) : d
    }
    /// The nested record when truthy (marble, woven, medium, ...).
    public func sub(_ k: String) -> MatRecord? {
        guard MatRecord.truthy(self[k]), let o = self[k]?.object else { return nil }
        return MatRecord(fields: o)
    }
    /// arr[i] for a color triple; an absent element reads as undefined, which a Float32Array stores as NaN.
    public func vec(_ k: String) -> [JSONValue]? {
        guard let a = self[k]?.array else { return nil }
        return a
    }
    public static func at(_ a: [JSONValue], _ i: Int) -> Double { i < a.count ? (number(a[i]) ?? .nan) : .nan }
    public func string(_ k: String) -> String? { self[k]?.string }
}

public enum MaterialPack {
    public static let stride = 52   // floats per record

    static let marbleStruct: [String: Double] = ["veined": 0, "clouded": 1, "breccia": 2, "speckled": 3, "uniform": 4]
    static let weaveStruct: [String: Double] = ["plain": 0, "twill": 1, "satin": 2, "basket": 3, "rib": 4]
    static let gridShape: [String: Double] = ["square": 0, "circular": 1, "diamond": 2]
    static let mediumDensitySource: [String: Double] = ["homogeneous": 0, "field": 1]
    static let mediumPhase: [String: Double] = ["isotropic": 0, "hg": 1]

    /// rtAbbeToDispersion.
    public static func abbeToDispersion(_ abbe: Double, _ ior: Double?) -> Double {
        if !(abbe > 0) { return 0 }
        let nd = ior ?? 1.5
        return max(0, min(1.4, 5.51 * (nd - 1) / abbe))
    }

    static func lookup(_ t: [String: Double], _ k: String?) -> Double { k.flatMap { t[$0] } ?? 0 }

    /// rtPackMediumInto.
    static func packMedium(_ f: inout [Float], _ o: Int, _ md: MatRecord) {
        let al = md.vec("albedo") ?? [.number(0), .number(0), .number(0)]
        f[o+15] = Float(lookup(mediumDensitySource, md.string("densitySource")))
        f[o+16] = Float(MatRecord.at(al, 0)); f[o+17] = Float(MatRecord.at(al, 1)); f[o+18] = Float(MatRecord.at(al, 2))
        f[o+19] = Float(md.num("densityScale", 1.0))
        let emo = md.sub("emission")
        let em = emo?.vec("color") ?? [.number(0), .number(0), .number(0)]
        f[o+20] = Float(MatRecord.at(em, 0)); f[o+21] = Float(MatRecord.at(em, 1)); f[o+22] = Float(MatRecord.at(em, 2))
        f[o+23] = Float(emo?.num("strength", 0) ?? 0)
        let ph = md.sub("phase")
        f[o+24] = Float(lookup(mediumPhase, ph?.string("kind") ?? "isotropic"))
        f[o+25] = Float(ph?.num("g", 0) ?? 0)
        f[o+26] = Float(md.or("priority", 0))
        f[o+27] = Float(md.num("maxScatterEvents", 8))
        f[o+28] = MatRecord.truthy(md["field"]) ? 0 : -1
        f[o+30] = Float(md.or("seed", 0))
    }

    /// rtPackMatInto. `texLayer` resolves m.tex.id to its texture-library index (rt.texLib); `texAspect` to its
    /// picture's width / height.
    public static func pack(_ f: inout [Float], _ o: Int, _ m: MatRecord, mmPerUnit: Double, texLayer: (String) -> Int?,
                            texAspect: (String) -> Double? = { _ in nil }) {
        let base = m.vec("base") ?? []
        f[o] = Float(MatRecord.at(base, 0)); f[o+1] = Float(MatRecord.at(base, 1)); f[o+2] = Float(MatRecord.at(base, 2))
        f[o+3] = Float(m.or("metallic", 0))
        f[o+4] = Float(m.num("rough", 0.4)); f[o+5] = Float(m.or("ior", 1.5)); f[o+6] = Float(m.or("trans", 0)); f[o+7] = Float(m.num("alpha", 1))
        let es = m.or("emisStr", 0)
        if let e = m.vec("emis"), MatRecord.truthy(m["emis"]) {
            f[o+8] = Float(MatRecord.at(e, 0) * es); f[o+9] = Float(MatRecord.at(e, 1) * es); f[o+10] = Float(MatRecord.at(e, 2) * es)
        } else {
            f[o+8] = Float(0 * es); f[o+9] = Float(0 * es); f[o+10] = Float(0 * es)
        }
        f[o+11] = Float(m.or("sheen", 0))
        f[o+12] = Float(m.or("coat", 0)); f[o+13] = Float(m.num("coatRough", 0.05))
        f[o+31] = Float(m.num("absorb", 1.0))
        f[o+32] = Float(m.or("aniso", 0)); f[o+33] = Float(m.or("sss", 0))
        let abbe = MatRecord.number(m["abbe"]) ?? .nan
        f[o+34] = Float(abbe > 0 ? abbeToDispersion(abbe, MatRecord.number(m["ior"])) : m.or("dispersion", 0))
        f[o+35] = Float(m.or("bump", 0))
        f[o+36] = Float(m.num("bumpScale", 1.0))
        if MatRecord.truthy(m["grainAxis"]), let ga = m.vec("grainAxis") {
            f[o+37] = Float(MatRecord.at(ga, 0)); f[o+38] = Float(MatRecord.at(ga, 1)); f[o+39] = Float(MatRecord.at(ga, 2))
        } else { f[o+37] = 0; f[o+38] = 0; f[o+39] = 0 }
        f[o+40] = MatRecord.truthy(m["phantom"]) ? 1 : 0
        f[o+41] = Float(m.num("frontOp", 0.08)); f[o+42] = Float(m.num("edgeOp", 0.70)); f[o+43] = Float(m.num("falloff", 3.0))
        f[o+44] = Float(m.num("filmIor", 1.4)); f[o+45] = Float(m.or("thicknessNm", 0))
        do {
            let t = m.sub("tex")
            let L = t.flatMap { $0.string("id") }.flatMap(texLayer) ?? -1
            f[o+49] = L >= 0 ? Float(L + 1) : 0
            f[o+50] = t != nil ? Float(t!.or("scale", 1)) : 1
            let mode: Float = (t?.string("mode") == "box") ? 1 : ((t.map { MatRecord.truthy($0["flip"]) } ?? false) ? 2 : 0)
            // native only: the rough and normal maps' layers above the mode (the kernels' MAPS decode); none packs the web's value
            func layer(_ k: String) -> Float {
                guard let l = t.flatMap({ $0.string(k) }).flatMap(texLayer), l >= 0, l < 255 else { return 0 }
                return Float(l + 1)
            }
            let R = layer("rough"), N = layer("normal")
            let metal: Float = R > 0 && (t.map { MatRecord.truthy($0["metal"]) } ?? false) ? 1 : 0
            f[o+51] = mode + 4 * metal + 8 * R + 2048 * N
            // native only: Box with a non-square picture carries the repeat (to 0.01) and log2 aspect (1/128 steps)
            // together in x6.z, flagged by 2^19 in x6.w; every other material packs the web's repeat
            if mode == 1, L >= 0, let a = t.flatMap({ $0.string("id") }).flatMap(texAspect), a > 0, abs(a - 1) > 1e-3 {
                let s = max(0, min(8191, (Double(f[o+50]) * 100).rounded()))
                let k = max(0, min(2047, (log2(a) * 128).rounded() + 1024))
                f[o+50] = Float(s * 2048 + k)
                f[o+51] += 524288
            }
        }
        f[o+48] = Float(m.or("relief", 0))
        f[o+46] = Float(m.or("isolate", 0))

        let md = m.sub("medium")
        let mb = md == nil ? m.sub("marble") : nil
        let wv = (md == nil && mb == nil) ? m.sub("woven") : nil
        let gn = (md == nil && mb == nil && wv == nil) ? m.sub("grain") : nil
        let gd = (md == nil && mb == nil && wv == nil && gn == nil) ? m.sub("grid") : nil
        let mt = (md == nil && mb == nil && wv == nil && gn == nil && gd == nil) ? m.sub("mottle") : nil
        let pr = (md == nil && mb == nil && wv == nil && gn == nil && gd == nil && mt == nil) ? m.sub("print") : nil
        f[o+14] = md != nil ? 6 : mb != nil ? 1 : wv != nil ? 2 : gn != nil ? 3 : gd != nil ? 4 : mt != nil ? 5 : pr != nil ? 7 : 0
        if let mb { f[o+15] = Float(lookup(marbleStruct, mb.string("structure"))) }
        else if let wv { f[o+15] = Float(lookup(weaveStruct, wv.string("structure"))) }
        else if let gd { f[o+15] = Float(lookup(gridShape, gd.string("shape"))) }
        else if let pr { f[o+15] = pr.string("process") == "sla" ? 1 : 0 }
        else if md == nil, gn == nil, mt == nil, MatRecord.truthy(m["fiber"]) {
            // FIBER: the highlight follows the thread direction in the mesh's UVs; filament spacing (stage units), value
            // spread and seed ride the vein slots a plain material never reads
            f[o+15] = 1
            let pitch = m.num("fiberPitch", 0)
            f[o+19] = pitch > 0 ? Float(pitch) : 0.0006
            f[o+23] = Float(m.num("fiberContrast", 0.12)); f[o+30] = Float(m.or("seed", 0))
        }
        else { f[o+15] = 0 }

        func put3(_ at: Int, _ a: [JSONValue]) {
            f[o+at] = Float(MatRecord.at(a, 0)); f[o+at+1] = Float(MatRecord.at(a, 1)); f[o+at+2] = Float(MatRecord.at(a, 2))
        }
        func color(_ r: MatRecord, _ k: String, _ d: [Double]) -> [JSONValue] {
            MatRecord.truthy(r[k]) ? (r.vec(k) ?? []) : d.map { .number($0) }
        }
        if let md { packMedium(&f, o, md) }
        else if let mb {
            let vc = color(mb, "vein", [0.5, 0.5, 0.5])
            let cc: [JSONValue] = MatRecord.truthy(mb["clast"]) ? (mb.vec("clast") ?? [])
                : MatRecord.truthy(mb["vein"]) ? (mb.vec("vein") ?? []) : base
            put3(16, vc); f[o+19] = Float(mb.num("veinScale", 2.5))
            put3(20, cc); f[o+23] = Float(mb.num("veinContrast", 0.4))
            f[o+24] = Float(mb.num("warp", 0.8)); f[o+25] = Float(mb.num("redox", 0.5)); f[o+26] = Float(mb.num("speckle", 0)); f[o+27] = Float(mb.num("clastScale", 3))
            f[o+28] = Float(mb.num("clastRand", 0.9)); f[o+29] = Float(mb.num("hue", 0)); f[o+30] = Float(mb.num("seed", 0))
        } else if let wv {
            put3(16, color(wv, "thread2", [0.5, 0.5, 0.5])); f[o+19] = Float(wv.num("pitch", 18.0))
            f[o+23] = Float(wv.num("contrast", 0.5))
            f[o+24] = Float(wv.num("irregular", 0.3))
            f[o+29] = Float(wv.num("hue", 0)); f[o+30] = Float(wv.num("seed", 0))
        } else if let gn {
            put3(16, color(gn, "ringCol", [0.3, 0.2, 0.1])); f[o+19] = Float(gn.num("scale", 2.5))
            f[o+23] = Float(gn.num("contrast", 0.5))
            f[o+24] = Float(gn.num("fiber", 0.8))
            f[o+29] = Float(gn.num("hue", 0)); f[o+30] = Float(gn.num("seed", 0))
        } else if let gd {
            put3(16, color(gd, "barCol", [0.1, 0.1, 0.1])); f[o+19] = Float(gd.num("pitch", 18.0))
            f[o+23] = Float(gd.num("thickness", 0.5))
            f[o+29] = Float(gd.num("hue", 0)); f[o+30] = Float(gd.num("seed", 0))
        } else if let mt {
            put3(16, color(mt, "tone2", [0.3, 0.3, 0.2])); f[o+19] = Float(mt.num("scale", 2.5))
            put3(20, color(mt, "tone3", [0.15, 0.15, 0.1]))
            f[o+24] = Float(mt.num("irregular", 0.8))
            f[o+30] = Float(mt.num("seed", 0))
            f[o+47] = Float(mt.num("soft", 0))
        } else if let pr {
            f[o+19] = Float(mmPerUnit / max(0.01, pr.num("layerMm", 0.2)))
            f[o+27] = Float(mmPerUnit / max(0.05, pr.num("lineMm", 0.42)))
            f[o+23] = Float(pr.num("contrast", 0.35))
            f[o+24] = Float(pr.num("wobble", 0.3))
            f[o+30] = Float(pr.num("seed", 0))
            packPrintPlace(&f, o, pr, anchor: m.vec(PrintAnchor.key))
        }
    }

    static let printTop: [String: Double] = ["lines45": 0, "concentric": 1]
    static let printBottom: [String: Double] = ["lines45": 1, "lines": 1, "concentric": 2, "glass": 3]

    /// rtPrintNum: Number(v) clamped to lo...hi, `d` when it is not a finite number.
    static func printNum(_ v: JSONValue?, _ lo: Double, _ hi: Double, _ d: Double) -> Double {
        let n = MatRecord.number(v) ?? (v == nil ? .nan : (v?.array != nil || v?.object != nil ? .nan : 0))
        return n.isFinite ? min(hi, max(lo, n)) : d
    }

    /// rtPackPrintPlace: where a print sits. Every slot stays 0 when the record leaves it unset, so an older print packs
    /// exactly as before. `anchor` is the part's foot when print.anchor is "part" (PrintAnchor), else nil (the world origin).
    static func packPrintPlace(_ f: inout [Float], _ o: Int, _ pr: MatRecord, anchor: [JSONValue]?) {
        let layer = max(0.01, pr.num("layerMm", 0.2))
        let c = pr.vec("center")
        let a = anchor.map { [MatRecord.at($0, 0), MatRecord.at($0, 1), MatRecord.at($0, 2)] }
        let cx = (c.map { printNum($0.count > 0 ? $0[0] : nil, -1e6, 1e6, 0) } ?? 0) + (a?[0] ?? 0)
        let cz = (c.map { printNum($0.count > 1 ? $0[1] : nil, -1e6, 1e6, 0) } ?? 0) + (a?[2] ?? 0)
        let by = a?[1] ?? 0
        if cx != 0 || by != 0 || cz != 0 { f[o+16] = Float(cx); f[o+17] = Float(by); f[o+18] = Float(cz) }
        if pr["originMm"] != nil { f[o+25] = Float(printNum(pr["originMm"], 0, 1000, 0) / layer) }
        f[o+26] = Float(pr.string("top").flatMap { printTop[$0] } ?? 0)
        f[o+28] = Float(pr.string("bottom").flatMap { printBottom[$0] } ?? 0)
        if let sp = pr["spiral"], sp.object != nil || sp.array != nil {
            let so = sp.object.map { MatRecord(fields: $0) }
            f[o+29] = (MatRecord.number(so?["sign"]) ?? .nan) < 0 ? -1 : 1
            f[o+20] = Float(printNum(so?["startDeg"], -1e6, 1e6, 0) * Double.pi / 180)
            f[o+21] = Float(printNum(so?["fromMm"], 0, 1e6, 0) / layer)
        }
    }
}

/// print.anchor "part": the layers are measured from the part's foot (rtPrintAnchorOf), so a part moved on the stage keeps
/// its lines. Each such part renders through a row of its own with the foot packed in (rtUploadMats' _anRow): on the GPU
/// those rows sit after one spare row per part, at rowCount + partCount + part.
public enum PrintAnchor {
    /// The record key the anchored copy carries the foot in (never saved: it lives only on the packed copy).
    public static let key = "_printAnchor"

    /// rtPrintAnchored.
    public static func anchored(_ m: MatRecord?) -> Bool {
        guard let m, let pr = m.sub("print"), pr.string("anchor") == "part" else { return false }
        return !["medium", "marble", "woven", "grain", "grid", "mottle"].contains { MatRecord.truthy(m[$0]) }
    }

    /// rtPrintAnchorOf: the lowest point under the middle of the bounding box, scene units; nil for no positions.
    public static func foot(_ v: [Float]) -> [Double]? {
        guard v.count >= 3 else { return nil }
        var x0 = 1e30, y0 = 1e30, z0 = 1e30, x1 = -1e30, z1 = -1e30
        var i = 0
        while i + 2 < v.count {
            let x = Double(v[i]), y = Double(v[i + 1]), z = Double(v[i + 2])
            if x < x0 { x0 = x }; if x > x1 { x1 = x }; if y < y0 { y0 = y }; if z < z0 { z0 = z }; if z > z1 { z1 = z }
            i += 3
        }
        let r = [(x0 + x1) / 2, y0, (z0 + z1) / 2]
        return r.allSatisfy(\.isFinite) ? r : nil
    }

    /// The record with the part's foot attached for packing.
    public static func record(_ m: MatRecord, foot: [Double]) -> MatRecord {
        var f = m.fields
        f[key] = .array(foot.map { .number($0) })
        return MatRecord(fields: f)
    }
}

/// The material rows a document resolves to: rtMats after rtApplyFile, plus one hidden row per
/// overridden part (rtUploadMats), and each part's row.
public struct MaterialTable: Sendable {
    /// rtMats in order: the library, the scene-ground row, then any material a part named that the
    /// library does not hold.
    public private(set) var rows: [MatRecord]
    /// Hidden override rows, in rt.parts order.
    public private(set) var overrides: [MatRecord]
    /// Row per rt.parts entry (imports in file order, then the Floor).
    public private(set) var partRows: [Int]
    /// p.matIdx per rt.parts entry: the rtMats row the part names, which an override does not change.
    public private(set) var partLibraryRows: [Int]
    public private(set) var partHidden: [Bool]
    public private(set) var groundPartIndex: Int
    public private(set) var groundMatIndex: Int
    /// rt.groundMatIdx: the floor row the scene booted with ('Studio Floor', after the library).
    public let freshGroundRow: Int
    public var rowCount: Int { rows.count + overrides.count }

    public static func freshFloor() -> [String: JSONValue] {
        ["name": .string("Studio Floor"), "cat": .string("scene-ground"),
         "base": .array([.number(0.215), .number(0.215), .number(0.222)]), "metallic": .number(0), "rough": .number(0.38),
         "ior": .number(1.5), "trans": .number(0), "coat": .number(0.0), "coatRough": .number(0.22), "sheen": .number(0),
         "emis": .array([.number(0), .number(0), .number(0)]), "emisStr": .number(0)]
    }

    init(document doc: RendreDocument, library: MaterialLibrary) {
        var rows = library.materials.map { MatRecord(fields: $0.fields.filter { $0.key != "group" }) }
        rows.append(MatRecord(fields: MaterialTable.freshFloor()))   // rtEnsureGroundMat at boot
        let groundRow = rows.count - 1
        let defaultRow = max(0, rows.firstIndex { $0.string("name") == "Chrome Mirrored" }
            ?? rows.firstIndex { ($0.string("name") ?? "").range(of: "plain gray|plain white|default", options: [.regularExpression, .caseInsensitive]) != nil }
            ?? -1)

        // rtResolveMat: exact name, else (a library record) the library row its old name was renamed to, else a copy
        // pushed as a new row. A part other than the floor never resolves to the floor's 'scene-ground' row: a saved
        // copy of the floor's record is its own 'scene' row (MaterialRows.resolve).
        let libCount = library.materials.count
        func resolve(_ mo: JSONObject?, ground: Bool) -> Int {
            guard let mo else { return defaultRow }
            var mat = shadingValue(.object(mo)).object ?? [:]
            if !ground, mat["cat"]?.string == "scene-ground" { mat["cat"] = .string("scene") }
            let name = mat["name"]?.string, ct = mat["cat"]?.string
            let renamedRow: Int? = {
                guard ct != "scene", ct != "scene-ground", let n = name, let to = library.renamed[n] else { return nil }
                return rows.prefix(libCount).firstIndex { $0.string("name") == to }
            }()
            if let i = rows.firstIndex(where: { $0.string("name") == name && (ground || !MaterialRows.isFloorRow($0.string("cat"))) }) ?? renamedRow {
                if ct == "scene" || ct == "scene-ground" { for (k, v) in mat { rows[i].fields[k] = v } }
                return i
            }
            rows.append(MatRecord(fields: mat))
            return rows.count - 1
        }

        var pr: [Int] = [], hid: [Bool] = [], ov: [MatRecord] = []
        let imports = doc.parts.filter { $0.src == "import" }
        // importParts resolves each part as it is read; finish() prunes the 'scene' rows (rtPruneSessionMats) and
        // resolves again, so a session row pushed in the first pass sits before every 'scene' row (GeometryPack.assemble)
        for p in imports { _ = resolve(p.material, ground: false) }
        rows.removeAll { $0.string("cat") == "scene" }
        for p in imports {
            pr.append(resolve(p.material, ground: false))
            hid.append(!p.visible)
        }
        var gmat = groundRow
        if let wg = doc.parts.first(where: { $0.isGround }) {
            gmat = resolve(wg.material, ground: true)
            hid.append(!wg.visible)
        } else { hid.append(false) }
        pr.append(gmat)
        partLibraryRows = pr
        // Hidden override rows follow rtMats, in part order; the floor's override is not restored.
        for (k, p) in imports.enumerated() {
            if let o = p.matOverride {
                ov.append(MatRecord(fields: shadingValue(.object(o)).object ?? [:]))
                pr[k] = rows.count + ov.count - 1
            }
        }
        // the Filigrana parts' rows follow, in their part order (GeometryPack.assemble)
        for fp in Filigrana(document: doc)?.renderParts() ?? [] { ov.append(MatRecord(fields: fp.record)) }
        for fp in Particles.renderParts(document: doc) { ov.append(MatRecord(fields: fp.record)) }   // after the cage's, as GeometryPack.assemble
        self.rows = rows
        overrides = ov
        partRows = pr; partHidden = hid
        groundPartIndex = imports.count
        groundMatIndex = gmat
        freshGroundRow = groundRow
    }

    public func record(_ row: Int) -> MatRecord { row < rows.count ? rows[row] : overrides[row - rows.count] }

    /// The packed buffer: rowCount × 52 Float32, at least 64 bytes.
    func pack(mmPerUnit: Double, textures: [TextureEntry]) -> [Float] {
        let n = rowCount
        var f = [Float](repeating: 0, count: max(n * MaterialPack.stride, 16))
        let tex: (String) -> Int? = { id in textures.firstIndex { $0.id == id } }
        let asp: (String) -> Double? = { id in textures.first { $0.id == id }?.aspect }
        for i in 0..<n { MaterialPack.pack(&f, i * MaterialPack.stride, record(i), mmPerUnit: mmPerUnit, texLayer: tex, texAspect: asp) }
        return f
    }
}

/// RendreDoc's JSON as RendreShared's value type, so library rows and document records pack through one path.
public func shadingValue(_ j: JSON) -> JSONValue {
    switch j {
    case .null: return .null
    case .bool(let b): return .bool(b)
    case .string(let s): return .string(s)
    case .array(let a): return .array(a.map(shadingValue))
    case .object(let o):
        var d = [String: JSONValue]()
        for (k, v) in o.entries { d[k] = shadingValue(v) }
        return .object(d)
    default: return .number(j.double ?? .nan)
    }
}
