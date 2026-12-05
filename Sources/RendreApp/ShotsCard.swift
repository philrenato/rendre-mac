import AppKit

/// Shots: the web's dialog. Moves | Stills; a target (whole subject or one part); the tiles of the mode (the presets,
/// then the scene's saved shots); Distance; Rotation, Elevation and FOV — a move's start → end pair, a still's one
/// value (its two ends being equal). Moves add Duration, Weight, Light sweep, the scrub, ▶ Preview, ↓ Render… (bake,
/// then Film) and the key count with ✕ Clear; Stills add Render this still…. + Save as new shot… in both.
@MainActor
final class ShotsCard: StageCard {
    private weak var document: Document?
    private(set) var modeSeg: NSSegmentedControl!
    let targetPop = NSPopUpButton(frame: .zero, pullsDown: false)
    private let tileGrid = NSGridView()
    private(set) var tiles: [String: NSButton] = [:]
    let duration = SliderRow(title: "Length", unit: "s", lo: 2, hi: 240, k: 1, digits: 0, tip: "How long the move runs: the animation’s length")
    let distance = SliderRow(title: "Distance ×", unit: "", lo: 0.3, hi: 2.2, k: 100, digits: 2, tip: "How far the camera stands, as a multiple of the fit")
    let weight = SliderRow(title: "Weight — light ↔ heavy", unit: "", lo: 0, hi: 1, k: 100, digits: 2, tip: "How the move feels: same path, different mass")
    let azimuth = SliderRow(title: "Rotation", unit: "°", lo: -360, hi: 360, k: 1, digits: 0, tip: "Degrees around the subject from your framing")
    let elevation = SliderRow(title: "Elevation", unit: "°", lo: -30, hi: 80, k: 1, digits: 0, tip: "Camera height, degrees above the subject")
    let fov = SliderRow(title: "FOV", unit: "°", lo: 10, hi: 100, k: 1, digits: 0, tip: "Lens angle — wider holds more scene")
    let az0 = SliderRow(title: "Rotation °", unit: "", lo: -360, hi: 360, k: 1, digits: 0, tip: "Rotation at the start of the move")
    let az1 = SliderRow(title: "→", unit: "", lo: -360, hi: 360, k: 1, digits: 0, tip: "Rotation at the end of the move")
    let el0 = SliderRow(title: "Elevation °", unit: "", lo: -30, hi: 80, k: 1, digits: 0, tip: "Camera height at the start of the move")
    let el1 = SliderRow(title: "→", unit: "", lo: -30, hi: 80, k: 1, digits: 0, tip: "Camera height at the end of the move")
    let fov0 = SliderRow(title: "FOV °", unit: "", lo: 10, hi: 100, k: 1, digits: 0, tip: "Lens angle at the start of the move")
    let fov1 = SliderRow(title: "→", unit: "", lo: 10, hi: 100, k: 1, digits: 0, tip: "Lens angle at the end of the move")
    private(set) var lightButton: NSButton!
    private(set) var animBreakupButton: NSButton!
    private var animBreakupRow: NSView!
    private var animBreakupShown = false
    let scrub = TrackingSlider()
    private(set) var previewButton: NSButton!
    private(set) var moveRenderButton: NSButton!
    private let note = StageCard.label("")
    private(set) var renderButton: NSButton!
    private(set) var saveButton: NSButton!
    private var moveOnly: [NSView] = []
    private var stillOnly: [NSView] = []

