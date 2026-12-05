import Foundation
import RendreDoc
import RendreScene
import RendreShared

/// What an imported file asks a part to wear: a 3DM layer or object color or render material, an OBJ .mtl entry, a USD
/// displayColor. `base` is linear; a color alone (`colorOnly`) says nothing about metal, roughness or transparency.
struct SourceMaterial: Sendable {
    var name: String?
    var base: SIMD3<Double>
    var metallic = 0.0, rough = 0.5, trans = 0.0
    var colorOnly = false
    /// The part key `matFrom`: "layer", "object", "mtl", "usd" ("gltf" and "template" are written elsewhere; "polareco" by PolarEco).
    var from: String
    /// map_Kd's picture, read beside the .mtl.
    var image: Data?, imageMime: String?, imageName: String?

    static func linear(_ c: Double) -> Double { c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4) }
    static func linear(_ c: SIMD3<Double>) -> SIMD3<Double> { SIMD3(linear(c.x), linear(c.y), linear(c.z)) }
}

/// The part key naming where an import's material came from; a hand-set material clears it.
enum MaterialSource {
    static let key = "matFrom"
    /// The words the parts list shows for each mark.
    static func words(_ from: String) -> String? {
        switch from {
        case "template": return "from your template"
        case "layer": return "from its Rhino layer"
        case "object": return "from its Rhino object"
        case "mtl": return "from the .mtl"
        case "gltf": return "from the glTF"
        case "usd": return "from the USD"
        case "polareco": return "from PolarEco"
        default: return nil
        }
    }

    /// The library rows a source is measured against: plain plastics, metals, paints, glass and rubber (no pattern,
    /// picture, medium, glow or ghost).
    static func pool(_ cat: MaterialCatalog) -> [Int] {
        let kinds: Set<String> = ["Plastic", "Metal", "Paint", "Glass", "Rubber"]
        return cat.library.materials.indices.filter { i in
            let m = cat.library.materials[i]
            guard i < cat.kindOf.count, kinds.contains(cat.kindOf[i]), m.base.count >= 3 else { return false }
            for k in ["marble", "woven", "grain", "grid", "mottle", "print", "medium", "tex", "phantom"] where MatRecord.truthy(m.fields[k]) { return false }
            return !(m.emisStr > 0)
        }
    }

    static func oklab(_ c: SIMD3<Double>) -> SIMD3<Double> {
        let r = min(1, max(0, c.x)), g = min(1, max(0, c.y)), b = min(1, max(0, c.z))
        let l = cbrt(0.4122214708 * r + 0.5363325363 * g + 0.0514459929 * b)
        let m = cbrt(0.2119034982 * r + 0.6806995451 * g + 0.1073969566 * b)
        let s = cbrt(0.0883024619 * r + 0.2817188376 * g + 0.6299787005 * b)
        return SIMD3(0.2104542553 * l + 0.7936177850 * m - 0.0040720468 * s,
                     1.9779984951 * l - 2.4285922050 * m + 0.4505937099 * s,
                     0.0259040371 * l + 0.7827717662 * m - 0.8086757660 * s)
    }

    /// The library row a source matches by measurement: OKLab distance at most 0.04, metal and transparency within
    /// 0.25, roughness within 0.15 (not compared for a color alone); the lowest score wins, the earlier row on a tie.
    static func nearest(_ s: SourceMaterial, _ cat: MaterialCatalog, pool: [Int]) -> Int? {
        let q = oklab(s.base)
        var best: Int?, bestScore = Double.infinity
        for i in pool {
            let m = cat.library.materials[i]
            let d = q - oklab(SIMD3(m.base[0], m.base[1], m.base[2]))
            let dE = (d * d).sum().squareRoot(), dm = abs(s.metallic - m.metallic), dt = abs(s.trans - m.trans), dr = abs(s.rough - m.rough)
            guard dE <= 0.04, dm <= 0.25, dt <= 0.25, s.colorOnly || dr <= 0.15 else { continue }
            let score = dE + 0.5 * (dm + dt) + (s.colorOnly ? 0 : 0.25 * dr)
            if score < bestScore { bestScore = score; best = i }
        }
        return best
    }

