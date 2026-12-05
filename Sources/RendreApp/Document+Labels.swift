import AppKit
import UniformTypeIdentifiers
import simd
import RendreDoc
import RendreScene

/// The labels (the web's [11] LABELS): per part, in list order, plus those on no part (a migrated decal whose part is
/// gone). One undo step per change; Save writes each part's as its record's `labels`, the rest as the scene's `labels`
/// and the pictures once each as `labelImages`.
struct LabelState: Equatable {
    var parts: [[Label]] = []
    var world: [Label] = []

    func list(_ part: Int) -> [Label] { part < 0 ? world : (part < parts.count ? parts[part] : []) }
    mutating func set(_ part: Int, _ ls: [Label]) {
        if part < 0 { world = ls; return }
        while parts.count <= part { parts.append([]) }
        parts[part] = ls
    }
    var all: [Label] { parts.flatMap { $0 } + world }
}

/// A label by its part (−1: on no part) and its place in that part's list.
struct LabelRef: Equatable { var part: Int; var k: Int }

extension Document {
    /// What + Label… answers in a script run.
    nonisolated(unsafe) static var scriptLabelURL: URL?
    /// Gates: a video added to a label is embedded (true) or referenced by its path.
    nonisolated(unsafe) static var scriptVideoEmbed = true

    func wireLabels(_ row: LabelRow, _ vp: Viewport) {
        row.onAdd = { [weak self] in self?.chooseLabel(nil) }
        row.onProj = { [weak self] k in self?.setLabelProjection(Label.Projection.allCases[max(0, min(3, k))]) }
        row.onFinish = { [weak self] k in self?.editLabel(actionName: "Label Finish") { $0.finish = Label.Finish.allCases[max(0, min(3, k))] } }
        row.onSize = { [weak self] v, final in
            self?.labelSlide(final: final) { L in L.size = max(5, v) / 200 * (L.proj == .uv ? 1 : L.span) }
        }
        row.onOpacity = { [weak self] v, final in self?.labelSlide(final: final) { $0.opacity = max(0, min(100, v)) / 100 } }
        row.onRotation = { [weak self] v, final in self?.labelSlide(final: final) { $0.rot = max(-180, min(180, v)) } }
        row.onPick = { [weak self] in self?.armLabelPick(!(self?.labelPick ?? true)) }
        row.onPixels = { [weak self] v, final in self?.labelSlide(final: final) { $0.pixels = max(0, min(4095, Int(v.rounded()))) } }
        row.onStripe = { [weak self] v, final in self?.labelSlide(final: final) { $0.stripe = max(0, min(100, v)) / 100 } }
        row.onVideo = { [weak self] in self?.chooseLabelVideo() }
        row.onRound = { [weak self] on in self?.editLabel(actionName: "Label Round") { $0.round = on } }
        row.onLoop = { [weak self] on in self?.editLabel(actionName: "Label Loop") { $0.video?.loop = on } }
        row.onGlow = { [weak self] v, final in self?.labelSlide(final: final) { $0.emissive = max(0, min(20, v)) } }
        row.onMode = { [weak self] k in self?.setVideoMode(k == 1 ? .keyed : .follow) }
        row.onMoment = { [weak self] v, final in self?.scrubVideo(v, final: final) }
        row.onFrame = { [weak self] n in
            guard let self, let L = self.selectedLabel, let v = L.video, let c = self.labelVideos.clip(v.src) else { return }
            self.scrubVideo(Double(n) * c.frameDuration.seconds, final: true)
        }
        row.onRate = { [weak self] v, final in self?.labelSlide(final: final) { $0.video?.rate = max(0.1, min(4, v)) } }
        row.onChapter = { [weak self] i in self?.jumpToChapter(i) }
        row.onKey = { [weak self] in self?.keyVideoHere() }
        row.onKeyRemove = { [weak self] i in self?.editLabel(actionName: "Remove Video Key") { if let n = $0.video?.keys.count, i < n { $0.video?.keys.remove(at: i) } } }
        row.onKeysClear = { [weak self] in self?.editLabel(actionName: "Clear Video Keys") { $0.video?.keys = [] } }
        row.onOffset = { [weak self] v, final in self?.labelSlide(final: final) { $0.video?.offset = v } }
        row.onRemove = { [weak self] in
            guard let self, let s = self.labelSel else { return }
            self.removeLabel(s); self.viewport?.flash("Label removed.", seconds: 1.8)
        }
        vp.onClickPoint = { [weak self] p in self?.labelClick(p) ?? false }
        vp.decalOutline = { [weak self] in self?.labelOutlinePoints() }
    }

