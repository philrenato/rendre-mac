import AppKit
import CryptoKit
import UniformTypeIdentifiers
import simd
import RendreDoc
import RendreScene

/// The look the main panel dials (the web's CAMERA, QUALITY, EXPOSURE and IMAGE STYLE):
/// all of it lives in the renderer's uniform words, Save writes it into look and bounces, and each release is one undo
/// step.
struct LookState: Equatable {
    var exposure = 1.0, bounces = 2, denoise = 1.0
    var aperture = 0.0, focusBias = 0.0, focusAbs: Double?
    var bloom = 0.0, spread = 0.5, aberration = 0.0
    var quality: String? = "studio"
    var style = ImageStyle()
    /// The Still's samples: the Quality pill sets them with the bounces, so one Undo puts both back (the Still sheet's own segment edits `stillSettings` directly).
    var samples = 512
}

extension Document {
    /// RT_QUAL: Draft, Studio, Final as bounces and render samples.
    static let qualityPresets: [String: (bounces: Int, samples: Int)] = ["draft": (2, 256), "studio": (4, 512), "final": (8, 1024)]
    /// The web's 42° field of view (RT_LENS_REF_TAN): Wide / Fit / Tight were tuned at it.
    static let lensRefTan = tan(42 * Double.pi / 360)
    static let posterFill = 0.72

    var look: LookState {
        guard let r = viewport?.renderer else { return LookState() }
        return LookState(exposure: Double(r.lookWord(29)), bounces: r.bounces, denoise: Double(r.lookWord(36)),
                         aperture: r.aperture, focusBias: r.focusBias, focusAbs: r.focusAbs,
                         bloom: Double(r.lookWord(38)), spread: Double(r.lookWord(39)), aberration: Double(r.lookWord(41)), quality: qualityPick,
                         style: r.style, samples: stillSettings.samples)
    }

    func wireLook(_ vp: Viewport) {
        let p = vp.controls.look
        p.onAngle = { [weak self] id in self?.cameraPreset(id) }
        p.onFit = { [weak self] id in self?.applyFit(id) }
        p.onLens = { [weak self] mm, final in self?.setLens(mm, final: final) }
        p.onShift = { [weak self] axis, v, final in self?.setShift(axis, v, final: final) }
        p.onStraighten = { [weak self] in self?.autoStraighten(nil) }
        p.onQuality = { [weak self] q in self?.applyQuality(q) }
        p.onBounces = { [weak self] n in self?.editLook(final: true, "Bounces") { $0.bounces = n; $0.quality = nil } }
        p.onDenoise = { [weak self] on in self?.editLook(final: true, "Denoise Preview") { $0.denoise = on ? 1 : 0 } }
        p.onAperture = { [weak self] v, f in self?.editLook(final: f, "Aperture") { $0.aperture = v / 100 * 0.09 } }
        p.onFocus = { [weak self] v, f in self?.editLook(final: f, "Focus") { $0.focusBias = v / 100; $0.focusAbs = nil } }
        p.onFocusPick = { [weak self] in self?.armFocusPick(!(self?.focusArmed ?? true)) }
        p.onExposure = { [weak self] ev, f in self?.editLook(final: f, "Exposure") { $0.exposure = pow(2, ev) } }
        p.onBloom = { [weak self] v, f in self?.editLook(final: f, "Bloom") { $0.bloom = v } }
        p.onBloomSpread = { [weak self] v, f in self?.editLook(final: f, "Bloom Spread") { $0.spread = v } }
        p.onAberration = { [weak self] v, f in self?.editLook(final: f, "Chromatic Aberration") { $0.aberration = v } }
        p.onTone = { [weak self] t in self?.editLook(final: true, "Tone") { $0.style.trueColor = t } }
        p.onWhiteBalance = { [weak self] v, f in self?.editLook(final: f, "White Balance") { $0.style.wb = v } }
        p.onContrast = { [weak self] v, f in self?.editLook(final: f, "Contrast") { $0.style.contrast = v } }
        p.onSaturation = { [weak self] v, f in self?.editLook(final: f, "Saturation") { $0.style.saturation = v } }
        p.onVignette = { [weak self] v, f in self?.editLook(final: f, "Vignette") { $0.style.vignette = v } }
        p.onSharpen = { [weak self] v, f in self?.editLook(final: f, "Sharpen") { $0.style.sharpen = v } }
        vp.onEnvironmentFile = { [weak self] u in self?.useEnvironmentFile(u) }
        vp.controls.onMeasure = { [weak self] in self?.toggleMeasure(nil) }
        vp.controls.onMarkup = { [weak self] in self?.toggleMarkup(nil) }
        vp.controls.onRegion = { [weak self] in self?.toggleRegion(nil) }
        vp.controls.onGuides = { [weak self] id in self?.setSafeGuides(id) }
        wireSection(vp)
        vp.photoLoose = { [weak self] in self?.photo.map { $0.on && !$0.lock } ?? false }
        vp.onPhotoPlace = { [weak self] m, k, turn, t, final in self?.placePhoto(about: m, scale: k, turn: turn, by: t, final: final) }
        vp.onEscapeKey = { [weak self] in (self?.aimEscape() ?? false) || (self?.highlightEscape() ?? false) }
        let prev = vp.onClickPoint
        vp.onClickPoint = { [weak self] pt in (self?.aimClick(pt) ?? false) || (self?.highlightClick(pt) ?? false) || (self?.focusClick(pt) ?? false) || (self?.measureClick(pt) ?? false) || (prev?(pt) ?? false) }
    }

