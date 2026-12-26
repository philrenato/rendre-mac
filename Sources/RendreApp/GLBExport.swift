import AppKit
import simd
import RendreDoc
import RendreScene

/// rtBuildSceneGLB: every visible part as a named, welded mesh in glTF meters (stage units × mm per unit / 1000), each
/// part's effective material in glTF metallic-roughness plus the KHR extensions, the camera as a node, and the studio
/// as a cited reference in asset.extras with the caveats listed.
extension Document {
    struct HandoffError: Error, CustomStringConvertible { let description: String }

    /// The web's CC0 sources for the photographic studios (RT_CC0_SOURCES).
    static let cc0Sources = ["ballroom": "dancing_hall", "photo-studio-sienna": "brown_photostudio_02",
                             "empty-cell": "small_empty_room_3", "snow-wood": "snowy_forest", "disused-warehouse": "empty_warehouse_01"]

    /// rtEnvProvenance.
    func environmentProvenance() -> [String: Any] {
        let slug = env.slug
        guard let e = EnvLibrary.shared.entry(slug) else {
            return ["slug": slug, "name": "(user-supplied image)", "url": NSNull(),
                    "license": "user-supplied — its license is the user’s to know; Rendre never redistributes it"]
        }
        let url = "https://renato.design/rendre-app/env/\(slug).hdr"
        if let src = Self.cc0Sources[slug] {
            return ["slug": slug, "name": e.name, "url": url, "license": "CC0 1.0 (Poly Haven) — https://polyhaven.com/a/\(src)"]
        }
        return ["slug": slug, "name": e.name, "url": slug == "studio" ? NSNull() : url,
                "license": "original procedural work by Phil Renato, used here in Rendre — attribution appreciated, not required"]
    }

