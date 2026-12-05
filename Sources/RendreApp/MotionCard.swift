import AppKit
import RendreImport

/// Motion: the clips of a rigged model, the web's imported-motion dialog. Clip chooser, ▶ Play (the chosen range
/// looped live on the stage), a scrubber over that range, and the Fit, Speed and Offset the Film plays it with.
@MainActor
final class MotionCard: StageCard {
    private weak var document: Document?
    let partLabel = StageCard.label("")
    private(set) var clipPopup = NSPopUpButton(frame: .zero, pullsDown: false)
    private(set) var playButton: NSButton!
    private(set) var soloButton: NSButton!
    /// Rig: this motion's parts to Wriggler (shown when the app carries it).
    private(set) var wrigButton: NSButton!
    private var wrigRow: NSView!
    let rangeLabel = StageCard.label("")
    private(set) var rangeStart = NSTextField(), rangeEnd = NSTextField()
    let scrub = SliderRow(title: "Scrub — preview the clip right here, no render needed", unit: "", lo: 0, hi: 1, k: 100, digits: 2,
                          tip: "Drag to preview any point in the clip’s own timeline")
    let frameLabel = StageCard.label("")
    private(set) var fitSeg: NSSegmentedControl!
    let speed = SliderRow(title: "Speed — multiplies the clip’s own rate", unit: "×", lo: 0.1, hi: 4, k: 100, digits: 2,
                          tip: "1.0 is the clip’s own pace, read from the file")
    let offset = SliderRow(title: "Offset — seconds into the shot before it starts", unit: "s", lo: 0, hi: 8, k: 10, digits: 1,
                           tip: "Delays the clip’s own start by this many seconds of shot time")
    private static let fits = ["once", "loop", "stretch"]

