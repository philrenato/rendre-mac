import AppKit
import RendreScene

/// The menu bar's commands on the window's document: each calls the path its on-screen control calls, and
/// `validateMenuCommand` enables, titles and checks the item from the same state that control reads.
extension Document {
    // MARK: Edit

    /// Find Material…: the materials drawer, its search field focused.
    @objc func findMaterial(_ sender: Any?) {
        showTab(1)
        if let d = drawer { window?.makeFirstResponder(d.searchField) }
    }

    @objc func editMaterialMenu(_ sender: Any?) {
        guard let pi = viewport?.selectedPart, pi >= 0 else { return }
        openEditor(pi)
    }

    @objc func resetMaterialMenu(_ sender: Any?) { resetEditedPart() }

    @objc func togglePartVisibleMenu(_ sender: Any?) {
        guard let pi = viewport?.selectedPart, pi >= 0 else { return }
        setPartVisible(pi, !isPartVisible(pi))
    }

    @objc func deselectPartMenu(_ sender: Any?) {
        guard let vp = viewport, vp.selectedPart >= 0 else { return }
        vp.selectedPart = -1
        selectionChanged(-1)
    }

    // MARK: View

    @objc func showEnvironmentTab(_ sender: Any?) { showTab(0) }
    @objc func showMaterialsTab(_ sender: Any?) { showTab(1) }
    @objc func showEditorTab(_ sender: Any?) { showTab(2) }
    @objc func showBatchTab(_ sender: Any?) { showTab(3) }

    /// Behind the model: surround (the cove) or flat (the background color alone).
    @objc func toggleBehindMenu(_ sender: Any?) {
        var s = env
        s.visible.toggle()
        envEdited(s, final: true)
    }

    @objc func cancelCompareMenu(_ sender: Any?) {
        if abPhase == .waitingB { abCancel() } else if abPhase == .showing { viewport?.compareView?.onClose?() }
    }

    // MARK: Render

    /// Stop Render: the still, the movie or the batch now rendering keeps what it has; a preview ends.
    @objc func stopRenderMenu(_ sender: Any?) {
        if batchRunning { batchStop(); return }
        if movieRecording || filmPreviewing { movieCancel = true; stillJob?.cancel(); return }
        if stillJob != nil { stopStill(); return }
        if turntablePreviewing { stopTurntablePreview() }
        if shotPreviewing { stopShotPreview() }
    }

    var somethingRendering: Bool {
        stillJob != nil || movieRecording || filmPreviewing || batchRunning || turntablePreviewing || shotPreviewing
    }

    @objc func toggleTransparentMenu(_ sender: Any?) {
        setTransparent(!stillSettings.transparent)
        filmCard?.sync(); turntableCard?.sync()
    }

    @objc func toggleDenoiseMenu(_ sender: Any?) { stillSettings.denoise.toggle() }

    @objc func previewShotMenu(_ sender: Any?) { toggleShotPreview() }

    @objc func renderShotMenu(_ sender: Any?) {
        guard let s = shotSession else { return }
        if s.mode == .move { animShotKeep(); guard animSetCamera(.shot) else { return }; closeShots(); openAnimRender() } else { renderShot() }
    }

    @objc func saveShotMenu(_ sender: Any?) { shotsCard?.save(sender) }

    @objc func previousKeyMenu(_ sender: Any?) { stepFilmKey(-1) }
    @objc func nextKeyMenu(_ sender: Any?) { stepFilmKey(1) }
    @objc func deleteKeyMenu(_ sender: Any?) { deleteFilmKey() }
    @objc func clearKeysMenu(_ sender: Any?) { clearFilmKeys() }
    @objc func previewFilmMenu(_ sender: Any?) { toggleFilmPreview() }
    @objc func renderFilmMenu(_ sender: Any?) { openAnimRender() }
    @objc func playAnimationMenu(_ sender: Any?) { animTogglePlay() }
    @objc func stopAnimationMenu(_ sender: Any?) { animStop() }
    @objc func saveFilmInfoMenu(_ sender: Any?) { saveFilmInfo() }
    @objc func animateBreakupMenu(_ sender: Any?) { toggleAnimateBreakup() }

    @objc func previewTurntableMenu(_ sender: Any?) { toggleTurntablePreview() }
    @objc func recordTurntableMenu(_ sender: Any?) { guard animSetCamera(.turn) else { return }; openAnimRender() }

