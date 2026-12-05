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
        Self.rememberStill(s)
        if aspectChanged { setRenderAspect(s.aspect) }
    }

    // MARK: Views

    /// Saved views: customShots that keep an exact camera.
    var cameraViews: [ShotPreset] { customShots.filter { $0.cam != nil } }

    func refreshViews() {
        viewport?.controls.look.showViews(cameraViews.map { ($0.id, $0.name) }, current: currentViewId)
    }

    /// A view picked: the camera exactly as it was saved, one undo step.
    func pickView(_ id: String) {
        guard let v = cameraViews.first(where: { $0.id == id }), let cam = v.cam else { return }
        currentViewId = id
        setCamera(cam.camera(groundY: groundY), actionName: "Camera View")
        refreshViews()
        viewport?.flash("“\(v.name)”", seconds: 1.4)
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
        let id = "custom_" + String((0 ..< 7).map { _ in "0123456789abcdefghijklmnopqrstuvwxyz".randomElement()! })
        let cv = CameraView(c)
        var e = ShotPreset(id: id, kind: "still", name: name, tags: "camera view", az: [0, 0], el: [cv.elevation, cv.elevation], fov: [c.fovDegrees, c.fovDegrees])
        if !Self.mutated("viewDropsCamera") { e.cam = cv }
        customShots.append(e)
        currentViewId = id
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
