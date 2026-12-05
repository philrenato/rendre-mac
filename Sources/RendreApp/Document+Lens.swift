import AppKit
import RendreScene

/// The lens (View › Lens, the Lens button): a circle on the stage that previews a dropped material or studio inside it.
/// Apply makes the swap the same edit as dropping the swatch on the part or clicking the studio; Discard, ✕ and Esc
/// leave the document untouched.
extension Document {
    func wireLens(_ vp: Viewport) {
        vp.onFitView = { [weak self] in self?.frameAll(nil) }
        vp.onEnvironmentDrop = { [weak self] slug in self?.studioClicked(slug) }
        vp.onLensMaterialDrop = { [weak self] mi in self?.selOne(-1); self?.lensTakeMaterial(mi) }
        vp.onLensEnvironmentDrop = { [weak self] slug in self?.lensTakeEnvironment(slug) }
        vp.onLensApply = { [weak self] in self?.lensApply() }
        vp.onLensSwap = { [weak self] in self?.lensSwap() }
        vp.onLensDiscard = { [weak self] in self?.lensDiscard() }
        vp.onLensClearMaterial = { [weak self] in self?.lensClearMaterial() }
        vp.onLensClearEnvironment = { [weak self] in self?.lensClearEnvironment() }
        vp.controls.onLens = { [weak self] in self?.toggleLens(nil) }
    }

    @objc func toggleLens(_ sender: Any?) {
        guard let vp = viewport, vp.renderer != nil else { return }
        if vp.lens != nil { lensDiscard(); return }
        vp.openLens()
        refreshLensPanel()
    }

    /// The swatch's material, worn inside the lens by the part under its center.
    func lensTakeMaterial(_ mi: Int) {
        guard let vp = viewport, let l = vp.lens, let lib = Swatches.shared.catalog?.library, mi >= 0, mi < lib.materials.count else { return }
        l.material = mi
        l.heldMaterial = nil
        l.look = nil
        refreshLensPanel()
        vp.lensChanged()
    }

    /// The studio, as a click on its tile would set it, loaded and bound inside the lens.
    func lensTakeEnvironment(_ slug: String) {
        guard let vp = viewport, let r = vp.renderer, vp.lens != nil, let e = EnvLibrary.shared.entry(slug) else { return }
        var s = env
        if s.slug != slug { s.hdriRecipe = nil }
        s.slug = slug; s.rot = e.rot; s.intensity = e.intensity
        EnvLibrary.shared.packed(s) { [weak self, weak vp] res in
            guard let self, let vp, let l = vp.lens else { return }
            switch res {
            case .success(let p):
                do { try l.setEnvironment(s, p, device: r.k.ctx.device) } catch { vp.flash("\(e.name) did not fit on the GPU.", seconds: 4); return }
                self.refreshLensPanel()
                vp.lensChanged()
            case .failure(let err): vp.flash("Couldn’t load \(e.name): \(err)", seconds: 4)
            }
        }
    }

    /// The lens's swap made real (one undo step for a material; a studio's step lands with its dome), the lens left
    /// open and empty for the next try.
    func lensApply() {
        guard let vp = viewport, let r = vp.renderer, let l = vp.lens, l.hasSwap else { return }
        undoManager?.beginUndoGrouping()
        commitLensSwap(l, r)
        undoManager?.endUndoGrouping()
        l.material = nil; l.heldMaterial = nil; l.look = nil
        try? l.setEnvironment(nil, nil, device: r.k.ctx.device)
        refreshLensPanel()
        vp.lensChanged()
    }

    /// The lens's material on the part under it and its studio on the stage: a swatch as dropping it there would put
    /// it, a held stage look as it was worn.
    private func commitLensSwap(_ l: LensSession, _ r: LiveRenderer) {
        if let lk = l.look { applyLook(lk.look) }
        if let mi = l.material, l.target >= 0 {
            let pi = Self.mutated("lensApplyWrongPart") ? (l.target + 1) % r.scene.partCount : l.target
            if let h = l.heldMaterial { commitPart(pi, h.state, from: partMaterial(pi), actionName: "Swap Lens") } else { apply(mi, to: pi) }
        }
        // the lens's dome as it holds it (a studio as its tile sets it, or the stage's own when Swap took it)
        if let e = l.environment { commitEnv(e, actionName: "Change Environment") }
    }