    /// A look control moved: live while held, one undo step on release (from where the drag began).
    func editLook(final: Bool, _ action: String, _ change: (inout LookState) -> Void) {
        guard viewport?.renderer != nil else { return }
        var s = look
        let from0 = look
        change(&s)
        if !final {
            if lookDragStart == nil { lookDragStart = look }
            setLook(s)
            if look.bounces != from0.bounces || look.aperture != from0.aperture || look.focusBias != from0.focusBias || look.focusAbs != from0.focusAbs { viewport?.noteDrag() }
            return
        }
        let from = lookDragStart ?? look
        lookDragStart = nil
        commitLook(s, from: from, action: action)
    }

    func commitLook(_ s: LookState, from old: LookState, action: String) {
        if s != old {
            flushPendingEnvUndo()
            undoManager?.registerUndo(withTarget: self) { doc in MainActor.assumeIsolated { doc.commitLook(old, from: s, action: action) } }
            undoManager?.setActionName(action)
            lookEdited = true
        }
        setLook(s)
    }

    /// Writes the look into the renderer's words: the trace restarts for bounces and depth of field; exposure, the preview denoise, bloom,
    /// spread, chromatic aberration and the image style only re-present (the present pass reads them from the same
    /// accumulation).
    func setLook(_ s: LookState) {
        guard let vp = viewport, let r = vp.renderer else { return }
        let old = look
        r.setLookWord(29, Float(s.exposure)); r.setBounces(s.bounces); r.setLookWord(36, Float(s.denoise))
        r.aperture = s.aperture; r.focusBias = s.focusBias; r.focusAbs = s.focusAbs
        r.setLookWord(38, Float(s.bloom)); r.setLookWord(39, Float(s.spread)); r.setLookWord(41, Float(s.aberration))
        r.style = s.style.clamped
        qualityPick = s.quality
        if stillSettings.samples != s.samples { stillSettings.samples = s.samples }
        lookExposure = s.exposure; lookBounces = Double(s.bounces); lookDof = (s.aperture, s.focusBias, s.focusAbs)
        // exposure and the preview denoise are read only by the present pass (no trace kernel reads them), so they re-present
        let traced = old.bounces != s.bounces || old.aperture != s.aperture
            || old.focusBias != s.focusBias || old.focusAbs != s.focusAbs
            || (old.exposure != s.exposure && Self.mutated("exposureResetsAccum"))
            || (old.style != s.style && Self.mutated("imageStyleResetsAccum"))
            || (old.style.trueColor != s.style.trueColor && r.photoShown)   // glass and mirrors show the photo through the tone map
        if traced { vp.materialChanged() } else { vp.remixChanged() }
        showLook()
    }

