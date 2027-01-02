import AppKit
import RendreImport

/// Film: the web's dialog. Keys · N with ◆ Capture and ✕ Clear all; Key i of N with ◂ ▸ ✕ Delete; the timeline (a dot
/// per key, evenly spread; click jumps, drag reorders, ✕ deletes; a chip per segment cycles its ease); Duration;
/// Frame rate; ▶ Preview; Frame size; Aspect; Samples per frame; Transparent background (the flag Render Still and
/// Turntable share) and its wrapper; the estimate; ↓ Render video and + Batch; the status line; ↓ Save render info.
@MainActor
final class FilmCard: StageCard {
    private weak var document: Document?
    let keyCount = StageCard.label("Keys · 0")
    private(set) var captureButton: NSButton!
    private(set) var clearButton: NSButton!
    let navLabel = StageCard.label("Key 1 of 1")
    private(set) var prevButton: NSButton!
    private(set) var nextButton: NSButton!
    private(set) var deleteButton: NSButton!
    private var navRow: NSView!
    var navShown: Bool { !navRow.isHidden }
    let timeline = FilmTimeline()
    let duration = SliderRow(title: "Length — keys spread evenly", unit: "s", lo: 2, hi: 240, k: 1, digits: 0, tip: "How long the film runs")
    private(set) var fpsSeg: NSSegmentedControl!
    /// Where each moving row plays along the film: one labelled bar per row (MotionSpan), hidden when nothing moves.
    private let spansBox = NSStackView()
    private(set) var spanRows: [(label: NSTextField, bar: FilmSpanBar)] = []
    private(set) var previewButton: NSButton!
    private(set) var denoiseButton: NSButton!
    let blur = StageCard.blurRow()
    private(set) var animBreakupButton: NSButton!
    private var animBreakupRow: NSView!
    let note = StageCard.label("")
    private(set) var renderButton: NSButton!

