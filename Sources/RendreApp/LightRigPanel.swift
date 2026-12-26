import AppKit
import RendreScene
import RendreShared

/// The Light Rig fold at the top of the Environment drawer, in the web's order: PRESETS (six), LIGHTS (a row per
/// light: On, its name, its color, ×; Intensity, Rotation, Elevation, Distance, Size; a Breakup disclosure), + Add light
/// and Clear, and the note when the lights do not all fit. Color, intensity and On change only the mix (no re-render);
/// placement and breakup re-trace. It reflects the document's rig and reports edits; it never owns the rig.
@MainActor
final class LightRigPanel: NSView {
    /// A light changed: `trace` when the edit moves light (placement, breakup), `final` once the value is committed.
    var onEdit: ((Int, SceneLight, _ trace: Bool, _ final: Bool) -> Void)?
    /// A press on a light's line, and its ⋯ menu.
    var onName: ((Int) -> Void)?, menuFor: ((Int) -> NSMenu?)?
    private var lines: [String] = []
    var onPreset: ((String) -> Void)?
    var onAdd: (() -> Void)?
    var onClear: (() -> Void)?
    var onRemove: ((Int) -> Void)?
    var onOn: ((Int, Bool) -> Void)?
    var onPreview: (() -> Void)?
    /// Click for a Highlight armed or let go; its target picked (true: an HDRI Edit strobe).
    var onHighlight: (() -> Void)?, onHighlightTarget: ((Bool) -> Void)?
    /// The fold opened or closed (the drawer lays out again).
    var onFold: (() -> Void)?
    /// Load audio track… / its ✕.
    var onLoadAudio: (() -> Void)?, onClearAudio: (() -> Void)?
    private(set) var audio: AudioBake?
    let audioLabel = NSTextField(labelWithString: "♪ no audio track")
    private(set) var audioLoad: NSButton!, audioClear: NSButton!

    private(set) var open = false
    private(set) var lights: [SceneLight] = []
    private var active = 0
    private(set) var expanded = Set<Int>()
    var previewing = false { didSet { rows.forEach { $0.previewButton?.title = previewing ? "■ Stop preview" : "▶ Preview over time" } } }

    private(set) var foldButton: NSButton!
    let body = NSStackView()
    private(set) var presetButtons: [String: NSButton] = [:]
    /// Preset ids by button tag (a view's identifier carries its tooltip).
    private var presetIds: [String] = []
    private(set) var addButton: NSButton!
    private(set) var clearButton: NSButton!
    private(set) var highlightButton: NSButton!
    private(set) var highlightTarget: NSSegmentedControl!
    private let lightsBox = NSStackView()
    private let emptyNote = NSTextField(wrappingLabelWithString: "No lights yet.")
    let clampNote = NSTextField(wrappingLabelWithString: "")
    private(set) var rows: [LightRow] = []
    /// The light PARTS has picked: its row carries the accent bar.
    private(set) var marked: Int?
    /// The first preset button (Edit Light Rig… focuses it).
    var firstPreset: NSButton? { presetIds.first.flatMap { presetButtons[$0] } }
    static let presetTitles = ["three_point": "3-Point"]