    /// The panel's rows as the look and camera read now.
    func showLook() {
        guard let vp = viewport else { return }
        let s = look
        let mm = vp.camera.map { 24 / (2 * tan($0.fovDegrees * Double.pi / 360)) } ?? 50
        vp.controls.look.show(lensMM: min(200, max(18, mm.rounded())), shift: vp.camera?.shift ?? .zero, fit: fitPick, quality: s.quality, bounces: s.bounces, denoise: s.denoise > 0,
                              aperture: (s.aperture / 0.09 * 100).rounded(), focus: (s.focusBias * 100).rounded(),
                              exposureEV: log2(max(s.exposure, 1e-6)), bloom: s.bloom, spread: s.spread, aberration: s.aberration,
                              style: s.style)
        vp.controls.look.setFocusArmed(focusArmed)
    }

    /// rtApplyQuality: bounces and the render's samples from the preset; preview denoise back on.
    func applyQuality(_ q: String) {
        guard let Q = Self.qualityPresets[q] else { return }
        if Self.mutated("qualitySamplesOutsideUndo") {
            stillSettings.samples = Q.samples   // red: the old behaviour, outside the undo step
            editLook(final: true, "Quality") { $0.bounces = Q.bounces; $0.quality = q; $0.denoise = 1 }
            return
        }
        editLook(final: true, "Quality") { $0.bounces = Q.bounces; $0.quality = q; $0.denoise = 1; $0.samples = Q.samples }
    }

    /// Save's look: the dialed values over the file's (written only once something here was dialed).
    func writeLook(into doc: RendreDocument) {
        guard lookEdited, viewport?.renderer != nil, !Self.mutated("lookNotWritten") else { return }
        let s = look
        var l = doc.look ?? JSONObject()
        l["exposure"] = .num(s.exposure); l["denoise"] = .num(s.denoise)
        l["aperture"] = .num(s.aperture); l["focusBias"] = .num(s.focusBias); l["focusAbs"] = s.focusAbs.map { .num($0) }
        var b = l["bloom"]?.object ?? JSONObject()
        b["intensity"] = .num(s.bloom); b["spread"] = .num(s.spread); if b["threshold"] == nil { b["threshold"] = .num(1) }
        l["bloom"] = .object(b)
        var c = l["ca"]?.object ?? JSONObject()
        c["amount"] = .num(s.aberration); if c["falloff"] == nil { c["falloff"] = .num(2) }
        l["ca"] = .object(c)
        if let r = viewport?.renderer { l["dispersionAdvanced"] = .bool(r.lookWord(44) > 0.5) }
        if (!s.style.isNeutral || l["style"] != nil) && !Self.mutated("imageStyleNotSaved") { l["style"] = s.style.json }
        doc.look = l
        doc.bounces = Double(s.bounces)
    }

    /// Preferences › Advanced dispersion on an open scene: u[44], the trace restarted, Save writes it.
    func setDispersionAdvanced(_ on: Bool) {
        guard let vp = viewport, let r = vp.renderer else { return }
        r.setLookWord(44, on ? 1 : 0)
        lookEdited = true
        vp.materialChanged()
    }

    // MARK: camera

    /// rtSceneBounds over the shown parts as they stand.
    func sceneBounds() -> (mn: SIMD3<Double>, mx: SIMD3<Double>)? {
        guard let r = viewport?.renderer else { return nil }
        var mn = SIMD3<Double>(repeating: .infinity), mx = -mn
        for pi in 0 ..< r.scene.partCount where pi != r.scene.groundPart && isPartVisible(pi) {
            guard let b = r.scene.shownBounds(part: pi) else { continue }
            mn = simd_min(mn, SIMD3(Double(b.mn[0]), Double(b.mn[1]), Double(b.mn[2])))
            mx = simd_max(mx, SIMD3(Double(b.mx[0]), Double(b.mx[1]), Double(b.mx[2])))
        }
        return mn.x.isFinite ? (mn, mx) : nil
    }

