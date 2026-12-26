import AppKit
import simd
import RendreDoc
import RendreScene

/// Click for a Highlight (the Light Rig fold; the web's rtHighlight*): armed, a click on the model moves the chosen
/// light so its specular highlight lands on the clicked point. The view ray mirrored about the shading normal there is
/// the direction the light must lie in: a Light Rig light slides along it to its own distance from the subject, an
/// HDRI Edit strobe takes it as its azimuth and elevation. One undo step; the light stays ordinary light data.
extension Document {
    static let highlightHint = "Click a point on the model: the light moves to put its highlight there. Esc to stop."

    func armHighlight(_ on: Bool) {
        guard let vp = viewport else { return }
        if on, vp.renderer == nil { return }
        if on, focusArmed { armFocusPick(false) }
        if on { armAim(nil) }
        highlightArmed = on
        envDrawer?.rig.showHighlight(armed: on, strobe: highlightStrobe)
        if on {
            vp.flash(Self.highlightHint, seconds: 600)
            vp.window?.makeFirstResponder(vp)
            NSCursor.crosshair.set()
        } else {
            vp.unflash(Self.highlightHint)
            NSCursor.arrow.set()
        }
    }

    func setHighlightTarget(_ strobe: Bool) {
        highlightStrobe = strobe
        envDrawer?.rig.showHighlight(armed: highlightArmed, strobe: strobe)
    }

    /// Esc while armed.
    func highlightEscape() -> Bool {
        guard highlightArmed else { return false }
        armHighlight(false)
        return true
    }

    /// The armed click: the surface under it (the trace's own ray against that part, the corners' shading normal), the
    /// mirrored view ray, the light moved. A click off the model says so and stays armed.
    func highlightClick(_ p: NSPoint) -> Bool {
        guard highlightArmed, let vp = viewport, let r = vp.renderer else { return false }
        let pi = vp.part(at: p)
        guard pi >= 0, pi != r.scene.groundPart, let ray = vp.ray(at: p), let h = r.scene.surfaceHit(part: pi, origin: ray.origin, dir: ray.dir) else {
            vp.flash("Click a point on the model to place a highlight there.", seconds: 3); return true
        }
        let point = ray.origin + ray.dir * h.t
        // the mirror of the view ray about the normal: d − 2(d·n)n (the red flips the sign of the normal term)
        let k = Self.mutated("highlightWrongSign") ? -1.0 : 1.0
        let refl = simd_normalize(ray.dir - k * 2 * simd_dot(ray.dir, h.normal) * h.normal)
        armHighlight(false)
        if highlightStrobe { aimHighlightStrobe(toward: refl) } else { highlightLight(at: point, toward: refl) }
        return true
    }

    /// The light PARTS has picked, else Light 1; with no rig, a new light (dimming the environment as + Add light does).
    private func highlightLight(at p: SIMD3<Double>, toward refl: SIMD3<Double>) {
        var s = rigState
        var i = 0, made = false
        if case .one(let j)? = lightPick, j < s.lights.count { i = j }
        if s.lights.isEmpty {
            s.lights = [LightRig.added]; made = true
            if s.envBeforeRig == nil { s.envBeforeRig = s.envIntensity }
            s.envIntensity = LightRig.firstAddEnvDim
        }
        LightRig.placeHighlight(&s.lights[i], at: p, toward: refl, lightBounds())
        commitRig(s, from: rigState, trace: true, action: "Highlight")
        highlightsPlaced += 1
        viewport?.flash(made ? "Added Light 1 with its highlight on the clicked point." : "Light \(i + 1) moved: its highlight is on the clicked point.", seconds: 3)
    }

    /// An open HDRI Edit takes the strobe into its session (kept when it closes); otherwise the dome's strobes are
    /// opened off screen, aimed and committed at once as one undo step.
    private func aimHighlightStrobe(toward refl: SIMD3<Double>) {
        let a = HDRIEdit.strobeAngles(refl, rot: env.rot)
        if let h = hdriEditor {
            let (name, made) = h.aimStrobe(azimuth: a.azimuth, elevation: a.elevation)
            highlightsPlaced += 1
            viewport?.flash("\(made ? "Added" : "Moved") \(name) in HDRI Edit; close it to keep the highlight.", seconds: 3.5)
            return
        }
        guard let vp = viewport else { return }
        if jobRunning { vp.flash("The highlight waits for the render to finish.", seconds: 3); return }
        let s = env
        vp.showProgress("Aiming a strobe…", fraction: 0.5)
        let dir = AppPaths.environments, rec = EnvLibrary.shared.recipes
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let img = Result { try EnvPack.image(slug: s.slug, envDirectory: dir, recipes: rec) }
            let box = Unchecked(img)
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.viewport?.showProgress(nil)
                    guard self.env == s else { return }
                    switch box.value {
                    case .failure(let e): self.viewport?.flash("Couldn’t open the dome: \(e)", seconds: 5)
                    case .success(let img):
                        let h = HDRIEditor(doc: self, slug: s.slug, original: img, committed: s.hdriRecipe)
                        let (name, made) = h.aimStrobe(azimuth: a.azimuth, elevation: a.elevation)
                        let recipe = h.recipe
                        h.discard()
                        var e = self.env; e.hdriRecipe = recipe
                        self.commitEnv(e, actionName: "Highlight")
                        self.highlightsPlaced += 1
                        self.viewport?.flash("\(made ? "Added" : "Moved") \(name): its highlight is on the clicked point.", seconds: 3)
                    }
                }
            }
        }
    }
}
