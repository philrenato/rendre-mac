import AppKit

/// Render › Render Passes… and View › Region Render.
extension Document {
    /// The Render Still sheet with its format on EXR · layered passes.
    @objc func renderPasses(_ sender: Any?) {
        stillSettings.format = .passes
        renderStill(sender)
    }

    /// Arms a drag on the stage that draws the region; with one drawn (or armed), clears it and the frame resumes.
    @objc func toggleRegion(_ sender: Any?) {
        if IntelClass.blocked("view.region", viewport) { return }
        guard let vp = viewport, vp.renderer != nil else { return }
        if vp.region != nil || vp.regionArmed { vp.clearRegion(); return }
        vp.regionArmed = true
        vp.flash("Drag a box over the area to refine.", seconds: 3)
    }
}