    /// The camera distance a span takes at the chosen fit and the lens in use (fitScale keeps the subject's size when
    /// only the focal length changes).
    func fitDistance(_ span: Double, fov: Double) -> Double {
        span * frameFit * Self.lensRefTan / max(tan(fov * Double.pi / 360), 1e-6)
    }

    /// rtCameraPreset: the model framed from a named angle at the chosen fit.
    func cameraPreset(_ name: String) {
        guard let vp = viewport, var c = vp.camera else { return }
        let (mn, mx) = sceneBounds() ?? (SIMD3(-1, 0, -1), SIMD3(1, 1, 1))
        let ctr = (mn + mx) / 2, span = max(mx.x - mn.x, mx.y - mn.y, mx.z - mn.z, 0.4)
        let dirs: [String: SIMD3<Double>] = ["front": [0, 0.16, 1], "left": [-1, 0.16, 0.12], "top": [0.001, 1, 0.001], "hero": [0.76, 0.5, 0.62], "three": [0.7, 0.34, 0.85]]
        let dir = simd_normalize(dirs[name] ?? dirs["three"]!)
        c.target = ctr
        c.position = ctr + dir * span * frameFit
        c.shift = .zero
        setCamera(c, actionName: "Camera Angle")
    }

    /// rtApplyFit: the camera re-distanced along its own direction so the model fills the chosen share of the frame;
    /// Poster solves the parts' projected extent to 72% of the stage's short side.
    func applyFit(_ id: String) {
        fitPick = id
        if id == "poster" { posterFit(); return }
        frameFit = Double(id) ?? 1.9
        guard let c = fittedCamera() else { return }
        setCamera(c, actionName: "Fit")
    }

    /// The camera re-distanced along its own direction so the model fills the frame at the chosen fit.
    func fittedCamera() -> OrbitCamera? {
        guard let vp = viewport, var c = vp.camera, let (mn, mx) = sceneBounds() else { return nil }
        let ctr = (mn + mx) / 2, span = max(mx.x - mn.x, mx.y - mn.y, mx.z - mn.z, 0.4)
        var dir = c.position - c.target
        if simd_length(dir) < 1e-9 { dir = SIMD3(0.7, 0.45, 0.8) }
        c.target = ctr
        c.position = ctr + simd_normalize(dir) * fitDistance(span, fov: c.fovDegrees)
        return c
    }

    /// rtPosterFit.
    func posterFit() {
        guard let vp = viewport, vp.camera != nil, sceneBounds() != nil, vp.renderer != nil else { return }
        frameFit = 1.9
        let fr = vp.viewFrame.rect   // the frame the poster fills
        guard let (c, f) = posterCamera(width: Double(fr.width), height: Double(fr.height)) else { return }
        frameFit = f
        setCamera(c, actionName: "Poster Fit")
    }

