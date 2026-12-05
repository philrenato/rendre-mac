import AppKit
import RendreScene

/// Field media in the live scene: rtBindSceneFields + rtSdfBindToPart + rtVolInfoUpload. The first import wearing a
/// field medium has its mesh baked (cached per part and triangle count) and bound; every applied record repacks volInfo.
extension Document {
    func wireVolume(_ me: MaterialEditor) {
        me.volTime = { [weak self] in self?.volTime ?? 0 }
        me.onVolTime = { [weak self] t in self?.setVolTime(t) }
        me.volResume = { [weak self] in self?.volResume ?? [:] }
        me.onVolResume = { [weak self] id, v in self?.volResume[id] = v }
    }

    /// The part Edit › Volume Field acts on: the editor's, else the selected one (never the Floor).
    func volumePart() -> Int {
        guard let r = viewport?.renderer else { return -1 }
        let pi = editorPart >= 0 ? editorPart : (viewport?.selectedPart ?? -1)
        return pi >= 0 && pi < r.scene.partCount - 1 ? pi : -1
    }

    /// Edit › Volume Field: a medium's Fill goes to Field (seeding a stack); any other material takes the shelf's
    /// field medium, Resin, Smoke. The editor opens on the part.
    @objc func volumeFieldMenu(_ sender: Any?) {
        let pi = volumePart()
        guard pi >= 0, let vp = viewport else { return }
        if !MatRecord.truthy(effectiveRecord(pi)?["medium"]) {
            guard let mi = Swatches.shared.catalog?.index(named: "Resin, Smoke") else { return }
            apply(mi, to: pi)
        }
        openEditor(pi)
        editor?.setSource("field")
        if let row = editor?.sliders["medDissolve"] { row.scrollToVisible(row.bounds) }
        vp.flash("Volume field on \(pi < partNames.count ? partNames[pi] : "part")")
    }

    /// rtVolSetTime: scene time, not a document edit; a scene without a bound field ignores it.
    func setVolTime(_ t: Double) {
        guard volTime != t else { return }
        volTime = t
        guard let r = viewport?.renderer, r.scene.fieldPart >= 0 else { return }
        refreshVolume()
        viewport?.materialChanged()
    }

    /// The field part, its bake when it changed, and the uniform packed from its record. The caller restarts. A bake
    /// not yet cached runs off the main thread with its progress over the stage; the part binds no field until it
    /// lands, then this runs again and the viewport restarts.
    func refreshVolume() {
        guard !Self.mutated("fieldIgnored"), let vp = viewport, let r = vp.renderer else { return }
        let imports = max(0, r.scene.partCount - 1)
        let pi = (0 ..< imports).first { VolumeField.fieldRecord(effectiveRecord($0)) != nil } ?? -1
        var bake: VolumeField.Bake?, grid = pi == r.scene.fieldPart ? r.scene.fieldGrid : nil
        if pi >= 0 && grid == nil {
            // keyed by the scene on the GPU (a load or an Update Model is a new one) and the part; one too large to
            // bake is not tried again on every edit
            let key = "\(sceneGeneration)|\(pi)"
            if let b = volumeBakes[key] { bake = b; grid = b.grid }
            else if volumeBaking != key, !volumeBakeRefused.contains(key) { startVolumeBake(r.scene.soup(part: pi), key: key, part: pi) }
        }
        let bound = grid != nil ? pi : -1
        let info = VolumeField.volInfo(grid: grid, field: bound >= 0 ? VolumeField.fieldRecord(effectiveRecord(bound)) : nil,
                                       part: bound >= 0 ? bound : nil, T: volTime, resume: volResume)
        try? r.scene.setVolume(info, bake: bake, part: bound, device: r.k.ctx.device)
    }

    private func startVolumeBake(_ pos: [Float], key: String, part pi: Int) {
        guard volumeBaking != key, let vp = viewport else { return }
        volumeBaking = key
        let label = "Baking volume for \(pi < partNames.count ? partNames[pi] : "part")…"
        vp.showProgress(label, fraction: 0)
        volumeBakeSeen = (false, 0)
        final class Box: @unchecked Sendable { weak var doc: Document?; init(_ d: Document) { doc = d } }
        let box = Box(self)
        let report: @Sendable (Double) -> Void = { f in
            DispatchQueue.main.async { MainActor.assumeIsolated {
                guard let d = box.doc, d.volumeBaking == key else { return }
                d.viewport?.showProgress(label, fraction: f)
                if let seen = d.volumeBakeSeen { d.volumeBakeSeen = (seen.offMain, max(seen.shown, f)) }
            } }
        }
        Task.detached(priority: .userInitiated) {
            let offMain = pthread_main_np() == 0
            let b = VolumeField.bake(pos, progress: report)
            await MainActor.run {
                guard let d = box.doc, d.volumeBaking == key else { return }
                d.volumeBaking = nil
                d.volumeBakeSeen?.offMain = offMain
                d.viewport?.showProgress(nil)
                guard let b else { d.volumeBakeRefused.insert(key); d.viewport?.flash("That mesh is too large to bake as a volume.", seconds: 6); return }
                d.volumeBakes[key] = b
                if !b.signed { d.viewport?.flash("This part has \(b.issues), so its volume reads as a shell.", seconds: 6) }
                d.refreshVolume()
                d.viewport?.materialChanged()
            }
        }
    }
}
