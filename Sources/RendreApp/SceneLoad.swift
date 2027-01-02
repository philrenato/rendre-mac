import Foundation
import simd
import COpenNURBS
import RendreDoc
import RendreExact
import RendreGPU
import RendreImport
import RendreScene
import RendreShared

enum LoadError: Error, CustomStringConvertible {
    case nurbs(String)
    case empty(String)
    case noRecipe(String)
    var description: String {
        switch self {
        case .nurbs(let m): return "The Rhino file could not be read: \(m)"
        case .empty(let f): return "\(f) holds no triangles Rendre can render."
        case .noRecipe(let f): return "\(f) carries no Rendre recipe (Preferences › Recipe in movies puts one in a Film movie)."
        }
    }
}

/// Builds the document a file opens as. A .rendre file is read as written; a mesh file becomes the
/// web's import: one part per object, longest span 1.6, centered in x/z, bottom on y = 0, default
/// material, the studio environment and the web's framing (ShadingPack's fallback camera).
enum SceneSource {
    static let geometryKeys = ["pos", "nrm", "uv", ExactRecord.key]

    /// The scene with every part's geometry left out (a few KB): the base a look is composed onto.
    static func skeleton(_ doc: RendreDocument) -> Data? {
        var sc = doc.scene
        sc["parts"] = .array([])
        guard let d = try? RendreDocument(root: sc) else { return nil }
        d.parts = doc.parts.map { p in
            var q = p
            for k in geometryKeys { q.raw[k] = nil }
            q.raw[RigRecord.key] = RigRecord.light(p.raw[RigRecord.key])   // a rig keeps its choices; its bulk is the source's
            q.mesh = nil
            return q
        }
        return d.data()
    }

    /// An autosaved look laid over its source: the look's scene keys replace the source's, each part keeps its geometry
    /// and takes the look's record for everything else, absences included. A reordered look names each part's source index in `_srcOrder`.
    static func overlay(_ look: RendreDocument, on base: RendreDocument) throws -> RendreDocument {
        var s = look.scene
        // a look written before imports carried their size takes the source's (the source's own skeleton carries it since)
        if s["mm"] == nil, !Document.mutated("overlayDropsMM") { s["mm"] = base.scene["mm"] }
        let order = s["_srcOrder"]?.array?.compactMap { $0.double.map(Int.init) }
        s["_srcOrder"] = nil
        s["parts"] = .array([])
        let out = try RendreDocument(root: s)
        out.parts = look.parts.enumerated().map { i, lp in
            let b = order.flatMap { i < $0.count ? $0[i] : nil } ?? i
            guard b >= 0, b < base.parts.count else { return lp }
            // the look's record whole (a field it no longer has stays gone); only the geometry is the source's
            var p = base.parts[b]
            if Document.mutated("overlayKeepsFields") { for (k, v) in lp.raw.entries where !geometryKeys.contains(k) { p.raw[k] = v }; return p }
            var raw = lp.raw
            for k in geometryKeys { raw[k] = p.raw[k] }
            // a rig: the look's clip, retime and placement choices over the source's skin, its pose the look last showed
            if let skin = RigRecord.merged(look: lp.raw[RigRecord.key], onto: p.raw[RigRecord.key]) {
                raw[RigRecord.key] = skin
                if let shown = lp.raw[RigRecord.key]?.object?[RigRecord.shownKey]?.double, var m = p.mesh,
                   let pose = RigRecord.pose(skin, at: shown) {
                    m.positions.values = pose.pos
                    if m.normals != nil { m.normals!.values = pose.nrm }
                    p.mesh = m
                }
                if case .object(var so)? = raw[RigRecord.key] { so[RigRecord.shownKey] = nil; raw[RigRecord.key] = .object(so) }
            }
            // shape keys and an Alembic part alike: the sample the look last showed becomes its points
            if case .object(var rec)? = raw[ClipRecord.key], ClipRecord.isMorph(.object(rec)), let shown = rec[RigRecord.shownKey]?.double {
                let word = rec[ClipStore.heldKey]?.string ?? ""
                rec[RigRecord.shownKey] = nil; rec[ClipStore.heldKey] = nil; raw[ClipRecord.key] = .object(rec)
                if var m = p.mesh, let clip = ClipStore.liveClip(word), m.triangleCount == clip.geo.tri.count / 3 {
                    let settings = ClipRecord.morphSettings(.object(rec), clips: clip.clips)
                    clip.choose(settings.clip)
                    let pose = clip.placedMesh(shown, ClipRecord.xform(.object(rec)), seq: settings)
                    m.positions.values = pose.pos
                    if m.normals != nil { m.normals!.values = pose.nrm }
                    p.mesh = m
                }
            } else if case .object(var rec)? = raw[ClipRecord.key], let shown = rec[RigRecord.shownKey]?.double {
                let word = rec[ClipStore.heldKey]?.string ?? ""
                rec[RigRecord.shownKey] = nil; rec[ClipStore.heldKey] = nil; raw[ClipRecord.key] = .object(rec)
                if var m = p.mesh, let mesh = ClipStore.live(word) {
                    let clip = RigClip(track: AlembicTrack(mesh), name: "", rigId: nil)
                    var pose = clip.placedMesh(shown, ClipRecord.xform(.object(rec)))
                    ClipStore.pad(&pose.pos, &pose.nrm, triangles: mesh.maxTriangles)
                    if pose.pos.count != m.positions.values.count { m.uv = nil }
                    m.positions.values = pose.pos; m.normals = RendreGeometry(values: pose.nrm)
                    p.mesh = m; p.nrmFlat = false
                }
            }
            p.raw = raw
            return p
        }
        return out
    }