    /// rtPosterFit's camera for a frame of `W` × `H` (any unit; the ratio and the short side's share count) and the
    /// fit it amounts to.
    func posterCamera(width W: Double, height H: Double) -> (OrbitCamera, Double)? {
        guard let vp = viewport, var c = vp.camera, let (mn, mx) = sceneBounds(), let r = vp.renderer else { return nil }
        var corners: [SIMD3<Double>] = []
        for pi in 0 ..< r.scene.partCount where pi != r.scene.groundPart && isPartVisible(pi) {
            guard let b = r.scene.shownBounds(part: pi) else { continue }
            for k in 0 ..< 8 { corners.append(SIMD3(Double(k & 1 == 0 ? b.mn[0] : b.mx[0]), Double(k & 2 == 0 ? b.mn[1] : b.mx[1]), Double(k & 4 == 0 ? b.mn[2] : b.mx[2]))) }
        }
        let S = min(W, H), tanV = tan(c.fovDegrees * Double.pi / 360), asp = W / max(H, 1)
        var ctr = (mn + mx) / 2
        let dir = simd_normalize(c.position - c.target == .zero ? SIMD3(0.7, 0.45, 0.8) : c.position - c.target)
        let radius = max(0.5 * simd_length(mx - mn), 1e-3)
        func measure(_ d: Double) -> (w: Double, h: Double, zMin: Double, cx: Double, cy: Double) {
            var cam = c; cam.target = ctr; cam.position = ctr + dir * d
            let b = cam.basis
            var x0 = 1e9, x1 = -1e9, y0 = 1e9, y1 = -1e9, zMin = 1e9
            for q in corners {
                let v = q - cam.position, z = simd_dot(v, b.forward); zMin = min(zMin, z); let zz = max(z, 1e-6)
                let nx = simd_dot(v, b.right) / (zz * tanV * asp), ny = simd_dot(v, b.up) / (zz * tanV)
                x0 = min(x0, nx); x1 = max(x1, nx); y0 = min(y0, ny); y1 = max(y1, ny)
            }
            return ((x1 - x0) / 2 * W, (y1 - y0) / 2 * H, zMin, (x0 + x1) / 2, (y0 + y1) / 2)
        }
        func over(_ d: Double) -> Double {
            let m = measure(d)
            if m.zMin < 0.25 * radius { return .infinity }
            return max(max(m.w, m.h) / (Self.posterFill * S), m.w / (0.9 * W), m.h / (0.9 * H))
        }
        var d = max(simd_length(c.position - c.target), radius)
        for _ in 0 ..< 5 {
            var lo = 1e-3 * radius, hi = d
            for _ in 0 ..< 60 where over(hi) > 1 { hi *= 2 }
            for _ in 0 ..< 60 { let mid = (lo * hi).squareRoot(); if over(mid) > 1 { lo = mid } else { hi = mid }; if hi / lo < 1.0005 { break } }
            d = hi
            let m = measure(d)
            if abs(m.cx) < 0.005 && abs(m.cy) < 0.005 { break }
            var cam = c; cam.target = ctr; cam.position = ctr + dir * d
            let b = cam.basis
            ctr += b.right * (m.cx * d * tanV * asp) + b.up * (m.cy * d * tanV)
        }
        c.target = ctr; c.position = ctr + dir * d
        let span = max(mx.x - mn.x, mx.y - mn.y, mx.z - mn.z, 0.4)
        return (c, d / (span * Self.lensRefTan / max(tanV, 1e-6)))
    }

    /// rtSetLens: the focal length (35 mm equivalent: fov = 2·atan(24 / 2f)) with the fit kept, so the perspective
    /// changes and the subject holds its size. Live while dragged, one undo step on release.
    func setLens(_ mm: Double, final: Bool) {
        if viewport?.viewRests() == true { return }
        guard let vp = viewport, var c = vp.camera else { return }
        let fov = 2 * atan(24 / (2 * max(mm, 8))) * 180 / .pi
        // a typed value commits on Return and again as its field ends editing: the same lens is no new step
        if final, lensDragStart == nil, abs(fov - c.fovDegrees) < 1e-9 { return }
        if lensDragStart == nil { lensDragStart = c }
        c.fovDegrees = fov
        if let (mn, mx) = sceneBounds() {
            let ctr = (mn + mx) / 2, span = max(mx.x - mn.x, mx.y - mn.y, mx.z - mn.z, 0.4)
            var dir = c.position - c.target
            if simd_length(dir) < 1e-9 { dir = SIMD3(0.7, 0.45, 0.8) }
            c.target = ctr; c.position = ctr + simd_normalize(dir) * fitDistance(span, fov: c.fovDegrees)
        }
        if !final { vp.camera = c; return }
        let from = lensDragStart ?? c
        lensDragStart = nil
        vp.camera = from
        setCamera(c, actionName: "Lens")
    }

