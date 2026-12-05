import AppKit
import UniformTypeIdentifiers
import RendreDoc
import RendreScene
import RendreShared

/// Files in and out of one window, as the web's render room does it: Load scene… and a drop land on this stage (one
/// undo step each), a render PNG carries its recipe (rtBuildRecipe / rtRestoreFromPng) and asks between AfterImage
/// and the scene when it holds both (rtShowAiChooser), Copy share link writes the web's `#rs=` URL
/// (buildRtShareLink), and the background color is the look's bgColor (#rtBgColor).
extension Document {
    /// A script run's answer to Load Scene…'s open panel.
    nonisolated(unsafe) static var scriptLoadURL: URL?
    /// The web edition a share link opens in.
    static let shareBase = "https://renato.design/rendre-app/"
    /// buildRtShareLink's budgets: geometry drops past the first, the link is refused past the second.
    static let shareGeometryBudget = 28_000, shareLinkLimit = 32_000
    /// rtBuildRecipe's budget for a recipe PNG (RT_RECIPE_GEOM_BUDGET). At 3 MB a ten-link chain
    /// (96k triangles) reopened from its own render as ten empty parts; a PNG text chunk has no practical limit.
    static let recipeGeometryBudget = 48_000_000

    /// Where Copy Share Link writes: the general pasteboard, a private one in a script run.
    static var sharePasteboard: NSPasteboard {
        TestScript.path != nil ? NSPasteboard(name: NSPasteboard.Name("design.renato.rendre.test-share")) : .general
    }

    static var appVersionLabel: String {
        (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String).map { "Rendre for Mac " + $0 } ?? "Rendre for Mac"
    }

    // MARK: Load scene, drops

    @objc func loadScene(_ sender: Any?) {
        guard canSwapScene, let w = window else { return }
        if let u = Self.scriptLoadURL { openInPlace(u); return }
        let p = NSOpenPanel()
        p.allowedContentTypes = [UTType(filenameExtension: "rendre"), .json].compactMap { $0 }
        p.message = "The scene replaces what’s on the stage; Undo puts it back."
        p.beginSheetModal(for: w) { [weak self] r in
            MainActor.assumeIsolated { if r == .OK, let u = p.url { self?.openInPlace(u) } }
        }
    }

    /// A file brought to this window: a model imports as Import… does; a scene or a movie's recipe replaces the stage;
    /// a render PNG restores its recipe or opens AfterImage. Each scene change is one undo step.
    func openInPlace(_ u: URL) {
        if Self.mutated("dropOpensWindow") { NSDocumentController.shared.openDocument(withContentsOf: u, display: true) { _, _, _ in }; return }
        let ext = u.pathExtension.lowercased()
        if SceneSource.meshExtensions.contains(ext) { importFile(u); return }
        if ext == "png" { openPNG(u); return }
        if Viewport.imageExtensions.contains(ext) { viewport?.flash("Drop a picture on a part to put it on that part’s material.", seconds: 4); return }
        guard canSwapScene else { return }
        do {
            let next = try SceneSource.document(from: u)
            let msg: String
            if SceneSource.movieExtensions.contains(ext) {
                let n = next.keys?.array?.count ?? 0
                msg = "Reproduced this movie’s keyed scene — \(n) key\(n == 1 ? "" : "s") ready."
            } else {
                let n = next.parts.filter { $0.src == "import" }.count
                msg = "Loaded \(u.lastPathComponent) — \(n) part\(n == 1 ? "" : "s")."
            }
            swapScene(to: next, actionName: "Load Scene", message: msg)
        } catch {
            viewport?.flash("Couldn’t read that scene: \(error)", seconds: 6)
        }
    }

    // MARK: recipe PNGs