    init(document d: Document) {
        document = d
        super.init(title: "Motion — imported clips")
        onClose = { [weak d] in d?.closeMotion() }
        partLabel.lineBreakMode = .byTruncatingMiddle
        add(partLabel)
        clipPopup.controlSize = .small
        clipPopup.target = self; clipPopup.action = #selector(clipChosen(_:))
        tip(clipPopup, "Which of the model’s animations plays")
        playButton = StageCard.button("▶ Play", tip: "Loop the clip live on the stage", target: self, action: #selector(playPressed(_:)))
        let clipRow = NSStackView(views: [clipPopup, playButton]); clipRow.spacing = 8; clipRow.distribution = .fill
        clipPopup.setContentHuggingPriority(.defaultLow, for: .horizontal)
        playButton.setContentHuggingPriority(.required, for: .horizontal)
        add(StageCard.label("Clip"))
        add(clipRow)
        soloButton = StageCard.toggle("Solo", tip: "Play only this motion; the rest hold", target: self, action: #selector(soloPressed(_:)))
        add(StageCard.row("Preview", soloButton))
        wrigButton = StageCard.button("Wriggler…", tip: "Open this motion’s parts in Wriggler", target: self, action: #selector(wrigPressed(_:)))
        wrigRow = StageCard.row("Rig", wrigButton)
        add(wrigRow)
        scrub.onChange = { [weak self] v, _ in guard let self, let d = self.document else { return }; d.rigScrub(d.motionPart, v) }
        add(scrub)
        frameLabel.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        add(frameLabel)
        fitSeg = StageCard.segmented(["Once", "Loop", "Stretch"],
                                     tips: ["Plays once at the clip’s own pace and holds its last sample", "Plays at the clip’s own pace and starts over",
                                            "Stretches the range across the whole shot"], target: self, action: #selector(fitChosen(_:)))
        add(StageCard.row("Fit", fitSeg))
        rangeLabel.lineBreakMode = .byTruncatingTail
        add(rangeLabel)
        for (f, t) in [(rangeStart, "First sample to use (0-based)"), (rangeEnd, "Last sample to use (0-based, inclusive)")] {
            f.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular); f.alignment = .center; f.controlSize = .small
            f.target = self; f.action = #selector(rangeTyped(_:))
            f.widthAnchor.constraint(equalToConstant: 64).isActive = true
            tip(f, t)
        }
        let rangeRow = NSStackView(views: [rangeStart, rangeEnd]); rangeRow.spacing = 6
        add(rangeRow, stretch: false)
        speed.onChange = { [weak self] v, final in guard let self, let d = self.document else { return }; d.rigSetSettings(d.motionPart, speed: v, commit: final) }
        offset.onChange = { [weak self] v, final in guard let self, let d = self.document else { return }; d.rigSetSettings(d.motionPart, offset: v, commit: final) }
        add(speed); add(offset)
    }
    required init?(coder: NSCoder) { fatalError() }

    /// The card shows the part's clips and clock; `frame` is the sample on the stage while it plays or scrubs.
    func sync(frame: Double? = nil) {
        guard let d = document, let rp = d.rigs[d.motionPart] else { return }
        wrigRow.isHidden = !d.wrigAvailable
        wrigButton.isEnabled = !d.jobRunning
        partLabel.stringValue = (d.motionPart < d.partNames.count ? d.partNames[d.motionPart] : "") + (rp.file.map { " — " + $0 } ?? "")
        let titles = rp.clip.clips.map { String(format: "%@ · %.2f s", $0.name, $0.dur) }
        if clipPopup.itemTitles != titles { clipPopup.removeAllItems(); clipPopup.addItems(withTitles: titles) }
        clipPopup.selectItem(at: rp.clip.cur)
        let s = rp.settings
        let mine = d.rigPlaying(d.motionPart)
        playButton.title = mine ? "■ Stop" : "▶ Play"
        soloButton.state = mine && d.rigPlay?.solo == true && d.rigPlay?.rows.count == 1 ? .on : .off
        fitSeg.selectedSegment = Self.fits.firstIndex(of: s.fit) ?? -1
        speed.show(s.speed); offset.show(s.offset)
        let f = frame ?? rp.shown ?? Double(s.range[0])
        if let lay = rp.clip.seqLay(s) {
            // a sequence plays each clip whole on one clock: the scrubber and the readout run in its seconds
            let fps = rp.clip.fps != 0 ? rp.clip.fps : Rig.fps
            rangeLabel.stringValue = "Range — a sequence of \(lay.items.count) clips plays each whole (edit it on the Motion card)"
            rangeStart.isEnabled = false; rangeEnd.isEnabled = false
            frameLabel.stringValue = String(format: "%.2f s / %.2f s · %d clips", f / fps, lay.L, lay.items.count)
            if frame == nil || d.rigPlaying(d.motionPart) { scrub.show(lay.L > 0 ? min(1, max(0, f / fps / lay.L)) : 0) }
            return
        }
        rangeStart.isEnabled = true; rangeEnd.isEnabled = true
        rangeLabel.stringValue = "Range — trim to samples \(s.range[0] + 1)–\(s.range[1] + 1) of \(rp.clip.N)"
        if rangeStart.currentEditor() == nil { rangeStart.stringValue = String(s.range[0]) }
        if rangeEnd.currentEditor() == nil { rangeEnd.stringValue = String(s.range[1]) }
        frameLabel.stringValue = "frame \(Int(f.rounded()) + 1) / \(rp.clip.N) · samples \(s.range[0] + 1)–\(s.range[1] + 1)"
        if frame == nil || d.rigPlaying(d.motionPart) {
            let span = Double(s.range[1] - s.range[0])
            scrub.show(span > 0 ? min(1, max(0, (f - Double(s.range[0])) / span)) : 0)
        }
    }

    @objc private func clipChosen(_ s: NSPopUpButton) {
        guard let d = document else { return }
        d.rigSetClip(d.motionPart, s.indexOfSelectedItem)
    }
    @objc private func playPressed(_ s: Any?) {
        guard let d = document else { return }
        d.toggleRigPlay(d.motionPart)
    }
    @objc private func wrigPressed(_ s: Any?) {
        guard let d = document, d.rigs[d.motionPart] != nil else { return }
        d.wrigOpen(d.rigClockMates(d.motionPart))
    }
    @objc private func soloPressed(_ s: Any?) {
        guard let d = document, let rp = d.rigs[d.motionPart] else { return }
        if let p = d.rigPlay, p.solo, p.rows.count == 1, p.rows[0] === rp.settings { d.stopRigPlay() } else { d.startRigPlay(d.motionPart) }
    }
    /// A typed Range end or start: kept inside the clip and never crossing the other end.
    @objc private func rangeTyped(_ f: NSTextField) {
        guard let d = document, let rp = d.rigs[d.motionPart] else { return }
        let r = rp.settings.range
        let v = Int(f.stringValue.trimmingCharacters(in: .whitespaces)) ?? (f === rangeStart ? r[0] : r[1])
        d.rigSetSettings(d.motionPart, range: f === rangeStart ? [min(v, r[1]), r[1]] : [r[0], max(v, r[0])])
        d.window?.makeFirstResponder(nil)
        sync()
    }
    @objc private func fitChosen(_ s: NSSegmentedControl) {
        guard let d = document, s.selectedSegment >= 0 else { return }
        d.rigSetSettings(d.motionPart, fit: Self.fits[s.selectedSegment])
    }
}