    /// Shift ↕ (axis 1) or ↔ (axis 0), in frame heights: live while dragged, one undo step on release.
    func setShift(_ axis: Int, _ v: Double, final: Bool) {
        if viewport?.viewRests() == true { return }
        guard let vp = viewport, var c = vp.camera else { return }
        let s = max(-OrbitCamera.shiftRange, min(OrbitCamera.shiftRange, RendreCamera.round4(v)))
        if final, shiftDragStart == nil, c.shift[axis] == s { return }
        if shiftDragStart == nil { shiftDragStart = c }
        c.shift[axis] = s
        if !final { vp.camera = c; return }
        let from = shiftDragStart ?? c
        shiftDragStart = nil
        vp.camera = from
        setCamera(c, actionName: "Shift")
    }

    /// CAMERA › Auto-straighten and View › Auto-straighten: OrbitCamera.straightened, one undo step.
    @objc func autoStraighten(_ sender: Any?) {
        guard let vp = viewport, let c = vp.camera else { return }
        guard let s = c.straightened() else { vp.flash("Looking straight down: there are no verticals to straighten.", seconds: 3); return }
        setCamera(s, actionName: "Auto-straighten")
    }

    /// View › Composition Guides: the person's choice for every open window (a script's run keeps its own).
    @objc func setSafeGuides(_ sender: Any?) {
        guard let id = (sender as? NSMenuItem)?.representedObject as? String ?? (sender as? String), Prefs.safeGuideIds.contains(id) else { return }
        if TestScript.path == nil { UserDefaults.standard.set(id, forKey: Prefs.safeGuidesKey) } else { Prefs.scriptSafeGuides = id }
        for d in NSDocumentController.shared.documents { (d as? Document)?.viewport?.guidesChanged(); (d as? Document)?.viewport?.controls.showGuides(id) }
    }

    // MARK: click to focus

    func armFocusPick(_ on: Bool) {
        if on, highlightArmed { armHighlight(false) }
        focusArmed = on
        viewport?.controls.look.setFocusArmed(on)
        if on { viewport?.flash("Click a point on the model to focus there.", seconds: 2.4) }
    }

    /// rtFocusArmed's click: the focus plane at the clicked point's depth along the view (aperture nudged on so the
    /// focus shows).
    func focusClick(_ p: NSPoint) -> Bool {
        guard focusArmed, let vp = viewport, let r = vp.renderer, let cam = vp.camera else { return false }
        armFocusPick(false)
        let pi = vp.part(at: p)
        guard pi >= 0, pi != r.scene.groundPart, let ray = vp.ray(at: p), let t = r.scene.hit(part: pi, origin: ray.origin, dir: ray.dir) else {
            vp.flash("Click a point on the model to set focus.", seconds: 3); return true
        }
        let depth = max(0.05, t * max(0.05, simd_dot(ray.dir, cam.basis.forward)))
        editLook(final: true, "Focus on a Point") { if $0.aperture <= 0 { $0.aperture = 0.02 }; $0.focusAbs = depth }
        vp.flash("Focus set on the clicked point: raise Aperture for more blur, or rack with Focus.", seconds: 4)
        return true
    }
}

// MARK: an environment from a picture

extension Document {
    /// View › Environment from Image…: a Radiance .hdr, or a JPG / PNG expanded to HDR (rtEnvFromBlob).
    @objc func environmentFromImage(_ sender: Any?) {
        guard let w = windowControllers.first?.window, viewport?.renderer != nil else { return }
        let p = NSOpenPanel()
        p.allowedContentTypes = ["hdr", "png", "jpg", "jpeg"].compactMap { UTType(filenameExtension: $0) }
        p.message = "Choose an .hdr, or a JPG or PNG to light the scene with"
        if let u = Self.scriptEnvURL { useEnvironmentFile(u); return }
        p.beginSheetModal(for: w) { [weak self] r in
            guard r == .OK, let u = p.url else { return }
            MainActor.assumeIsolated { self?.useEnvironmentFile(u) }
        }
    }
    /// A script run's answer to the open panel.
    nonisolated(unsafe) static var scriptEnvURL: URL?

