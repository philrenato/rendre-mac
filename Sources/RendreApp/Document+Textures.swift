import AppKit
import UniformTypeIdentifiers
import RendreScene
import RendreShared

/// Image textures (the web's r398): a picture on a part's material, times its color, on the part's UVs or projected
/// from the sides. The library grows by one 1024² layer per picture; a material points at an entry by id. A material
/// may also point a roughness map (`tex.rough`: green scales Rough, blue scales Metal when `tex.metal`) and a
/// tangent-space normal map (`tex.normal`) at entries; both ride the image's UVs, Repeat and Flip.
extension Document {
    /// What Image › Choose… answers in a script run.
    nonisolated(unsafe) static var scriptImageURL: URL?

    func wireImageEditing(_ me: MaterialEditor, _ vp: Viewport) {
        me.imageInfo = { [weak self] id in
            guard let e = self?.textures.first(where: { $0.id == id }) else { return nil }
            return (e.name, TextureLibrary.bytes(dataURL: e.data).flatMap { NSImage(data: $0) })
        }
        me.partHasUV = { [weak self] in
            guard let self, self.editorPart >= 0, self.editorPart < self.partHasUV.count else { return false }
            return self.partHasUV[self.editorPart]
        }
        me.onChooseImage = { [weak self] slot in self?.chooseImage(slot) }
    }

    /// Material › Choose Image…: a picture for the part the editor shows (else the selected part). `slot` "rough" or
    /// "normal" chooses that map instead.
    @objc func chooseImage(_ sender: Any?) {
        let slot = (sender as? String).flatMap { MapSlot(rawValue: $0) } ?? .image
        guard let vp = viewport, vp.renderer != nil else { return }
        let pi = editorPart >= 0 ? editorPart : vp.selectedPart
        guard pi >= 0 else { vp.flash("Click a part first, then choose its image.", seconds: 4); return }
        if let u = Self.scriptImageURL { if !Self.mutated("imageChooseIgnored") { applyImage(u, to: pi, slot: slot) }; return }
        guard let w = window else { return }
        let p = NSOpenPanel()
        p.allowedContentTypes = Viewport.imageExtensions.compactMap { UTType(filenameExtension: $0) }
        p.message = slot.message
        p.beginSheetModal(for: w) { [weak self] r in
            MainActor.assumeIsolated { if r == .OK, let u = p.url { self?.applyImage(u, to: pi, slot: slot) } }
        }
    }

    /// A picture dropped on a part becomes its image; a render carrying Rendre data, a 2:1 panorama, or a drop on
    /// empty space keeps its old meaning.
    func imageDropped(_ u: URL, on pi: Int) -> Bool {
        guard pi >= 0, let d = try? Data(contentsOf: u, options: .alwaysMapped) else { return false }
        if u.pathExtension.lowercased() == "png", PNGText.entries(d).contains(where: { $0.key == "rendre-recipe" || $0.key == "rendre-afterimage" }) { return false }
        if let a = TextureLibrary.aspect(d), abs(a - 2) < 0.03 { return false }
        viewport?.selectedPart = pi
        selectionChanged(pi)
        applyImage(u, to: pi)
        return true
    }