    /// rtMatToGltf. `mm`: millimeters per stage unit; `thick`: the glass's own thickness in meters; `painted`: the color
    /// rides in COLOR_0, so the factor is white and the color under the paint goes to extras.
    nonisolated static func gltfMaterial(_ m: MatRecord, mm: Double, thick: Double = 0, painted: Bool = false) -> (mat: [String: Any], ext: [String: Any]) {
        let b = m.vec("base") ?? []
        func c(_ i: Int) -> Double { let v = MatRecord.at(b, i); return v.isNaN ? 0.5 : v }
        let base = [c(0), c(1), c(2)], ghost = m.num("phantom", 0) > 0 ? [m.num("frontOp", 0.08), m.num("edgeOp", 0.70), m.num("falloff", 3)] : nil
        // a shell's opacity averaged over the angles it is seen at
        let alpha = ghost.map { $0[0] + ($0[1] - $0[0]) * 2 / (($0[2] + 1) * ($0[2] + 2)) } ?? MatRecord.number(m["alpha"]) ?? 1
        // glass carries its color in the volume, so the base color holds only what the volume doesn't: white when all light passes,
        // and in between the share that leaves, (1-T)·b + T·b·color, equal to the color
        let T = min(1, max(0, m.num("trans", 0)))
        let pb = painted ? [1, 1, 1] : T > 0 ? base.map { T >= 1 ? 1 : $0 / ((1 - T) + T * min(1, max(0, $0))) } : base
        var mat: [String: Any] = ["name": m.string("name") ?? "material",
                                  "pbrMetallicRoughness": ["baseColorFactor": [pb[0], pb[1], pb[2], alpha],
                                                           "metallicFactor": m.num("metallic", 0), "roughnessFactor": MatRecord.number(m["rough"]) ?? 0.5]]
        var ext: [String: Any] = [:], extras: [String: Any] = [:]
        let ior = m.num("ior", 0), trans = m.num("trans", 0), coat = m.num("coat", 0), sheen = m.num("sheen", 0)
        let emisStr = m.num("emisStr", 0), aniso = m.num("aniso", 0), sss = m.num("sss", 0)
        if ior != 0, abs(ior - 1.5) > 1e-4 { ext["KHR_materials_ior"] = ["ior": ior] }
        if trans > 0 {
            let ab = m.num("absorb", 1)
            ext["KHR_materials_transmission"] = ["transmissionFactor": trans]
            ext["KHR_materials_volume"] = ["thicknessFactor": thick > 0 ? thick : mm / 1000, "attenuationColor": base.map { min(1, max(0, $0)) },
                                           "attenuationDistance": ab > 0 ? mm / (1000 * ab) : 1e9] as [String: Any]
        } else { mat["doubleSided"] = true }
        if coat > 0 { ext["KHR_materials_clearcoat"] = ["clearcoatFactor": coat, "clearcoatRoughnessFactor": m.num("coatRough", 0)] }
        if sheen > 0 { ext["KHR_materials_sheen"] = ["sheenColorFactor": [sheen, sheen, sheen], "sheenRoughnessFactor": 0.5] as [String: Any] }
        if emisStr > 0 {
            let e = m.vec("emis") ?? [], f = (0 ..< 3).map { i -> Double in let v = MatRecord.at(e, i); return v.isNaN ? 1 : v }
            let k = max(1, f.max()!), str = emisStr * k   // a factor stops at 1; the rest is strength
            mat["emissiveFactor"] = f.map { $0 / k }
            if str != 1 { ext["KHR_materials_emissive_strength"] = ["emissiveStrength": str] }
        }
        let film = m.num("thicknessNm", 0), abbe = m.num("abbe", 0), n1 = (ior != 0 ? ior : 1.5) - 1
        if film > 0.5 {
            ext["KHR_materials_iridescence"] = ["iridescenceFactor": 1, "iridescenceIor": m.num("filmIor", 1.4), "iridescenceThicknessMinimum": film, "iridescenceThicknessMaximum": film] as [String: Any]
        }
        let fire = abbe > 0 ? MaterialPack.abbeToDispersion(abbe, ior != 0 ? ior : nil) : m.num("dispersion", 0)
        if fire > 0, n1 > 1e-3 { ext["KHR_materials_dispersion"] = ["dispersion": 20 * fire / (5.51 * n1)] }   // 20 / Abbe
        if aniso > 0 { ext["KHR_materials_anisotropy"] = ["anisotropyStrength": aniso] }
        if alpha < 1 && !(trans > 0) { mat["alphaMode"] = "BLEND" }
        if sss > 0 { extras["rendre_sss"] = sss; extras["note"] = "subsurface amount — no ratified glTF home; approximate in your DCC" }
        if let ghost { extras["rendre_phantom"] = ghost }
        if painted { extras["rendre_paint_base"] = base }
        if !extras.isEmpty { mat["extras"] = extras }
        return (mat, ext)
    }

    nonisolated static let handoffCaveats = [
        "environment lighting is REFERENCED, not embedded — fetch the .hdr at extras.environment.url and apply rotation/intensity/height from extras.environment",
        "the infinite floor is analytic in Rendre and stays behind — add a ground plane in your DCC",
        "hidden parts were not exported",
        "subsurface (sss) has no ratified glTF extension — nonzero values ride on each material’s extras.rendre_sss",
        "Rendre sheen is a scalar — exported as a gray sheenColorFactor",
        "anisotropy uses KHR_materials_anisotropy — Blender 4.x reads it, Rhino currently ignores it",
        "procedural marble/stone, woven-cloth, wood grain, grid, mottle and 3D-print patterns are NOT exported — a patterned part’s baseColorFactor is its average color only",
        "an authored grain axis (Woven’s thread direction, Aniso’s brushed streak) is NOT exported",
        "procedural bump is computed by world position at render time and is NOT exported",
        "gem fire is KHR_materials_dispersion and a thin film KHR_materials_iridescence — an app that reads neither shows plain glass or metal",
        "glass carries its color in KHR_materials_volume; its base color is white, or it would be tinted twice",
        "models that were IMPORTED into the Rendre stage were auto-uniform-scaled there — their original units did not survive; other parts are true size",
        "Looks are KHR_materials_variants: materials only, a part a Look hides stays shown",
        "rig lights are point lights; a disk’s size rides on extras.rendre_radius_m, its Breakup pattern stays behind",
        "painted color is COLOR_0 over a white base color; the color under the paint rides on extras.rendre_paint_base",
        "a see-through shell is an even opacity; how it changes with angle rides on extras.rendre_phantom",
        "this is a mesh hand-off for extending the work elsewhere — the re-editable scene file is the .rendre save",
    ]