    /// The picture read and expanded off the main thread, then the environment, at rotation 0 and intensity 1; one
    /// undo step.
    func useEnvironmentFile(_ u: URL) {
        guard let vp = viewport else { return }
        vp.showProgress("Reading \(u.lastPathComponent)…", fraction: 0.5)
        DispatchQueue.global(qos: .userInitiated).async {
            let r = Result { try Self.environmentImage(u) }
            DispatchQueue.main.async {
                MainActor.assumeIsolated { [weak self] in
                    guard let self, let vp = self.viewport else { return }
                    vp.showProgress(nil)
                    switch r {
                    case .failure(let e): vp.flash("Couldn’t read \(u.lastPathComponent) as an environment: \(e)", seconds: 7)
                    case .success(let (img, slug)):
                        EnvLibrary.shared.remember(dropped: img, slug: slug)
                        var s = self.env
                        s.slug = slug; s.rot = 0; s.intensity = 1; s.hdriRecipe = nil
                        self.commitEnv(s, actionName: "Environment from Image")
                        let hdr = u.pathExtension.lowercased() == "hdr"
                        vp.flash(u.lastPathComponent + " is now the environment: every reflection and shadow just moved." + (hdr ? "" : " (Image expanded to HDR: its highlights now light the scene.)"), seconds: 6)
                    }
                }
            }
        }
    }

    /// The picture as an environment image and its slug: a .hdr as read; any other picture at most 2048 × 1024,
    /// linearized and inverse-tonemapped so its highlights become lights (l / (1 − min(l, 0.96)·0.92), at most 24).
    nonisolated static func environmentImage(_ u: URL) throws -> (EnvImage, String) {
        let data = try Data(contentsOf: u, options: .alwaysMapped)
        let digest = SHA256.hash(data: data).prefix(8).map { String(format: "%02x", $0) }.joined()
        let slug = "dropped:" + digest
        if u.pathExtension.lowercased() == "hdr" { return (try EnvPack.parseHDR(data), slug) }
        guard let src = CGImageSourceCreateWithData(data as CFData, nil), let img = CGImageSourceCreateImageAtIndex(src, 0, nil) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        let W = min(img.width, 2048), H = min(img.height, 1024)
        var px = [UInt8](repeating: 0, count: W * H * 4)
        guard let ctx = CGContext(data: &px, width: W, height: H, bitsPerComponent: 8, bytesPerRow: W * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { throw CocoaError(.fileReadCorruptFile) }
        ctx.interpolationQuality = .high
        ctx.draw(img, in: CGRect(x: 0, y: 0, width: W, height: H))
        var rgb = [Float](repeating: 0, count: W * H * 3)
        for i in 0 ..< W * H { for k in 0 ..< 3 {
            let l = pow(Float(px[i * 4 + k]) / 255, 2.2)
            rgb[i * 3 + k] = min(24, l / (1 - min(l, 0.96) * 0.92))
        } }
        return (EnvImage(width: W, height: H, rgb: rgb), slug)
    }
}

// MARK: Measure

extension Document {
    /// The Measure button and View › Measure (setMeasure): clicks place points on the surface instead of selecting.
    /// View › Show Render Stats: every stage's readout follows the one preference.
    @objc func toggleStatsHUD(_ sender: Any?) {
        Prefs.setStatsHUD(!Prefs.statsHUD)
        for vp in Viewport.all.allObjects { vp.refreshStats() }
    }