    init(document d: Document) {
        document = d
        super.init(title: "Shots — camera moves")
        onClose = { [weak d] in d?.closeShots() }
        modeSeg = StageCard.segmented(["Moves", "Stills"], tips: ["Camera moves: the animation’s camera", "Single-frame compositions, rendered to a PNG"],
                                      target: self, action: #selector(modeChanged(_:)))
        add(modeSeg)
        targetPop.controlSize = .small; targetPop.font = .systemFont(ofSize: 11)
        targetPop.target = self; targetPop.action = #selector(targetChanged(_:))
        tip(targetPop, "Frame the whole subject, or one part")
        targetPop.addItem(withTitle: "Whole subject")
        for (i, n) in d.partNames.enumerated() where i < d.partBoxes.count && d.partBoxes[i] != nil {
            targetPop.addItem(withTitle: n); targetPop.lastItem?.tag = i
        }
        targetPop.item(at: 0)?.tag = -1
        add(StageCard.row("Target", targetPop))
        tileGrid.rowSpacing = 6; tileGrid.columnSpacing = 6
        add(tileGrid)
        rebuildTiles()
        duration.onChange = { [weak d] v, _ in d?.setShotDuration(v.rounded()) }
        distance.onChange = { [weak d] v, _ in d?.setShotDistance(v) }
        weight.onChange = { [weak d] v, _ in d?.setShotWeight(v) }
        azimuth.onChange = { [weak d] v, _ in d?.setShotAxis("az", v) }
        elevation.onChange = { [weak d] v, _ in d?.setShotAxis("el", v) }
        fov.onChange = { [weak d] v, _ in d?.setShotAxis("fov", v) }
        for (r, axis, end) in [(az0, "az", 0), (az1, "az", 1), (el0, "el", 0), (el1, "el", 1), (fov0, "fov", 0), (fov1, "fov", 1)] {
            r.onChange = { [weak d] v, _ in d?.setShotAxis(axis, v, end: end) }
        }
        add(duration); add(distance); add(weight)
        for r in [azimuth, elevation, fov] { add(r) }
        var pairs: [NSView] = []
        for (a, b) in [(az0, az1), (el0, el1), (fov0, fov1)] {
            let p = NSStackView(views: [a, b]); p.distribution = .fillEqually; p.spacing = 10
            add(p); pairs.append(p)
        }
        lightButton = StageCard.toggle("coupled", tip: "Couple the studio to the camera: a highlight crawls", target: self, action: #selector(light(_:)))
        let lightRow = StageCard.row("Light sweep", lightButton)
        add(lightRow)
        animBreakupButton = StageCard.toggle("Off", tip: "Let each light’s Breakup drift, spin or scroll across this move", target: self, action: #selector(animBreakup(_:)))
        animBreakupRow = StageCard.row("Animate Breakup", animBreakupButton)
        add(animBreakupRow)
        scrub.minValue = 0; scrub.maxValue = 1000; scrub.controlSize = .small; scrub.isContinuous = true
        scrub.target = self; scrub.action = #selector(scrubbed(_:))
        tip(scrub, "Drag through the shot; the viewport follows")
        let scrubCol = NSStackView(views: [StageCard.label("Scrub the move"), scrub])
        scrubCol.orientation = .vertical; scrubCol.alignment = .leading; scrubCol.spacing = 3
        scrub.widthAnchor.constraint(equalTo: scrubCol.widthAnchor).isActive = true
        add(scrubCol)
        previewButton = StageCard.button("▶ Preview", tip: "Play the move once in the viewport, at speed", target: self, action: #selector(preview(_:)))
        moveRenderButton = StageCard.button("Render animation…", tip: "Make this move the camera and open the render card", target: self, action: #selector(renderMove(_:)))
        let go = NSStackView(views: [previewButton, moveRenderButton]); go.distribution = .fillEqually; go.spacing = 8
        add(go)
        renderButton = StageCard.button("Render this still…", tip: "Open Render Still with the camera where this still framed it", target: self, action: #selector(render(_:)))
        saveButton = StageCard.button("+ Save as new shot…", tip: "Keep this angle as a tile in this scene", target: self, action: #selector(save(_:)))
        add(renderButton); add(saveButton)
        note.maximumNumberOfLines = 2; note.lineBreakMode = .byTruncatingTail
        note.preferredMaxLayoutWidth = StageCard.inner
        add(note)
        moveOnly = [duration, weight, lightRow, scrubCol, go] + pairs
        stillOnly = [azimuth, elevation, fov, renderButton]
    }
    required init?(coder: NSCoder) { fatalError() }

    func rebuildTiles() {
        guard let d = document else { return }
        while tileGrid.numberOfRows > 0 { tileGrid.removeRow(at: 0) }
        tiles = [:]
        let still = d.shotSession?.mode == .still
        var row: [NSView] = []
        for P in d.shotPresets {
            let b = NSButton(title: P.name, target: nil, action: nil)
            b.cell = TileCell(textCell: P.name)
            b.target = self; b.action = #selector(tileClicked(_:))
            b.setButtonType(.pushOnPushOff); b.bezelStyle = .flexiblePush
            b.attributedTitle = Self.tileTitle(P.name, P.tags)
            b.alignment = .left
            b.heightAnchor.constraint(equalToConstant: 42).isActive = true
            b.identifier = NSUserInterfaceItemIdentifier(P.id)
            let tag = P.tags.components(separatedBy: " · ").first ?? ""
            Tooltips.set(b, P.wantsPart ? "Pick a part in Target first — \(tag)" : tag)
            b.translatesAutoresizingMaskIntoConstraints = false
            b.widthAnchor.constraint(equalToConstant: (StageCard.inner - 6) / 2).isActive = true
            tiles[P.id] = b
            row.append(b)
            if row.count == 2 { tileGrid.addRow(with: row); row = [] }
        }
        if !row.isEmpty { tileGrid.addRow(with: row + [NSGridCell.emptyContentView]) }
        heading = still ? "Shots — stills" : "Shots — camera moves"
    }

    /// A tile's two lines, the web's: the shot's name over what it shows.
    static func tileTitle(_ name: String, _ tags: String) -> NSAttributedString {
        let ps = NSMutableParagraphStyle(); ps.alignment = .left; ps.lineBreakMode = .byTruncatingTail
        let t = NSMutableAttributedString(string: name, attributes: [.font: NSFont.systemFont(ofSize: 12, weight: .semibold),
                                                                     .foregroundColor: NSColor.labelColor, .paragraphStyle: ps])
        t.append(NSAttributedString(string: "\n" + tags, attributes: [.font: NSFont.systemFont(ofSize: 10.5),
                                                                       .foregroundColor: NSColor.secondaryLabelColor, .paragraphStyle: ps]))
        return t
    }

    func sync() {
        guard let d = document, let s = d.shotSession else { return }
        let still = s.mode == .still
        animBreakupShown = d.lights.contains { $0.breakup?.on == true }
        modeSeg.selectedSegment = still ? 1 : 0
        for v in moveOnly { v.isHidden = still }
        animBreakupRow.isHidden = still || !animBreakupShown
        animBreakupButton.state = d.film.animateBreakup ? .on : .off; animBreakupButton.title = d.film.animateBreakup ? "On" : "Off"
        for v in stillOnly { v.isHidden = !still }
        targetPop.selectItem(withTag: s.target ?? -1)
        for (id, b) in tiles { b.state = id == s.presetId ? .on : .off; b.bezelColor = id == s.presetId ? .controlAccentColor : nil }
        let P = d.activeShot()
        let on = P != nil
        for r in [distance, azimuth, elevation, fov, az0, az1, el0, el1, fov0, fov1, weight] { r.slider.isEnabled = on }
        renderButton.isEnabled = on; saveButton.isEnabled = on; scrub.isEnabled = on && !d.shotPreviewing
        previewButton.isEnabled = on; moveRenderButton.isEnabled = on && !d.shotPreviewing
        distance.show(s.dist); duration.show(d.film.duration); weight.show(s.w)
        let f0 = s.origin?.fov0 ?? s.snap.fovDegrees
        let az = P?.az ?? [0, 0], el = P?.el ?? [0, 0], fv = P?.fov ?? [f0, f0]
        azimuth.show(az[0]); elevation.show(el[0]); fov.show(fv[0])
        az0.show(az[0]); az1.show(az[1]); el0.show(el[0]); el1.show(el[1]); fov0.show(fv[0]); fov1.show(fv[1])
        let hasLight = P?.light != nil
        lightButton.isEnabled = hasLight
        lightButton.state = hasLight && s.light ? .on : .off
        lightButton.title = hasLight ? (s.light ? "coupled" : "off") : "n/a"
        previewButton.title = d.shotPreviewing ? "■ Stop" : "▶ Preview"
        syncScrub()
        if let P {
            note.stringValue = P.name + " — " + P.tags + (still ? (P.wantsPart && s.target == nil ? " (pick a part in Target)" : "") : ". It is the animation’s camera: scrub it, weigh it, then Render animation….")
        } else {
            note.stringValue = still ? "Pick a still. Closing puts the camera back." : "Pick a move; it starts from where your camera stands. Closing puts the camera back."
        }
    }

    @objc private func animBreakup(_ sender: Any?) { document?.toggleAnimateBreakup() }

    func setAnimBreakup(shown: Bool, on: Bool) {
        animBreakupShown = shown
        animBreakupRow.isHidden = !shown || document?.shotSession?.mode == .still
        animBreakupButton.state = on ? .on : .off; animBreakupButton.title = on ? "On" : "Off"
    }

    func syncScrub() { if let s = document?.shotSession { scrub.doubleValue = (s.t * 1000).rounded() } }

    @objc private func modeChanged(_ sender: Any?) { document?.setShotMode(modeSeg.selectedSegment == 1 ? .still : .move) }
    @objc private func tileClicked(_ b: NSButton) {
        guard let id = b.identifier?.rawValue else { return }
        document?.selectShot(id)
    }
    @objc private func targetChanged(_ p: NSPopUpButton) {
        let t = p.selectedTag()
        document?.setShotTarget(t >= 0 ? t : nil)
        sync()
    }
    @objc private func light(_ sender: Any?) { document?.toggleShotLight() }
    @objc private func scrubbed(_ sender: Any?) { document?.scrubShot(scrub.doubleValue / 1000) }
    @objc private func preview(_ sender: Any?) { document?.toggleShotPreview() }
    @objc private func renderMove(_ sender: Any?) {
        guard let d = document else { return }
        d.animShotKeep()
        guard d.animSetCamera(.shot) else { return }
        d.closeShots()
        d.openAnimRender()
    }
    @objc private func render(_ sender: Any?) { document?.renderShot() }

    /// Name this shot: a sheet with one field (the web's prompt); a script run passes `scriptName`.
    nonisolated(unsafe) static var scriptName: String?
    @objc func save(_ sender: Any?) {
        guard let d = document, let P = d.activeShot() else { return }
        if let n = Self.scriptName { d.saveShot(named: n); return }
        let a = NSAlert()
        a.messageText = "Name this shot"
        let f = NSTextField(string: P.name + " (custom)")
        f.frame = NSRect(x: 0, y: 0, width: 240, height: 22)
        a.accessoryView = f
        a.addButton(withTitle: "Save"); a.addButton(withTitle: "Cancel")
        guard let w = window else { return }
        a.beginSheetModal(for: w) { [weak d] r in
            MainActor.assumeIsolated {
                let n = f.stringValue.trimmingCharacters(in: .whitespaces)
                if r == .alertFirstButtonReturn, !n.isEmpty { d?.saveShot(named: n) }
            }
        }
    }
}

/// A Shots tile's cell: the two-line title drawn from a fixed left inset, vertically centered (a push button
/// centers the text block, so tiles with longer tags would start further left).
final class TileCell: NSButtonCell {
    override func drawTitle(_ title: NSAttributedString, withFrame frame: NSRect, in controlView: NSView) -> NSRect {
        let b = controlView.bounds.insetBy(dx: 12, dy: 2)
        let h = ceil(title.boundingRect(with: b.size, options: [.usesLineFragmentOrigin]).height)
        let r = NSRect(x: b.minX, y: b.midY - h / 2, width: b.width, height: h)
        title.draw(with: r, options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
        return r
    }
}
