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

    /// rtMatToGltf.
    static func gltfMaterial(_ m: MatRecord) -> (mat: [String: Any], ext: [String: Any]) {
        let b = m.vec("base") ?? []
        func c(_ i: Int) -> Double { let v = MatRecord.at(b, i); return v.isNaN ? 0.5 : v }
        let alpha = MatRecord.number(m["alpha"]) ?? 1
        var mat: [String: Any] = ["name": m.string("name") ?? "material",
                                  "pbrMetallicRoughness": ["baseColorFactor": [c(0), c(1), c(2), alpha],
                                                           "metallicFactor": m.num("metallic", 0), "roughnessFactor": MatRecord.number(m["rough"]) ?? 0.5]]
        var ext: [String: Any] = [:]
        let ior = m.num("ior", 0), trans = m.num("trans", 0), coat = m.num("coat", 0), sheen = m.num("sheen", 0)
        let emisStr = m.num("emisStr", 0), aniso = m.num("aniso", 0), sss = m.num("sss", 0)
        if ior != 0, abs(ior - 1.5) > 1e-4 { ext["KHR_materials_ior"] = ["ior": ior] }
        if trans > 0 { ext["KHR_materials_transmission"] = ["transmissionFactor": trans] }
        if coat > 0 { ext["KHR_materials_clearcoat"] = ["clearcoatFactor": coat, "clearcoatRoughnessFactor": m.num("coatRough", 0)] }
        if sheen > 0 { ext["KHR_materials_sheen"] = ["sheenColorFactor": [sheen, sheen, sheen], "sheenRoughnessFactor": 0.5] }
        if emisStr > 0 {
            let e = m.vec("emis") ?? []
            mat["emissiveFactor"] = (0 ..< 3).map { i -> Double in let v = MatRecord.at(e, i); return v.isNaN ? 1 : min(1, v) }
            if emisStr != 1 { ext["KHR_materials_emissive_strength"] = ["emissiveStrength": emisStr] }
        }
        if aniso > 0 { ext["KHR_materials_anisotropy"] = ["anisotropyStrength": aniso] }
        if alpha < 1 && !(trans > 0) { mat["alphaMode"] = "BLEND" }
        if sss > 0 { mat["extras"] = ["rendre_sss": sss, "note": "subsurface amount — no ratified glTF home; approximate in your DCC"] }
        return (mat, ext)
    }

    static let handoffCaveats = [
        "environment lighting is REFERENCED, not embedded — fetch the .hdr at extras.environment.url and apply rotation/intensity/height from extras.environment",
        "the infinite floor is analytic in Rendre and stays behind — add a ground plane in your DCC",
        "hidden parts were not exported",
        "subsurface (sss) has no ratified glTF extension — nonzero values ride on each material’s extras.rendre_sss",
        "Rendre sheen is a scalar — exported as a gray sheenColorFactor",
        "anisotropy uses KHR_materials_anisotropy — Blender 4.x reads it, Rhino currently ignores it",
        "procedural marble/stone, woven-cloth, wood grain, grid, mottle and 3D-print patterns are NOT exported — a patterned part’s baseColorFactor is its average color only",
        "an authored grain axis (Woven’s thread direction, Aniso’s brushed streak) is NOT exported",
        "procedural bump is computed by world position at render time and is NOT exported",
        "spectral dispersion (gem fire) has no ratified glTF extension and is not exported",
        "models that were IMPORTED into the Rendre stage were auto-uniform-scaled there — their original units did not survive; other parts are true size",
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

        var matIndex: [String: Int] = [:], materials: [[String: Any]] = [], extUsed = Set<String>()
        func materialKey(_ pi: Int) -> String { let pm = partMaterial(pi); return pm.override != nil ? "o\(pi)" : "r\(pm.libRow)" }
        for pi in live where matIndex[materialKey(pi)] == nil {
            matIndex[materialKey(pi)] = materials.count
            var (mat, ext) = Self.gltfMaterial(effectiveRecord(pi) ?? MatRecord(fields: [:]))
            if !ext.isEmpty { mat["extensions"] = ext; extUsed.formUnion(ext.keys) }
            materials.append(mat)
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
            struct Key: Hashable { let x, y, z, a, b, c: Int32 }
            var index: [Key: UInt32] = [:], V: [Float] = [], NN: [Float] = []
            var idx = [UInt32](repeating: 0, count: nT * 3)
            V.reserveCapacity(P.count / 3); NN.reserveCapacity(P.count / 3)
            for c in 0 ..< nT * 3 {
                let o = c * 3
                let x = P[o] * S, y = P[o + 1] * S, z = P[o + 2] * S
                let k = Key(x: Int32((x * 2e5).rounded()), y: Int32((y * 2e5).rounded()), z: Int32((z * 2e5).rounded()),
                            a: Int32((N[o] * 500).rounded()), b: Int32((N[o + 1] * 500).rounded()), c: Int32((N[o + 2] * 500).rounded()))
                if let i = index[k] { idx[c] = i } else {
                    let i = UInt32(V.count / 3); index[k] = i; idx[c] = i
                    V += [x, y, z]; NN += [N[o], N[o + 1], N[o + 2]]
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
            let name = imports[pi].name ?? (pi < partNames.count ? partNames[pi] : "part \(pi + 1)")
            meshes.append(["name": name, "primitives": [["attributes": ["POSITION": a0 + 1, "NORMAL": a0 + 2], "indices": a0,
                                                          "material": matIndex[materialKey(pi)]!]]])
            nodes.append(["name": name, "mesh": meshes.count - 1])
        }

        // the camera: Y-up, right-handed, looking down −Z (three.js lookAt with up +Y)
        let p = cam.position, t = cam.target
        let zf = simd_normalize(p - t), xf = simd_normalize(simd_cross(SIMD3<Double>(0, 1, 0), zf)), yf = simd_cross(zf, xf)
        let q = simd_quatd(simd_double3x3(columns: (xf, yf, zf)))
        let s = Double(S)
        nodes.append(["name": "Rendre camera", "camera": 0, "translation": [p.x * s, p.y * s, p.z * s],
                      "rotation": [q.imag.x, q.imag.y, q.imag.z, q.real], "extras": ["look_at_m": [t.x * s, t.y * s, t.z * s]]])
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
                "caveats": Self.handoffCaveats]],
            "scene": 0, "scenes": [["name": "Rendre scene", "nodes": Array(nodes.indices)]],
            "nodes": nodes, "meshes": meshes, "materials": materials,
            "cameras": [["type": "perspective", "perspective": ["yfov": cam.fovDegrees * .pi / 180, "znear": 0.001, "zfar": 1000]]],
            "buffers": [["byteLength": bin.count]], "bufferViews": views, "accessors": accessors,
        ]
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
