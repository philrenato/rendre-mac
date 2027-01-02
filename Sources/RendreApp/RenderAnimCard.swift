import AppKit

/// Render animation: the one place an animation renders. Frame size, Aspect, Samples per frame, Transparent background
/// (the flag Render Still shares) and its wrapper, the estimate, ↓ Render video and + Batch, the status line and
/// ↓ Save render info. What plays is the ANIMATION drawer's: the summary line says what is in it.
@MainActor
final class RenderAnimCard: StageCard {
    private weak var document: Document?
    let summary = StageCard.label("")
    private(set) var sizeSeg: NSSegmentedControl!
    private(set) var aspectSeg: NSSegmentedControl!
    private(set) var sppSeg: NSSegmentedControl!
    let alphaBox = ChoiceButton(checkboxWithTitle: "Transparent background", target: nil, action: nil)
    private(set) var formatSeg: NSSegmentedControl!
    private var formatRow: NSView!
    let blur = StageCard.blurRow()
    let eta = StageCard.label("")
    private(set) var renderButton: NSButton!
    private(set) var batchButton: NSButton!
    let note = StageCard.label("")
    private(set) var infoButton: NSButton!

    init(document d: Document) {
        document = d
        super.init(title: "Render animation")
        onClose = { [weak d] in d?.closeAnimRender() }
        tip(summary, "Renders every type on in ANIMATION, as ▶ Play shows it")
        summary.maximumNumberOfLines = 2; summary.lineBreakMode = .byWordWrapping; summary.preferredMaxLayoutWidth = StageCard.inner
        add(summary)
        sizeSeg = StageCard.segmented(FilmSettings.sizes.map(\.label), tips: [], target: self, action: #selector(changed(_:)))
        add(StageCard.row("Frame size", sizeSeg))
        aspectSeg = StageCard.segmented(FilmSettings.aspects.map(\.label), tips: FilmSettings.aspects.map(\.tip), target: self, action: #selector(changed(_:)))
        add(StageCard.row("Aspect", aspectSeg))
        sppSeg = StageCard.segmented(FilmSettings.sampleCounts.map { "\($0.n)" }, tips: FilmSettings.sampleCounts.map(\.tip), target: self, action: #selector(changed(_:)))
        let sppCol = NSStackView(views: [StageCard.label("Samples per frame"), sppSeg])
        sppCol.orientation = .vertical; sppCol.alignment = .leading; sppCol.spacing = 4
        sppSeg.widthAnchor.constraint(equalTo: sppCol.widthAnchor).isActive = true
        add(sppCol)
        blur.onChange = { [weak d] v, _ in d?.setFilmBlur(v / 100) }
        add(blur)
        alphaBox.font = .systemFont(ofSize: 11)
        alphaBox.target = self; alphaBox.action = #selector(alphaChanged(_:))
        tip(alphaBox, "Render the animation over nothing, every frame cut out")
        add(alphaBox, stretch: false)
        formatSeg = StageCard.segmented(["Movie (.mov)", "PNG frames"], tips: ["One ProRes 4444 movie with alpha", "The same frames as loose PNGs in a folder"],
                                        target: self, action: #selector(changed(_:)))
        formatRow = StageCard.row("Save it as", formatSeg)
        add(formatRow)
        for l in [eta, note] {
            l.maximumNumberOfLines = 3; l.lineBreakMode = .byTruncatingTail
            l.preferredMaxLayoutWidth = StageCard.inner
        }
        eta.textColor = .controlAccentColor
        add(eta)
        renderButton = StageCard.button("↓ Render video (.mp4)", tip: "Render frame by frame at full quality", target: self, action: #selector(render(_:)))
        renderButton.keyEquivalent = "\r"
        batchButton = StageCard.button("+ Batch", tip: "Add this animation to Batch instead of rendering it now", target: self, action: #selector(batch(_:)))
        batchButton.setContentHuggingPriority(.required, for: .horizontal)
        let go = NSStackView(views: [renderButton, batchButton]); go.spacing = 8
        add(go)
        add(note)
        infoButton = StageCard.button("↓ Save render info (.json)", tip: "Save the settings of the video that just finished", target: self, action: #selector(info(_:)))
        infoButton.controlSize = .small
        add(infoButton)
    }
    required init?(coder: NSCoder) { fatalError() }

    func sync() {
        guard let d = document else { return }
        let f = d.film
        summary.stringValue = d.animSummary
        sizeSeg.selectedSegment = FilmSettings.sizes.firstIndex { $0.px == f.longEdge } ?? -1
        aspectSeg.selectedSegment = FilmSettings.aspects.firstIndex { abs($0.value - f.aspect) < 1e-3 } ?? -1
        sppSeg.selectedSegment = FilmSettings.sampleCounts.firstIndex { $0.n == f.samples } ?? -1
        blur.show(f.blur * 100)
        let alpha = d.stillSettings.transparent
        alphaBox.state = alpha ? .on : .off
        formatRow.isHidden = !alpha
        formatSeg.selectedSegment = d.turntable.alphaFormat == .mov ? 0 : 1
        let (W, H) = f.size, N = f.frames
        let out = alpha ? "\n" + Document.alphaOutLabel(d.turntable.alphaFormat, W, H, N) : ""
        let floor = d.anim.cam == .turn && d.turntableSpin()?.floorClip == true ? " · Cam Pan held at the floor" : ""
        eta.stringValue = "\(N) frames · ~\(Document.duration(d.estimateSeconds(W, H, f.samples, frames: N)))\(floor)\(out)"
        renderButton.title = !alpha ? "↓ Render video (.mp4)" : d.turntable.alphaFormat == .mov ? "↓ Render video (.mov)" : "↓ Render frames (PNG)"
        note.stringValue = d.filmNote
        note.isHidden = d.filmNote.isEmpty
        infoButton.isHidden = d.filmInfo == nil
        let busy = d.movieRecording
        for c in [sizeSeg, aspectSeg, sppSeg, formatSeg] as [NSControl] { c.isEnabled = !busy }
        for b in [renderButton, batchButton, alphaBox] as [NSButton] { b.isEnabled = !busy }
        blur.slider.isEnabled = !busy
    }

    @objc private func changed(_ sender: Any?) {
        guard let d = document else { return }
        let fmt: TurntableSettings.AlphaFormat = formatSeg.selectedSegment == 1 ? .frames : .mov
        if fmt != d.turntable.alphaFormat { var t = d.turntable; t.alphaFormat = fmt; d.setTurntable(t) }
        var s = d.film
        if sizeSeg.selectedSegment >= 0 { s.longEdge = FilmSettings.sizes[sizeSeg.selectedSegment].px }
        if aspectSeg.selectedSegment >= 0 { s.aspect = FilmSettings.aspects[aspectSeg.selectedSegment].value }
        if sppSeg.selectedSegment >= 0 { s.samples = FilmSettings.sampleCounts[sppSeg.selectedSegment].n }
        d.setFilm(s)
    }
    @objc private func alphaChanged(_ sender: Any?) { document?.setTransparent(alphaBox.state == .on); sync() }
    @objc private func render(_ sender: Any?) { document?.animRenderClicked() }
    @objc private func batch(_ sender: Any?) { document?.batchAddAnim() }
    @objc private func info(_ sender: Any?) { document?.saveFilmInfo() }
}