    /// Writes the hand-off GLB; returns the parts it holds.
    func writeHandoffGLB(to url: URL) throws -> Int {
        guard let cam = viewport?.camera else { throw HandoffError(description: "Nothing on the stage to hand off.") }
        let doc = try RendreDocument.load(data: data(ofType: DocumentTypes.rendre))
        let S = Float(mmPerUnit / 1000)
        let imports = doc.parts.filter { $0.src == "import" }
        var live = imports.indices.filter { imports[$0].mesh.map { $0.positions.values.count >= 9 } ?? false && isPartVisible($0) }
        if Self.mutated("glbDropLastPart"), !live.isEmpty { live.removeLast() }
        guard !live.isEmpty else { throw HandoffError(description: "Nothing visible to hand off — import a model first.") }

        // equal records are one glTF material
        var matIndex: [Data: Int] = [:], materials: [[String: Any]] = [], extUsed = Set<String>()
        func materialIndex(_ rec: MatRecord, thick: Double, painted: Bool) throws -> Int {
            var (mat, ext) = Self.gltfMaterial(rec, mm: mmPerUnit, thick: thick, painted: painted)
            if !ext.isEmpty { mat["extensions"] = ext }
            let key = try JSONSerialization.data(withJSONObject: mat, options: .sortedKeys)
            if let i = matIndex[key] { return i }
            matIndex[key] = materials.count; extUsed.formUnion(ext.keys); materials.append(mat)
            return materials.count - 1
        }
        let plain = MatRecord(fields: [:])
        // what each Look puts on each part
        let worn: [[Int: MatRecord]] = looks.map { l in
            Dictionary(uniqueKeysWithValues: lookTargets(l).compactMap { t in
                let m = lookMaterial(t.entry, for: t.part)
                return (m.override ?? effectiveRecordOfRow(m.libRow)).map { (t.part, $0) }
            })
        }

        var bin = Data(), views: [[String: Any]] = [], accessors: [[String: Any]] = [], meshes: [[String: Any]] = [], nodes: [[String: Any]] = []
        func push(_ d: Data, target: Int) -> Int {
            views.append(["buffer": 0, "byteOffset": bin.count, "byteLength": d.count, "target": target])
            bin.append(d)
            while bin.count % 4 != 0 { bin.append(0) }
            return views.count - 1
        }
        for pi in live {
            let m = imports[pi].mesh!
            let P = m.positions.values, N = m.resolvedNormals
            let nT = P.count / 9
            // weld on quantized position + normal, as the web does
            struct Key: Hashable { let x, y, z, a, b, c: Int32; var paint = SIMD4<Int32>(repeating: 0) }
            var index: [Key: UInt32] = [:], V: [Float] = [], NN: [Float] = [], C: [Float] = []
            let rec = effectiveRecord(pi) ?? plain, paint = Self.readPaint(imports[pi].raw[Self.paintKey])
            let bc = rec.vec("base") ?? [], base = (0 ..< 3).map { i -> Float in let v = MatRecord.at(bc, i); return v.isNaN ? 0.5 : Float(v) }
            // a see-through material reads COLOR_0's alpha as its opacity
            let see = rec.num("phantom", 0) > 0 || (rec.num("alpha", 1) < 1 && !(rec.num("trans", 0) > 0))
            var idx = [UInt32](repeating: 0, count: nT * 3)
            V.reserveCapacity(P.count / 3); NN.reserveCapacity(P.count / 3)
            for c in 0 ..< nT * 3 {
                let o = c * 3
                let x = P[o] * S, y = P[o + 1] * S, z = P[o + 2] * S
                var color: SIMD4<Float>?
                if let paint {   // paint over the part's color; how much of it is paint rides in alpha
                    let f = paint[c / 3], q = (c % 3) * 4, w = f.map { min(1, max(0, $0[q + 3])) } ?? 0
                    func over(_ j: Int) -> Float { base[j] * (1 - w) + (f?[q + j] ?? 0) * w }
                    color = SIMD4(over(0), over(1), over(2), see ? 1 : w)
                }
                var k = Key(x: Int32((x * 2e5).rounded()), y: Int32((y * 2e5).rounded()), z: Int32((z * 2e5).rounded()),
                            a: Int32((N[o] * 500).rounded()), b: Int32((N[o + 1] * 500).rounded()), c: Int32((N[o + 2] * 500).rounded()))
                if let q = color { k.paint = SIMD4<Int32>((q * 1000).rounded(.toNearestOrAwayFromZero)) }
                if let i = index[k] { idx[c] = i } else {
                    let i = UInt32(V.count / 3); index[k] = i; idx[c] = i
                    V += [x, y, z]; NN += [N[o], N[o + 1], N[o + 2]]
                    if let q = color { C += [q.x, q.y, q.z, q.w] }
                }
            }
            var mn = [Float](repeating: .infinity, count: 3), mx = [Float](repeating: -.infinity, count: 3)
            var i = 0
            while i < V.count { for a in 0 ..< 3 { mn[a] = min(mn[a], V[i + a]); mx[a] = max(mx[a], V[i + a]) }; i += 3 }
            let vi = push(idx.withUnsafeBytes { Data($0) }, target: 34963)
            let vp = push(V.withUnsafeBytes { Data($0) }, target: 34962)
            let vn = push(NN.withUnsafeBytes { Data($0) }, target: 34962)
            accessors.append(["bufferView": vi, "componentType": 5125, "count": idx.count, "type": "SCALAR"])
            accessors.append(["bufferView": vp, "componentType": 5126, "count": V.count / 3, "type": "VEC3", "min": mn.map(Double.init), "max": mx.map(Double.init)])
            accessors.append(["bufferView": vn, "componentType": 5126, "count": NN.count / 3, "type": "VEC3"])
            let a0 = accessors.count - 3
            var attributes = ["POSITION": a0 + 1, "NORMAL": a0 + 2]
            if !C.isEmpty {
                accessors.append(["bufferView": push(C.withUnsafeBytes { Data($0) }, target: 34962), "componentType": 5126, "count": C.count / 4, "type": "VEC4"])
                attributes["COLOR_0"] = accessors.count - 1
            }
            let thick = max(1e-6, Double(min(mx[0] - mn[0], mx[1] - mn[1], mx[2] - mn[2])))
            var prim: [String: Any] = ["attributes": attributes, "indices": a0, "material": try materialIndex(rec, thick: thick, painted: paint != nil)]
            var maps: [(material: Int, variants: [Int])] = []
            for (li, w) in worn.enumerated() {
                guard let r = w[pi] else { continue }
                let k = try materialIndex(r, thick: thick, painted: paint != nil)
                if let i = maps.firstIndex(where: { $0.material == k }) { maps[i].variants.append(li) } else { maps.append((k, [li])) }
            }
            if !maps.isEmpty { prim["extensions"] = ["KHR_materials_variants": ["mappings": maps.map { ["material": $0.material, "variants": $0.variants] as [String: Any] }]] }
            let name = imports[pi].name ?? (pi < partNames.count ? partNames[pi] : "part \(pi + 1)")
            meshes.append(["name": name, "primitives": [prim]])
            nodes.append(["name": name, "mesh": meshes.count - 1])
        }

        // the cameras, the one on screen and each saved View: Y-up, right-handed, looking down −Z (three.js lookAt with up +Y)
        let s = Double(S)
        func scaled(_ v: SIMD3<Double>) -> [Double] { [v.x * s, v.y * s, v.z * s] }
        var cameras: [[String: Any]] = []
        func addCamera(_ name: String, _ v: CameraView) {
            let zf = simd_normalize(v.pos - v.tgt)
            var side = simd_cross(SIMD3<Double>(0, 1, 0), zf)
            if simd_length(side) < 1e-9 { side = SIMD3(1, 0, 0) }
            let xf = simd_normalize(side), q = simd_quatd(simd_double3x3(columns: (xf, simd_cross(zf, xf), zf)))
            nodes.append(["name": name, "camera": cameras.count, "translation": scaled(v.pos), "rotation": [q.imag.x, q.imag.y, q.imag.z, q.real],
                          "extras": ["look_at_m": scaled(v.tgt)]])
            cameras.append(["type": "perspective", "perspective": ["yfov": v.fov * .pi / 180, "znear": 0.001, "zfar": 1000]])
        }
        let here = CameraView(cam)
        addCamera("Rendre camera", here)
        for v in cameraViews {
            guard let c = v.cam, simd_length(c.pos - here.pos) + simd_length(c.tgt - here.tgt) + abs(c.fov - here.fov) > 1e-5, simd_length(c.pos - c.tgt) > 1e-9 else { continue }
            addCamera(v.name, c)
        }
        // the rig: a disk of radiance L and area A gives L·A candela along its axis; its size and an off light's strength ride in extras
        let bounds = lightBounds()
        let rig = lights.enumerated().map { i, l -> [String: Any] in
            let R = LightRig.diskRadius(l, bounds) * s, cd = l.intensity * LightRig.lightScale * .pi * R * R
            nodes.append(["name": "Light \(i + 1)", "translation": scaled(LightRig.shownPos(l, bounds, floorY: lightFloorY)),
                          "extensions": ["KHR_lights_punctual": ["light": i]]])
            var extras = ["rendre_radius_m": R]
            if !l.on { extras["rendre_off_cd"] = cd }
            return ["type": "point", "name": "Light \(i + 1)", "color": l.color.map { min(1, max(0, $0)) }, "intensity": l.on ? cd : 0, "extras": extras]
        }
        var rootExt: [String: Any] = [:]
        if !rig.isEmpty { rootExt["KHR_lights_punctual"] = ["lights": rig] }
        if !looks.isEmpty { rootExt["KHR_materials_variants"] = ["variants": looks.map { ["name": $0.name] }] }
        extUsed.formUnion(rootExt.keys)
        var envRef = environmentProvenance()
        envRef["rotation_deg"] = (env.rot.truncatingRemainder(dividingBy: 360) * 100).rounded() / 100
        envRef["intensity"] = env.intensity; envRef["height"] = env.height; envRef["background_visible"] = env.visible
        var gltf: [String: Any] = [
            "asset": ["version": "2.0", "generator": "RENDRE — renato.design", "extras": [
                "trademark": "RENDRE™ is a mark of Phil Renato. Ideas and source may travel; the names may not.",
                "license": "Your exported model is yours. Rendre itself is MIT-licensed research software — https://renato.design/rendre-app/LICENSE.txt",
                "units": "meters (1 stage unit = \(String(format: "%.4f", mmPerUnit)) mm; \(mmSource))",
                "environment": envRef,
                "render_settings": ["exposure": lookExposure ?? 1, "bounces": lookBounces ?? 2],
                "caveats": Self.handoffCaveats, "round_trip": 1]],
            "scene": 0, "scenes": [["name": "Rendre scene", "nodes": Array(nodes.indices)]],
            "nodes": nodes, "meshes": meshes, "materials": materials,
            "cameras": cameras,
            "buffers": [["byteLength": bin.count]], "bufferViews": views, "accessors": accessors,
        ]
        if !rootExt.isEmpty { gltf["extensions"] = rootExt }
        if !extUsed.isEmpty { gltf["extensionsUsed"] = extUsed.sorted() }
        var json = try JSONSerialization.data(withJSONObject: gltf, options: [.sortedKeys, .withoutEscapingSlashes])
        while json.count % 4 != 0 { json.append(0x20) }
        var out = Data()
        func u32(_ v: Int) { var x = UInt32(v).littleEndian; withUnsafeBytes(of: &x) { out.append(contentsOf: $0) } }
        u32(0x4654_6C67); u32(2); u32(12 + 8 + json.count + 8 + bin.count)
        u32(json.count); u32(0x4E4F_534A); out.append(json)
        u32(bin.count); u32(0x004E_4942); out.append(bin)
        try out.write(to: url, options: .atomic)
        return live.count
    }
}
