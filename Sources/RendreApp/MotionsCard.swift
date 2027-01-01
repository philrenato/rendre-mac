import AppKit
import RendreImport

/// Motion: everything that moves, the web's Motion dialog. One row per clock (a rigged model's parts share one):
/// its name (a click selects it), Clip, Fit, Speed, Offset, the length it plays, Edit (the part's own card, with Range
/// and the scrubber) and Solo; below, Play all and Stop. Previews are never saved and never change a render.
@MainActor
final class MotionsCard: StageCard {
    private weak var document: Document?
    let empty = StageCard.label("Import a rigged GLB to play motion.")
    private let list = NSStackView()
    private(set) var rows: [MotionRowView] = []
    private(set) var playAllButton: NSButton!
    private(set) var stopButton: NSButton!
    private var bar: NSView!
    /// Rig: the selected parts to Wriggler (shown when the app carries it).
    private(set) var wrigButton: NSButton!
    private var wrigRow: NSView!
    private let note = StageCard.label("")

    init(document d: Document) {
        document = d
        super.init(title: "Motion")
        onClose = { [weak d] in d?.closeMotions() }
        empty.maximumNumberOfLines = 2; empty.lineBreakMode = .byWordWrapping
        empty.preferredMaxLayoutWidth = StageCard.inner
        add(empty)
        list.orientation = .vertical; list.alignment = .leading; list.spacing = 12
        add(list)
        playAllButton = StageCard.button("▶ Play all", tip: "loop every motion live; renders always play all", target: self, action: #selector(playAll(_:)))
        stopButton = StageCard.button("■ Stop", tip: "stop the live preview", target: self, action: #selector(stop(_:)))
        for b in [playAllButton!, stopButton!] { b.controlSize = .small }
        let btns = NSStackView(views: [playAllButton, stopButton]); btns.spacing = 8
        bar = StageCard.row("Preview", btns)
        add(bar)
        wrigButton = StageCard.button("Wriggler…", tip: "open the selected parts in Wriggler to rig and animate them", target: self, action: #selector(wriggler(_:)))
        wrigButton.controlSize = .small
        wrigRow = StageCard.row("Rig", wrigButton)
        add(wrigRow)
        note.maximumNumberOfLines = 3; note.lineBreakMode = .byWordWrapping
        note.preferredMaxLayoutWidth = StageCard.inner
        for l in [note, empty] { l.setContentCompressionResistancePriority(.init(250), for: .horizontal) }   // a scroller narrows the card; the words wrap instead of pushing the rows out
        add(note)
    }
    required init?(coder: NSCoder) { fatalError() }

    /// The card shows the moving rows: the rows are rebuilt when the set of clocks or a row's clips change, and
    /// otherwise only their values and play marks are put right (a slider held by the pointer stays in the hand).
    func sync() {
        guard let d = document else { return }
        let motion = d.motionRows()
        let same = motion.count == rows.count && zip(motion, rows).allSatisfy { m, v in
            m.settings === v.settings && v.clipTitles == d.rigs[m.parts[0]]!.clip.clips.map { String(format: "%@ · %.2f s", $0.name, $0.dur) }
                && v.chips == d.motionChips(m)
        }
        if !same {
            TypedField.drop(in: list)
            for v in rows { list.removeArrangedSubview(v); v.removeFromSuperview() }
            rows = motion.map { MotionRowView(document: d, row: $0) }
            for v in rows { list.addArrangedSubview(v); v.widthAnchor.constraint(equalTo: list.widthAnchor).isActive = true }
            layoutSubtreeIfNeeded()
        }
        for (m, v) in zip(motion, rows) { v.show(m) }
        empty.isHidden = !motion.isEmpty
        bar.isHidden = motion.isEmpty
        note.isHidden = true
        wrigRow.isHidden = !d.wrigAvailable || motion.allSatisfy { d.rigs[$0.parts[0]]?.clip.track != nil }
        wrigButton.isEnabled = !d.jobRunning
        DispatchQueue.main.async { [weak self] in self?.relayoutRows() }
        playAllButton.state = d.rigPlay.map { !$0.solo } == true ? .on : .off
        playAllButton.title = playAllButton.state == .on ? "■ Play all" : "▶ Play all"
    }

    @objc private func playAll(_ s: Any?) {
        guard let d = document else { return }
        let rows = d.motionRows()
        if !rows.isEmpty { d.startMotionPlay(rows: rows.map(\.settings), solo: false, fromMotion: true) }
    }
    @objc private func stop(_ s: Any?) { document?.stopRigPlay() }
    @objc private func wriggler(_ s: Any?) { document?.wrigOpen() }
}

/// One moving row of the card.
@MainActor
final class MotionRowView: NSStackView {
    private weak var document: Document?
    let settings: RigSettings
    private(set) var clipTitles: [String] = []
    let nameButton = NSButton(title: "", target: nil, action: nil)
    private(set) var editButton: NSButton!
    private(set) var soloButton: NSButton!
    /// The first chip's clip chooser.
    var clipPopup: NSPopUpButton { chipViews[0].popup }
    /// The chips the row shows (one is an ordinary clip), and their views, in order.
    private(set) var chips: [SeqItem] = []
    private(set) var chipViews: [ChipView] = []
    private let chipsBox = NSStackView()
    private(set) var addButton: NSButton!
    private(set) var fitSeg: NSSegmentedControl!
    let speed = SliderRow(title: "Speed", unit: "×", lo: 0.1, hi: 4, k: 100, digits: 2, tip: "playback speed, 0.1 to 4 times")
    let offset = SliderRow(title: "Offset", unit: "s", lo: 0, hi: 8, k: 10, digits: 1, tip: "seconds into the film before it starts, 0 to 8")
    let length = StageCard.label("")
    private static let fits = ["once", "loop", "stretch"]

    init(document d: Document, row: MotionRow) {
        document = d; settings = row.settings
        super.init(frame: .zero)
        orientation = .vertical; alignment = .leading; spacing = 6
        clipTitles = d.rigs[row.parts[0]]!.clip.clips.map { String(format: "%@ · %.2f s", $0.name, $0.dur) }
        nameButton.isBordered = false; nameButton.alignment = .left
        nameButton.font = .systemFont(ofSize: 12, weight: .semibold)
        nameButton.lineBreakMode = .byTruncatingMiddle
        nameButton.target = self; nameButton.action = #selector(selectPart(_:))
        nameButton.setContentHuggingPriority(.defaultLow, for: .horizontal)
        nameButton.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        tip(nameButton, "select this part")
        editButton = StageCard.button("Edit", tip: "range, scrub and the full controls", target: self, action: #selector(edit(_:)))
        soloButton = StageCard.toggle("Solo", tip: "play only this motion; the rest hold", target: self, action: #selector(solo(_:)))
        editButton.controlSize = .small
        editButton.setContentHuggingPriority(.required, for: .horizontal); soloButton.setContentHuggingPriority(.required, for: .horizontal)
        let head = NSStackView(views: [nameButton, editButton, soloButton]); head.spacing = 6; head.distribution = .fill
        addArrangedSubview(head)
        head.widthAnchor.constraint(equalTo: widthAnchor).isActive = true
        chips = d.motionChips(row)
        chipsBox.orientation = .vertical; chipsBox.alignment = .leading; chipsBox.spacing = 4
        addButton = StageCard.button("+", tip: "add a clip after this one", target: self, action: #selector(addChip(_:)))
        addButton.isHidden = d.rigs[row.parts[0]]!.clip.track != nil   // one clip: nothing to follow it
        addButton.controlSize = .small; addButton.bezelStyle = .texturedRounded
        addButton.widthAnchor.constraint(equalToConstant: 28).isActive = true
        for (k, it) in chips.enumerated() {
            let cv = ChipView(index: k, item: it, count: chips.count, titles: clipTitles)
            cv.onEdit = { [weak self] edit in self?.editChips(edit) }
            chipViews.append(cv)
            chipsBox.addArrangedSubview(cv); cv.widthAnchor.constraint(equalTo: chipsBox.widthAnchor).isActive = true
        }
        let clipRow = StageCard.row("Clip", addButton)
        addArrangedSubview(clipRow); clipRow.widthAnchor.constraint(equalTo: widthAnchor).isActive = true
        addArrangedSubview(chipsBox); chipsBox.widthAnchor.constraint(equalTo: widthAnchor).isActive = true
        fitSeg = StageCard.segmented(["Once", "Loop", "Stretch"], tips: [], target: self, action: #selector(fitChosen(_:)))
        tip(fitSeg, "Once holds, Loop wraps, Stretch fills the film")
        let fitRow = StageCard.row("Fit", fitSeg)
        addArrangedSubview(fitRow); fitRow.widthAnchor.constraint(equalTo: widthAnchor).isActive = true
        speed.onChange = { [weak self] v, final in self?.edit(speed: v, commit: final) }
        offset.onChange = { [weak self] v, final in self?.edit(offset: v, commit: final) }
        for s in [speed, offset] { addArrangedSubview(s); s.widthAnchor.constraint(equalTo: widthAnchor).isActive = true }
        length.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        setCustomSpacing(10, after: offset)
        addArrangedSubview(length)
        let sep = NSBox(); sep.boxType = .separator
        addArrangedSubview(sep); sep.widthAnchor.constraint(equalTo: widthAnchor).isActive = true
    }
    required init(coder: NSCoder) { fatalError() }

    private var current: MotionRow? { document?.motionRows().first { $0.settings === settings } }

    func show(_ r: MotionRow) {
        guard let d = document, let rp = d.rigs[r.parts[0]] else { return }
        nameButton.title = d.motionName(r)
        for (cv, it) in zip(chipViews, chips) { cv.show(it) }
        fitSeg.selectedSegment = Self.fits.firstIndex(of: settings.fit) ?? -1
        speed.show(settings.speed); offset.show(settings.offset)
        length.stringValue = chips.count > 1 ? String(format: "%.2f s · %d clips", d.motionLength(r), chips.count) : String(format: "%.2f s · %d frames", d.motionLength(r), rp.clip.N)
        let on = d.rigPlay.map { $0.solo && $0.rows.count == 1 && $0.rows[0] === settings } == true
        soloButton.state = on ? .on : .off
    }

    @objc private func selectPart(_ s: Any?) { if let r = current { document?.selOne(r.parts[0]) } }
    @objc private func edit(_ s: Any?) { if let r = current { document?.openMotion(r.parts[0], keepPlaying: true) } }
    @objc private func solo(_ s: Any?) { if let r = current { document?.toggleSolo(r, fromMotion: true) } }
    /// A chip edit: the row's chips after it, as one undo step (a single chip's clip is the ordinary clip choice).
    private func editChips(_ edit: ChipEdit) {
        guard let r = current, let d = document else { return }
        var q = chips
        let n = d.rigs[r.parts[0]]!.clip.clips.count
        switch edit {
        case .clip(let k, let v):
            if q.count == 1 { d.rigSetClip(r.parts[0], v); return }
            q[k].clip = v
        case .count(let k, let v):
            let last = k == q.count - 1
            if q[k].sec != nil { q[k].sec = max(0.1, v) } else { q[k].reps = (last || v > 0) ? max(0, v) : 1 }
        case .unit(let k):
            if q[k].sec != nil { q[k].sec = nil }
            else { q[k].sec = max(0.1, ((d.rigs[r.parts[0]]!.clip.clips[q[k].clip].dur * max(1, q[k].reps)) * 100).rounded() / 100) }
        case .blend(let k, let v): q[k].blend = max(0, min(5, v))
        case .earlier(let k): q.swapAt(k - 1, k)
        case .later(let k): q.swapAt(k, k + 1)
        case .remove(let k): q.remove(at: k)
        }
        _ = n
        d.rigSetSeq(r.parts[0], q)
    }
    @objc private func addChip(_ s: Any?) {
        guard let r = current, let d = document else { return }
        var q = chips
        let n = d.rigs[r.parts[0]]!.clip.clips.count
        if q.count == 1 { q[0].reps = 1 }
        if q[q.count - 1].reps == 0, q[q.count - 1].sec == nil { q[q.count - 1].reps = 1 }
        q.append(SeqItem(clip: min(n - 1, q[q.count - 1].clip + 1), reps: 1, blend: 0.25))
        d.rigSetSeq(r.parts[0], q)
    }
    @objc private func fitChosen(_ s: NSSegmentedControl) {
        guard let r = current, s.selectedSegment >= 0 else { return }
        document?.rigSetSettings(r.parts[0], fit: Self.fits[s.selectedSegment])
    }
    private func edit(speed v: Double, commit: Bool) { if let r = current { document?.rigSetSettings(r.parts[0], speed: v, commit: commit) } }
    private func edit(offset v: Double, commit: Bool) { if let r = current { document?.rigSetSettings(r.parts[0], offset: v, commit: commit) } }
}

enum ChipEdit {
    case clip(Int, Int), count(Int, Double), unit(Int), blend(Int, Double), earlier(Int), later(Int), remove(Int)
}

/// One chip of a row's sequence: its clip, how long it plays (repeats, or seconds), the seconds it crossfades from the chip
/// before, and move earlier, move later and remove. The first chip alone is the ordinary clip chooser.
@MainActor
final class ChipView: NSStackView, NSTextFieldDelegate {
    let index: Int
    let multi: Bool
    private(set) var popup = NSPopUpButton(frame: .zero, pullsDown: false)
    private(set) var countField = TypedField()
    private(set) var unitButton: NSButton?
    private(set) var blendField: NSTextField?
    private(set) var leftButton: NSButton?, rightButton: NSButton?, removeButton: NSButton?
    var onEdit: ((ChipEdit) -> Void)?
    private let last: Bool

    init(index k: Int, item: SeqItem, count n: Int, titles: [String]) {
        index = k; multi = n > 1; last = k == n - 1
        super.init(frame: .zero)
        orientation = .vertical; alignment = .leading; spacing = 3
        popup.controlSize = .small
        popup.addItems(withTitles: titles)
        popup.target = self; popup.action = #selector(clipChosen(_:))
        tip(popup, k == 0 ? "which clip plays first" : "the clip that plays next")
        popup.setContentHuggingPriority(.defaultLow, for: .horizontal)
        popup.setContentCompressionResistancePriority(.required, for: .horizontal)
        if !multi {
            addArrangedSubview(popup); popup.widthAnchor.constraint(equalTo: widthAnchor).isActive = true
        } else {
            addArrangedSubview(popup); popup.widthAnchor.constraint(equalTo: widthAnchor).isActive = true
            countField.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular); countField.alignment = .right; countField.controlSize = .small
            countField.target = self; countField.action = #selector(counted(_:)); countField.delegate = self
            countField.widthAnchor.constraint(equalToConstant: 38).isActive = true
            let unit = Self.mini("×", "count in repeats or in seconds", self, #selector(unitToggled(_:)))
            unitButton = unit
            var views: [NSView] = [countField, unit]
            if k > 0 {
                let b = TypedField(); b.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular); b.alignment = .right; b.controlSize = .small
                b.target = self; b.action = #selector(blended(_:)); b.delegate = self
                b.widthAnchor.constraint(equalToConstant: 38).isActive = true
                tip(b, "blend: seconds it crossfades from the chip before")
                blendField = b
                let lbl = StageCard.label("blend")
                views += [lbl, b]
            }
            let line = NSStackView(views: views); line.spacing = 4
            line.addArrangedSubview(NSView())
            if k > 0 { let l = Self.mini("◀", "move this chip earlier", self, #selector(movedEarlier(_:))); leftButton = l; line.addArrangedSubview(l) }
            if k < n - 1 { let r = Self.mini("▶", "move this chip later", self, #selector(movedLater(_:))); rightButton = r; line.addArrangedSubview(r) }
            let rm = Self.mini("✕", "remove this chip", self, #selector(removed(_:)))
            removeButton = rm; line.addArrangedSubview(rm)
            addArrangedSubview(line); line.widthAnchor.constraint(equalTo: widthAnchor).isActive = true
            let box = NSBox(); box.boxType = .separator
            addArrangedSubview(box); box.widthAnchor.constraint(equalTo: widthAnchor).isActive = true
        }
    }
    required init?(coder: NSCoder) { fatalError() }

    private static func mini(_ title: String, _ t: String, _ target: AnyObject, _ action: Selector) -> NSButton {
        let b = NSButton(title: title, target: target, action: action)
        b.bezelStyle = .rounded; b.controlSize = .small
        b.setContentHuggingPriority(.required, for: .horizontal)
        b.widthAnchor.constraint(greaterThanOrEqualToConstant: 22).isActive = true
        tip(b, t)
        return b
    }

    func show(_ it: SeqItem) {
        popup.selectItem(at: it.clip)
        guard multi else { return }
        let secs = it.sec != nil
        unitButton?.title = secs ? "s" : "×"
        tip(countField, secs ? "seconds this chip lasts" : last ? "times it plays (0 repeats for ever)" : "times it plays")
        if countField.currentEditor() == nil { countField.stringValue = secs ? String(format: "%.1f", it.sec!) : Self.num(it.reps) }
        if let b = blendField, b.currentEditor() == nil { b.stringValue = String(format: "%.2f", it.blend) }
    }
    private static func num(_ v: Double) -> String { v == v.rounded() ? String(Int(v)) : String(format: "%g", v) }

    @objc private func clipChosen(_ s: NSPopUpButton) { onEdit?(.clip(index, s.indexOfSelectedItem)) }
    @objc private func counted(_ f: NSTextField) { if let v = Double(f.stringValue.trimmingCharacters(in: .whitespaces)) { onEdit?(.count(index, v)) } }
    @objc private func blended(_ f: NSTextField) { if let v = Double(f.stringValue.trimmingCharacters(in: .whitespaces)) { onEdit?(.blend(index, v)) } }
    @objc private func unitToggled(_ s: Any?) { onEdit?(.unit(index)) }
    @objc private func movedEarlier(_ s: Any?) { onEdit?(.earlier(index)) }
    @objc private func movedLater(_ s: Any?) { onEdit?(.later(index)) }
    @objc private func removed(_ s: Any?) { onEdit?(.remove(index)) }
}
