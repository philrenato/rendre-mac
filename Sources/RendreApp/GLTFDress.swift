import Foundation
import simd
import RendreDoc
import RendreImport
import RendreScene
import RendreShared

/// A glTF material as the fields of a stage record (rtGltfFields). `mm`: millimeters per stage unit; absorb is per stage
/// unit (the kernel's −log(base)·absorb).
struct GLTFFields {
    var base: [Double], ghost: [Double]?, emis: [Double]
    /// The scalar fields by record key.
    var num: [String: Double]

    init(_ g: MeshMaterial, mm: Double) {
        let L = g.look ?? GLTFLook()
        base = L.paintBase ?? L.volume?.color ?? [Double(g.baseColor.x), Double(g.baseColor.y), Double(g.baseColor.z)]
        ghost = L.ghost; emis = L.emis
        let ab = L.volume.map { mm / (1000 * $0.distance) } ?? 1, rough = Double(g.roughness)
        num = ["metallic": Double(g.metallic), "rough": L.marked ? rough : max(0.02, rough), "ior": L.ior, "trans": L.trans,
               "absorb": ab < 1e-5 ? 0 : ab, "coat": L.coat, "coatRough": L.coatRough, "sheen": L.sheen, "aniso": L.aniso,
               "sss": L.sss, "emisStr": L.emisStr, "thicknessNm": L.film, "filmIor": L.filmIor,
               "dispersion": MaterialPack.abbeToDispersion(L.abbe, L.ior)]
    }

    static func near(_ a: Double, _ b: Double) -> Bool { abs(a - b) <= max(1e-3, 1e-3 * abs(b)) }
    static func near(_ a: [Double], _ b: [Double]) -> Bool { a.count <= b.count && zip(a, b).allSatisfy { abs($0 - $1) <= 2e-3 } }
}

/// What a part wears: a library row (nil: the default swatch) and its own copy.
struct GLTFWear { var row: JSONObject?; var own: JSONObject? }

/// A glTF's materials on the parts it brought (rtGltfDress). In Rendre's own files a material named as a library row lands on
/// that row, and what the file says differently rides on the part's own copy. In any other file the name lands on the row only
/// when the file gives no finish, or gives the row's own: a stated finish is never the row's to change. Anything else is the
/// default swatch with the file's fields.
/// COLOR_0 becomes paint. Then the variants become Looks, and parts whose materials are the same are linked.
struct GLTFDresser {
    let lib: MaterialLibrary, cat: MaterialCatalog, mm: Double
    private var textures: [JSON]
    private struct Tilt: Hashable { let map: Data, scale: Double }
    private var tilted: [Tilt: Data] = [:]
    /// A picture the system could not read.
    private(set) var unread = false

    init?(_ doc: RendreDocument) {
        guard let lib = try? SharedData.materials(in: AppPaths.shared) else { return nil }
        self.lib = lib
        cat = MaterialCatalog(library: lib, aliases: try? SharedData.aliases(in: AppPaths.shared), kinds: nil)
        mm = doc.mmPerUnit ?? ImportScale.stageMMPerUnit
        textures = doc.scene["textures"]?.array ?? []
    }

    private static func rgb(_ v: [Double]) -> JSON { .array(v.map { .num($0) }) }
    private static func setGhost(_ o: inout JSONObject, _ g: [Double]?) {
        guard let g else { o["phantom"] = .num(0); return }
        o["phantom"] = .num(1); o["frontOp"] = .num(g[0]); o["edgeOp"] = .num(g[1]); o["falloff"] = .num(g[2])
    }