    /// Movies whose embedded recipe reopens as a keyed scene (the web writes MP4 or WebM; QuickTime is MP4's box format).
    static let movieExtensions: Set<String> = ["mp4", "mov", "m4v", "webm"]
    static let meshExtensions: Set<String> = ["stl", "obj", "glb", "gltf", "3dm", "3mf", "usdz", "usda", "usdc", "usd", "step", "stp", "iges", "igs", "abc"]

    /// rtRestoreFromMovie: the recipe's scene (`base.rendre`) with its keys rebuilt as the web rebuilds them (the
    /// base's other fields, the key's look, its ease) and the film's settings.
    static func movieDocument(_ url: URL) throws -> RendreDocument {
        guard let gz = MovieRecipe.read(try Data(contentsOf: url, options: .alwaysMapped), webmFirst: url.pathExtension.lowercased() == "webm") else { throw LoadError.noRecipe(url.lastPathComponent) }
        guard case .object(let p) = try JSONCodec.parse(try MovieRecipe.gunzip(gz)), case .object(var base)? = p["base"],
              case .object(var scene)? = base["rendre"] else { throw LoadError.noRecipe(url.lastPathComponent) }
        base["rendre"] = nil; base["session"] = nil
        let keys: [JSON] = (p["keys"]?.array ?? []).compactMap { k in
            guard let o = k.object else { return nil }
            var r = base
            r["rendre"] = o["rendre"] ?? .null; r["easeMode"] = .string(o["easeMode"]?.string ?? "ease"); r["_on"] = .bool(true)
            return .object(r)
        }
        scene["keys"] = keys.isEmpty ? nil : .array(keys)
        scene["keysActive"] = keys.isEmpty ? nil : .bool(keys.count >= 2)
        if case .object(var f)? = p["film"] { f["interpolateParts"] = nil; scene["film"] = .object(f) }
        return try RendreDocument(root: scene)
    }

