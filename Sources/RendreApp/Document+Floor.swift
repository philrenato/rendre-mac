import AppKit
import RendreDoc
import RendreScene

/// The environment drawer's Floor shadow (look.floorShadow: the white floor's shadow, u.stage.y = 1 − it, and the
/// shadow catcher's strength) and Floor reflection (the Floor's own roughness, as Edit Floor Material sets it), and its
/// Background image (the still's backplate).
extension Document {
    func wireFloor(_ ed: EnvironmentDrawer) {
        ed.onFloorShadow = { [weak self] v, f in self?.setFloorShadow(v, final: f) }
        ed.onFloorReflection = { [weak self] v, f in self?.setFloorReflection(v, final: f) }
        ed.onBackplate = { [weak self] in self?.backplatePressed() }
        ed.onPhotoChoose = { [weak self] in self?.choosePhoto() }
        ed.onPhotoClear = { [weak self] in self?.clearPhoto() }
        ed.onPhotoLock = { [weak self] on in self?.editPhoto(final: true, "Lock Photo") { $0.lock = on } }
        ed.onPhotoBlur = { [weak self] v, f in self?.editPhoto(final: f, "Photo Blur") { $0.far = v } }
        ed.onPhotoFit = { [weak self] in self?.editPhoto(final: true, "Fit Photo") { $0.x = 0; $0.y = 0; $0.s = 1; $0.r = 0 } }
        ed.onPhotoMatch = { [weak self] in self?.openPhotoMatch() }
    }

    var floorShadow: Double { viewport?.renderer.map { 1 - Double($0.lookWord(189)) } ?? 1 }
    /// The floor painted as the background (a white background over an uncolored floor).
    var floorIsBackdrop: Bool { (viewport?.renderer?.lookWord(176) ?? 0) > 0.5 }
    /// 1 − the Floor's roughness, or nil without a Floor.
    var floorReflection: Double? {
        guard let g = viewport?.renderer?.scene.groundPart, g >= 0, let m = effectiveRecord(g) else { return nil }
        return 1 - min(1, max(0, m.num("rough", 0.38)))
    }

    func showFloorRows() {
        // over a photo the floor is the photo's: its own reflection, and no white background painting it
        let shot = photo.flatMap { $0.on ? $0 : nil }
        envDrawer?.showFloor(shadow: floorShadow, reflection: shot?.refl ?? floorReflection, whiteFloor: shot == nil && floorIsBackdrop)
        envDrawer?.showBackplate(stillSettings.backplate)
    }

    /// Live while held (the present pass alone: nothing re-traces), one undo step on release.
    func setFloorShadow(_ v: Double, final: Bool) {
        guard let vp = viewport, let r = vp.renderer else { return }
        let v = min(1, max(0, v))
        if floorDragStart == nil { floorDragStart = floorShadow }
        if !Self.mutated("floorShadowIgnored") { r.setLookWord(189, Float(1 - v)) }
        vp.remixChanged()
        guard final else { return }
        let from = floorDragStart ?? v
        floorDragStart = nil
        lookEdited = true
        if abs(from - v) > 1e-9 {
            undoManager?.registerUndo(withTarget: self) { doc in MainActor.assumeIsolated { doc.setFloorShadow(from, final: true) } }
            undoManager?.setActionName("Floor Shadow")
            updateChangeCount(.changeDone)
        }
        showFloorRows()
    }

    /// The Floor's roughness as 1 − v, written as the editor writes it (an override, or the scene's floor row).
    func setFloorReflection(_ v: Double, final: Bool) {
        if photo?.on == true { editPhoto(final: final, "Floor Reflection") { $0.refl = v }; showFloorRows(); return }
        guard let r = viewport?.renderer, r.scene.groundPart >= 0 else { return }
        let g = r.scene.groundPart
        guard var m = editableRecord(g) else { return }
        m.fields["rough"] = .number(max(0.02, 1 - min(1, max(0, v))))
        let old = partMaterial(g)
        var s = old
        if old.override == nil && isScene(old.libRow) { s.sceneRecord = m } else { s.override = m }
        if !final {
            if matDragStart == nil { matDragStart = old }
            applyPart(g, s)
            return
        }
        let from = matDragStart ?? old
        matDragStart = nil
        commitPart(g, s, from: from, actionName: "Floor Reflection")
    }

    /// Background image: Load… a picture (Transparent background comes on with it), or clear the one set.
    func backplatePressed() {
        if stillSettings.backplate != nil {
            stillSettings.backplate = nil
            showFloorRows()
            viewport?.flash("Background image cleared.", seconds: 1.8)
            return
        }
        if let u = Self.scriptBackplate { setBackplate(u); return }
        guard let w = windowControllers.first?.window else { return }
        let p = NSOpenPanel()
        p.allowedContentTypes = [.png, .jpeg, .heic, .tiff]
        p.beginSheetModal(for: w) { [weak self] r in
            guard r == .OK, let u = p.url else { return }
            MainActor.assumeIsolated { self?.setBackplate(u) }
        }
    }

    /// A script run's answer to the backplate's open panel.
    nonisolated(unsafe) static var scriptBackplate: URL?

    func setBackplate(_ u: URL) {
        stillSettings.backplate = u
        rememberStill(stillSettings)
        if !stillSettings.transparent { setTransparent(true) }
        showFloorRows()
        viewport?.flash("Background image set — Render to land the product on it. Pick a studio that matches its light.", seconds: 3.6)
    }
}