    func wear(_ g: MeshMaterial) -> GLTFWear {
        let F = GLTFFields(g, mm: mm), L = g.look ?? GLTFLook()
        row: if let n = g.name, !L.pictured, !Document.mutated("gltfNameNotMatched"), let i = cat.index(named: n), lib.materials[i].base.count >= 3 {
            let m = lib.materials[i], w = Document.gltfMaterial(MatRecord(fields: m.fields), mm: mm)
            var full = w.mat; full["extensions"] = w.ext
            let F0 = GLTFFields(MeshMaterial(gltf: full, own: true, marked: L.marked), mm: mm)
            var o = m.savedRecord, differs = false
            if !GLTFFields.near(F.base, m.base) { o["base"] = Self.rgb(F.base); differs = true }
            if L.own || L.says {   // a bare name and color: the finish is the row's
                let same = F.ghost.flatMap { a in F0.ghost.map { GLTFFields.near(a, $0) } } ?? (F.ghost == nil && F0.ghost == nil)
                if F.ghost != nil || L.marked, !same { Self.setGhost(&o, F.ghost); differs = true }
                if F.num["emisStr"]! > 0, !GLTFFields.near(F.emis, F0.emis) { o["emis"] = Self.rgb(F.emis); differs = true }
                for (k, v) in F.num where !(k == "absorb" && !(F.num["trans"]! > 0)) && !(k == "filmIor" && !(F.num["thicknessNm"]! > 0)) && !GLTFFields.near(v, F0.num[k]!) {
                    o[k] = .num(v); differs = true
                    if k == "dispersion" { o["abbe"] = nil }
                }
            }
            if L.says, !L.own, differs { break row }
            guard differs else { return GLTFWear(row: m.savedRecord) }
            o["isLibrary"] = nil; o["cat"] = nil
            if o["emis"] == nil { o["emis"] = Self.rgb([1, 1, 1]) }
            return GLTFWear(row: m.savedRecord, own: o)
        }
        var o = lib.materials.first { $0.name == "Chrome Mirrored" }?.savedRecord ?? JSONObject()
        o["isLibrary"] = nil; o["cat"] = nil
        o["name"] = .string(g.name ?? o["name"]?.string ?? "material")
        o["base"] = Self.rgb(F.base); o["kind"] = .num(0)
        for k in ["metallic", "rough", "trans", "coat"] { o[k] = .num(F.num[k]!) }
        for (k, d) in [("ior", 1.5), ("coatRough", 0), ("sheen", 0), ("aniso", 0), ("sss", 0), ("emisStr", 0)] where F.num[k]! != o[k]?.double ?? d { o[k] = .num(F.num[k]!) }
        if F.num["emisStr"]! > 0 { o["emis"] = Self.rgb(F.emis) }
        if L.volume != nil { o["absorb"] = .num(F.num["absorb"]!) }
        if L.film > 0 { o["thicknessNm"] = .num(L.film); o["filmIor"] = .num(L.filmIor) }
        if F.num["dispersion"]! > 0 { o["dispersion"] = .num(F.num["dispersion"]!) }
        if let gh = F.ghost { Self.setGhost(&o, gh) }
        return GLTFWear(own: o)
    }

    /// The pictures on `o`: base color anywhere, roughness and normal maps only where the mesh carries UVs.
    private mutating func pictures(_ g: MeshMaterial, on o: inout JSONObject, uv: Bool) {
        func entry(_ img: Data?, _ mime: String?, _ name: String, map: Bool, _ all: inout [JSON]) -> String? {
            guard let img else { return nil }
            guard let aspect = TextureLibrary.aspect(img) else { unread = true; return nil }
            let data = TextureLibrary.dataURL(img, mime: mime)
            if let same = all.first(where: { $0.object?["data"]?.string == data && ($0.object?["map"]?.bool ?? false) == map })?.object?["id"]?.string { return same }
            let id = TextureLibrary.newId()
            all.append(TextureEntry(id: id, name: name, data: data, aspect: aspect, mips: [], map: map).json)
            return id
        }
        let name = g.name ?? "texture", maps = uv && !Document.mutated("gltfMapsIgnored")
        let id = entry(g.image, g.imageMime, g.imageName ?? "texture", map: false, &textures)
        let rough = maps ? entry(g.roughImage, g.roughMime, name + " roughness", map: true, &textures) : nil
        var (tilt, tiltMime) = (g.normalImage, g.normalMime)
        if maps, let map = tilt, let k = g.look?.normalScale, k != 1, !Document.mutated("gltfTiltIgnored") {
            let key = Tilt(map: map, scale: k)
            if tilted[key] == nil { tilted[key] = Self.tilt(map, by: k) }
            if let t = tilted[key] { (tilt, tiltMime) = (t, "image/png") }
        }
        let normal = maps ? entry(tilt, tiltMime, name + " normal", map: true, &textures) : nil
        guard id != nil || rough != nil || normal != nil else { return }
        var t = JSONObject()
        if let id { t["id"] = .string(id) }
        if let rough { t["rough"] = .string(rough); t["metal"] = .bool(true) }
        if let normal { t["normal"] = .string(normal) }
        t["scale"] = .num(1); t["mode"] = .string(uv ? "uv" : "box")
        o["tex"] = .object(t)
    }