    /// `frame`: a placement to use in place of the import's own normalization ([s, cx, by, cz], a linked scene's), so a
    /// later send of the same model lands where the first did.
    static func document(from url: URL, frame fixed: [Double]? = nil) throws -> RendreDocument {
        let ext = url.pathExtension.lowercased()
        if ext == "rendre" || ext == "json" { return try ExactFill.load(url: url, bundle: AppPaths.centinaBundle) }
        if movieExtensions.contains(ext) { return try movieDocument(url) }
        var parts: [(name: String, positions: [Float])] = []
        // Per-part normals as the file carries them (glTF, OBJ vn); nil = flat, as the web marks STL nrmFlat.
        var normals: [[Float]?] = []
        var uvs: [[Float]?] = [], dress: [MeshPart] = [], extras: GLTFExtras?, sources: [SourceMaterial?] = [], layers: [String?] = []
        var exacts: [JSONObject?] = [], exactNote: String?, placements: [[Double]?] = [], rids: [String?] = [], layerPaths: [String?] = []
        var stated: ImportScale.Unit?
        var rigged: [RigAttachment?] = []
        var clips: [AlembicMesh] = []
        if ext == "abc" {
            for m in try ClipStore.meshes(url) {
                // a clip that builds up can begin with no faces: its part is taken from the first sample that has some
                var first = m.frame(0, blend: false), at = 1
                while first.pos.isEmpty, at < m.N { first = m.frame(Double(at), blend: false); at += 1 }
                if first.pos.isEmpty { continue }
                clips.append(m)
                let stem = (url.lastPathComponent as NSString).deletingPathExtension
                parts.append(("", first.pos)); normals.append(first.nrm)
                parts[parts.count - 1].name = stem.isEmpty ? "clip" : stem
            }
            if clips.count > 1 { for k in parts.indices { parts[k].name += " — " + (clips[k].path.last ?? "part \(k + 1)") } }
            ClipStore.remember(url)
        } else if ext == "3dm" || ExactImport.cadExtensions.contains(ext) {
            let n = try nurbsParts(url)
            stated = n.unit
            parts = n.parts.map { ($0.name, $0.positions) }
            normals = n.parts.map(\.normals)
            sources = n.parts.map(\.source); layers = n.parts.map(\.layer)
            exacts = n.parts.map(\.exact); exactNote = n.note; placements = n.parts.map(\.placement); rids = n.parts.map(\.rid); layerPaths = n.parts.map(\.layerPath)
        } else {
            Mesh.applyTextureTransform = !Document.mutated("gltfTransformIgnored")
            let m = try Mesh.load(contentsOf: url)
            stated = ImportScale.unit(of: m)
            let hasN = m.normals.count == m.positions.count && ext != "stl"
            let ranges = m.parts.isEmpty ? [MeshPart(name: m.name, firstTriangle: 0, triangleCount: m.triangleCount)] : m.parts
            parts = ranges.map { r in (r.name, Array(m.positions[r.firstTriangle * 9 ..< (r.firstTriangle + r.triangleCount) * 9])) }
            normals = ranges.map { r in hasN ? Array(m.normals[r.firstTriangle * 9 ..< (r.firstTriangle + r.triangleCount) * 9]) : nil }
            uvs = ranges.map { r in r.hasUV && m.uv.count == m.triangleCount * 6 ? Array(m.uv[r.firstTriangle * 6 ..< (r.firstTriangle + r.triangleCount) * 6]) : nil }
            if m.gltf != nil { dress = ranges; extras = m.gltf }
            if !m.notes.isEmpty { exactNote = m.notes.joined(separator: " ") }
            rigged = ranges.map(\.rig)
            if rigged.contains(where: { $0?.clip.geo.morph != nil }) { ClipStore.remember(url) }
            sources = ranges.map { r in
                guard let g = r.material, let from = g.source else { return nil }
                return SourceMaterial(name: g.name, base: SIMD3(Double(g.baseColor.x), Double(g.baseColor.y), Double(g.baseColor.z)),
                                      metallic: Double(g.metallic), rough: Double(g.roughness), trans: Double(g.transparency), colorOnly: g.colorOnly,
                                      from: from, image: g.image, imageMime: g.imageMime, imageName: g.imageName)
            }
        }
        if parts.isEmpty { throw LoadError.empty(url.lastPathComponent) }
        let span = ImportScale.span(parts.map(\.positions))
        let asRead = clips.isEmpty ? [] : parts.map(\.positions)
        var frame = fixed.flatMap { f in f.count == 4 && f.allSatisfy(\.isFinite) && f[0] > 0 ? place(&parts, s: Float(f[0]), c: SIMD3(Float(f[1]), Float(f[2]), Float(f[3]))) : nil }
            ?? normalize(&parts)   // uniform scale + translation: normals are unchanged
        // a clip's frames are placed by its record, in the web's double arithmetic: its first is placed the same way
        var clipXform: RigXform?
        if !clips.isEmpty {
            var mn = SIMD3<Double>(repeating: .infinity), mx = -SIMD3<Double>(repeating: .infinity)
            for p in asRead { var i = 0; while i + 2 < p.count { let v = SIMD3(Double(p[i]), Double(p[i + 1]), Double(p[i + 2])); mn = simd_min(mn, v); mx = simd_max(mx, v); i += 3 } }
            let xf = RigXform(s: 1.6 / max(mx.x - mn.x, mx.y - mn.y, mx.z - mn.z, 1e-9), cx: (mn.x + mx.x) / 2, cz: (mn.z + mx.z) / 2, by: mn.y)
            for k in parts.indices { var p = asRead[k]; RigClip.applyXform(&p, xf); parts[k].positions = p }
            frame = (Float(xf.s), SIMD3(Float(xf.cx), Float(xf.by), Float(xf.cz)))
            clipXform = xf
        }
        var root = JSONObject()
        root["v"] = .num(1)
        root["parts"] = .array([])
        if !Document.mutated("importMMDropped") {
            root["mm"] = ImportScale.record(span: span, unit: ImportScale.unit(fileName: url.lastPathComponent, stated: stated), ext: url.pathExtension)
        }
        let doc = try RendreDocument(root: root)
        doc.importedName = FileNaming.importedName(fromFile: url.lastPathComponent)
        doc.importFrame = [Double(frame.s), Double(frame.c.x), Double(frame.c.y), Double(frame.c.z)]
        let clipGroup = clips.count > 1 ? "g" + String((0 ..< 7).map { _ in "0123456789abcdefghijklmnopqrstuvwxyz".randomElement()! }) : nil
        if let g = clipGroup {
            var names = JSONObject()
            names[g] = .string("\((url.lastPathComponent as NSString).deletingPathExtension) (IMotion, \(clips.count))")
            doc.scene["groups"] = .object(names)
        }
        let clipSettings = RigSettings(range: [0, max(0, (clips.map(\.N).max() ?? 1) - 1)], speed: 1, offset: 0, fit: "once")
        doc.parts = zip(parts, normals).enumerated().map { k, pn in
            let (p, n) = pn
            let uv = k < uvs.count ? uvs[k] : nil
            var part = RendrePart(name: p.name, mesh: RendreMesh(positions: RendreGeometry(values: p.positions),
                                                                normals: n.map { RendreGeometry(values: $0) },
                                                                uv: uv.map { RendreGeometry(values: $0) }), material: nil)
            part.nrmFlat = n == nil
            if k < rigged.count, let r = rigged[k], !Document.mutated("rigNotKept") {
                // a rig's frames are posed in file space and placed by the same transform as its first frame
                let xf = RigXform(s: Double(frame.s), cx: Double(frame.c.x), cz: Double(frame.c.z), by: Double(frame.c.y), dx: 0)
                if !r.clip.onlyMorphs { part.raw[RigRecord.key] = RigRecord.encode(clip: r.clip, settings: r.settings, xform: xf, file: url.lastPathComponent) }
                if r.clip.geo.morph != nil { part.raw[ClipRecord.key] = ClipRecord.encodeMorph(clip: r.clip, file: url.lastPathComponent, settings: r.settings, xform: xf) }
            }
            if k < clips.count, let xf = clipXform {
                part.raw[ClipRecord.key] = ClipRecord.encode(mesh: clips[k], file: url.lastPathComponent, settings: clipSettings, xform: xf)
                if let g = clipGroup { part.groupId = .string(g) }
            }
            if k < rids.count, let r = rids[k] { part.rid = r }
            if k < exacts.count, var e = exacts[k] {
                let c = SIMD3(Double(frame.c.x), Double(frame.c.y), Double(frame.c.z))
                e["frame"] = ExactRecord.frame(scale: Double(frame.s), offset: c)
                if k < placements.count, let xf = placements[k] { e["xf"] = ExactRecord.placedXf(xf, scale: Double(frame.s), offset: c) }
                if !Document.mutated("exactProbeDropped") { e["probe"] = ExactFill.probe(mesh: p.positions, record: e) }
                part.raw[ExactRecord.key] = .object(e)
            }
            return part
        }
        doc.importNote = exactNote
        var dresser = extras == nil ? nil : GLTFDresser(doc)
        dresser?.materials(doc, dress)
        applySources(doc, sources: sources, layers: layers, layerPaths: layerPaths, rules: MaterialTemplates.rules)
        dresser?.linksAndLooks(doc, dress, variants: extras?.variants ?? [])
        if dresser?.unread == true, exactNote?.contains(Mesh.pictureLeftOut) != true { doc.importNote = [exactNote, Mesh.pictureLeftOut].compactMap { $0 }.joined(separator: " ") }
        if let x = extras { gltfScene(doc, x, s: Double(frame.s), c: SIMD3(Double(frame.c.x), Double(frame.c.y), Double(frame.c.z))) }
        return doc
    }