    /// The base an edited copy starts from: the kind the source reads as (Glass from transparency 0.5, Metal from metal
    /// 0.5, else Plastic), its row nearest in metal, transparency and (unless a color alone) roughness.
    static func baseRow(_ s: SourceMaterial, _ cat: MaterialCatalog, pool: [Int]) -> Int? {
        let kind = s.trans >= 0.5 ? "Glass" : s.metallic >= 0.5 ? "Metal" : "Plastic"
        var best: Int?, bestScore = Double.infinity
        for i in pool where cat.kindOf[i] == kind {
            let m = cat.library.materials[i]
            let score = abs(s.metallic - m.metallic) + abs(s.trans - m.trans) + (s.colorOnly ? 0 : abs(s.rough - m.rough))
            if score < bestScore { bestScore = score; best = i }
        }
        return best
    }

    /// The edited copy: the base row's record with the source's color (and, unless a color alone, its metal and
    /// roughness), named after the source.
    static func editedCopy(_ s: SourceMaterial, row: Int, _ cat: MaterialCatalog) -> JSONObject {
        var o = cat.library.materials[row].savedRecord
        o["isLibrary"] = nil; o["cat"] = nil
        o["name"] = .string(s.name.flatMap { $0.isEmpty ? nil : $0 } ?? cat.library.materials[row].name)
        o["base"] = .array([.num(round4(s.base.x)), .num(round4(s.base.y)), .num(round4(s.base.z))])
        if !s.colorOnly { o["metallic"] = .num(round4(s.metallic)); o["rough"] = .num(round4(max(0.02, min(1, s.rough)))) }
        return o
    }

    static func round4(_ v: Double) -> Double { (v * 10000).rounded() / 10000 }
}

/// Rules "part or layer name contains X → material Y", kept in Preferences and applied to every import (Rhino layer or
/// object names, OBJ groups, glTF nodes, ...). The first rule whose text the name holds, any case, wins.
enum MaterialTemplates {
    struct Rule: Equatable, Sendable { var match: String; var material: String }

    /// UserDefaults key holding the rules as a JSON array of {match, mat} (the web keeps the same array in localStorage
    /// under "rendre.materialTemplates").
    static let key = "materialTemplates"
    /// A script run's rules, so a script never reads or writes the user's.
    nonisolated(unsafe) static var script: [Rule]?
    static let changed = Notification.Name("RendreMaterialTemplatesChanged")

    static func decode(_ s: String?) -> [Rule] {
        guard let s, let a = try? JSONSerialization.jsonObject(with: Data(s.utf8)) as? [[String: Any]] else { return [] }
        return a.compactMap { d in
            guard let m = d["match"] as? String, let t = d["mat"] as? String else { return nil }
            return Rule(match: m, material: t)
        }
    }
    static func encode(_ rules: [Rule]) -> String {
        let a = rules.map { ["match": $0.match, "mat": $0.material] }
        return (try? JSONSerialization.data(withJSONObject: a, options: [.sortedKeys])).map { String(decoding: $0, as: UTF8.self) } ?? "[]"
    }

    static var rules: [Rule] {
        get { script ?? (TestScript.path != nil ? [] : decode(UserDefaults.standard.string(forKey: key))) }
        set {
            if script != nil || TestScript.path != nil { script = newValue } else { UserDefaults.standard.set(encode(newValue), forKey: key) }
            NotificationCenter.default.post(name: changed, object: nil)
        }
    }

    /// The library row the first matching rule names (by name, an alias, or any case).
    static func row(for names: [String], rules: [Rule], _ cat: MaterialCatalog) -> Int? {
        for r in rules {
            let t = r.match.trimmingCharacters(in: .whitespaces).lowercased()
            guard !t.isEmpty, names.contains(where: { $0.lowercased().contains(t) }), let i = cat.index(named: r.material) else { continue }
            return i
        }
        return nil
    }

