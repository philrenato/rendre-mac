import Foundation
import RendreDoc
import RendreExact
import RendreScene
import simd

/// The part key an exact import carries, the same in both editions: the exchange body it was cut from and how,
/// so a later cut can re-cut it without the source file. Its pos/nrm stay the import cut, the
/// mesh every reader (and an older build) draws.
///   exact: { v: 1, centina: "<branch> <commit>", body: <Centina exchange body, file units, Z-up>,
///            chord, angle (the cut's tolerances, file units and degrees), tris, hash (ExactImport.Cut.hash),
///            frame: [s, tx, ty, tz] (the import's placement: mesh = s · (x, z, −y) + t),
///            xf: 12 floats, column-major 3×4, the edits the web baked into pos after the frame (absent: none) }
/// An Append moves the part after its placement (xf's translation, else t); an Update replaces the record with the incoming one.
enum ExactRecord {
    static let key = "exact"

    static func record(_ c: ExactImport.Cut, centina: String) -> JSONObject? {
        guard let body = try? JSONCodec.parse(Data(c.bodyJSON.utf8)) else { return nil }
        var o = JSONObject()
        o["v"] = .num(1)
        o["centina"] = .string(centina)
        o["body"] = body
        o["chord"] = .num(c.chord); o["angle"] = .num(c.angle)
        o["tris"] = .num(Double(c.triangles)); o["hash"] = .string(c.hash)
        return o
    }

    /// normalized = (p − c) · s as [s, −c·s].
    static func frame(scale s: Double, offset c: SIMD3<Double>) -> JSON {
        .array([.num(s), .num(-c.x * s), .num(-c.y * s), .num(-c.z * s)])
    }

    /// The record moved along x after its placement (Append sets the model down beside the one already there): xf's
    /// translation when it has one, else the frame's (ExactImport.shiftedAfterPlacement).
    static func shifted(_ e: JSON?, dx: Double) -> JSON? {
        guard var o = e?.object, let f = o["frame"]?.doubles, f.count == 4 else { return e }
        let m = ExactImport.shiftedAfterPlacement(frame: f, xf: o["xf"]?.doubles, dx: dx)
        o["frame"] = .array(m.frame.map { .num($0) })
        if let x = m.xf { o["xf"] = .array(x.map { .num($0) }) }
        return .object(o)
    }

    /// A STEP/IGES occurrence's placement (column-major 3×4, file units, Z-up) as the record's `xf`: the frame
    /// takes the shared body to mesh space as y = s·S·x + T, the occurrence is A·(S·x) + b there before the frame,
    /// so xf = [A | T − A·T + s·b].
    static func placedXf(_ xf: [Double], scale s: Double, offset c: SIMD3<Double>) -> JSON? {
        guard let M = ExactImport.placement(xf) else { return nil }
        let A = simd_double3x3(SIMD3(M.columns.0.x, M.columns.0.y, M.columns.0.z), SIMD3(M.columns.1.x, M.columns.1.y, M.columns.1.z),
                               SIMD3(M.columns.2.x, M.columns.2.y, M.columns.2.z))
        let b = SIMD3(M.columns.3.x, M.columns.3.y, M.columns.3.z), T = -c * s
        let t = T - A * T + s * b
        return .array([A.columns.0.x, A.columns.0.y, A.columns.0.z, A.columns.1.x, A.columns.1.y, A.columns.1.z,
                       A.columns.2.x, A.columns.2.y, A.columns.2.z, t.x, t.y, t.z].map { .num($0) })
    }

    static func isExact(_ p: RendrePart) -> Bool { p.raw[key]?.object != nil }

    /// An import part whose mesh is its record's cut through frame and xf (the triangle count the record names, its
    /// probe on its points, no UVs, every placement baked, nothing keyed to its vertices: labels, unlogged paint):
    /// a file may carry it as its surfaces alone (ExactFill cuts it back). A part whose surfaces did not cut on open
    /// stays surfaces alone.
    static func keepsCut(_ p: RendrePart) -> Bool {
        guard p.src == "import", let e = p.raw[key]?.object, e["body"]?.object != nil, e["hash"]?.string != nil,
              let f = e["frame"]?.doubles, f.count == 4, let t = e["tris"]?.double, let m = p.mesh else { return false }
        if p.raw["posFromExact"]?.bool == true && m.triangleCount == 0 { return true }
        guard m.uv == nil, m.triangleCount == Int(t), p.raw[Placement.key] == nil, p.raw["labels"] == nil,
              p.raw[Document.paintKey] == nil, ExactFill.standsAtCut(p) else { return false }
        return true
    }