    /// An incoming file's pictures joined to `cur`'s library: one already there (same data URL) keeps its id and the
    /// incoming parts' materials are pointed at it.
    static func mergeTextures(into cur: RendreDocument, from incoming: RendreDocument, parts: inout [RendrePart]) {
        guard let inc = incoming.scene["textures"]?.array, !inc.isEmpty else { return }
        var lib = cur.scene["textures"]?.array ?? []
        var remap: [String: String] = [:]
        for t in inc {
            guard let o = t.object, let id = o["id"]?.string else { continue }
            if let same = lib.first(where: { $0.object?["data"]?.string == o["data"]?.string })?.object?["id"]?.string { remap[id] = same }
            else { lib.append(t) }
        }
        cur.scene["textures"] = .array(lib)
        guard !remap.isEmpty else { return }
        func pointed(_ ov: JSONObject?) -> JSONObject? {
            guard var o = ov, var t = o["tex"]?.object else { return ov }
            for key in ["id", "rough", "normal"] { if let id = t[key]?.string, let to = remap[id] { t[key] = .string(to) } }
            o["tex"] = .object(t)
            return o
        }
        for k in parts.indices { parts[k].matOverride = pointed(parts[k].matOverride) }
        if let looks = incoming.scene["looks"] {
            incoming.scene["looks"] = .array(SavedLook.list(looks).map { l in
                var l = l
                for i in l.parts.indices { l.parts[i].matOverride = pointed(l.parts[i].matOverride) }
                return l.json
            })
        }
    }