    /// The selected label, when it still exists.
    var selectedLabel: Label? {
        guard let s = labelSel else { return nil }
        let ls = labels.list(s.part)
        return s.k >= 0 && s.k < ls.count ? ls[s.k] : nil
    }

    /// Every part's labels where their parts now are (a label rides the corners it is anchored to).
    func shownLabels() -> [[Label]] {
        guard let r = viewport?.renderer, !Self.mutated("labelIgnoresPartTransform") else { return labels.parts }
        return LabelPack.moved(labels.parts) { pi, cs in r.scene.shownCorners(part: pi, cs) }
    }

    /// One label where its part now is.
    func shownLabel(_ L: Label, part pi: Int) -> Label {
        guard pi >= 0, let a = L.anchor, let r = viewport?.renderer, !Self.mutated("labelIgnoresPartTransform") else { return L }
        return L.moved(to: r.scene.shownCorners(part: pi, a.corners))
    }

    /// Three corners of part `pi` to anchor a label to, where they show now.
    func labelAnchor(_ pi: Int) -> LabelAnchor? {
        guard pi >= 0, let r = viewport?.renderer, let cs = LabelAnchor.pick(r.scene.anchorCorners(part: pi)),
              let at = r.scene.shownCorners(part: pi, cs) else { return nil }
        return LabelAnchor(corners: cs, at: at)
    }

    /// The labels' uniform again from where the parts now are (a part moved; nothing about the labels changed).
    func labelsFollow() {
        guard labels.all.contains(where: { $0.anchor != nil || $0.video != nil }) else { return }
        repackLabels()
        viewport?.materialChanged()
        viewport?.refreshDecalOutline()
    }

    /// The selected label's outline while the editor shows it, not armed, not hidden.
    func labelOutlinePoints() -> [SIMD3<Double>]? {
        guard !labelPick, let L0 = selectedLabel, let sel = labelSel, case let L = shownLabel(L0, part: sel.part), !L.hidden, let row = editor?.labelRow, row.window != nil,
              !row.isHiddenOrHasHiddenAncestor, row.panelShown else { return nil }
        return L.outline
    }

    /// _rtLabelPart: the editor's part unless it is the floor or empty, else the selected one, else the first visible part.
    func labelPart() -> Int {
        guard let r = viewport?.renderer else { return -1 }
        func ok(_ i: Int) -> Bool { i >= 0 && i < partBoxes.count && i != r.scene.groundPart && partBoxes[i] != nil }
        if ok(editorPart) { return editorPart }
        let sel = viewport?.selectedPart ?? -1
        if ok(sel) { return sel }
        return partBoxes.indices.first { ok($0) && isPartVisible($0) } ?? -1
    }

    /// Edit › Add Label…: a PNG, JPG or SVG on the editor's part.
    @objc func chooseLabel(_ sender: Any?) {
        guard let vp = viewport, vp.renderer != nil else { return }
        if let u = Self.scriptLabelURL { if !Self.mutated("labelIgnored") { addLabel(u) }; return }
        guard let w = window else { return }
        let p = NSOpenPanel()
        p.allowedContentTypes = (Viewport.imageExtensions + ["svg"] + Self.videoExtensions).compactMap { UTType(filenameExtension: $0) }
        p.message = "A logo, mark, label or video for the part. Then click the part where it goes."
        p.beginSheetModal(for: w) { [weak self] r in
            MainActor.assumeIsolated { if r == .OK, let u = p.url { self?.addLabel(u) } }
        }
    }