    @objc func addFilmToBatchMenu(_ sender: Any?) { batchAddFilm() }
    @objc func startBatchMenu(_ sender: Any?) { if !batchRunning { batchStartClicked() } }
    @objc func pauseBatchMenu(_ sender: Any?) { batchPauseToggle() }
    @objc func clearFinishedMenu(_ sender: Any?) { batchClearDone() }
    @objc func toggleBudgetMenu(_ sender: Any?) { showTab(3); batchDrawer?.toggleBudget() }
    @objc func revealBatchFolderMenu(_ sender: Any?) { batchRevealFolder() }

    /// Show Light Rig: the environment drawer, its Light Rig fold opened or closed (an active rig never folds).
    @objc func toggleLightRigMenu(_ sender: Any?) {
        guard let rig = envDrawer?.rig else { return }
        let open = !(rig.open && tabs?.selected == 0)
        showTab(0)
        if open != rig.open, open || lights.isEmpty { rig.setOpen(open) }
    }

    @objc func applyLightPresetMenu(_ sender: Any?) {
        guard let id = (sender as? NSMenuItem)?.representedObject as? String else { return }
        showTab(0); envDrawer?.rig.setOpen(true)
        applyLightPreset(id)
    }

    @objc func addLightMenu(_ sender: Any?) { showTab(0); envDrawer?.rig.setOpen(true); addLight() }
    @objc func clearLightsMenu(_ sender: Any?) { clearLights() }

    // MARK: validation