    /// A part name as a rule's text: a trailing reuse number ("Body 2") dropped.
    static func matchText(_ name: String) -> String {
        guard let r = name.range(of: #" \d+$"#, options: .regularExpression), r.lowerBound > name.startIndex else { return name }
        return String(name[..<r.lowerBound])
    }

    /// `incoming` merged into `rules`: a rule with the same text (any case) takes the new material, the rest append.
    static func merged(_ rules: [Rule], with incoming: [Rule]) -> [Rule] {
        var out = rules
        for r in incoming {
            if let i = out.firstIndex(where: { $0.match.lowercased() == r.match.lowercased() }) { out[i].material = r.material }
            else { out.append(r) }
        }
        return out
    }
}

extension SceneSource {
    /// An import's parts dressed by the rules first, then by what the file asks for: a library row when one matches by
    /// measurement, else an edited copy of a base kind with the source's color. Each part so dressed carries matFrom.
    /// A rule matches the part's name, its layer, or its layer's full path ("Parent::Child").
    static func applySources(_ doc: RendreDocument, sources: [SourceMaterial?], layers: [String?], layerPaths: [String?] = [], rules: [Rule]) {
        guard !doc.parts.isEmpty, rules.count > 0 || sources.contains(where: { $0 != nil }),
              let lib = try? SharedData.materials(in: AppPaths.shared) else { return }
        let cat = MaterialCatalog(library: lib, aliases: try? SharedData.aliases(in: AppPaths.shared), kinds: try? SharedData.kinds(in: AppPaths.shared))
        let pool = MaterialSource.pool(cat)
        var textures = doc.scene["textures"]?.array ?? []
        for k in doc.parts.indices {
            var names = [doc.parts[k].name ?? ""] + (k < layers.count ? layers[k].map { [$0] } ?? [] : [])
            if k < layerPaths.count, let lp = layerPaths[k], !names.contains(lp) { names.append(lp) }
            if !Document.mutated("templateIgnored"), let i = MaterialTemplates.row(for: names, rules: rules, cat) {
                doc.parts[k].material = lib.materials[i].savedRecord
                doc.parts[k].matOverride = nil
                doc.parts[k].raw[MaterialSource.key] = .string("template")
                continue
            }
            guard k < sources.count, let s = sources[k], !Document.mutated("sourceColorIgnored") else { continue }
            if s.image == nil, let i = MaterialSource.nearest(s, cat, pool: pool) {
                doc.parts[k].material = lib.materials[i].savedRecord
            } else if let b = MaterialSource.baseRow(s, cat, pool: pool) {
                var o = MaterialSource.editedCopy(s, row: b, cat)
                if let img = s.image, let aspect = TextureLibrary.aspect(img) {
                    let data = TextureLibrary.dataURL(img, mime: s.imageMime)
                    let id = textures.first(where: { $0.object?["data"]?.string == data })?.object?["id"]?.string ?? {
                        let id = TextureLibrary.newId()
                        textures.append(TextureEntry(id: id, name: s.imageName ?? "texture", data: data, aspect: aspect, mips: [], map: false).json)
                        return id
                    }()
                    var t = JSONObject()
                    t["id"] = .string(id); t["scale"] = .num(1); t["mode"] = .string(doc.parts[k].mesh?.uv != nil ? "uv" : "box")
                    o["tex"] = .object(t)
                }
                doc.parts[k].material = lib.materials[b].savedRecord
                doc.parts[k].matOverride = o
            } else { continue }
            doc.parts[k].raw[MaterialSource.key] = .string(s.from)
        }
        if !textures.isEmpty { doc.scene["textures"] = .array(textures) }
    }
    typealias Rule = MaterialTemplates.Rule
}