    /// A normal map with its x and y scaled: the renderer shows a map at full strength.
    static func tilt(_ map: Data, by k: Double) -> Data? {
        guard let (map, w, h) = TextureLibrary.rgba(map) else { return nil }
        var px = map
        for i in stride(from: 0, to: px.count, by: 4) {
            var n = SIMD3(Double(px[i]), Double(px[i + 1]), Double(px[i + 2])) / 127.5 - 1
            n.x *= k; n.y *= k
            let l = simd_length(n)
            n = l > 0 ? n / l : SIMD3(0, 0, 1)
            for c in 0 ..< 3 { px[i + c] = UInt8(max(0, min(255, ((n[c] + 1) * 127.5).rounded()))) }
        }
        return try? px.withUnsafeBytes { try RawPNG.encode(rgba: $0, width: w, height: h) }
    }

    /// Color, metal and roughness alone (red gltfBaseOnly).
    private static func bare(_ g: MeshMaterial) -> MeshMaterial { var b = g; b.look = nil; return b }

    private mutating func dressed(_ g: MeshMaterial, uv: Bool) -> GLTFWear {
        let old = Document.mutated("gltfBaseOnly")
        var w = wear(old ? Self.bare(g) : g)
        if var o = w.own { pictures(g, on: &o, uv: uv); w.own = o }
        return w
    }

    mutating func materials(_ doc: RendreDocument, _ mesh: [MeshPart]) {
        for (k, p) in mesh.enumerated() where k < doc.parts.count {
            guard let g = p.material, g.source == nil else { continue }
            let w = dressed(g, uv: doc.parts[k].mesh?.uv != nil)
            if let r = w.row { doc.parts[k].material = r }
            doc.parts[k].matOverride = w.own
            doc.parts[k].raw[MaterialSource.key] = .string("gltf")
        }
        if !Document.mutated("gltfBaseOnly") {
            for (k, p) in mesh.enumerated() where k < doc.parts.count { if let j = Self.paint(p) { doc.parts[k].raw[Document.paintKey] = j } }
        }
        if !textures.isEmpty { doc.scene["textures"] = .array(textures) }
    }

    /// COLOR_0 as the paint record; under a base-color picture the colors have no place.
    static func paint(_ p: MeshPart) -> JSON? {
        let n = p.triangleCount, g = p.material
        guard n > 0, p.colors.count == n * 12, g?.image == nil else { return nil }
        let b: [Float] = g.map { [$0.baseColor.x, $0.baseColor.y, $0.baseColor.z] } ?? [1, 1, 1], under: [Float]? = g?.look?.paintBase.map { $0.map { Float($0) } }
        var ks: [UInt32] = [], vs: [Float] = []
        for t in 0 ..< n {
            var f = [Float](repeating: 0, count: 12), any = false
            for c in stride(from: 0, to: 12, by: 4) {
                let o = t * 12 + c, w: Float = under == nil ? 1 : p.colors[o + 3]
                guard w > 0.002 else { continue }
                any = true; f[c + 3] = w
                for k in 0 ..< 3 {
                    let v = p.colors[o + k]
                    if let under { f[c + k] = min(1, max(0, (v - under[k] * (1 - w)) / w)) } else { f[c + k] = v * b[k] }
                }
            }
            if any { ks.append(UInt32(t)); vs += f }
        }
        guard !ks.isEmpty else { return nil }
        var o = JSONObject()
        o["tris"] = .string(ks.withUnsafeBytes { Data($0).base64EncodedString() })
        o["rgba"] = .string(vs.withUnsafeBytes { Data($0).base64EncodedString() })
        return .object(o)
    }