    /// Swap Inside and Outside: the stage takes the lens's look (one undo step) and the lens takes what the stage wore
    /// there (the part's material, the studio), so a second press flips back.
    func lensSwap() {
        guard let vp = viewport, let r = vp.renderer, let l = vp.lens, l.hasSwap else { return }
        var outMat: (Int, PartMaterial, String, NSImage?)?
        if l.material != nil, l.target >= 0, l.target < r.scene.partCount {
            let pi = l.target, pm = partMaterial(pi)
            let lib = Swatches.shared.catalog?.library
            let swatch = pm.override == nil && pm.sceneRecord == nil && pm.libRow < (lib?.materials.count ?? 0)
            let name = effectiveRecord(pi)?.string("name") ?? (pi < partNames.count ? partNames[pi] : "part")
            outMat = (Int(r.scene.partWord(pi) & 0x7fff_ffff), pm, name, swatch ? Swatches.shared.image(pm.libRow) : nil)
        }
        let outEnv: EnvironmentState? = l.environment != nil ? env : nil
        let outLook: SavedLook? = l.look != nil ? currentLook(named: "On stage") : nil
        undoManager?.beginUndoGrouping()
        commitLensSwap(l, r)
        undoManager?.setActionName("Swap Lens")
        undoManager?.endUndoGrouping()
        if let (row, pm, name, img) = outMat { l.material = row; l.heldMaterial = (pm, name, img) } else { l.material = nil; l.heldMaterial = nil }
        l.look = outLook.map { lensLook($0, r) }
        if let e = outEnv {
            EnvLibrary.shared.packed(e) { [weak self, weak vp] res in
                guard let self, let vp, let l = vp.lens, case .success(let p) = res else { return }
                try? l.setEnvironment(e, p, device: r.k.ctx.device)
                self.refreshLensPanel(); vp.lensChanged()
            }
        } else { try? l.setEnvironment(nil, nil, device: r.k.ctx.device) }
        refreshLensPanel()
        vp.lensChanged()
        vp.flash("Swapped: the stage wears the lens’s look; the lens holds what the stage had.", seconds: 2.6)
    }

    /// Puts the lens away; the document is as it was.
    func lensDiscard() {
        guard let vp = viewport, let l = vp.lens else { return }
        if Self.mutated("lensDiscardLeaks"), let r = vp.renderer, let mi = l.material, l.target >= 0 {
            r.scene.setPartWord(l.target, UInt32(mi))
            vp.materialChanged()
        }
        vp.closeLens()
    }

    func lensClearMaterial() {
        guard let vp = viewport, let l = vp.lens else { return }
        l.material = nil; l.heldMaterial = nil; l.look = nil
        refreshLensPanel(); vp.lensChanged()
    }

    func lensClearEnvironment() {
        guard let vp = viewport, let r = vp.renderer, let l = vp.lens else { return }
        try? l.setEnvironment(nil, nil, device: r.k.ctx.device)
        refreshLensPanel(); vp.lensChanged()
    }

    func refreshLensPanel() {
        guard let vp = viewport, let l = vp.lens else { return }
        let lib = Swatches.shared.catalog?.library
        let m = l.look.map { (Optional($0.look.swatch(NSSize(width: 28, height: 28))), $0.look.name) }
            ?? l.heldMaterial.map { ($0.image, $0.name) }
            ?? l.material.flatMap { mi in lib.flatMap { mi < $0.materials.count ? (Swatches.shared.image(mi), $0.materials[mi].name) : nil } }
        let e = l.environment.map { (EnvLibrary.shared.thumbnail($0.slug), EnvLibrary.shared.entry($0.slug)?.name ?? (EnvLibrary.isDropped($0.slug) ? "your image" : $0.slug)) }
        l.panel.show(material: m, environment: e)
        vp.layoutLens()
    }
}