    /// A .3dm's parts, Y-up triangle soup with per-corner normals: each Brep, Extrusion and surface cut from its exact
    /// surfaces (ExactImport, Preferences › Exact surfaces), else the file's render meshes as the web's
    /// rhino3dm path reads them (smartNormals). `note` names what the exact path refused.
    /// `unit`: the file's model unit system (a STEP/IGES read is millimeters), nil when it is not one Rendre maps.
    static func nurbsParts(_ url: URL) throws -> (parts: [(name: String, positions: [Float], normals: [Float]?, layer: String?, source: SourceMaterial?, exact: JSONObject?, placement: [Double]?, rid: String?, layerPath: String?)], note: String?, unit: ImportScale.Unit?) {
        var muts = Set<String>()
        for m in ["exactReadsRenderMesh", "layerColorDropped", "instancesFlattened", "colorsDropped"] where Document.mutated(m) { muts.insert(m) }
        let r = try ExactCache.read(url, exact: exactMode(for: url), mutations: muts)
        let out = r.parts.map { p -> (String, [Float], [Float]?, String?, SourceMaterial?, JSONObject?, [Double]?, String?, String?) in
            let cs = p.source
            var src: SourceMaterial?
            if cs.from > 0 {
                let raw = SIMD3(Double(cs.base.0), Double(cs.base.1), Double(cs.base.2))
                src = SourceMaterial(name: p.sourceName, base: cs.linear != 0 ? raw : SourceMaterial.linear(raw),
                                     metallic: Double(cs.metallic), rough: Double(cs.rough), trans: Double(cs.trans), colorOnly: cs.color_only != 0,
                                     from: cs.from == 1 || cs.from == 3 ? "layer" : "object")
            }
            return (p.name, p.positions, p.normals, p.layer, src, p.exact.flatMap { ExactRecord.record($0, centina: r.centina) }, p.placement, p.rid, p.layerPath)
        }
        var note = ExactRecord.note(r.refused, mesh: r.cad == nil ? "the file’s mesh" : "a mesh")
        if let c = r.cad, c.format == "iges", c.sewnFree > 0 {
            let seams = "IGES: \(c.sewnFree) edge\(c.sewnFree == 1 ? "" : "s") stayed open after sewing."
            note = note.map { $0 + " " + seams } ?? seams
        }
        if out.isEmpty, let first = r.refused.first { throw LoadError.nurbs("its surfaces were refused — \(first.name): \(first.reason)") }
        return (out, note, ImportScale.unit(mm: r.counts.unit_mm))
    }

    /// Whether a .3dm is read exact: the preference when it is first read, then pinned for an owned source (a file in
    /// SourceStore, which Save and the autosave read again), so a later change of the preference cannot give the same
    /// window a different mesh under its paint and label anchors.
    nonisolated static func exactMode(for url: URL) -> Bool {
        guard let dir = SourceStore.folder(of: url) else { return Prefs.exact3dm }
        let pin = dir.appendingPathComponent(".exact3dm")
        if let s = try? String(contentsOf: pin, encoding: .utf8), s == "1" || s == "0" { return s == "1" }
        let on = Prefs.exact3dm
        try? (on ? "1" : "0").write(to: pin, atomically: true, encoding: .utf8)
        return on
    }

    /// Returns the scale and the point that went to the origin: normalized = (p - c) * s.
    @discardableResult
    static func normalize(_ parts: inout [(name: String, positions: [Float])], maxDim: Float = 1.6) -> (s: Float, c: SIMD3<Float>) {
        var mn = SIMD3<Float>(repeating: .infinity), mx = SIMD3<Float>(repeating: -.infinity)
        for p in parts {
            p.positions.withUnsafeBufferPointer { a in
                var i = 0
                while i + 2 < a.count { let v = SIMD3(a[i], a[i + 1], a[i + 2]); mn = simd_min(mn, v); mx = simd_max(mx, v); i += 3 }
            }
        }
        let s = maxDim / max(mx.x - mn.x, mx.y - mn.y, mx.z - mn.z, 1e-9)
        let cx = (mn.x + mx.x) / 2, cz = (mn.z + mx.z) / 2, by = mn.y
        for k in parts.indices {
            parts[k].positions.withUnsafeMutableBufferPointer { a in
                var i = 0
                while i + 2 < a.count {
                    a[i] = (a[i] - cx) * s; a[i + 1] = (a[i + 1] - by) * s; a[i + 2] = (a[i + 2] - cz) * s
                    i += 3
                }
            }
        }
        return (s, SIMD3(cx, by, cz))
    }