    /// Parts still wearing the file's material whose materials are the same, copies' numbers aside (Gold, Gold.001, Gold_2),
    /// share one link; then each variant as a Look over every part.
    mutating func linksAndLooks(_ doc: RendreDocument, _ mesh: [MeshPart], variants: [String]) {
        guard !Document.mutated("gltfBaseOnly") else { return }
        // the pictures count (each distinct one has one id); how a part without UVs wears them does not
        var same: [(key: (String, JSONObject?, JSONObject?), parts: [Int])] = []
        for (k, p) in mesh.enumerated() where k < doc.parts.count {
            guard doc.parts[k].raw[MaterialSource.key]?.string == "gltf", let g = p.material else { continue }
            let stem = (g.name ?? "").replacingOccurrences(of: #"(?:[ ._-]\d+|\(\d+\))$"#, with: "", options: .regularExpression)
                .trimmingCharacters(in: .whitespaces).lowercased()
            var o = doc.parts[k].matOverride; o?["name"] = nil
            if case .object(var t)? = o?["tex"], !Document.mutated("gltfLinkIgnoresMaps") { t["mode"] = nil; o?["tex"] = .object(t) } else { o?["tex"] = nil }
            let key = (stem, doc.parts[k].material, o)
            if let i = same.firstIndex(where: { $0.key == key }) { same[i].parts.append(k) } else { same.append((key, [k])) }
        }
        for s in same where s.parts.count > 1 {
            let id = "lg" + String(UInt32.random(in: 0 ... .max), radix: 36), name = doc.parts[s.parts[0]].matOverride?["name"]
            for k in s.parts {
                doc.parts[k].matLink = .string(id)
                if var o = doc.parts[k].matOverride { o["name"] = name; doc.parts[k].matOverride = o }
            }
        }
        guard !variants.isEmpty else { return }
        for k in doc.parts.indices where doc.parts[k].uid == nil { doc.parts[k].uid = "u" + String(UInt32.random(in: 0 ... .max), radix: 36) }
        let plain = lib.materials.first { $0.name == "Chrome Mirrored" }?.savedRecord
        var taken = Set<String>(), looks: [JSON] = []
        for (v, n) in variants.enumerated() {
            let entries = doc.parts.indices.map { k -> SavedLook.Part in
                let p = doc.parts[k]
                var w = GLTFWear(row: p.material, own: p.matOverride)
                if k < mesh.count, let g = mesh[k].variants[v] { w = dressed(g, uv: p.mesh?.uv != nil) }
                return SavedLook.Part(uid: p.uid, name: p.name ?? "part", mat: w.row ?? plain, matOverride: w.own, visible: true)
            }
            var look = SavedLook(name: Self.free(n, &taken), parts: entries)
            look.from = "gltf"
            looks.append(look.json)
        }
        doc.scene["looks"] = .array(looks)
        if !textures.isEmpty { doc.scene["textures"] = .array(textures) }
    }

    /// `n`, or `n 2`, `n 3`, … when it is taken.
    static func free(_ n: String, _ taken: inout Set<String>) -> String {
        var name = n, k = 2
        while !taken.insert(name).inserted { name = "\(n) \(k)"; k += 1 }
        return name
    }
}

extension SceneSource {
    /// A glTF's cameras as saved Views, its lights as the rig, its studio's strength; `s`, `c`: normalize's placement.
    static func gltfScene(_ doc: RendreDocument, _ x: GLTFExtras, s: Double, c: SIMD3<Double>) {
        guard !Document.mutated("gltfBaseOnly") else { return }
        let b = LightRig.Bounds.of(doc)
        let views = x.cameras.map { cam -> JSON in
            // the orbit turns about the point nearest the model on the camera's line
            let p = (cam.pos - c) * s, to = b.c - p, along = simd_dot(to, cam.dir)
            let d = cam.distance > 0 ? cam.distance * s : along > 0.05 * b.r ? along : max(0.05 * b.r, simd_length(to))
            func r6(_ v: SIMD3<Double>) -> SIMD3<Double> { (v * 1e6).rounded(.toNearestOrAwayFromZero) / 1e6 }
            var v = ShotPreset.view(cam.name, CameraView(pos: r6(p), tgt: r6(p + cam.dir * d), fov: (cam.fovDegrees * 1e4).rounded() / 1e4))
            v.from = "gltf"
            return docJSON(v.json)
        }
        if !views.isEmpty { doc.customShots = .array(views) }
        doc.importLights = x.lights.map { ImportedLight(sun: $0.sun, pos: ($0.pos - c) * s, dir: $0.dir, color: $0.color, power: $0.power, radius: $0.radius * s, off: $0.off) }
        placeLights(doc, environment: x.environment)
        doc.importEnvironment = doc.importLights.isEmpty ? nil : x.environment ?? LightRig.importEnvDim
    }

