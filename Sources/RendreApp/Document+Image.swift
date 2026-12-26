import AppKit
import simd

/// IMAGE (the still's size and shape, shared with the Render sheet) and CAMERA › Views (saved camera views, the
/// scene's customShots that carry an exact camera).
extension Document {
    func wireImage(_ vp: Viewport) {
        let p = vp.controls.look
        p.image.onChange = { [weak self] st in self?.setStillSize(st) }
        p.onView = { [weak self] id in self?.pickView(id) }
        p.onSaveView = { [weak self] in self?.saveViewPressed() }
        p.onRenameView = { [weak self] in self?.renameViewPressed() }
        p.onDeleteView = { [weak self] in self?.deleteCurrentView() }
        p.onLockView = { [weak self] on in guard let self, let id = self.currentViewId else { return }; self.lockView(id, on) }
        vp.onTwistTake = { [weak self] in self?.takeTwist() ?? false }
        vp.onTwist = { [weak self] turn, over in self?.twistStudio(by: turn, over: over) }
        p.image.show(stillSettings)
        refreshViews()
    }

    /// IMAGE changed the size or shape: those fields are taken (the rest of the still's settings stay this window's),
    /// and the safe box follows the aspect.
    func setStillSize(_ st: StillSettings) {
        var s = stillSettings
        s.aspect = st.aspect; s.longEdge = st.longEdge; s.width = st.width; s.height = st.height
        s.unit = st.unit; s.dpi = st.dpi; s.lockAspect = st.lockAspect
        let aspectChanged = abs(s.aspect - stillSettings.aspect) > 1e-9
        stillSettings = s
        rememberStill(s)
        if aspectChanged { setRenderAspect(s.aspect) }
    }

    // MARK: Views

    /// Saved views: customShots that keep an exact camera.
    var cameraViews: [ShotPreset] { customShots.filter { $0.cam != nil } }

    func refreshViews() {
        let locked = cameraViews.first { $0.id == currentViewId && $0.lock }
        viewport?.lockedView = locked?.name
        viewport?.controls.look.showViews(cameraViews.map { ($0.id, $0.lock ? $0.name + " · locked" : $0.name) }, current: currentViewId,
                                          name: cameraViews.first { $0.id == currentViewId }?.name, locked: locked != nil)
    }

    /// A view picked: the camera exactly as it was saved, one undo step.
    func pickView(_ id: String) {
        guard let v = cameraViews.first(where: { $0.id == id }), let cam = v.cam else { return }
        if v.lock, match != nil { closePhotoMatch(keep: false) }
        currentViewId = id
        setCamera(cam.camera(groundY: groundY), actionName: "Camera View", toView: true)
        refreshViews()
        viewport?.flash("“\(v.name)”", seconds: 1.4)
    }

    /// Lock Camera: the camera goes back to the view and rests there. One undo step.
    func lockView(_ id: String, _ on: Bool) {
        guard let v = cameraViews.first(where: { $0.id == id }), let cam = v.cam, v.lock != on else { refreshViews(); return }
        guard let um = undoManager else { return }
        if on, match != nil { closePhotoMatch(keep: false) }   // it moves the camera
        flushPendingEnvUndo()
        let own = um.groupingLevel == 0, byEvent = um.groupsByEvent
        if own { um.groupsByEvent = false; um.beginUndoGrouping() }
        if on { setCamera(cam.camera(groundY: groundY), actionName: "Lock Camera", toView: true) }
        putLock(id, on)
        if own { um.endUndoGrouping(); um.groupsByEvent = byEvent }
    }

    private func putLock(_ id: String, _ on: Bool) {
        guard let i = customShots.firstIndex(where: { $0.id == id }) else { return }
        undoManager?.registerUndo(withTarget: self) { doc in MainActor.assumeIsolated { doc.putLock(id, !on) } }
        undoManager?.setActionName(on ? "Lock Camera" : "Unlock Camera")
        customShots[i].lock = on
        autosaveSoon()
    }

    // MARK: twist

    /// Whether a twist on the trackpad may turn the studio now; a locked view does not stop it.
    private func takeTwist() -> Bool {
        viewport?.renderer != nil && !jobRunning && viewport?.cameraLocked != true && aimArmed == nil && !paintOn && match == nil
    }

    private func twistStudio(by turn: Double, over: Bool) {
        let from = twistFrom ?? env.rot
        twistFrom = over ? nil : from
        var s = env
        s.rot = ((from + turn).rounded().truncatingRemainder(dividingBy: 360) + 360).truncatingRemainder(dividingBy: 360)
        envEdited(s, final: over)
        viewport?.flash("studio \(Int(s.rot))°", seconds: 1)
    }

    /// A script run's answer to the name prompt.
    nonisolated(unsafe) static var scriptViewName: String?

    private func askName(_ title: String, _ initial: String, _ done: @escaping (String) -> Void) {
        if let n = Self.scriptViewName { done(n); return }
        guard let w = windowControllers.first?.window else { return }
        let a = NSAlert()
        a.messageText = title
        let f = NSTextField(string: initial)
        f.frame = NSRect(x: 0, y: 0, width: 240, height: 22)
        a.accessoryView = f
        a.addButton(withTitle: "Save"); a.addButton(withTitle: "Cancel")
        a.beginSheetModal(for: w) { r in
            MainActor.assumeIsolated {
                let n = f.stringValue.trimmingCharacters(in: .whitespaces)
                if r == .alertFirstButtonReturn, !n.isEmpty { done(n) }
            }
        }
        a.window.initialFirstResponder = f
    }

    func saveViewPressed() {
        guard viewport?.camera != nil else { return }
        askName("Name this view", "View \(cameraViews.count + 1)") { [weak self] n in self?.saveView(named: n) }
    }

    /// The camera as it stands, kept as a still in this scene's shots with its exact camera.
    func saveView(named name: String) {
        guard let c = viewport?.camera else { return }
        let e = ShotPreset.view(name, CameraView(c))
        customShots.append(e)
        currentViewId = e.id
        updateChangeCount(.changeDone)
        shotsCard?.rebuildTiles(); shotsCard?.sync()
        refreshViews()
        viewport?.flash("Saved view “\(name)” — Views and Shots › Stills both list it.", seconds: 3)
    }

    func renameViewPressed() {
        guard let id = currentViewId, let v = cameraViews.first(where: { $0.id == id }) else { refreshViews(); return }
        askName("Rename this view", v.name) { [weak self] n in self?.renameView(id, to: n) }
        refreshViews()
    }

    func renameView(_ id: String, to name: String) {
        guard let i = customShots.firstIndex(where: { $0.id == id }) else { return }
        customShots[i].name = name
        updateChangeCount(.changeDone)
        shotsCard?.rebuildTiles(); shotsCard?.sync()
        refreshViews()
    }

    func deleteCurrentView() {
        guard let id = currentViewId, let i = customShots.firstIndex(where: { $0.id == id }) else { refreshViews(); return }
        let name = customShots[i].name
        customShots.remove(at: i)
        currentViewId = nil
        updateChangeCount(.changeDone)
        shotsCard?.rebuildTiles(); shotsCard?.sync()
        refreshViews()
        viewport?.flash("Deleted view “\(name)”.", seconds: 2)
    }
}

extension Document {
    /// A world point in the stage's view coordinates; nil behind the camera.
    func stagePoint(_ p: SIMD3<Double>) -> NSPoint? {
        guard let vp = viewport, vp.camera != nil, vp.bounds.width > 0, vp.bounds.height > 0 else { return nil }
        return vp.viewPoint(p)
    }
}