    /// normalize's placement with a given scale and offset: normalized = (p − c) · s.
    static func place(_ parts: inout [(name: String, positions: [Float])], s: Float, c: SIMD3<Float>) -> (s: Float, c: SIMD3<Float>) {
        for k in parts.indices {
            parts[k].positions.withUnsafeMutableBufferPointer { a in
                var i = 0
                while i + 2 < a.count {
                    a[i] = (a[i] - c.x) * s; a[i + 1] = (a[i + 1] - c.y) * s; a[i + 2] = (a[i + 2] - c.z) * s
                    i += 3
                }
            }
        }
        return (s, c)
    }

    /// The orbit target a document opens with: its saved look.cam target, else rtFrameScene's
    /// bounding-box center over the visible imports.
    static func target(_ doc: RendreDocument) -> SIMD3<Double> {
        if doc.camera?.position != nil, let t = doc.camera?.target { return t }
        var mn = SIMD3<Double>(repeating: 1e30), mx = SIMD3<Double>(repeating: -1e30), any = false
        for p in doc.parts where p.src == "import" && p.visible {
            guard let v = p.mesh?.positions.values, !v.isEmpty else { continue }
            any = true
            var i = 0
            while i + 2 < v.count {
                let q = SIMD3(Double(v[i]), Double(v[i + 1]), Double(v[i + 2])); mn = simd_min(mn, q); mx = simd_max(mx, q); i += 3
            }
        }
        if !any { mn = SIMD3(-1, 0, -1); mx = SIMD3(1, 1, 1) }
        return (mn + mx) / 2
    }
}

/// Everything the viewport needs from a document, with the document's own geometry already dropped.
struct PreparedScene: @unchecked Sendable {
    var lean: LeanPack
    /// The web's layouts of the same triangles (BVH order, normals, nodes), made only for a GPU that runs the BVH walk.
    var bvh: GeometryPack?
    var shade: ShadingPack
    var target: SIMD3<Double>
    var fovDegrees: Double
    /// look.cam.shift, in frame heights.
    var shift: SIMD2<Double> = .zero
    var aperture: Double, focusBias: Double, focusAbs: Double?
    /// look.style (ImageStyle defaults when absent).
    var style = ImageStyle()
    var groundY: Double
    /// The document's import name (RendreDocument.effectiveImportedName), carried to the file names.
    var importedName: String?
    /// What the .3dm exact read refused or left out (RendreDocument.importNote), shown when the scene opens.
    var importNote: String?
    /// rt.parts names: the imports in file order, then the Floor.
    var partNames: [String]
    /// Per import, in partNames order: its bounding box (nil without triangles), uid and excludeFromFraming.
    var partBoxes: [(mn: SIMD3<Double>, mx: SIMD3<Double>)?] = []
    var partUids: [String?] = []
    var partExcluded: [Bool] = []
    /// Per import: its `place` from the look, baked into the points before packing (Placement).
    var partPlacements: [simd_double4x4?] = []
    /// Per import: its skin record's clips, when it holds together and fits the part's triangles.
    var partRigs: [RigRecord.Loaded?] = []
    /// Alembic parts whose .abc was not found (by import index): the file's name.
    var clipsMissing: [Int: String] = [:]
    /// Per import: its matLink (parts that share one look).
    var partLinks: [String?] = []
    /// Per import: where its material came from (matFrom), nil when set by hand or the default.
    var partFrom: [String?] = []
    /// Per import: cut from the file's exact surfaces (its record carries `exact`).
    var partExact: [Bool] = []
    /// The geometry a view cut repacks from (nil without an exact part).
    var recutBase: RecutBase?
    var partPaintLog: [Int: [PaintOp]] = [:]
    /// Per import with paint: its painted triangles (part-local index → 12 floats).
    var partPaint: [Int: [Int: [Float]]] = [:]
    /// Per import: Explodre's Opens and held/moved answers (exHinge, exHold).
    var partExAnswers: [(hinge: String?, hold: String?)] = []
    /// Per import: its group (groupId); the scene's group names (groups).
    var partGroups: [String?] = []
    var groupNames: [String: String] = [:]
    /// Per rt.parts entry (imports, then the Floor): the part carries one UV pair per corner.
    var partHasUV: [Bool] = []
    /// Triangles across the imports (rtGeomKey's tris).
    var importTriangles = 0
    /// The file's queued Batch items and saved shots, raw (rendreSerializeFile batch / customShots).
    var batch: JSON?
    var customShots: JSON?
    /// The file's Looks, raw.
    var looks: JSON?
    /// The file's last mood worn, raw.
    var mood: JSON?
    /// The Film timeline: keys, keysActive, film (rendreSerializeFile).
    var keys: JSON?, keysActive = false, film: JSONObject?
    /// The ANIMATION drawer's switches (`anim`, ANIMATION.md); absent in a file written before it.
    var anim: JSONObject?
    /// look.frame: the picture shape and long edge a file asks for (a square sewing field).
    var frame: JSONObject?
    /// The file's explodre block (rendreSerializeFile): the inputs a re-solve on load takes.
    var explodre: JSONObject?
    /// The source scene with its geometry left out: what the autosave composes a look onto (Persistence).
    var skeleton: Data?
    var lookExposure: Double?, bounces: Double?
    /// The scene's audioBake record (a light's audio-reactive track).
    var audioBake: JSON?
    /// The studio's strength before the scene's rig dimmed it.
    var envBeforeRig: Double?
    /// look.bgColor (white when the file has none) and whether a near-white one turns the floor white.
    var bgColor: [Double] = [1, 1, 1]
    var floorCanWhite = false
    var photo: PhotoRecord?
    var roll = 0.0
    /// The scene's Filigrana block as read (nil without one) and, while it is on with lines, its lines.
    var fili: Filigrana?
    var filiLines: FiliLines?
    /// The specks (Particles) with their motion; generated once, shared with the pack and the material table.
    var specks: [Particles.Derived] = []