    init(document d: Document) {
        document = d
        super.init(title: "Film")
        onClose = { [weak d] in d?.closeFilm() }
        captureButton = StageCard.button("◆ Capture", tip: "Capture a film keyframe", target: self, action: #selector(capture(_:)))
        clearButton = StageCard.button("✕ Clear all", tip: "Delete every keyframe", target: self, action: #selector(clearAll(_:)))
        for b in [captureButton!, clearButton!] { b.controlSize = .small }
        let keyBtns = NSStackView(views: [captureButton, clearButton]); keyBtns.spacing = 8
        add(StageCard.row("", keyBtns).replacingLabel(keyCount))
        prevButton = StageCard.button("◂", tip: "Step to the previous key", target: self, action: #selector(prev(_:)))
        nextButton = StageCard.button("▸", tip: "Step to the next key", target: self, action: #selector(next(_:)))
        deleteButton = StageCard.button("✕ Delete", tip: "Delete only this key", target: self, action: #selector(deleteKey(_:)))
        deleteButton.contentTintColor = .systemRed
        for b in [prevButton!, nextButton!, deleteButton!] { b.controlSize = .small }
        for (b, sym) in [(prevButton!, "chevron.left"), (nextButton!, "chevron.right")] {
            b.image = NSImage(systemSymbolName: sym, accessibilityDescription: b.title); b.imagePosition = .imageOnly
        }
        let navBtns = NSStackView(views: [prevButton, nextButton, deleteButton]); navBtns.spacing = 6
        navRow = StageCard.row("", navBtns).replacingLabel(navLabel)
        add(navRow)
        timeline.document = d
        timeline.heightAnchor.constraint(equalToConstant: 48).isActive = true
        add(timeline)
        duration.onChange = { [weak self] v, _ in self?.edit { $0.duration = min(240, max(2, v.rounded())) } }
        add(duration)
        spansBox.orientation = .vertical; spansBox.alignment = .leading; spansBox.spacing = 4
        add(spansBox)
        fpsSeg = StageCard.segmented(FilmSettings.rates.map { "\($0.fps)" }, tips: FilmSettings.rates.map(\.tip), target: self, action: #selector(changed(_:)))
        fpsSeg.widthAnchor.constraint(equalToConstant: 110).isActive = true
        add(StageCard.row("Frame rate", fpsSeg))
        animBreakupButton = StageCard.toggle("Off", tip: "Let each light’s Breakup drift, spin or scroll across the clip", target: self, action: #selector(animBreakup(_:)))
        animBreakupRow = StageCard.row("Animate Breakup", animBreakupButton)
        animBreakupRow.isHidden = true
        add(animBreakupRow)
        denoiseButton = StageCard.toggle("Off", tip: "Clean each frame with OIDN", target: self, action: #selector(denoiseToggled(_:)))
        add(StageCard.row("Denoise", denoiseButton))
        blur.onChange = { [weak d] v, _ in d?.setFilmBlur(v / 100) }
        add(blur)
        previewButton = StageCard.button("▶ Preview", tip: "Play the animation on the clock, every type that is on", target: self, action: #selector(preview(_:)))
        previewButton.controlSize = .small
        add(StageCard.row("Preview in the viewport", previewButton))
        note.maximumNumberOfLines = 3; note.lineBreakMode = .byTruncatingTail
        note.preferredMaxLayoutWidth = StageCard.inner
        add(note)
        renderButton = StageCard.button("Render animation…", tip: "Open the card that renders every animation type that is on", target: self, action: #selector(render(_:)))
        add(renderButton)
    }
    required init?(coder: NSCoder) { fatalError() }

    @objc private func denoiseToggled(_ sender: Any?) { document?.setFilmDenoise(denoiseButton.state == .on) }
    @objc private func animBreakup(_ sender: Any?) { document?.toggleAnimateBreakup() }

    func setAnimBreakup(shown: Bool, on: Bool) {
        animBreakupRow.isHidden = !shown
        animBreakupButton.state = on ? .on : .off; animBreakupButton.title = on ? "On" : "Off"
    }

    private func edit(_ f: (inout FilmSettings) -> Void) {
        guard let d = document else { return }
        var s = d.film; f(&s); d.setFilm(s)
    }

    func sync() {
        guard let d = document else { return }
        let f = d.film, n = d.filmKeys.count
        setAnimBreakup(shown: d.lights.contains { $0.breakup?.on == true }, on: f.animateBreakup)
        denoiseButton.state = f.denoise ? .on : .off; denoiseButton.title = f.denoise ? "On" : "Off"
        keyCount.stringValue = "Keys · \(n)"
        navRow.isHidden = n == 0
        if n > 0 { navLabel.stringValue = "Key \((d.filmCur < 0 ? n - 1 : d.filmCur) + 1) of \(n)" }
        timeline.isHidden = n == 0
        timeline.needsDisplay = true
        duration.show(f.duration)
        blur.show(f.blur * 100)
        syncSpans(d, duration: f.duration)
        fpsSeg.selectedSegment = FilmSettings.rates.firstIndex { $0.fps == f.fps } ?? -1
        note.stringValue = d.anim.cam == .film ? "" : "Not the camera: pick Film keys in ANIMATION."
        note.isHidden = note.stringValue.isEmpty
        let busy = d.movieRecording || d.animPlaying
        previewButton.title = d.animPlaying ? "■ Stop" : "▶ Preview"
        fpsSeg.isEnabled = !busy
        for b in [captureButton, clearButton, prevButton, nextButton, deleteButton, renderButton] as [NSButton] { b.isEnabled = !busy }
        previewButton.isEnabled = !d.movieRecording
        clearButton.isEnabled = !busy && n > 0
        duration.slider.isEnabled = !busy
        blur.slider.isEnabled = !busy
    }

    private func syncSpans(_ d: Document, duration: Double) {
        let rows = d.motionRows()
        spansBox.isHidden = rows.isEmpty
        TypedField.drop(in: spansBox)
        for v in spansBox.arrangedSubviews { spansBox.removeArrangedSubview(v); v.removeFromSuperview() }
        spanRows = []
        guard !rows.isEmpty else { return }
        let head = StageCard.label("Motion")
        spansBox.addArrangedSubview(head)
        for r in rows {
            let sp = d.motionSpan(r, duration: duration)
            let how = sp.fit == "once" ? String(format: " · %.1f s", sp.len) : sp.fit == "loop" ? String(format: " · every %.1f s", sp.period) : " · whole film"
            let label = StageCard.label(d.motionName(r) + (sp.chips.isEmpty ? "" : " · \(sp.chips.count) clips") + " · " + sp.fit + how)
            label.font = .systemFont(ofSize: 10); label.lineBreakMode = .byTruncatingTail
            let bar = FilmSpanBar(sp)
            for v in [label, bar] { spansBox.addArrangedSubview(v); v.widthAnchor.constraint(equalTo: spansBox.widthAnchor).isActive = true }
            spansBox.setCustomSpacing(8, after: bar)
            spanRows.append((label, bar))
        }
    }

    @objc private func changed(_ sender: Any?) {
        guard fpsSeg.selectedSegment >= 0 else { return }
        edit { $0.fps = FilmSettings.rates[fpsSeg.selectedSegment].fps }
    }
    @objc private func capture(_ sender: Any?) { document?.captureFilmKey() }
    @objc private func clearAll(_ sender: Any?) { document?.clearFilmKeys() }
    @objc private func prev(_ sender: Any?) { document?.stepFilmKey(-1) }
    @objc private func next(_ sender: Any?) { document?.stepFilmKey(1) }
    @objc private func deleteKey(_ sender: Any?) { document?.deleteFilmKey() }
    @objc private func preview(_ sender: Any?) { document?.toggleFilmPreview() }
    @objc private func render(_ sender: Any?) { document?.openAnimRender() }
}

extension StageCard {
    /// The Film and Render animation cards' one Motion blur slider.
    static func blurRow() -> SliderRow {
        SliderRow(title: "Motion blur", unit: "%", lo: 0, hi: 100, k: 1, digits: 0, tip: "Shutter time per frame: 0 is off, 50 is film")
    }
}

extension NSStackView {
    /// A StageCard.row whose leading label is `l` (a live readout) in place of the static title.
    func replacingLabel(_ l: NSTextField) -> NSStackView {
        guard let old = arrangedSubviews.first else { return self }
        removeArrangedSubview(old); old.removeFromSuperview()
        l.setContentCompressionResistancePriority(.required, for: .horizontal)
        insertArrangedSubview(l, at: 0)
        return self
    }
}

/// The keyframe timeline: a dot per key spread evenly from edge to edge (a key's place in the list is its time), the
/// current key filled; a ✕ above the current or hovered dot deletes it; a chip between two dots names that segment's
/// ease and cycles it. Click a dot to jump to its key, drag it to reorder.
@MainActor
final class FilmTimeline: NSView {
    weak var document: Document?
    static let dot: CGFloat = 16
    private var hover = -1
    private var drag: (index: Int, startX: CGFloat, x: CGFloat, moved: Bool)?

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override init(frame: NSRect) {
        super.init(frame: frame)
        translatesAutoresizingMaskIntoConstraints = false
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self))
        tip(self, "Click a key to jump, drag to reorder")
    }
    required init?(coder: NSCoder) { fatalError() }

    private var count: Int { document?.filmKeys.count ?? 0 }
    private var current: Int { let n = count, c = document?.filmCur ?? -1; return c < 0 ? n - 1 : c }
    private let dotY: CGFloat = 30

    /// A dot's center x: flush with the track's ends.
    func x(_ i: Int) -> CGFloat {
        let n = count, w = bounds.width
        return n <= 1 ? w / 2 : Self.dot / 2 + (w - Self.dot) * CGFloat(i) / CGFloat(n - 1)
    }
    /// Where the dot, its ✕ and its outgoing segment's chip sit, in this view's coordinates.
    func dotPoint(_ i: Int) -> NSPoint { NSPoint(x: x(i), y: dotY) }
    func deletePoint(_ i: Int) -> NSPoint { NSPoint(x: x(i), y: dotY - 18) }
    func chipPoint(_ i: Int) -> NSPoint { NSPoint(x: (x(i) + x(i + 1)) / 2, y: 9) }

    private func chipRect(_ i: Int) -> NSRect {
        let s = chipText(i).size(withAttributes: chipAttrs)
        let p = chipPoint(i)
        return NSRect(x: p.x - s.width / 2 - 5, y: p.y - 8, width: s.width + 10, height: 16)
    }
    private func chipText(_ i: Int) -> NSString { ((document?.filmKeys[i].ease ?? .ease).glyph) as NSString }
    private var chipAttrs: [NSAttributedString.Key: Any] { [.font: NSFont.systemFont(ofSize: 10), .foregroundColor: NSColor.quietText] }

    override func draw(_ dirty: NSRect) {
        let n = count
        guard n > 0 else { return }
        NSColor.tertiaryLabelColor.setFill()
        NSBezierPath(roundedRect: NSRect(x: Self.dot / 2, y: dotY - 1.5, width: max(0, bounds.width - Self.dot), height: 3), xRadius: 1.5, yRadius: 1.5).fill()
        for i in 0 ..< max(0, n - 1) {
            let r = chipRect(i)
            NSColor.windowBackgroundColor.withAlphaComponent(0.8).setFill()
            NSBezierPath(roundedRect: r, xRadius: 8, yRadius: 8).fill()
            chipText(i).draw(at: NSPoint(x: r.minX + 5, y: r.minY + 1.5), withAttributes: chipAttrs)
        }
        for i in 0 ..< n {
            var cx = x(i)
            if let d = drag, d.index == i { cx = d.x }
            let r = NSRect(x: cx - Self.dot / 2, y: dotY - Self.dot / 2, width: Self.dot, height: Self.dot)
            let p = NSBezierPath(ovalIn: r.insetBy(dx: 1, dy: 1))
            (i == current ? NSColor.controlAccentColor : NSColor.labelColor.withAlphaComponent(0.25)).setFill()
            p.fill()
            NSColor.labelColor.withAlphaComponent(0.6).setStroke()
            p.lineWidth = 1; p.stroke()
            if (i == current || i == hover) && drag == nil {
                let dp = deletePoint(i)
                ("✕" as NSString).draw(at: NSPoint(x: dp.x - 4, y: dp.y - 7), withAttributes: [.font: NSFont.systemFont(ofSize: 10, weight: .bold), .foregroundColor: NSColor.systemRed])
            }
        }
    }

    private func dotAt(_ p: NSPoint) -> Int? {
        (0 ..< count).first { abs(p.x - x($0)) <= Self.dot / 2 + 2 && abs(p.y - dotY) <= Self.dot / 2 + 2 }
    }
    private func deleteAt(_ p: NSPoint) -> Int? {
        [current, hover].first { $0 >= 0 && $0 < count && abs(p.x - deletePoint($0).x) <= 7 && abs(p.y - deletePoint($0).y) <= 7 }
    }

    override func mouseMoved(with e: NSEvent) {
        let h = dotAt(convert(e.locationInWindow, from: nil)) ?? -1
        if h != hover { hover = h; needsDisplay = true }
    }
    override func mouseExited(with e: NSEvent) { hover = -1; needsDisplay = true }

    override func mouseDown(with e: NSEvent) {
        let p = convert(e.locationInWindow, from: nil)
        if let i = deleteAt(p) { document?.deleteFilmKey(at: i); return }
        if let i = (0 ..< max(0, count - 1)).first(where: { chipRect($0).insetBy(dx: -2, dy: -2).contains(p) }) { document?.cycleFilmEase(i); return }
        if let i = dotAt(p) { drag = (i, p.x, x(i), false) }
    }
    override func mouseDragged(with e: NSEvent) {
        guard var d = drag else { return }
        let p = convert(e.locationInWindow, from: nil)
        d.x = max(Self.dot / 2, min(bounds.width - Self.dot / 2, x(d.index) + p.x - d.startX))
        if abs(p.x - d.startX) > 3 { d.moved = true }
        drag = d
        needsDisplay = true
    }
    override func mouseUp(with e: NSEvent) {
        guard let d = drag else { return }
        drag = nil
        needsDisplay = true
        if !d.moved { document?.jumpFilmKey(d.index); return }
        let target = (0 ..< count).min { abs(x($0) - d.x) < abs(x($1) - d.x) } ?? d.index
        if target != d.index { document?.reorderFilmKey(d.index, target) }
    }
}

/// One motion's bar over the film's length: the span it plays accent-filled, the first or last sample's hold hatched,
/// and a tick wherever a loop starts over.
@MainActor
final class FilmSpanBar: NSView {
    let span: MotionSpan
    init(_ s: MotionSpan) {
        span = s
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        heightAnchor.constraint(equalToConstant: 8).isActive = true
        tip(self, "Where this motion plays in the film: hatched holds, ticks where a loop starts over")
    }
    required init?(coder: NSCoder) { fatalError() }
    override var isFlipped: Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        let r = bounds, w = r.width, dur = max(span.dur, 1e-6)
        func x(_ t: Double) -> CGFloat { CGFloat(t / dur) * w }
        let track = NSBezierPath(roundedRect: r, xRadius: 4, yRadius: 4)
        NSColor.quaternaryLabelColor.setFill(); track.fill()
        NSGraphicsContext.saveGraphicsState()
        track.addClip()
        for h in span.hold {
            let box = NSRect(x: x(h[0]), y: 0, width: x(h[1]) - x(h[0]), height: r.height)
            NSColor.tertiaryLabelColor.setStroke()
            var d = box.minX - r.height
            while d < box.maxX {
                let line = NSBezierPath()
                line.move(to: NSPoint(x: d, y: r.height)); line.line(to: NSPoint(x: d + r.height, y: 0))
                line.lineWidth = 1
                NSGraphicsContext.saveGraphicsState(); NSBezierPath(rect: box).addClip(); line.stroke(); NSGraphicsContext.restoreGraphicsState()
                d += 4
            }
        }
        if span.chips.isEmpty {
            NSColor.controlAccentColor.withAlphaComponent(0.85).setFill()
            NSRect(x: x(span.start), y: 0, width: max(0, x(span.end) - x(span.start)), height: r.height).fill()
        } else {
            // one bar per chip, alternate chips lighter, a lighter ramp where a chip crossfades in
            for c in span.chips {
                NSColor.controlAccentColor.withAlphaComponent(c.i % 2 == 0 ? 0.85 : 0.55).setFill()
                let box = NSRect(x: x(c.start), y: 0, width: max(0, x(c.end) - x(c.start)), height: r.height)
                box.fill()
                if c.i > 0, c.blend > 0 {
                    NSColor.white.withAlphaComponent(0.35).setFill()
                    NSRect(x: box.minX, y: 0, width: min(box.width, x(c.blend)), height: r.height).fill()
                }
                NSColor.windowBackgroundColor.setFill()
                NSRect(x: box.minX, y: 0, width: 1, height: r.height).fill()
            }
        }
        NSColor.windowBackgroundColor.setFill()
        for t in span.ticks { NSRect(x: x(t), y: 0, width: 1, height: r.height).fill() }
        NSGraphicsContext.restoreGraphicsState()
    }
}
