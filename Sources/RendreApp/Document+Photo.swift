import AppKit
import UniformTypeIdentifiers
import RendreDoc

/// What choosing or clearing a photo changes: the record, the frame it shapes, and the cutout settings it turns off.
struct PhotoState {
    var record: PhotoRecord?
    var aspect: Double
    var longEdge: Int
    var transparent: Bool
    var backplate: URL?
}

/// The photo behind the model (rendre.html rt.photo): look.photo with look.frame, one undo step a change.
extension Document {
    var photoState: PhotoState {
        PhotoState(record: photo, aspect: stillSettings.aspect, longEdge: stillSettings.longEdge, transparent: stillSettings.transparent,
                   backplate: stillSettings.backplate)
    }

    /// The stage takes the record as it stands; a change the tracer reads starts the samples over.
    func applyPhoto(from old: PhotoRecord?) {
        envDrawer?.showPhoto(photo)
        guard let vp = viewport, let r = vp.renderer else { return }
        r.photo = photo
        if let new = photo, let old, !new.retraces(from: old) { vp.remixChanged() } else { vp.materialChanged() }
        vp.lens?.invalidate()
    }

    private func applyPhotoState(_ s: PhotoState) {
        let old = photo
        photo = s.record
        photoDragStart = nil
        if s.aspect != stillSettings.aspect || s.longEdge != stillSettings.longEdge {
            stillSettings.setAspect(s.aspect); stillSettings.setLongEdge(s.longEdge)
            if !Self.mutated("aspectSplit") { film.aspect = stillSettings.aspect }
            viewport?.safeAspect = docAspect
            filmCard?.sync(); animRenderCard?.sync(); turntableCard?.sync(); shotsCard?.sync()
        }
        stillSettings.backplate = s.backplate
        setTransparent(s.transparent)
        applyPhoto(from: old)
        showFloorRows()
    }

    /// One undo step from `from` to what stands now.
    func registerPhotoUndo(_ from: PhotoState, actionName: String) {
        flushPendingEnvUndo()
        undoManager?.registerUndo(withTarget: self) { doc in
            MainActor.assumeIsolated {
                let now = doc.photoState
                doc.applyPhotoState(from)
                doc.registerPhotoUndo(now, actionName: actionName)
            }
        }
        undoManager?.setActionName(actionName)
    }

    /// A change to the record: live while held, one undo step on release (from where the drag began).
    func editPhoto(final: Bool, _ actionName: String, _ change: (inout PhotoRecord) -> Void) {
        guard var p = photo, !viewHeldForJob else { envDrawer?.showPhoto(photo); return }
        if photoDragStart == nil { photoDragStart = photoState }
        let old = photo
        change(&p)
        defer { showFloorRows() }
        photo = p
        applyPhoto(from: old)
        guard final else { return }
        let from = photoDragStart
        photoDragStart = nil
        if let from, from.record != photo { registerPhotoUndo(from, actionName: actionName) }
    }

    /// The photo scaled and turned about a point of the frame, then moved (rtPhotoFrom's units: frame heights).
    func placePhoto(about m: SIMD2<Double>, scale k: Double, turn: Double, by t: SIMD2<Double>, final: Bool) {
        if final && photoDragStart == nil { return }
        editPhoto(final: final, "Place Photo") { p in
            let s = max(0.05, min(20, p.s * k)), g = s / p.s, a = turn * .pi / 180
            let dx = (p.x - m.x) * g, dy = (p.y - m.y) * g
            p.s = s
            if turn != 0 { p.r = (p.r + turn + 540).truncatingRemainder(dividingBy: 360) - 180 }
            p.x = m.x + dx * cos(a) - dy * sin(a) + t.x
            p.y = m.y + dx * sin(a) + dy * cos(a) + t.y
        }
    }

    /// A picture file becomes the photo: the frame takes its shape and size, the cutout and its backplate go off and the
    /// Floor shows (the shadow falls on it).
    func setPhotoFile(_ url: URL) {
        guard viewport?.renderer != nil, !viewHeldForJob else { return }
        guard let data = try? Data(contentsOf: url), let p = PhotoImage.record(file: data, name: url.lastPathComponent) else {
            viewport?.flash("That picture could not be read.", seconds: 4); return
        }
        let from = photoState
        floorHiddenByScene = false
        var s = from
        s.record = p; s.transparent = false; s.backplate = nil
        s.aspect = p.w / p.h; s.longEdge = Int(max(p.w, p.h))
        applyPhotoState(s)
        guard viewport?.renderer?.photoShown == true else {
            applyPhotoState(from)
            viewport?.flash("The photo could not be shown on this Mac.", seconds: 6); return
        }
        registerPhotoUndo(from, actionName: from.record == nil ? "Photo" : "Swap Photo")
    }

    func clearPhoto() {
        guard photo != nil, !viewHeldForJob else { return }
        closePhotoMatch(keep: false)
        let from = photoState
        var s = from
        s.record = nil
        applyPhotoState(s)
        registerPhotoUndo(from, actionName: "Clear Photo")
    }

    /// A script run's answer to the photo's open panel.
    nonisolated(unsafe) static var scriptPhoto: URL?

    func choosePhoto() {
        if let u = Self.scriptPhoto { setPhotoFile(u); return }
        guard let w = windowControllers.first?.window else { return }
        let p = NSOpenPanel()
        p.allowedContentTypes = [.png, .jpeg, .heic, .tiff, .gif, .webP, .bmp]
        p.beginSheetModal(for: w) { [weak self] r in
            guard r == .OK, let u = p.url else { return }
            MainActor.assumeIsolated { self?.setPhotoFile(u) }
        }
    }

    /// look.photo and look.frame as the web writes them; a cleared photo takes both with it.
    func writePhoto(into doc: RendreDocument) {
        var l = doc.look ?? JSONObject()
        if let p = photo, !Self.mutated("photoNotSaved") {
            l["photo"] = .object(p.json)
            var f = l["frame"]?.object ?? JSONObject()
            f["aspect"] = .num(stillSettings.aspect); f["long"] = .num(Double(stillSettings.longEdge))
            l["frame"] = .object(f)
        } else if PhotoRecord(json: l["photo"]) != nil {
            l["photo"] = nil; l["frame"] = nil
        } else { return }
        doc.look = l
    }
}