    @objc func toggleMeasure(_ sender: Any?) {
        guard let vp = viewport, vp.renderer != nil else { return }
        measureOn.toggle()
        measurePts = []
        if measureOn, markupView?.superview != nil { toggleMarkup(nil) }
        vp.controls.measureButton.state = measureOn ? .on : .off
        if measureOn, vp.selectedPart >= 0 { vp.selectedPart = -1; selectionChanged(-1) }
        gumball?.needsDisplay = true
    }

    /// The point a click lands on: a part's surface (the trace's own ray against that part), or the floor plane.
    func surfacePoint(_ p: NSPoint) -> SIMD3<Double>? {
        guard let vp = viewport, let r = vp.renderer, let ray = vp.ray(at: p) else { return nil }
        let pi = vp.part(at: p)
        guard pi >= 0 else { return nil }
        if pi == r.scene.groundPart {
            guard abs(ray.dir.y) > 1e-9 else { return nil }
            let t = (groundY - ray.origin.y) / ray.dir.y
            return t > 0 ? ray.origin + ray.dir * t : nil
        }
        return r.scene.hit(part: pi, origin: ray.origin, dir: ray.dir).map { ray.origin + ray.dir * $0 }
    }

    /// measClick: a point, a second for the distance, a third starts over; empty space clears.
    func measureClick(_ p: NSPoint) -> Bool {
        guard measureOn else { return false }
        if measurePts.count >= 2 { measurePts = [] }
        if let q = surfacePoint(p) { measurePts.append(q) }
        gumball?.needsDisplay = true
        return true
    }

    /// measHudUpdate: the shown model's size and the measured distance, in mm.
    func measureText() -> String {
        let M = mmPerUnit
        var t = "import a model"
        if let (mn, mx) = sceneBounds() { let s = (mx - mn) * M; t = String(format: "size %.1f × %.1f × %.1f mm", s.x, s.y, s.z) }
        switch measurePts.count {
        case 1: t += "  ·  click a second point"
        case 2: t += String(format: "  ·  %.2f mm · click to restart", simd_distance(measurePts[0], measurePts[1]) * M)
        default: t += "  ·  click a point on the surface"
        }
        return "measure · " + t + " · " + mmSource
    }
}

// MARK: Section

extension Document {
    func wireSection(_ vp: Viewport) {
        vp.controls.onSection = { [weak self] in self?.toggleSection(nil) }
        vp.controls.onSectionAxis = { [weak self] a in self?.setSection(axis: a) }
        vp.controls.onSectionFlip = { [weak self] in guard let self else { return }; self.sectionSign *= -1; self.applySection() }
        vp.controls.onSectionSlice = { [weak self] v in guard let self else { return }; self.sectionSlice = v; self.applySection() }
        sectionToolChanged()
    }

    func sectionToolChanged() {
        if !Prefs.sectionTool && sectionOn { sectionOn = false; applySection() }
        showSection()
    }

    func showSection() {
        viewport?.controls.showSection(available: Prefs.sectionTool, on: sectionOn, axis: sectionAxis, slice: sectionSlice)
    }

    /// setCutView: on at the model's middle along the axis (rtCutSensibleDefault), or off.
    @objc func toggleSection(_ sender: Any?) {
        sectionOn.toggle()
        if sectionOn { setSection(axis: sectionAxis) } else { applySection() }
    }

    /// A new axis puts the plane through the model's middle along it.
    func setSection(axis a: Int) {
        sectionAxis = a
        if let (mn, mx) = sceneBounds() { sectionSlice = (max(-1.8, min(1.8, (mn[a] + mx[a]) / 2)) / 1.8 * 100).rounded() }
        applySection()
    }

    /// u[45] the axis (−1 off), u[46] the plane's position, u[47] the side kept; the trace restarts.
    func applySection() {
        guard let vp = viewport, let r = vp.renderer else { showSection(); return }
        r.setLookWord(45, sectionOn ? Float(sectionAxis) : -1)
        r.setLookWord(46, Float(sectionSlice / 100 * 1.8))
        r.setLookWord(47, Float(sectionSign))
        vp.materialChanged()
        showSection()
    }
}