    /// The web's drop of a PNG: both payloads ask, AfterImage alone opens the retouch window, a recipe alone rebuilds the scene.
    func openPNG(_ u: URL) {
        guard let d = try? Data(contentsOf: u, options: .alwaysMapped) else { viewport?.flash("Couldn’t read \(u.lastPathComponent).", seconds: 5); return }
        let t = PNGText.entries(d)
        let ai = t.contains { $0.key == "rendre-afterimage" }, recipe = t.first { $0.key == "rendre-recipe" }?.text
        switch (ai, recipe) {
        case (true, let r?): chooseAfterImageOrScene(u, r)
        case (true, nil): AfterImageRetouch.open(u, from: window)
        case (false, let r?): restoreRecipe(r)
        default: viewport?.flash("\(u.lastPathComponent) carries no Rendre recipe or AfterImage light data.", seconds: 6)
        }
    }

    /// #aiChooserDlg.
    private func chooseAfterImageOrScene(_ u: URL, _ recipe: String) {
        guard let w = window else { return }
        let a = NSAlert()
        a.messageText = "This render carries two things"
        a.informativeText = "It has a quick per-light remix and its whole scene recipe (model, materials, camera, lighting). Which do you want?"
        a.addButton(withTitle: "Remix lights (AfterImage)")
        a.addButton(withTitle: "Reopen full scene in Rendre")
        a.addButton(withTitle: "Cancel")
        a.beginSheetModal(for: w) { [weak self] r in
            MainActor.assumeIsolated {
                if r == .alertFirstButtonReturn { AfterImageRetouch.open(u, from: self?.window) }
                else if r == .alertSecondButtonReturn { self?.restoreRecipe(recipe) }
            }
        }
    }

    /// rtRestoreFromPng: the recipe's scene with its camera, exposure, bloom, chromatic aberration and image style.
    func restoreRecipe(_ gz: String) {
        guard canSwapScene else { return }
        guard let z = AfterImage.unb64url(gz), let js = try? MovieRecipe.gunzip(z), case .object(let s)? = try? JSONCodec.parse(js) else {
            viewport?.flash("This image carries a Rendre recipe, but it could not be read (corrupt).", seconds: 6); return
        }
        guard case .object(var scene)? = s["rendre"] else { viewport?.flash("This image’s recipe holds no render scene.", seconds: 6); return }
        let rc = s["_recipe"]?.object ?? JSONObject()
        var look = scene["look"]?.object ?? JSONObject()
        if let c = rc["cam"]?.object, let pos = c["pos"] {
            var cam = look["cam"]?.object ?? JSONObject()
            cam["pos"] = pos; cam["tgt"] = c["tgt"] ?? JSON.array([.num(0), .num(0), .num(0)])
            look["cam"] = .object(cam)
        }
        for k in ["exposure", "bloom", "ca", "style"] { if let v = rc[k] { look[k] = v } }
        scene["look"] = .object(look)
        scene["keys"] = nil; scene["keysActive"] = nil
        do {
            let next = try RendreDocument(root: scene)
            let stripped = rc["_geomStripped"]?.bool == true
            swapScene(to: next, actionName: "Open Recipe", message: "Reproduced the render from its embedded recipe — "
                      + (stripped ? "the imported mesh was too large to embed, so re-import it; materials, camera & lighting are restored."
                                  : "the model, materials, camera & lighting are back."))
        } catch {
            viewport?.flash("This image’s recipe could not be opened: \(error)", seconds: 6)
        }
    }

    /// The scene as Save writes it, its keys and Quick Look thumbnail taken out (a recipe or a link reproduces one still,
    /// never a timeline; the thumbnail alone is ~20 KB, most of a link's 32 000).
    private func sceneWithoutKeys() -> JSONObject? {
        guard let data = try? data(ofType: DocumentTypes.rendre), case .object(let root)? = try? JSONCodec.parse(data) else { return nil }
        var scene = root["rendre"]?.object ?? root
        scene["keys"] = nil; scene["keysActive"] = nil; scene["thumb"] = nil
        return scene
    }

    /// __rtCam's pos, tgt and fov.
    private func cameraRecord() -> JSON? {
        guard let c = viewport?.camera else { return nil }
        var o = JSONObject()
        o["pos"] = .array([.num(c.position.x), .num(c.position.y), .num(c.position.z)])
        o["tgt"] = .array([.num(c.target.x), .num(c.target.y), .num(c.target.z)])
        o["fov"] = .num(c.fovDegrees)
        return .object(o)
    }