    /// rtApplyImageToPart: the picture joins the library (once per distinct file), and the part's material takes it
    /// with base white, metal 0 and glass 0, so it shows as printed. One undo step.
    /// A map (`slot` rough or normal) only sets its own key; the image's color, metal and glass stay.
    func applyImage(_ u: URL, to pi: Int, slot: MapSlot = .image) {
        guard let vp = viewport, vp.renderer != nil, pi >= 0 else { return }
        let map = slot != .image && !Self.mutated("mapsAsColor")
        let known = textures.map { ($0.id, $0.data, $0.map) }
        // the picture lands only on the scene and the request it was asked for: a load or swap meanwhile, or a newer
        // picture for the same part and slot, leaves it out
        let scene = sceneGeneration, key = "\(pi)|\(slot.key)"
        imageSeq += 1
        let seq = imageSeq
        imageLatest[key] = seq
        // the read, decode, resample and mips run off the main thread; the stage keeps working meanwhile
        imageLoads += 1
        vp.showProgress("Reading \(u.lastPathComponent)…", fraction: 0.5)
        let me = Unchecked(self)
        DispatchQueue.global(qos: .userInitiated).async {
            var found: String?, made: TextureEntry?, failed = false
            if let d = try? Data(contentsOf: u), TextureLibrary.aspect(d) != nil {
                let url = TextureLibrary.dataURL(d)
                if let same = known.first(where: { $0.1 == url && $0.2 == map }) { found = same.0 }
                else { made = TextureLibrary.entry(id: TextureLibrary.newId(), name: u.lastPathComponent, data: url, map: map); failed = made == nil }
            } else { failed = true }
            let entry = Unchecked(made)
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    let doc = me.value
                    doc.imageLoads -= 1
                    doc.viewport?.showProgress(nil)
                    if failed { doc.viewport?.flash("Couldn’t read that image.", seconds: 4); return }
                    if !Self.mutated("imageLandsAnywhere") {
                        guard doc.viewport?.renderer != nil, doc.sceneGeneration == scene else {
                            doc.viewport?.flash("The scene changed while \(u.lastPathComponent) was read; it wasn’t applied.", seconds: 4); return
                        }
                        guard doc.imageLatest[key] == seq else { return }
                    }
                    doc.finishImage(found: found, made: entry.value, to: pi, slot: slot)
                }
            }
        }
    }

    /// applyImage's main-thread half: a new picture uploaded into matTex, then the part's material takes it.
    private func finishImage(found: String?, made: TextureEntry?, to pi: Int, slot: MapSlot) {
        guard let vp = viewport, let r = vp.renderer, pi >= 0, pi < r.scene.partCount else { return }
        let id: String
        if let found { id = found } else {
            guard let e = made else { return }
            do { try r.scene.replaceMatTex(textures + [e], device: r.k.ctx.device) } catch {
                vp.flash("Couldn’t upload that image: \(error)", seconds: 5); return
            }
            textures.append(e); textureIds = textures.map(\.id)
            id = e.id
        }
        guard var m = editableRecord(pi) else { return }
        let hasUV = pi < partHasUV.count && partHasUV[pi]
        let prev = m.sub("tex")
        var t: [String: JSONValue] = prev?.fields ?? [:]
        t["scale"] = .number(prev?.num("scale", 1) ?? 1)
        if prev == nil || slot == .image { t["mode"] = .string(hasUV ? "uv" : "box") }
        t["flip"] = .bool(prev.map { MatRecord.truthy($0["flip"]) } ?? false)
        t[slot.key] = .string(id)
        if slot == .rough { t["metal"] = nil }
        m.fields["tex"] = .object(t)
        if slot == .image { m.fields["base"] = .array([.number(1), .number(1), .number(1)]); m.fields["metallic"] = .number(0); m.fields["trans"] = .number(0) }
        let old = partMaterial(pi)
        var s = old
        if old.override == nil && isScene(old.libRow) { s.sceneRecord = m } else { s.override = m }
        commitPart(pi, s, from: old, actionName: slot.action)
        let name = pi < partNames.count ? partNames[pi] : "part"
        if slot == .image {
            vp.flash("Image on \(name)" + (hasUV ? "." : " — projected from the sides (the model has no UV layout)."), seconds: 2.6)
        } else {
            vp.flash("\(slot.title) on \(name)" + (hasUV ? "." : " — it shows once the part has UVs."), seconds: 2.6)
        }
    }
}

/// A material's pictures: the image (`tex.id`) and its maps, each a key in `tex`.
enum MapSlot: String {
    case image, rough, normal
    var key: String { self == .image ? "id" : rawValue }
    var title: String { self == .image ? "Image" : self == .rough ? "Roughness map" : "Normal map" }
    var action: String { self == .image ? "Apply Image" : "Apply \(title)" }
    var message: String {
        switch self {
        case .image: "A picture on this part’s material, times its color."
        case .rough: "A roughness map: light is rough, dark is glossy."
        case .normal: "A tangent-space normal map (OpenGL, green up)."
        }
    }
}