    /// rtLabelImageFrom: a raster as its own file up to 2048 px a side, past that (and an SVG, drawn 1024 px on its long
    /// side) a PNG of the pixels used.
    static func labelDataURL(_ u: URL) -> String? {
        guard let d = try? Data(contentsOf: u) else { return nil }
        let svg = u.pathExtension.lowercased() == "svg"
        if !svg, let px = TextureLibrary.rgba(d), max(px.w, px.h) <= 2048 { return TextureLibrary.dataURL(d) }
        guard let im = NSImage(data: d), im.size.width > 0, im.size.height > 0 else { return nil }
        let long = svg ? 1024.0 : 2048.0, k = long / max(im.size.width, im.size.height)
        let W = max(1, Int((im.size.width * k).rounded())), H = max(1, Int((im.size.height * k).rounded()))
        guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: W, pixelsHigh: H, bitsPerSample: 8, samplesPerPixel: 4,
                                         hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: W * 4, bitsPerPixel: 32)
        else { return nil }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        im.draw(in: NSRect(x: 0, y: 0, width: W, height: H))
        NSGraphicsContext.restoreGraphicsState()
        return rep.representation(using: .png, properties: [:]).map { TextureLibrary.dataURL($0, mime: "image/png") }
    }

    /// rtLabelAdd: the picture at the part's middle facing the camera, selected, with Click to place armed. One undo step.
    func addLabel(_ u: URL) {
        guard let vp = viewport, let cam = vp.camera else { return }
        var video: LabelVideo?
        var still: String?
        if Self.isVideo(u) {
            guard let v = videoLabelParts(u) else { vp.flash("Couldn’t read that video.", seconds: 4); return }
            video = v.video; still = v.still
        }
        guard let data = still ?? Self.labelDataURL(u), let h = labelImages.add(data), let pic = labelImages[h] else {
            vp.flash("Couldn’t load that picture.", seconds: 4); return
        }
        let pi = labelPart()
        guard pi >= 0, let b = partBoxes[pi] else { vp.flash("Add a part first, then the label.", seconds: 4); return }
        let e = b.mx - b.mn, span = max(e.x, e.y, e.z, 0.2), basis = cam.basis
        var L = Label(img: h, name: u.lastPathComponent, center: (b.mn + b.mx) / 2, normal: -basis.forward, up: basis.up, size: span * 0.5)
        L.right = basis.right; L.aspect = Double(pic.h) / Double(max(1, pic.w)); L.span = span; L.depth = 0
        L.video = video
        L.anchor = labelAnchor(pi)
        var s = labels
        s.set(pi, s.list(pi) + [L])
        labelSel = LabelRef(part: pi, k: s.list(pi).count - 1)
        commitLabels(s, from: labels, actionName: "Add Label")
        armLabelPick(true)
        vp.flash("Label on \(pi < partNames.count ? partNames[pi] : "the part"). Click the part where it goes.", seconds: 3)
    }

    static let videoExtensions = ["mp4", "mov", "m4v"]
    static func isVideo(_ u: URL) -> Bool { videoExtensions.contains(u.pathExtension.lowercased()) }

    /// A video file as a label's `video` record and its still: the clip kept in the scene's clips, its frame at second
    /// `at` as the PNG data URL the label keeps as its picture.
    func videoLabelParts(_ u: URL, still at: Double = 0) -> (video: LabelVideo, still: String)? {
        guard let h = labelVideos.add(file: u, embed: Self.scriptVideoEmbed), let clip = labelVideos.clip(h),
              let pic = clip.picture(clip.index(clipTime: at, loop: false)), let png = Self.pngDataURL(pic) else { return nil }
        var v = LabelVideo(src: h); v.still = at
        return (v, png)
    }

    static func pngDataURL(_ p: LabelImages.Picture) -> String? {
        var px = p.px
        guard let cs = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        // straight alpha in, premultiplied for CoreGraphics
        for k in 0 ..< p.w * p.h { let a = Int(px[k * 4 + 3]); if a < 255 { for c in 0 ..< 3 { px[k * 4 + c] = UInt8((Int(px[k * 4 + c]) * a + 127) / 255) } } }
        let img: CGImage? = px.withUnsafeMutableBytes { raw in
            CGContext(data: raw.baseAddress, width: p.w, height: p.h, bitsPerComponent: 8, bytesPerRow: p.w * 4, space: cs,
                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue)?.makeImage()
        }
        guard let img, let d = CFDataCreateMutable(nil, 0), let dst = CGImageDestinationCreateWithData(d, "public.png" as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(dst, img, nil)
        guard CGImageDestinationFinalize(dst) else { return nil }
        return TextureLibrary.dataURL(d as Data, mime: "image/png")
    }

    /// Names of the reds that change what a video or glowing label draws (RENDRE_GATE_MUTATION).
    var labelMutations: Set<String> {
        Set(["videoFrameOffByOne", "videoFrameDrifts", "labelRoundIgnored", "labelEmissiveIgnored", "videoMissingDrops", "videoKeysIgnored", "labelPixelsIgnored", "labelStripeIgnored"].filter { Self.mutated($0) })
    }

    /// The scene clock for video labels: the frame each shows at `t` seconds. A time that leaves every frame as it was
    /// changes nothing and restarts nothing.
    func setLabelTime(_ t: Double) {
        guard labelTime != t else { return }
        labelTime = t
        guard labels.all.contains(where: { $0.video != nil && !$0.hidden }), let vp = viewport, vp.renderer != nil else { return }
        let before = labelPacked?.key
        guard repackLabels(), labelPacked?.key != before else { return }
        vp.materialChanged()
        if selectedLabel?.video != nil { showLabelRow() }
    }

    /// Video… on the selected label: its picture becomes the clip, the still frame taken at the clip's start. One undo step.
    func chooseLabelVideo() {
        guard labelSel != nil, selectedLabel != nil else { return }
        if let u = Self.scriptLabelURL { setLabelVideo(u); return }
        guard let w = window else { return }
        let p = NSOpenPanel()
        p.allowedContentTypes = Self.videoExtensions.compactMap { UTType(filenameExtension: $0) }
        p.message = "A video for this label. Its first frame stays as the still."
        p.beginSheetModal(for: w) { [weak self] r in
            MainActor.assumeIsolated { if r == .OK, let u = p.url { self?.setLabelVideo(u) } }
        }
    }

    func setLabelVideo(_ u: URL) {
        guard let v = videoLabelParts(u), let h = labelImages.add(v.still), let pic = labelImages[h] else { viewport?.flash("Couldn’t read that video.", seconds: 4); return }
        editLabel(actionName: "Label Video") { L in
            L.video = v.video; L.img = h; L.name = u.lastPathComponent; L.aspect = Double(pic.h) / Double(max(1, pic.w))
        }
    }

    /// _rtLabelFrame: planar, box and uv face the surface normal with the camera's up laid on it; cylindrical wraps the
    /// part's vertical axis (world Y through its box center) and centers on the point.
    func labelFrame(_ L0: Label, part pi: Int, at p: SIMD3<Double>, normal nIn: SIMD3<Double>?, uv: SIMD2<Double>?) -> Label {
        var L = L0
        let basis = viewport?.camera?.basis ?? (right: SIMD3(1, 0, 0), up: SIMD3(0, 1, 0), forward: SIMD3(0, 0, -1))
        let n = nIn.flatMap { simd_length($0) > 1e-12 ? simd_normalize($0) : nil } ?? -basis.forward
        L.center = p; L.depth = 1; L.axis = nil; L.arc = nil; L.uv = nil
        if L.proj == .cylindrical {
            let box = pi >= 0 && pi < partBoxes.count ? partBoxes[pi] : nil
            let c = box.map { ($0.mn + $0.mx) / 2 } ?? p
            let ax = SIMD3(c.x, p.y, c.z)
            var r = SIMD3(p.x - ax.x, 0, p.z - ax.z)
            // a label on the axis (a new one sits at the box center) has no radius and would wrap nothing: it goes
            // out to the box's side facing the camera
            let hb = box.map { SIMD2(($0.mx.x - $0.mn.x) / 2, ($0.mx.z - $0.mn.z) / 2) } ?? .zero
            let onAxis = box != nil && simd_length(r) < 0.05 * max(hb.x, hb.y)
            if onAxis { r = SIMD3(-basis.forward.x, 0, -basis.forward.z) }
            if simd_length(r) < 1e-9 { r = SIMD3(basis.right.x, 0, basis.right.z) }
            if simd_length(r) < 1e-9 { r = SIMD3(1, 0, 0) }
            r = simd_normalize(r)
            if onAxis { L.center = ax + r * (abs(r.x) * hb.x + abs(r.z) * hb.y) }
            L.axis = ax; L.up = SIMD3(0, 1, 0); L.right = r; L.normal = r
            return L
        }
        var up = basis.up - n * simd_dot(basis.up, n)
        if simd_length(up) < 1e-9 { up = SIMD3(0, 1, 0) - n * n.y }
        if simd_length(up) < 1e-9 { up = SIMD3(1, 0, 0) }
        up = simd_normalize(up)
        let rr = simd_cross(up, n)
        L.normal = n; L.up = up; L.right = simd_length(rr) > 1e-12 ? simd_normalize(rr) : basis.right
        if L.proj == .uv { L.uv = uv ?? SIMD2(0.5, 0.5) }
        return L
    }

    /// One undo step back to `old`, which selects `undoSel` again (the selection before the change); a step that
    /// changes nothing is not registered.
    func commitLabels(_ s: LabelState, from old: LabelState, actionName: String, undoSel: LabelRef? = nil) {
        if s != old {
            flushPendingEnvUndo()
            let back = undoSel ?? labelSel, fwd = labelSel
            undoManager?.registerUndo(withTarget: self) { doc in
                MainActor.assumeIsolated { doc.labelSel = back; doc.commitLabels(old, from: s, actionName: actionName, undoSel: fwd) }
            }
            undoManager?.setActionName(actionName)
        }
        applyLabels(s)
    }

    /// rtLabelPack: the uniform written in place; the atlas swapped only when the pictures drawn changed.
    func applyLabels(_ s: LabelState) {
        labels = s
        if let sel = labelSel, sel.k >= labels.list(sel.part).count { labelSel = nil }
        guard let vp = viewport, vp.renderer != nil, repackLabels() else { return }
        if selectedLabel == nil { armLabelPick(false) }
        vp.materialChanged()
        showLabelRow()
        refreshParts()
        vp.refreshDecalOutline()
    }

    /// rtLabelPack over the labels where their parts now are: the uniform written in place, the atlas swapped only when
    /// the pictures drawn changed.
    @discardableResult
    func repackLabels() -> Bool {
        guard let vp = viewport, let r = vp.renderer else { return false }
        let packed = LabelPack.pack(parts: shownLabels(), world: labels.world, images: labelImages, groundPart: r.scene.groundPart, previous: labelPacked,
                                    overwritesFirst: Self.mutated("labelOverwritesFirst"), outside: Self.mutated("labelOutsideOutline"),
                                    videos: labelVideos, time: labelTime, mutate: labelMutations)
        let pic: (px: [UInt8], w: Int, h: Int)? = packed.key == labelPacked?.key ? nil : (packed.atlas, packed.width, packed.height)
        do { try r.scene.setDecal(params: packed.params, picture: pic, device: r.k.ctx.device) } catch {
            vp.flash("Couldn’t upload the labels: \(error)", seconds: 5); return false
        }
        labelPacked = packed
        return true
    }

    /// The editor's LABELS panel: the selected label when it is on the editor's part.
    func showLabelRow() {
        let L = labelSel.flatMap { $0.part == editorPart || $0.part < 0 ? selectedLabel : nil }
        editor?.labelRow?.show(L, armed: labelPick)
        if let L, let v = L.video, let c = labelVideos.clip(v.src), let sec = videoMoment(L) {
            let names = labelVideos.chapters(v.src).map(\.name)
            editor?.labelRow?.showMoment(sec, length: c.duration, fps: 1 / c.frameDuration.seconds, chapters: names,
                                         keys: v.keys.map { String(format: "%.2f s → %.2f s", $0.t, $0.v) })
        }
    }

    /// The clip second a video label shows at the live clock, looped or held as its picture is.
    func videoMoment(_ L: Label, at t: Double? = nil) -> Double? {
        guard let v = L.video, let c = labelVideos.clip(v.src) else { return nil }
        let d = c.duration, fd = c.frameDuration.seconds
        var s = v.clipSeconds(at: t ?? labelTime)
        if v.wraps { s -= (s / d).rounded(.down) * d } else { s = min(max(s, 0), d - fd * 0.5) }
        return Double(c.index(clipTime: s, loop: false)) * fd
    }

    /// Put the label's video on clip second `sec` at the live clock: following moves the offset so the clock shows it; keyed
    /// sets the hold time, or the key at the clock's time once there are keys.
    func moveMoment(_ L: inout Label, to sec: Double) {
        guard var v = L.video, let c = labelVideos.clip(v.src) else { return }
        let s = max(0, min(sec, c.duration - c.frameDuration.seconds))
        switch v.mode {
        case .follow: v.offset = labelTime - s / (v.rate == 0 ? 1 : v.rate)
        case .keyed:
            if v.keys.isEmpty { v.time = s } else { v.upsertKey(at: labelTime, to: s) }
        }
        L.video = v
    }

    /// The Time slider and its fields: live while held, one undo step on release.
    func scrubVideo(_ sec: Double, final: Bool) {
        if Self.mutated("videoScrubIgnored") { return }
        labelSlide(final: final) { self.moveMoment(&$0, to: sec) }
    }

    func jumpToChapter(_ i: Int) {
        guard let L = selectedLabel, let v = L.video else { return }
        let cs = labelVideos.chapters(v.src)
        guard i >= 0, i < cs.count else { return }
        let t = Self.mutated("chapterIgnored") ? 0 : cs[i].t
        editLabel(actionName: "Video Chapter") { self.moveMoment(&$0, to: t) }
    }

    func setVideoMode(_ m: LabelVideo.Mode) {
        guard let L = selectedLabel, let v = L.video, v.mode != m else { return }
        let here = videoMoment(L) ?? 0
        editLabel(actionName: "Video Mode") { L in
            guard var v = L.video else { return }
            v.mode = m
            if m == .keyed { v.time = here } else { v.offset = self.labelTime - here / (v.rate == 0 ? 1 : v.rate) }
            L.video = v
        }
    }

    /// ◆: a key at the clock's time holding the moment shown now; the label goes keyed.
    func keyVideoHere() {
        guard let L = selectedLabel, L.video != nil else { return }
        let here = videoMoment(L) ?? 0
        editLabel(actionName: "Video Key") { L in
            guard var v = L.video else { return }
            v.mode = .keyed
            v.upsertKey(at: self.labelTime, to: here)
            L.video = v
        }
    }

    /// One change to the selected label, one undo step.
    func editLabel(actionName: String, _ change: (inout Label) -> Void) {
        guard let s = labelSel, var L = selectedLabel else { return }
        change(&L)
        var st = labels; var ls = st.list(s.part); ls[s.k] = L; st.set(s.part, ls)
        commitLabels(st, from: labels, actionName: actionName)
    }

    /// Size, Opacity and Rotation: live while held, one undo step on release.
    private func labelSlide(final: Bool, _ change: (inout Label) -> Void) {
        guard let s = labelSel, var L = selectedLabel else { return }
        if labelSlideStart == nil { labelSlideStart = labels }
        change(&L)
        var st = labels; var ls = st.list(s.part); ls[s.k] = L; st.set(s.part, ls)
        if final, let start = labelSlideStart {
            labelSlideStart = nil
            commitLabels(st, from: start, actionName: "Label")
        } else { applyLabels(st) }
    }

    /// Projection: the label re-framed under the new one at its own center and normal.
    func setLabelProjection(_ p: Label.Projection) {
        guard let s = labelSel, let Ls = selectedLabel, Ls.proj != p else { return }
        let L0 = shownLabel(Ls, part: s.part)
        var L = L0; L.proj = p
        let n = L0.proj == .cylindrical ? L0.rightAxis : L0.normal
        if s.part >= 0 { L = labelFrame(L, part: s.part, at: L0.center, normal: n, uv: L0.uv) }
        if s.part >= 0 && L.anchor == nil { L.anchor = labelAnchor(s.part) }
        if p == .uv && L.uv == nil { L.uv = SIMD2(0.5, 0.5) }
        if p == .uv && L0.proj != .uv { L.size = min(1, L0.size / max(L0.span, 1e-9)) }
        if p != .uv && L0.proj == .uv { L.size = L0.size * L0.span }
        if L0.depth == 0 && p != .cylindrical { L.depth = 0 }
        var st = labels; var ls = st.list(s.part); ls[s.k] = L; st.set(s.part, ls)
        commitLabels(st, from: labels, actionName: "Label Projection")
    }

    /// ⊙ Click to place.
    func armLabelPick(_ on: Bool) {
        labelPick = on && selectedLabel != nil
        showLabelRow()
        viewport?.refreshDecalOutline()
    }

    /// An armed click: a point on the label's own part centers it there, on the surface normal; anywhere else says so.
    private func labelClick(_ p: NSPoint) -> Bool {
        guard labelPick, let vp = viewport, let r = vp.renderer, let s = labelSel, let L = selectedLabel else { return false }
        armLabelPick(false)
        guard s.part >= 0, vp.part(at: p) == s.part, let ray = vp.ray(at: p),
              let h = r.scene.surfaceHit(part: s.part, origin: ray.origin, dir: ray.dir) else {
            vp.flash("Click a point on the label’s own part.", seconds: 3); return true
        }
        var placed = labelFrame(L, part: s.part, at: ray.origin + ray.dir * h.t, normal: h.normal, uv: h.uv)
        placed.anchor = labelAnchor(s.part)
        var st = labels; var ls = st.list(s.part); ls[s.k] = placed; st.set(s.part, ls)
        commitLabels(st, from: labels, actionName: "Place Label")
        vp.flash("Label placed.", seconds: 2)
        return true
    }

    /// PARTS: a label row selects it and opens its part in the editor.
    func selectLabel(_ ref: LabelRef?) {
        labelSel = ref; armLabelPick(false)
        if let ref, ref.part >= 0 { openEditor(ref.part) }
        showLabelRow(); refreshParts(); viewport?.refreshDecalOutline()
    }

    func removeLabel(_ ref: LabelRef) {
        var st = labels; var ls = st.list(ref.part)
        guard ref.k >= 0, ref.k < ls.count else { return }
        let before = labelSel
        ls.remove(at: ref.k); st.set(ref.part, ls)
        if let s = labelSel, s.part == ref.part { labelSel = s.k == ref.k ? nil : (s.k > ref.k ? LabelRef(part: s.part, k: s.k - 1) : s) }
        commitLabels(st, from: labels, actionName: "Delete Label", undoSel: before)
    }

    func moveLabel(_ ref: LabelRef, by d: Int) {
        var st = labels; var ls = st.list(ref.part); let j = ref.k + d
        guard ref.k >= 0, ref.k < ls.count, j >= 0, j < ls.count else { return }
        ls.swapAt(ref.k, j); st.set(ref.part, ls)
        if labelSel == ref { labelSel = LabelRef(part: ref.part, k: j) }
        commitLabels(st, from: labels, actionName: "Move Label")
    }

    func toggleLabelHidden(_ ref: LabelRef) {
        var st = labels; var ls = st.list(ref.part)
        guard ref.k >= 0, ref.k < ls.count else { return }
        ls[ref.k].hidden.toggle(); st.set(ref.part, ls)
        commitLabels(st, from: labels, actionName: ls[ref.k].hidden ? "Hide Label" : "Show Label")
    }

    func labelMenu(_ ref: LabelRef) -> NSMenu {
        let m = NSMenu(), n = labels.list(ref.part).count, hidden = labels.list(ref.part)[safe: ref.k]?.hidden ?? false
        func item(_ id: String, _ t: String, _ on: Bool = true, _ f: @escaping () -> Void) -> NSMenuItem {
            let i = ClosureMenuItem(title: t, f); i.identifier = NSUserInterfaceItemIdentifier("labelMenu." + id); i.isEnabled = on; return i
        }
        m.autoenablesItems = false
        m.addItem(item("up", "Move Up", ref.k > 0) { [weak self] in self?.moveLabel(ref, by: -1) })
        m.addItem(item("down", "Move Down", ref.k < n - 1) { [weak self] in self?.moveLabel(ref, by: 1) })
        m.addItem(item("hide", hidden ? "Show" : "Hide") { [weak self] in self?.toggleLabelHidden(ref) })
        m.addItem(.separator())
        m.addItem(item("delete", "Delete Label") { [weak self] in self?.removeLabel(ref) })
        return m
    }

    /// Save: each import part's labels on its record, those on no part and every picture used on the scene; a legacy
    /// `decal` is gone once its label is.
    func writeLabels(into doc: RendreDocument) {
        // a video label's saved still is the frame it shows at the clock's start, so an app without video shows that moment
        var st = labels, imgs = labelImages
        if !Self.mutated("videoStillStale") {
            func fresh(_ L: Label) -> Label {
                guard var v = L.video, let sec = videoMoment(L, at: 0), let c = labelVideos.clip(v.src),
                      let pic = c.picture(c.index(clipTime: sec, loop: false)), let png = Self.pngDataURL(pic), let h = imgs.add(png) else { return L }
                var o = L; v.still = sec; o.video = v; o.img = h
                return o
            }
            st.parts = st.parts.map { $0.map(fresh) }; st.world = st.world.map(fresh)
        }
        if Self.mutated("videoKeysNotSaved") {
            func bare(_ L: Label) -> Label { var o = L; o.video?.keys = []; o.video?.mode = .follow; return o }
            st.parts = st.parts.map { $0.map(bare) }; st.world = st.world.map(bare)
        }
        let imports = doc.parts.indices.filter { doc.parts[$0].src == "import" }
        for (pi, k) in imports.enumerated() {
            let ls = st.list(pi)
            doc.parts[k].raw["labels"] = ls.isEmpty ? nil : .array(ls.map(\.json))
        }
        doc.scene["labels"] = st.world.isEmpty ? nil : .array(st.world.map(\.json))
        // the pictures and clips a queued item's labels draw are kept too, so a reopened batch renders them
        let queued = batchItems.flatMap { $0.snapshot?.labels?.all ?? [] }
        let used = st.all + (Self.mutated("batchLabelsNotKept") ? [] : queued)
        doc.scene["labelImages"] = imgs.json(for: used)
        doc.scene["labelVideos"] = Self.mutated("videoNotSaved") ? nil : labelVideos.json(for: used, relativeTo: saveFolder ?? fileURL?.deletingLastPathComponent(), keepSavedPath: Self.mutated("videoPathKeptRelative"))
        if Self.mutated("videoWritesAlways") { doc.scene["labelVideos"] = .object(JSONObject()) }
        doc.scene["decal"] = nil
    }

    /// Edit › Relief Carve: the floor in the editor, its Relief carve field focused (the carve cuts the floor).
    @objc func reliefCarveMenu(_ sender: Any?) {
        guard let r = viewport?.renderer, r.scene.groundPart >= 0 else { return }
        openEditor(r.scene.groundPart)
        if let row = editor?.sliders["relief"] {
            row.scrollToVisible(row.bounds)
            window?.makeFirstResponder(row.field)
        }
    }
}