    /// The imported lights as the scene's rig, in the bounds of all it shows, and the studio dimmed under them.
    @discardableResult static func placeLights(_ doc: RendreDocument, environment: Double?) -> Bool {
        let rig = LightRig.imported(doc.importLights, LightRig.Bounds.of(doc), mm: doc.mmPerUnit ?? ImportScale.stageMMPerUnit)
        guard !rig.isEmpty else { return false }
        doc.lights = LightRig.json(rig)
        var e = doc.environment ?? RendreEnvironment()
        if doc.scene[RigState.beforeKey] == nil { doc.scene[RigState.beforeKey] = .num(e.intensity ?? 1) }
        e.intensity = environment ?? LightRig.importEnvDim
        doc.environment = e
        return true
    }

    /// The incoming looks, views and lights joined to the scene (rtGltfScene): a fresh import takes the place of the last
    /// file's, never of the person's own; an appended one adds its looks and views, and its lights only to a scene without a rig. `dx`: how far the
    /// append moved the model. Returns what came, in words.
    static func mergeExtras(into cur: RendreDocument, from incoming: RendreDocument, append: Bool, dx: Double) -> [String] {
        var words: [String] = []
        func count(_ n: Int, _ w: String) { if n > 0 { words.append("\(n) \(w)\(n == 1 ? "" : "s")") } }
        let looks = incoming.scene["looks"]?.array ?? [], stood = cur.scene["looks"]?.array ?? []
        let have = append ? stood : stood.filter { $0.object?["from"]?.string != "gltf" }
        count(looks.count, "look")
        if !looks.isEmpty || have.count != stood.count {
            var taken = Set(have.compactMap { $0.object?["name"]?.string })
            cur.scene["looks"] = .array(have + looks.map { j in
                guard case .object(var o) = j else { return j }
                o["name"] = .string(GLTFDresser.free(o["name"]?.string ?? "Look", &taken)); return .object(o)
            })
        }
        let had = cur.customShots?.array ?? [], keep = append ? had : had.filter { $0.object?["from"]?.string != "gltf" }
        let views = (incoming.customShots?.array ?? []).map { j -> JSON in
            guard dx != 0, case .object(var o) = j, var cam = o["cam"]?.object else { return j }
            for k in ["pos", "tgt"] { if var p = cam[k]?.doubles, p.count == 3 { p[0] += dx; cam[k] = .array(p.map { .num($0) }) } }
            o["cam"] = .object(cam); return .object(o)
        }
        count(views.count, "view")
        if !views.isEmpty || keep.count != had.count { cur.customShots = .array(keep + views) }
        if !incoming.importLights.isEmpty, !(append && !(cur.lights?.array ?? []).isEmpty) {
            cur.importLights = incoming.importLights.map { var l = $0; l.pos.x += dx; return l }
            if placeLights(cur, environment: incoming.importEnvironment) { count(cur.lights?.array?.count ?? 0, "light") }
        }
        return words
    }
}