    /// rtBuildRecipe's object, `_recipe.spp` 0 until the still finishes.
    func stillRecipe() -> JSONObject? {
        guard let scene = sceneWithoutKeys() else { return nil }
        let look = scene["look"]?.object ?? JSONObject()
        var bloom = JSONObject(); bloom["intensity"] = .num(0); bloom["spread"] = .num(0.5); bloom["threshold"] = .num(1)
        var ca = JSONObject(); ca["amount"] = .num(0); ca["falloff"] = .num(2)
        let df = DateFormatter(); df.dateFormat = "yyyy-MM-dd"; df.locale = Locale(identifier: "en_US_POSIX")
        var rc = JSONObject()
        rc["app"] = .string("Rendre"); rc["ver"] = .string(Self.appVersionLabel); rc["when"] = .string(df.string(from: Date()))
        rc["cam"] = cameraRecord() ?? .null
        rc["exposure"] = .num(Double(viewport?.renderer?.exposure ?? 1))
        rc["spp"] = .num(0)
        rc["denoise"] = look["denoise"] ?? .num(1)
        rc["bloom"] = look["bloom"] ?? .object(bloom)
        rc["ca"] = look["ca"] ?? .object(ca)
        if let st = viewport?.renderer?.style, !st.isNeutral { rc["style"] = st.json }
        var s = JSONObject()
        s["v"] = .num(1); s["forms"] = .array([]); s["rendre"] = .object(scene); s["_recipe"] = .object(rc)
        return s
    }

    /// gzip · base64url of `s`; over `budget` characters the imported geometry and the label pictures are left out
    /// (`_recipe._geomStripped` when `flagIn` names the record that carries the flag).
    static func packRecipe(_ s: JSONObject, budget: Int, flagIn: String?) -> (text: String, stripped: Bool)? {
        func pack(_ o: JSONObject) -> String? {
            if mutated("shareLinkNoGzip") { return AfterImage.b64url(JSONCodec.serialize(.object(o))) }
            return (try? MovieRecipe.gzip(JSONCodec.serialize(.object(o)))).map(AfterImage.b64url)
        }
        var s = s
        if case .object(let sc)? = s["rendre"] { s["rendre"] = .object(RigRecord.dropped(ExactRecord.dropped(sc))) }   // a still carries a rigged part in the pose it was rendered in, not its clips   // the mesh rides; the exact record is the .rendre's
        guard let full = pack(s) else { return nil }
        if full.count <= budget { return (full, false) }
        var light = s
        if case .object(var sc)? = light["rendre"] {
            if case .array(let parts)? = sc["parts"] {
                sc["parts"] = .array(parts.map { j in
                    guard case .object(var o) = j, o["src"]?.string == "import" else { return j }
                    o["pos"] = .string(""); o["nrm"] = .string(""); o[RigRecord.key] = nil; return .object(o)
                })
            }
            if case .object(var dc)? = sc["decal"] { dc["img"] = .string(""); sc["decal"] = .object(dc) }
            sc["labelImages"] = nil
            sc["labelVideos"] = nil
            light["rendre"] = .object(sc)
        }
        if let f = flagIn, case .object(var r)? = light[f] { r["_geomStripped"] = .bool(true); light[f] = .object(r) }
        return pack(light).map { ($0, true) }
    }

    /// The recipe chunk a finished still carries, its spp the samples it actually rendered.
    static func embedRecipe(_ s: JSONObject, spp: Int, in url: URL) {
        var s = s
        if case .object(var rc)? = s["_recipe"] { rc["spp"] = .num(Double(spp)); s["_recipe"] = .object(rc) }
        guard let gz = packRecipe(s, budget: recipeGeometryBudget, flagIn: "_recipe")?.text else { return }
        switch url.pathExtension.lowercased() {
        case "jpg", "jpeg": try? ImageText.addJPEGComment(file: url, prefix: "rendre-recipe:", gz)
        case "tif", "tiff": try? ImageText.setTIFFDescription(file: url, "rendre-recipe:" + gz)
        default: try? PNGText.add(file: url, [("rendre-recipe", gz)])
        }
    }