    enum Stage: String { case reading = "Reading file", packing = "Packing geometry", shading = "Preparing materials and light",
                         uploading = "Building the scene on the GPU", compiling = "Compiling the path tracer" }

    /// `overlay`: an autosaved look (Persistence) laid over the source's scene before packing.
    static func prepare(_ url: URL?, overlay: Data? = nil, backend: TraceIntersect? = nil, beside: URL? = nil, stage: (Stage) -> Void) throws -> PreparedScene {
        stage(.reading)
        var doc: RendreDocument
        if let url { doc = try SceneSource.document(from: url) } else {
            var root = JSONObject(); root["parts"] = .array([]); doc = try RendreDocument(root: root)
        }
        if let overlay, let look = try? RendreDocument.load(data: overlay) { doc = try SceneSource.overlay(look, on: doc) }
        var prep = try prepare(document: doc, backend: backend, beside: [beside, url?.deletingLastPathComponent()].compactMap { $0 }, stage: stage)
        prep.skeleton = SceneSource.skeleton(doc)
        return prep
    }

    static func prepare(document source: RendreDocument, backend given: TraceIntersect? = nil, beside: [URL] = [], stage: (Stage) -> Void = { _ in }) throws -> PreparedScene {
        // Alembic parts are posed and given room in a copy: the caller's document keeps the file's own geometry
        var doc = source
        var clips: (loaded: [Int: RigRecord.Loaded], missing: [Int: String]) = ([:], [:])
        if source.parts.contains(where: { $0.raw[ClipRecord.key] != nil }) {
            doc = source.copy(parts: source.parts)
            doc.importedName = source.importedName
            clips = ClipStore.link(doc, beside: beside)
        }
        let lib = try SharedData.materials(in: AppPaths.shared)
        let backend = try given ?? Kernels.shared().backend
        if Document.mutated("filiIgnored") || backend == .bvh { doc.scene["filigrana"] = nil }   // the cage's stones are spheres the BVH walk has no structure for
        let placed = doc.parts.filter { $0.src == "import" }.map { Placement.matrix($0.raw[Placement.key]) }
        // a rig as its source holds it: the part's own `place` stands on top of it, so it is read before the bake folds it in
        let rigs: [RigRecord.Loaded?] = doc.parts.filter { $0.src == "import" }.enumerated().map { i, p in
            if let c = clips.loaded[i] { return c }
            guard let r = RigRecord.decode(p.raw[RigRecord.key]), r.clip.geo.tri.count / 3 == p.mesh?.triangleCount else { return nil }
            return r
        }
        Placement.bake(doc)
        let recutBase = RecutBase(doc, placed: placed)
        stage(.packing)
        let lean = try LeanPack.build(document: doc, library: lib)
        let bvh = backend == .bvh ? try GeometryPack.build(document: doc, library: lib) : nil
        stage(.shading)
        var opts = ShadingPack.Options()
        opts.envDirectory = AppPaths.environments
        opts.recipes = EnvLibrary.recipesForLoading
        opts.dispersionAdvancedDefault = Prefs.dispersionAdvanced
        let shade = try ShadingPack.build(document: doc, library: lib, width: 16, height: 16, options: opts)
        let look = doc.look ?? JSONObject()
        let groundY = shade.uniforms(frame: 0, spp: 0).withUnsafeBytes { Double($0.load(fromByteOffset: 92, as: Float.self)) }
        var fov = 42.0
        if doc.camera?.position != nil, let f = doc.camera?.fovDegrees, f != 0, !f.isNaN { fov = f }
        let imports = doc.parts.filter { $0.src == "import" }
        var prep = PreparedScene(lean: lean, bvh: bvh, shade: shade, target: SceneSource.target(doc), fovDegrees: fov,
                                 aperture: look["aperture"]?.double ?? 0, focusBias: look["focusBias"]?.double ?? 0,
                                 focusAbs: look["focusAbs"]?.double, groundY: groundY,
                                 importedName: doc.effectiveImportedName,
                                 partNames: imports.enumerated().map { $1.name ?? "part \($0 + 1)" } + ["Floor"])
        prep.importNote = doc.importNote
        prep.clipsMissing = clips.missing
        if let file = clips.missing.values.sorted().first {
            let still = (file as NSString).pathExtension.lowercased() == "abc" ? "its part stands still"
                : clips.missing.contains(where: { $0.value == file && $0.key < rigs.count && rigs[$0.key] != nil }) ? "its shape keys do not play (the bones do)" : "its shape keys do not play"
            prep.importNote = [doc.importNote, "\(file) wasn’t found, so \(still). Right-click the part › Find Clip File…"].compactMap { $0 }.joined(separator: " ")
        }
        prep.recutBase = recutBase
        if doc.camera?.position != nil { prep.shift = doc.camera?.shift ?? .zero; prep.roll = Document.clampedRoll(doc.camera?.raw["roll"]?.double) }
        prep.photo = PhotoRecord(json: look["photo"])
        prep.partBoxes = imports.map { p in
            guard let v = p.mesh?.positions.values, v.count >= 9 else { return nil }
            var mn = SIMD3<Double>(repeating: .infinity), mx = SIMD3<Double>(repeating: -.infinity)
            var i = 0
            while i + 2 < v.count { let q = SIMD3(Double(v[i]), Double(v[i + 1]), Double(v[i + 2])); mn = simd_min(mn, q); mx = simd_max(mx, q); i += 3 }
            return (mn, mx)
        }
        prep.partUids = imports.map { $0.raw["uid"].flatMap { $0.string ?? $0.int(in: Int.min ... Int.max).map { String($0) } } }
        prep.partExcluded = imports.map(\.excludeFromFraming)
        prep.partPlacements = placed
        prep.partRigs = rigs
        prep.partLinks = imports.map { $0.matLink?.string }
        prep.partFrom = imports.map { $0.raw[MaterialSource.key]?.string }
        prep.partExact = imports.map(ExactRecord.isExact)
        for (i, p) in imports.enumerated() { if let pp = Document.readPaint(p.raw[Document.paintKey]) { prep.partPaint[i] = pp } }
        // a log is saved in its part's file space; the stage holds it where the part stands
        for (i, p) in imports.enumerated() {
            if let l = Document.readPaintLog(p.raw[Document.paintLogKey]) { prep.partPaintLog[i] = (i < placed.count ? placed[i] : nil).map { m in l.map { $0.placed(m) } } ?? l }
        }
        prep.partExAnswers = imports.map { ($0.exHinge, $0.exHold) }
        prep.partGroups = imports.map { $0.groupId?.string }
        if let g = doc.scene["groups"]?.object { for (k, v) in g.entries { if let n = v.string { prep.groupNames[k] = n } } }
        prep.partHasUV = imports.map { p in p.mesh.map { $0.uv != nil && $0.uv!.values.count == $0.triangleCount * 6 } ?? false } + [false]
        prep.importTriangles = imports.reduce(0) { $0 + ($1.mesh?.triangleCount ?? 0) }
        prep.lookExposure = look["exposure"]?.double
        prep.style = ImageStyle(json: look["style"])
        prep.audioBake = doc.scene["audioBake"]
        prep.envBeforeRig = doc.scene[RigState.beforeKey]?.double
        if let bg = look["bgColor"]?.doubles, bg.count == 3 { prep.bgColor = bg }
        prep.floorCanWhite = ShadingPack.whiteFloor(bg: [1, 1, 1], table: shade.materialTable, doc: doc)
        prep.bounces = doc.bounces
        prep.batch = doc.batch
        prep.customShots = doc.customShots
        prep.looks = doc.scene["looks"]
        prep.mood = doc.scene["mood"]
        prep.keys = doc.keys
        prep.keysActive = doc.scene["keysActive"]?.bool ?? false
        prep.film = doc.film?.raw
        prep.frame = doc.look?["frame"]?.object
        prep.anim = doc.scene["anim"]?.object
        prep.explodre = (doc.scene["explodre"] ?? doc.scene["explodr"])?.object
        prep.specks = Particles.derive(document: doc)
        if let f = Filigrana(document: doc) {
            prep.fili = f
            // membrane parts first after the Floor (GeometryPack.assemble)
            let first = imports.count + 1, films = f.renderParts().filter { $0.spheres == nil }.count
            prep.filiLines = FiliLines(f, membraneParts: first ..< first + films)
        }
        return prep
    }
}
