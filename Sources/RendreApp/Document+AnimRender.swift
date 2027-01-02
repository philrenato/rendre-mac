import AppKit
import RendreDoc
import RendreScene
import RendreShared

extension Document {
    // MARK: the Render animation card

    /// ↓ Animation… and every card's Render animation…: the one place an animation renders.
    func openAnimRender() {
        guard let vp = viewport, vp.renderer != nil, stillJob == nil else { return }
        animStop()
        guard animDoesMove else {
            vp.flash("Nothing moves yet: pick a camera move or switch an animation type on.", seconds: 5)
            vp.controls.setAnimationOpen(true)
            return
        }
        if shotSession != nil { closeShots() }
        if turntableCard != nil { closeTurntable() }
        if filmCard != nil { closeFilm() }
        if motionCard != nil { closeMotion() }
        if motionsCard != nil { closeMotions() }
        if animRenderCard == nil {
            let card = RenderAnimCard(document: self)
            animRenderCard = card
            vp.showCard(card)
        }
        vp.safeAspect = docAspect
        animRenderCard?.sync()
    }

    /// Closing while it renders stops the render and keeps the card.
    func closeAnimRender() {
        if movieRecording { movieCancel = true; stillJob?.cancel(); return }
        animRenderCard = nil
        viewport?.showCard(nil)
        viewport?.safeAspect = stillSettings.aspect
    }

    @objc func openAnimRenderMenu(_ sender: Any?) { openAnimRender() }

    // MARK: render

    var animFileName: String { turntable.fileName(base: batchLabel(), transparent: stillSettings.transparent) }

    /// ↓ Render video: the save panel, then the render.
    func animRenderClicked() {
        guard let w = windowControllers.first?.window, !stageBusy else { return }
        animStop()
        guard animDoesMove else { viewport?.flash("Nothing moves yet: pick a camera move or switch an animation type on.", seconds: 5); return }
        let alpha = stillSettings.transparent
        if let u = Self.scriptFilmURL { Task { await recordAnim(to: u) }; return }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = animFileName
        if !alpha { panel.allowedContentTypes = [.mpeg4Movie] } else if turntable.alphaFormat == .mov { panel.allowedContentTypes = [.quickTimeMovie] }
        panel.beginSheetModal(for: w) { [weak self] resp in
            MainActor.assumeIsolated {
                guard resp == .OK, let url = panel.url, let self else { return }
                Task { await self.recordAnim(to: url) }
            }
        }
    }

    /// A frame's pose through the one stepper; the camera the stage then holds is the frame's.
    func recordAnim(to url: URL) async {
        guard let vp = viewport, !movieRecording, stillJob == nil, let run = await animBegin() else { return }
        filmInfo = nil
        animRenderCard?.isHidden = true
        let alpha = stillSettings.transparent, (W, H) = MovieCommand.size ?? film.size, f = film, keys = filmKeys, a = anim
        var spec = MovieSpec(title: "Animation", W: W, H: H, fps: f.fps, frames: f.frames, samples: f.samples, alpha: alpha,
                             alphaFormat: turntable.alphaFormat, viewAspect: viewAspect)
        spec.volumeClock = true
        spec.loop = a.loop
        spec.denoise = f.denoise
        spec.blur = f.blur
        spec.hasTracks = a.tracks != nil
        if Prefs.embedMovieRecipe, keys.count >= 2 { spec.recipe = { [weak self] in self?.movieRecipe(keys: keys, film: f) } }
        if MovieCommand.running {
            spec.command = true
            spec.first = MovieCommand.from; spec.total = f.frames
            spec.frames = (MovieCommand.to ?? f.frames - 1) - MovieCommand.from + 1
        }
        Self.lastAnimSignatures = []
        let out = await recordMovie(spec, to: url) { [weak self, weak vp] p in
            guard let self else { return nil }
            await self.animStep(run, p: p)
            if TestScript.path != nil, !self.posingMoment { Self.lastAnimSignatures.append(self.animSignature()) }
            return vp?.camera
        }
        await animEnd(run)
        lastFilm = out
        // a Resume on a changed film did nothing: what is on the card stays (the offer says why)
        if out.failure == FilmRun.changed {
            animRenderCard?.isHidden = false
            animRenderCard?.sync()
            return
        }
        if a.cam == .turn { lastTurntable = (url, out.frames, out.planned, out.failure) }
        if out.failure == nil {
            filmInfo = (renderInfo(out, settings: f, keyCount: keys.count, animation: a), url.deletingPathExtension().lastPathComponent.replacingOccurrences(of: "-frames", with: "") + ".json")
        }
        filmNote = filmOutcomeLine(out)
        animRenderCard?.isHidden = false
        animRenderCard?.sync()
        filmCard?.sync()
        // stopped or failed with frames to go on from: the offer says so, where the progress was
        filmKeep.close()
        let toOffer = out.failure != nil || out.stopped ? FilmRegistry.all().first { $0.kind == "film" && $0.scene == filmSceneID }?.id : nil
        if let toOffer { filmOffer(toOffer) }
        if let e = out.failure { vp.flash("Video render failed: \(e)", seconds: 6) } else if toOffer == nil { vp.flash(filmNote, seconds: 8) }
    }

    // MARK: Batch

    /// + beside ↓ Animation…, and + Animation in Batch: the animation as the drawer has it now: its switches, the Film
    /// keys and the clips' choices, on the clock's length and rate.
    func batchAddAnim() {
        guard animDoesMove else { viewport?.flash("Nothing moves yet: pick a camera move or switch an animation type on.", seconds: 5); return }
        animStop()
        guard let snap = currentSnapshot() else { return }
        let (W, H) = film.size
        var it = BatchItem(id: batchIdSeq, label: batchLabel(), W: W, H: H, SPP: film.samples, geomKey: (importedName ?? "", importTriangles))
        batchIdSeq += 1
        it.kind = .film
        it.frames = film.frames
        it.filmBlur = film.blur
        it.filmKeys = filmKeys; it.filmDur = film.duration; it.filmFps = film.fps; it.filmAspect = docAspect; it.filmLoop = film.loop; it.filmDenoise = film.denoise && !Self.mutated("batchDropsFilmDenoise")
        it.motion = rigClipAny ? motionStates() : nil
        it.anim = anim
        it.snapshot = snap
        it.lights = lights
        it.thumb = batchThumb()
        it.thumbDataURL = it.thumb.flatMap(imageDataURL)
        it.at = Date()
        batchItems.append(it)
        if let h = budgetHours { applyBudget(hours: h) }
        updateChangeCount(.changeDone)
        showTab(3)
        batchDrawer?.refresh()
        batchSpliceSoon()
        viewport?.flash("Added animation (\(it.frames) frames · \(animSummary)) to Batch.", seconds: 2.2)
    }

    func batchAddFilm() { batchAddAnim() }

    /// An item added with the drawer's switches renders through them; an older queue's film item plays its keys and
    /// clips as it always did.
    func batchItemAnim(_ it: BatchItem) -> AnimSettings {
        if let a = it.anim { return a }
        var a = AnimSettings.infer(keys: it.filmKeys, film: { var f = FilmSettings(); f.loop = it.filmLoop; return f }())
        a.cam = it.filmKeys.isEmpty ? .still : .film
        return a
    }
}