    @objc func toggleRecipeInRenders(_ sender: Any?) {
        (NSApp.delegate as? AppDelegate)?.setEmbedRecipe(!Prefs.embedRecipe)
    }

    // MARK: share link

    /// buildRtShareLink + doRtShareLink: {rendre, _recipe: {cam, exposure}} as gzip · base64url after `#rs=`.
    @objc func copyShareLink(_ sender: Any?) {
        guard let vp = viewport, vp.renderer != nil else { return }
        guard let scene = sceneWithoutKeys(), scene["parts"]?.array?.isEmpty == false else { vp.flash("Nothing on the stage to share yet.", seconds: 4); return }
        var rc = JSONObject()
        rc["cam"] = cameraRecord() ?? .null
        rc["exposure"] = .num(Double(vp.renderer?.exposure ?? 1))
        var s = JSONObject(); s["rendre"] = .object(scene); s["_recipe"] = .object(rc)
        guard let packed = Self.packRecipe(s, budget: Self.shareGeometryBudget, flagIn: nil) else { return }
        let url = Self.shareBase + "#rs=" + packed.text
        if url.count > Self.shareLinkLimit {
            vp.flash("This render is too big for a link even with the imported mesh dropped — save the .rendre file or a recipe PNG and send that instead.", seconds: 8)
            return
        }
        let pb = Self.sharePasteboard
        pb.clearContents()
        pb.setString(url, forType: .string)
        let note = packed.stripped ? " — the imported mesh was too heavy for a link, so materials, camera and lighting travel but the far end re-imports the model" : ""
        vp.flash(String(format: "Share link copied — %.1f KB, no backend. Paste it anywhere; opening it rebuilds this render in Rendre on the web%@.",
                        Double(packed.text.count) / 1024, note), seconds: 7)
    }

    // MARK: background color

    @objc func showBackgroundColor(_ sender: Any?) {
        showTab(0)
        envDrawer?.openBackgroundWell()
    }

    /// The color well moved: the stage follows at once; the change becomes one undo step when it rests.
    func backgroundEdited(_ c: [Double]) {
        guard viewport?.renderer != nil else { return }
        if bgEditStart == nil { bgEditStart = bgColor }
        applyBackground(c)
        bgCommitTimer?.invalidate()
        bgCommitTimer = Timer.scheduledTimer(withTimeInterval: 0.4, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.commitBackground() }
        }
    }

    private func commitBackground() {
        guard let from = bgEditStart else { return }
        bgEditStart = nil
        if from != bgColor { registerBackgroundUndo(from) }
    }

    private func registerBackgroundUndo(_ old: [Double]) {
        flushPendingEnvUndo()
        undoManager?.registerUndo(withTarget: self) { doc in
            MainActor.assumeIsolated {
                let now = doc.bgColor
                doc.applyBackground(old)
                doc.registerBackgroundUndo(now)
            }
        }
        undoManager?.setActionName("Background Color")
    }

    /// u.bgColor, and rtWhiteFloor: a near-white background turns an uncolored floor white.
    func applyBackground(_ c: [Double]) {
        bgColor = c
        envDrawer?.showBackground(c)
        guard let vp = viewport, let r = vp.renderer else { return }
        let white = !Self.mutated("bgNotApplied") ? c : [1, 1, 1]
        r.setBackground(white, whiteFloor: floorCanWhite && white.count >= 3 && white.allSatisfy { $0 >= 0.98 })
        vp.materialChanged()
        showFloorRows()
    }

    /// look.bgColor, written once the file has one or the color is not the default white.
    func writeBackground(into doc: RendreDocument) {
        let fs = floorShadow
        if abs(fs - 1) > 1e-9 || doc.look?["floorShadow"] != nil {
            var l = doc.look ?? JSONObject()
            l["floorShadow"] = .num((fs * 1000).rounded() / 1000)
            doc.look = l
        }
        guard bgColor != [1, 1, 1] || doc.look?["bgColor"] != nil else { return }
        var l = doc.look ?? JSONObject()
        l["bgColor"] = .array(bgColor.map { .num($0) })
        doc.look = l
    }
}