    func validateMenuCommand(_ item: NSValidatedUserInterfaceItem) -> Bool? {
        let mi = item as? NSMenuItem
        let live = viewport?.renderer != nil
        let free = live && !stageBusy
        // what only moves the stage (film keys, the cards): not while something renders, a paused batch aside
        let quiet = live && stillJob == nil && !movieRecording && !filmPreviewing
        func on(_ b: Bool) { if !Self.mutated("menuNoValidate") { mi?.state = b ? .on : .off } }
        func title(_ s: String) { if !Self.mutated("menuNoValidate") { mi?.title = s } }
        let sel = viewport?.selectedPart ?? -1
        let v: Bool
        switch item.action {
        case #selector(findMaterial(_:)): v = drawer != nil
        case #selector(editMaterialMenu(_:)): v = live && sel >= 0
        case #selector(resetMaterialMenu(_:)): v = live && editorPart >= 0 && overrides[editorPart] != nil
        case #selector(chooseImage(_:)): v = live && (editorPart >= 0 || sel >= 0)
        case #selector(chooseLabel(_:)): v = live && labelPart() >= 0
        case #selector(reliefCarveMenu(_:)): v = live && (viewport?.renderer?.scene.groundPart ?? -1) >= 0
        case #selector(volumeFieldMenu(_:)): v = live && volumePart() >= 0
        case #selector(renderPasses(_:)): v = free
        case #selector(contactSheet(_:)), #selector(contactSheetStudios(_:)), #selector(contactSheetFinishes(_:)): v = free && !contactRunning
        case #selector(contactSheetLooks(_:)): v = free && !contactRunning && !looks.isEmpty
        case #selector(contactSheetMoods(_:)): v = free && !contactRunning
        case #selector(toggleRegion(_:)): on(viewport?.region != nil || viewport?.regionArmed == true); v = live
        case #selector(toggleLens(_:)): on(viewport?.lens != nil); v = live
        case #selector(toggleStatsHUD(_:)): on(Prefs.statsHUD); v = true
        case #selector(toggleExplodre(_:)): on(ex.panelOpen); v = live
        case #selector(editHDRI(_:)): on(hdriEditor != nil); v = live
        case #selector(togglePartVisibleMenu(_:)):
            title(sel >= 0 && !isPartVisible(sel) ? "Show Part" : "Hide Part")
            v = live && sel >= 0
        case #selector(deselectPartMenu(_:)): v = live && sel >= 0
        case #selector(showEnvironmentTab(_:)): on(tabs?.selected == 0); v = tabs != nil
        case #selector(showMaterialsTab(_:)): on(tabs?.selected == 1); v = tabs != nil
        case #selector(showEditorTab(_:)): on(tabs?.selected == 2); v = tabs != nil
        case #selector(showBatchTab(_:)): on(tabs?.selected == 3); v = tabs != nil
        case #selector(toggleBehindMenu(_:)): on(env.visible); v = live
        case #selector(cancelCompareMenu(_:)): v = abPhase == .waitingB || abPhase == .showing
        case #selector(stopRenderMenu(_:)): v = somethingRendering
        case #selector(toggleTransparentMenu(_:)): on(stillSettings.transparent); v = live && !movieRecording && stillJob == nil
        case #selector(toggleDenoiseMenu(_:)): on(stillSettings.denoise); v = stillSheetOpen == nil
        case #selector(toggleRecipeInRenders(_:)): on(Prefs.embedRecipe); v = true
        case #selector(toggleUseOtherComputers(_:)): on(Prefs.useOtherComputers); v = true
        case #selector(showComputers(_:)): v = true
        case #selector(loadScene(_:)): v = canSwapScene
        case #selector(copyShareLink(_:)), #selector(showBackgroundColor(_:)): v = live
        case #selector(previewShotMenu(_:)):
            title(shotPreviewing ? "Stop Shot Preview" : "Preview Shot")
            v = shotPreviewing || (shotSession?.presetId != nil && shotSession?.mode == .move && !movieRecording)
        case #selector(renderShotMenu(_:)): v = shotSession?.presetId != nil && !movieRecording
        case #selector(saveShotMenu(_:)): v = shotsCard != nil && activeShot() != nil
        case #selector(previousKeyMenu(_:)): v = quiet && filmKeys.count > 1 && filmCur != 0
        case #selector(nextKeyMenu(_:)): v = quiet && filmKeys.count > 1 && filmCur >= 0 && filmCur < filmKeys.count - 1
        case #selector(deleteKeyMenu(_:)), #selector(clearKeysMenu(_:)): v = quiet && !filmKeys.isEmpty
        case #selector(previewFilmMenu(_:)):
            title(animPlaying ? "Stop Animation" : "Play Animation")
            v = animPlaying || (free && animDoesMove)
        case #selector(renderFilmMenu(_:)): v = free && animDoesMove
        case #selector(saveFilmInfoMenu(_:)): v = filmInfo != nil
        case #selector(animateBreakupMenu(_:)):
            on(film.animateBreakup)
            v = quiet && lights.contains { $0.breakup?.on == true }
        case #selector(previewTurntableMenu(_:)):
            title(turntablePreviewing ? "Stop Turntable Preview" : "Preview Turntable")
            v = turntablePreviewing || (free && hasImports && !(animPlaying))
        case #selector(recordTurntableMenu(_:)): v = free && hasImports
        case #selector(addFilmToBatchMenu(_:)): v = live && animDoesMove
        case #selector(startBatchMenu(_:)): v = !stageBusy && batchItems.contains { $0.status == .pending }
        case #selector(pauseBatchMenu(_:)): title(batchPaused ? "Resume Batch" : "Pause Batch"); v = batchRunning
        case #selector(clearFinishedMenu(_:)): v = batchItems.contains { $0.status == .done || $0.status == .error || $0.status == .held }
        case #selector(toggleBudgetMenu(_:)): on(budgetHours != nil); v = !batchRunning
        case #selector(revealBatchFolderMenu(_:)): v = batchFolder != nil
        case #selector(toggleLightRigMenu(_:)): on(envDrawer?.rig.open == true && tabs?.selected == 0); v = envDrawer != nil
        case #selector(applyLightPresetMenu(_:)): v = live && !movieRecording && stillJob == nil
        case #selector(addLightMenu(_:)): v = live && !movieRecording && stillJob == nil && lights.count < LightRig.addMax
        case #selector(clearLightsMenu(_:)): v = live && !lights.isEmpty && !movieRecording && stillJob == nil
        case #selector(openShotsMenu(_:)): on(shotsCard != nil); v = quiet
        case #selector(openFilmMenu(_:)): on(filmCard != nil); v = live && stillJob == nil
        case #selector(openTurntableMenu(_:)): on(turntableCard != nil); v = quiet
        case #selector(addToBatchMenu(_:)): v = live && stillSheetOpen == nil
        default: return nil
        }
        return Self.mutated("menuNoValidate") ? true : v
    }
}