    /// A scene's parts without their exact records: a recipe PNG, a movie's recipe and a share link carry the mesh only.
    static func dropped(_ sc: JSONObject) -> JSONObject {
        guard case .array(let parts)? = sc["parts"], parts.contains(where: { $0.object?[key] != nil }) else { return sc }
        var out = sc
        out["parts"] = .array(parts.map { j in guard case .object(var o) = j else { return j }; o[key] = nil; return .object(o) })
        return out
    }

    /// One line for the import's message: which objects the exact path refused and why (the first one's reason); `mesh`
    /// names what a refused object kept.
    static func note(_ refused: [(name: String, reason: String, kept: Bool)], mesh: String = "the file’s mesh") -> String? {
        guard let f = refused.first else { return nil }
        let kept = refused.filter(\.kept).count, out = refused.count - kept
        var bits: [String] = []
        if kept > 0 { bits.append("\(kept) kept \(mesh)") }
        if out > 0 { bits.append("\(out) left out") }
        return "Exact surfaces: \(bits.joined(separator: ", ")) — \(f.name): \(f.reason)."
    }

    /// An Update swapped a part's mesh: each anchored label is put where the old mesh carried it (the part's `place`
    /// applied, as the stage shows it) and anchored again to three corners of the new mesh, so its corner indices
    /// name corners that exist and stand where it was set.
    static func reanchorLabels(_ p: inout RendrePart, old: [Float]) {
        guard let recs = p.raw["labels"]?.array, !recs.isEmpty, let new = p.mesh?.positions.values else { return }
        let M = Placement.matrix(p.raw[Placement.key]) ?? matrix_identity_double4x4
        func shown(_ v: [Float], _ cs: [Int]) -> [SIMD3<Double>]? {
            var out: [SIMD3<Double>] = []
            for k in cs {
                guard k >= 0, k * 3 + 2 < v.count else { return nil }
                let q = M * SIMD4(Double(v[k * 3]), Double(v[k * 3 + 1]), Double(v[k * 3 + 2]), 1)
                out.append(SIMD3(q.x, q.y, q.z))
            }
            return out
        }
        guard let cs = LabelAnchor.pick(new), let at = shown(new, cs) else { return }
        p.raw["labels"] = .array(recs.map { j in
            guard var L = Label(json: j), let a = L.anchor else { return j }
            if let now = shown(old, a.corners) { L = L.moved(to: now) }
            L.anchor = LabelAnchor(corners: cs, at: at)
            return L.json
        })
    }
}

/// The last two .3dm reads, by path, size, modification date and mode: Save and the autosave read a window's source
/// again, and an exact cut takes seconds where a render mesh took milliseconds. The parts' arrays are shared, not copied.
enum ExactCache {
    nonisolated(unsafe) private static var entries: [(key: String, result: ExactImport.Result)] = []
    private static let lock = NSLock()

    static func read(_ url: URL, exact: Bool, mutations: Set<String>) throws -> ExactImport.Result {
        let a = try? FileManager.default.attributesOfItem(atPath: url.path)
        let stamp = "\((a?[.size] as? Int) ?? -1):\((a?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? -1)"
        let key = [url.standardizedFileURL.path, stamp, exact ? "1" : "0", mutations.sorted().joined(separator: ",")].joined(separator: "|")
        lock.lock()
        if let hit = entries.first(where: { $0.key == key }) { lock.unlock(); return hit.result }
        lock.unlock()
        let r: ExactImport.Result
        do {
            r = ExactImport.cadExtensions.contains(url.pathExtension.lowercased())
                ? try ExactImport.readCAD(url, exact: exact, helper: AppPaths.occtHelper, bundle: AppPaths.centinaBundle, mutations: mutations)
                : try ExactImport.read(url, exact: exact, bundle: AppPaths.centinaBundle, mutations: mutations)
        }
        catch let e as ExactImport.Failure { throw LoadError.nurbs(e.description) }
        lock.lock()
        entries.removeAll { $0.key == key }
        entries.insert((key, r), at: 0)
        if entries.count > 2 { entries.removeLast(entries.count - 2) }
        lock.unlock()
        return r
    }
}