    override init(frame: NSRect) {
        super.init(frame: frame)
        translatesAutoresizingMaskIntoConstraints = false
        foldButton = NSButton(title: "LIGHT RIG + AFTERIMAGE", target: self, action: #selector(toggleFold))
        foldButton.setButtonType(.momentaryPushIn); foldButton.isBordered = false
        foldButton.font = .systemFont(ofSize: 10, weight: .semibold)
        foldButton.contentTintColor = .quietText
        foldButton.imagePosition = .imageTrailing
        foldButton.alignment = .left
        tip(foldButton, "Place lights; remix each one after the render")
        foldButton.translatesAutoresizingMaskIntoConstraints = false

        body.orientation = .vertical; body.alignment = .leading; body.spacing = 6
        body.translatesAutoresizingMaskIntoConstraints = false
        // The fold is as tall as its rows; the drawer scrolls it with everything else.
        let col = NSStackView(views: [foldButton, body])
        col.orientation = .vertical; col.alignment = .leading; col.spacing = 6
        col.translatesAutoresizingMaskIntoConstraints = false
        addSubview(col)
        NSLayoutConstraint.activate([
            col.leadingAnchor.constraint(equalTo: leadingAnchor), col.trailingAnchor.constraint(equalTo: trailingAnchor),
            col.topAnchor.constraint(equalTo: topAnchor), col.bottomAnchor.constraint(equalTo: bottomAnchor),
            foldButton.widthAnchor.constraint(equalTo: col.widthAnchor), body.widthAnchor.constraint(equalTo: col.widthAnchor),
        ])

        body.addArrangedSubview(Self.section("PRESETS"))
        let presets = (try? SharedData.lightPresets(in: AppPaths.shared).presets) ?? []
        let grid = NSGridView()
        grid.columnSpacing = 6; grid.rowSpacing = 6
        var row: [NSView] = []
        for p in presets {
            let b = NSButton(title: Self.presetTitles[p.id] ?? p.name, target: self, action: #selector(presetClicked(_:)))
            b.bezelStyle = .rounded; b.controlSize = .small; b.font = .systemFont(ofSize: 11)
            b.tag = presetIds.count; presetIds.append(p.id)
            tip(b, "Replace the rig with \(p.name) (\(p.lights.count) light\(p.lights.count == 1 ? "" : "s"))")
            b.translatesAutoresizingMaskIntoConstraints = false
            b.widthAnchor.constraint(equalToConstant: 82).isActive = true
            presetButtons[p.id] = b
            row.append(b)
            if row.count == 3 { grid.addRow(with: row); row = [] }
        }
        if !row.isEmpty { grid.addRow(with: row) }
        body.addArrangedSubview(grid)
        body.addArrangedSubview(Self.section("LIGHTS"))
        // one track for every audio-reactive light (rtBuildAudioTrackRow)
        audioLabel.font = .systemFont(ofSize: 11); audioLabel.textColor = .quietText; audioLabel.lineBreakMode = .byTruncatingMiddle
        audioLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        audioLoad = NSButton(title: "Load…", target: self, action: #selector(loadAudioClicked))
        audioClear = NSButton(title: "✕", target: self, action: #selector(clearAudioClicked))
        for b in [audioLoad!, audioClear!] { b.bezelStyle = .rounded; b.controlSize = .small }
        tip(audioLoad, "A music or sound file whose loudness drives audio-reactive lights")
        tip(audioClear, "Clear the track; the lights hold their own intensity")
        let audioRow = NSStackView(views: [audioLabel, NSView(), audioLoad, audioClear]); audioRow.spacing = 6
        body.addArrangedSubview(audioRow)
        audioRow.widthAnchor.constraint(equalTo: body.widthAnchor).isActive = true
        showAudio(nil)
        emptyNote.font = .systemFont(ofSize: 11); emptyNote.textColor = .quietText
        lightsBox.orientation = .vertical; lightsBox.alignment = .leading; lightsBox.spacing = 10
        body.addArrangedSubview(emptyNote)
        body.addArrangedSubview(lightsBox)
        addButton = NSButton(title: "+ Add light", target: self, action: #selector(addClicked))
        clearButton = NSButton(title: "Clear", target: self, action: #selector(clearClicked))
        for b in [addButton!, clearButton!] { b.bezelStyle = .rounded; b.controlSize = .small }
        tip(addButton, "Add one light, aimed at the subject")
        tip(clearButton, "Remove every light; the environment returns")
        let addRow = NSStackView(views: [addButton, clearButton]); addRow.spacing = 6
        addButton.setContentHuggingPriority(.defaultLow, for: .horizontal)
        body.addArrangedSubview(addRow)
        highlightButton = NSButton(title: "Click for a Highlight", target: self, action: #selector(highlightClicked))
        highlightButton.bezelStyle = .rounded; highlightButton.controlSize = .small; highlightButton.setButtonType(.pushOnPushOff)
        highlightButton.image = NSImage(systemSymbolName: "scope", accessibilityDescription: nil)?.withSymbolConfiguration(.init(pointSize: 10, weight: .regular))
        highlightButton.imagePosition = .imageLeading
        tip(highlightButton, "Click the model; a light moves to put its highlight there")
        highlightTarget = NSSegmentedControl(labels: ["Light", "Strobe"], trackingMode: .selectOne, target: self, action: #selector(highlightTargetChanged))
        highlightTarget.controlSize = .small; highlightTarget.selectedSegment = 0
        tip(highlightTarget, "Which light the click moves")
        let hlRow = NSStackView(views: [highlightButton, highlightTarget]); hlRow.spacing = 6
        highlightButton.setContentHuggingPriority(.defaultLow, for: .horizontal)
        body.addArrangedSubview(hlRow)
        hlRow.widthAnchor.constraint(equalTo: body.widthAnchor).isActive = true
        clampNote.font = .systemFont(ofSize: 11); clampNote.textColor = .alertText; clampNote.isHidden = true
        body.addArrangedSubview(clampNote)
        for v in [emptyNote, lightsBox, addRow, clampNote] as [NSView] { v.widthAnchor.constraint(equalTo: body.widthAnchor).isActive = true }
        setOpen(false)
    }
    required init?(coder: NSCoder) { fatalError() }

    static func section(_ s: String) -> NSTextField {
        let t = NSTextField(labelWithString: s)
        t.font = .systemFont(ofSize: 10, weight: .semibold); t.textColor = .quietText
        return t
    }

    @objc private func toggleFold() { setOpen(!open) }

    func setOpen(_ o: Bool) {
        open = o
        foldButton.image = NSImage(systemSymbolName: o ? "chevron.down" : "chevron.right", accessibilityDescription: nil)
        body.isHidden = !o
        onFold?()
    }

    /// Shows the rig; rows are rebuilt when the count (or a breakup disclosure) changes, else only their values move.
    /// An active rig is never folded away (rtBuildLightsDrawer).
    func show(_ ls: [SceneLight], active n: Int) {
        let rebuild = ls.count != lights.count || rows.count != ls.count
        lights = ls; active = n
        if !ls.isEmpty && !open { setOpen(true) }
        if rebuild { rebuildRows() } else { for (i, r) in rows.enumerated() { r.show(ls[i]) } }
        emptyNote.isHidden = !ls.isEmpty
        addButton.isEnabled = ls.count < LightRig.addMax
        clearButton.isEnabled = !ls.isEmpty
        let shown = min(ls.count, LightRig.kernelMax)
        clampNote.isHidden = n >= shown
        clampNote.stringValue = "\(n) of \(ls.count) lights fit at this size; the rest are off."
    }

    private func rebuildRows() {
        TypedField.drop(in: lightsBox)
        for r in rows { lightsBox.removeArrangedSubview(r); r.removeFromSuperview() }
        rows = []
        expanded = expanded.filter { $0 < lights.count }
        for (i, l) in lights.enumerated() {
            let r = LightRow(index: i, light: l, breakupOpen: expanded.contains(i), previewing: previewing)
            r.hasTrack = audio != nil
            r.marked = i == marked
            r.onEdit = { [weak self] l, trace, final in self?.onEdit?(i, l, trace, final) }
            r.onRemove = { [weak self] in self?.onRemove?(i) }
            r.onOn = { [weak self] on in self?.onOn?(i, on) }
            r.onPreview = { [weak self] in self?.onPreview?() }
            r.onName = { [weak self] in self?.onName?(i) }
            r.menuFor = { [weak self] in self?.menuFor?(i) }
            if i < lines.count { r.showLine(lines[i]) }
            r.onDisclose = { [weak self] in
                guard let self else { return }
                if self.expanded.contains(i) { self.expanded.remove(i) } else { self.expanded.insert(i) }
                self.rebuildRows()
            }
            lightsBox.addArrangedSubview(r)
            r.widthAnchor.constraint(equalTo: lightsBox.widthAnchor).isActive = true
            rows.append(r)
        }
    }

    func showLines(_ l: [String]) {
        lines = l
        for (i, r) in rows.enumerated() where i < l.count { r.showLine(l[i]) }
    }

    /// Marks the picked light's row (nil: no single light picked).
    func mark(_ i: Int?) {
        marked = i
        for r in rows { r.marked = r.index == i }
    }

    /// The loaded track's line; the lights' Audio-reactive switches follow it.
    func showAudio(_ a: AudioBake?) {
        audio = a
        audioLabel.stringValue = a.map { "♪ \($0.name) (\(String(format: "%.1f", $0.duration)) s)" } ?? "♪ no audio track"
        audioLoad.title = a == nil ? "Load…" : "Replace…"
        audioClear.isHidden = a == nil
        for r in rows { r.hasTrack = a != nil }
    }
    @objc private func loadAudioClicked() { onLoadAudio?() }
    @objc private func clearAudioClicked() { onClearAudio?() }

    @objc private func presetClicked(_ b: NSButton) { if b.tag >= 0, b.tag < presetIds.count { onPreset?(presetIds[b.tag]) } }
    @objc private func addClicked() { onAdd?() }
    @objc private func highlightClicked() { onHighlight?() }
    @objc private func highlightTargetChanged() { onHighlightTarget?(highlightTarget.selectedSegment == 1) }

    /// The tool as the document holds it.
    func showHighlight(armed: Bool, strobe: Bool) {
        highlightButton.state = armed ? .on : .off
        highlightButton.title = armed ? "Click the Model…" : "Click for a Highlight"
        highlightTarget.selectedSegment = strobe ? 1 : 0
    }
    @objc private func clearClicked() { onClear?() }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

/// One light: On, its name, its color, ×; five sliders; the Breakup disclosure and, open, its shape, scale, rotation,
/// contrast, softness, speed, a live preview and the seed.
@MainActor
final class LightRow: NSView {
    var onEdit: ((SceneLight, Bool, Bool) -> Void)?
    var onRemove: (() -> Void)?
    var onOn: ((Bool) -> Void)?
    var onPreview: (() -> Void)?
    var onDisclose: (() -> Void)?

    private(set) var light: SceneLight
    let index: Int
    private(set) var onButton: NSButton!
    private(set) var colorWell: NSColorWell!
    private(set) var removeButton: NSButton!
    let intensity = SliderRow(title: "Intensity", unit: "", lo: 0, hi: 5, k: 100, digits: 2, tip: "Brightness of this light, live")
    let azimuth = SliderRow(title: "Rotation", unit: "°", lo: -180, hi: 180, k: 1, digits: 0, tip: "Around the subject; re-renders")
    let elevation = SliderRow(title: "Elevation", unit: "°", lo: -10, hi: 85, k: 1, digits: 0, tip: "Above the subject; re-renders")
    let distance = SliderRow(title: "Distance", unit: "", lo: 1, hi: 6, k: 10, digits: 1, tip: "How far out, in subject sizes; re-renders")
    let size = SliderRow(title: "Size", unit: "", lo: 0.02, hi: 1.5, k: 100, digits: 2, tip: "The disk's size: bigger is softer; re-renders")
    private(set) var discloseButton: NSButton!
    private(set) var breakupOn: NSButton!
    private(set) var shapeButtons: [String: NSButton] = [:]
    let scaleU = SliderRow(title: "Scale U", unit: "", lo: 0.1, hi: 5, k: 100, digits: 2, tip: "Pattern repeats across")
    let scaleV = SliderRow(title: "Scale V", unit: "", lo: 0.1, hi: 5, k: 100, digits: 2, tip: "Pattern repeats up and down")
    let rotation = SliderRow(title: "Rotation", unit: "°", lo: -180, hi: 180, k: 1, digits: 0, tip: "Turn the pattern")
    let contrast = SliderRow(title: "Contrast", unit: "", lo: 0, hi: 1, k: 100, digits: 2, tip: "How dark the shadow bars fall")
    let softness = SliderRow(title: "Softness", unit: "", lo: 0, hi: 1, k: 100, digits: 2, tip: "Soften the pattern's edges")
    let driftU = SliderRow(title: "Drift U", unit: "", lo: -3, hi: 3, k: 100, digits: 2, tip: "Slide across per second of film")
    let driftV = SliderRow(title: "Drift V", unit: "", lo: -3, hi: 3, k: 100, digits: 2, tip: "Slide up per second of film")
    let spin = SliderRow(title: "Spin", unit: "", lo: -3, hi: 3, k: 100, digits: 2, tip: "Turn per second of film, radians")
    let audioStrength = SliderRow(title: "Strength", unit: "", lo: 0, hi: 1, k: 100, digits: 2, tip: "0 no effect, 1 from silent to the track's peak")
    private(set) var audioOn: NSButton!
    private(set) var previewButton: NSButton?
    private(set) var rerollButton: NSButton?
    private let seedLabel = NSTextField(labelWithString: "")
    private(set) var nameButton: NSButton!
    private(set) var moreButton: NSButton!
    var onName: (() -> Void)?, menuFor: (() -> NSMenu?)?
    /// The accent bar beside a light PARTS has picked, just outside the row so its controls keep their column.
    private let bar = NSView()
    var marked = false { didSet { bar.isHidden = !marked } }

    init(index i: Int, light l: SceneLight, breakupOpen: Bool, previewing: Bool) {
        index = i; light = l
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        bar.wantsLayer = true; bar.layer?.backgroundColor = NSColor.controlAccentColor.cgColor; bar.layer?.cornerRadius = 1
        bar.isHidden = true; bar.translatesAutoresizingMaskIntoConstraints = false
        addSubview(bar)
        NSLayoutConstraint.activate([bar.trailingAnchor.constraint(equalTo: leadingAnchor, constant: -4), bar.widthAnchor.constraint(equalToConstant: 2),
                                     bar.topAnchor.constraint(equalTo: topAnchor), bar.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -8)])
        let stack = NSStackView(); stack.orientation = .vertical; stack.alignment = .leading; stack.spacing = 5
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([stack.leadingAnchor.constraint(equalTo: leadingAnchor), stack.trailingAnchor.constraint(equalTo: trailingAnchor),
                                     stack.topAnchor.constraint(equalTo: topAnchor), stack.bottomAnchor.constraint(equalTo: bottomAnchor)])
        func full(_ v: NSView) { stack.addArrangedSubview(v); v.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true }

        onButton = NSButton(title: "On", target: self, action: #selector(onClicked))
        onButton.setButtonType(.pushOnPushOff); onButton.bezelStyle = .rounded; onButton.controlSize = .small
        tip(onButton, "Turn this light on or off, live")
        nameButton = NSButton(title: "", target: self, action: #selector(nameClicked))
        nameButton.isBordered = false
        nameButton.lineBreakMode = .byTruncatingTail
        nameButton.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        tip(nameButton, "Pick this light: a ring on the stage sets its size")
        showLine("Light \(i + 1)")
        moreButton = NSButton(title: "⋯", target: self, action: #selector(moreClicked))
        moreButton.bezelStyle = .rounded; moreButton.controlSize = .small
        tip(moreButton, "Aim, turn off, delete")
        moreButton.setAccessibilityLabel("Light \(i + 1) options")
        let well = SwatchWell(style: .minimal)
        colorWell = well
        colorWell.target = self; colorWell.action = #selector(colorChanged)
        colorWell.translatesAutoresizingMaskIntoConstraints = false
        let swatch = well.framed()
        swatch.widthAnchor.constraint(equalToConstant: 38).isActive = true
        swatch.heightAnchor.constraint(equalToConstant: 20).isActive = true
        tip(colorWell, "This light's color, live")
        removeButton = NSButton(title: "×", target: self, action: #selector(removeClicked))
        removeButton.bezelStyle = .rounded; removeButton.controlSize = .small
        tip(removeButton, "Remove this light")
        let hd = NSStackView(views: [onButton, nameButton, NSView(), swatch, moreButton, removeButton]); hd.spacing = 6
        full(hd)
        intensity.onChange = { [weak self] v, f in self?.edit(trace: false, final: f) { $0.intensity = v } }
        azimuth.onChange = { [weak self] v, f in self?.edit(trace: true, final: f) { $0.az = v } }
        elevation.onChange = { [weak self] v, f in self?.edit(trace: true, final: f) { $0.el = v } }
        distance.onChange = { [weak self] v, f in self?.edit(trace: true, final: f) { $0.dist = v } }
        size.onChange = { [weak self] v, f in self?.edit(trace: true, final: f) { $0.radius = v } }
        for r in [intensity, azimuth, elevation, distance, size] { full(r) }

        discloseButton = NSButton(title: "Breakup", target: self, action: #selector(discloseClicked))
        discloseButton.isBordered = false; discloseButton.font = .systemFont(ofSize: 11)
        discloseButton.image = NSImage(systemSymbolName: breakupOpen ? "chevron.down" : "chevron.right", accessibilityDescription: nil)
        discloseButton.imagePosition = .imageLeading
        tip(discloseButton, "A patterned shadow from a gobo in front of this light")
        breakupOn = NSButton(title: "Off", target: self, action: #selector(breakupToggled))
        breakupOn.setButtonType(.pushOnPushOff); breakupOn.bezelStyle = .rounded; breakupOn.controlSize = .small
        tip(breakupOn, "Throw the pattern; re-renders")
        full(NSStackView(views: [discloseButton, NSView(), breakupOn]))

        if breakupOpen {
            let grid = NSGridView(); grid.columnSpacing = 4; grid.rowSpacing = 4
            var row: [NSView] = []
            for k in LightBreakup.kinds {
                let b = NSButton(title: k.title, target: self, action: #selector(shapeClicked(_:)))
                b.setButtonType(.pushOnPushOff); b.bezelStyle = .rounded; b.controlSize = .small; b.font = .systemFont(ofSize: 11)
                b.tag = LightBreakup.kinds.firstIndex { $0.id == k.id } ?? 0
                tip(b, "A \(k.title.lowercased()) patterned shadow")
                b.translatesAutoresizingMaskIntoConstraints = false
                b.widthAnchor.constraint(equalToConstant: 78).isActive = true
                shapeButtons[k.id] = b
                row.append(b)
                if row.count == 3 { grid.addRow(with: row); row = [] }
            }
            stack.addArrangedSubview(grid)
            scaleU.onChange = { [weak self] v, f in self?.editBreakup(final: f) { $0.scaleU = v; $0.scaleTouched = true } }
            scaleV.onChange = { [weak self] v, f in self?.editBreakup(final: f) { $0.scaleV = v; $0.scaleTouched = true } }
            rotation.onChange = { [weak self] v, f in self?.editBreakup(final: f) { $0.rot = v * Double.pi / 180 } }
            contrast.onChange = { [weak self] v, f in self?.editBreakup(final: f) { $0.contrast = v } }
            softness.onChange = { [weak self] v, f in self?.editBreakup(final: f) { $0.softness = v } }
            for r in [scaleU, scaleV, rotation, contrast, softness] { full(r) }
            full(LightRigPanel.section("SPEED"))
            driftU.onChange = { [weak self] v, f in self?.editBreakup(final: f) { $0.driftU = v } }
            driftV.onChange = { [weak self] v, f in self?.editBreakup(final: f) { $0.driftV = v } }
            spin.onChange = { [weak self] v, f in self?.editBreakup(final: f) { $0.spin = v } }
            for r in [driftU, driftV, spin] { full(r) }
            let pv = NSButton(title: previewing ? "■ Stop preview" : "▶ Preview over time", target: self, action: #selector(previewClicked))
            pv.bezelStyle = .rounded; pv.controlSize = .small
            tip(pv, "Play the drift and spin live; click again to stop")
            previewButton = pv
            full(pv)
            seedLabel.font = .systemFont(ofSize: 11); seedLabel.textColor = .quietText
            let rr = NSButton(title: "⟳ Re-roll", target: self, action: #selector(rerollClicked))
            rr.bezelStyle = .rounded; rr.controlSize = .small
            tip(rr, "A new random offset for this pattern")
            rerollButton = rr
            full(NSStackView(views: [seedLabel, NSView(), rr]))
        }
        audioOn = NSButton(title: "Off", target: self, action: #selector(audioToggled))
        audioOn.setButtonType(.pushOnPushOff); audioOn.bezelStyle = .rounded; audioOn.controlSize = .small
        tip(audioOn, "Pulse this light with the track's loudness, in Film and Turntable")
        let al = NSTextField(labelWithString: "♪ Audio-reactive"); al.font = .systemFont(ofSize: 11); al.textColor = .quietText
        full(NSStackView(views: [al, NSView(), audioOn]))
        audioStrength.onChange = { [weak self] v, f in self?.edit(trace: false, final: f) { $0.audioReact.strength = v } }
        full(audioStrength)
        let sep = NSBox(); sep.boxType = .separator
        full(sep)
        show(l)
    }
    required init?(coder: NSCoder) { fatalError() }

    func showLine(_ s: String) {
        nameButton.attributedTitle = NSAttributedString(string: s, attributes: [.font: NSFont.systemFont(ofSize: 12), .foregroundColor: NSColor.quietText])
    }
    @objc private func nameClicked() { onName?() }
    @objc private func moreClicked() {
        menuFor?()?.popUp(positioning: nil, at: NSPoint(x: 0, y: moreButton.isFlipped ? moreButton.bounds.maxY + 2 : -2), in: moreButton)
    }

    func show(_ l: SceneLight) {
        light = l
        onButton.state = l.on ? .on : .off; onButton.title = l.on ? "On" : "Off"
        colorWell.color = NSColor(srgbRed: l.color[0], green: l.color[1], blue: l.color[2], alpha: 1)
        intensity.show(l.intensity); azimuth.show(l.az); elevation.show(l.el); distance.show(l.dist); size.show(l.radius)
        let bu = l.breakup ?? LightBreakup()
        breakupOn.state = bu.on ? .on : .off; breakupOn.title = bu.on ? "On" : "Off"
        for (id, b) in shapeButtons { b.state = id == bu.kind ? .on : .off }
        scaleU.show(bu.scaleU); scaleV.show(bu.scaleV); rotation.show(bu.rot * 180 / Double.pi)
        contrast.show(bu.contrast); softness.show(bu.softness)
        driftU.show(bu.driftU); driftV.show(bu.driftV); spin.show(bu.spin)
        seedLabel.stringValue = String(format: "Seed %.1f", bu.seed)
        audioOn.state = l.audioReact.on ? .on : .off; audioOn.title = l.audioReact.on ? "On" : "Off"
        audioStrength.show(l.audioReact.strength)
        audioStrength.isHidden = !l.audioReact.on
    }

    /// A track is loaded: the switch works (without one it waits, as the web's does).
    var hasTrack = false { didSet { audioOn?.isEnabled = hasTrack } }
    @objc private func audioToggled() { edit(trace: false, final: true) { $0.audioReact.on.toggle() }; show(light) }

    private func edit(trace: Bool, final: Bool, _ f: (inout SceneLight) -> Void) {
        var l = light; f(&l); light = l
        onEdit?(l, trace, final)
    }

    /// mkBreakupDisclosure's record: the web makes it with these defaults the first time the disclosure is built.
    private func editBreakup(final: Bool, _ f: (inout LightBreakup) -> Void) {
        edit(trace: true, final: final) { l in var b = l.breakup ?? LightBreakup(); f(&b); l.breakup = b }
    }

    @objc private func onClicked() { onOn?(!light.on) }
    @objc private func removeClicked() { onRemove?() }
    @objc private func discloseClicked() { onDisclose?() }
    @objc private func previewClicked() { onPreview?() }

    @objc private func colorChanged() {
        guard let c = colorWell.color.usingColorSpace(.sRGB) else { return }
        edit(trace: false, final: false) { $0.color = [Double(c.redComponent), Double(c.greenComponent), Double(c.blueComponent)] }
    }

    @objc private func breakupToggled() { editBreakup(final: true) { $0.on.toggle() } }

    /// A shape change retunes the scale to the new pattern unless the user set it by hand.
    @objc private func shapeClicked(_ b: NSButton) {
        guard b.tag >= 0, b.tag < LightBreakup.kinds.count else { return }
        let id = LightBreakup.kinds[b.tag].id
        editBreakup(final: true) { bu in
            if let d = LightBreakup.defaultScale[id], !bu.scaleTouched { bu.scaleU = d; bu.scaleV = d }
            bu.kind = id
        }
    }

    @objc private func rerollClicked() {
        editBreakup(final: true) { $0.seed = (Double.random(in: 0 ..< 1) * 1000 * 10).rounded() / 10 }
    }

    /// The press a script's real events land on: a control by name.
    func control(_ name: String) -> NSView? {
        if name.hasSuffix("Field") { return (control(String(name.dropLast(5))) as? SliderRow)?.textField }
        return switch name {
        case "on": onButton
        case "color": colorWell
        case "remove": removeButton
        case "intensity": intensity
        case "az": azimuth
        case "el": elevation
        case "dist": distance
        case "size": size
        case "breakup": discloseButton
        case "breakupOn": breakupOn
        case "audioOn": audioOn
        case "audioStrength": audioStrength
        case "scaleU": scaleU
        case "scaleV": scaleV
        case "rotation": rotation
        case "contrast": contrast
        case "softness": softness
        case "driftU": driftU
        case "driftV": driftV
        case "spin": spin
        case "preview": previewButton
        case "reroll": rerollButton
        default: shapeButtons[name]
        }
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

/// A color well shown as the web's swatch: the color in a rounded rectangle with a hairline edge (a light color
/// stays readable on a dark drawer), ringed in the accent color while its picker is open. The well draws through
/// its own subviews, so the swatch is a sibling face over it that passes every click through to the well.
final class SwatchWell: NSColorWell {
    var onRedraw: (() -> Void)?
    override var color: NSColor { didSet { onRedraw?() } }
    override func activate(_ exclusive: Bool) { super.activate(exclusive); onRedraw?() }
    override func deactivate() { super.deactivate(); onRedraw?() }

    /// The well with its face on top, sized by the caller.
    func framed() -> NSView {
        let box = NSView(), face = Face()
        face.well = self
        for v in [self, face] as [NSView] {
            v.translatesAutoresizingMaskIntoConstraints = false
            box.addSubview(v)
            NSLayoutConstraint.activate([v.leadingAnchor.constraint(equalTo: box.leadingAnchor), v.trailingAnchor.constraint(equalTo: box.trailingAnchor),
                                         v.topAnchor.constraint(equalTo: box.topAnchor), v.bottomAnchor.constraint(equalTo: box.bottomAnchor)])
        }
        alphaValue = 0   // the well still takes clicks and anchors its picker; only the face shows
        onRedraw = { [weak face] in face?.needsDisplay = true }
        return box
    }

    private final class Face: NSView {
        weak var well: SwatchWell?
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override func draw(_ dirtyRect: NSRect) {
            guard let w = well else { return }
            let p = NSBezierPath(roundedRect: bounds.insetBy(dx: 1, dy: 1), xRadius: 4, yRadius: 4)
            w.color.setFill(); p.fill()
            (w.isActive ? NSColor.controlAccentColor : NSColor.quietText).setStroke()
            p.lineWidth = w.isActive ? 2 : 1
            p.stroke()
        }
    }
}
