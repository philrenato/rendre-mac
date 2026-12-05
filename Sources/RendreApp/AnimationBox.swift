import AppKit

/// The ANIMATION drawer's rows (the web's #rtAnimDetails): one clock (▶ Play, ■ Stop, a scrub, Length, frames per
/// second, Loop); the camera's one source (Still · Shot with its move picker · Turntable · Film keys); and the three
/// switches Explodre, Motion and Lighting, each with Edit… and a one-line note. The Edit… buttons are the panel's own
/// (ControlsPanel), so each opens the card it always opened.
@MainActor
final class AnimationBox: NSStackView {
    let playButton = NSButton(title: "▶ Play", target: nil, action: nil)
    let stopButton = NSButton(title: "■ Stop", target: nil, action: nil)
    let timeLabel = NSTextField(labelWithString: "0.0 / 8 s")
    let scrub = TrackingSlider()
    let length = SliderRow(title: "Length", unit: "s", lo: 2, hi: 240, k: 1, digits: 0, tip: "How long the animation runs, in seconds")
    let fpsSeg = NSSegmentedControl(labels: FilmSettings.rates.map { "\($0.fps)" }, trackingMode: .selectOne, target: nil, action: nil)
    let loopBox = NSButton(checkboxWithTitle: "Loop", target: nil, action: nil)
    var camRadios: [AnimSettings.Cam: NSButton] = [:]
    let shotPop = NSPopUpButton(frame: .zero, pullsDown: false)
    let exBox = NSButton(checkboxWithTitle: "Explodre", target: nil, action: nil)
    let motionBox = NSButton(checkboxWithTitle: "Motion", target: nil, action: nil)
    let lookBox = NSButton(checkboxWithTitle: "Lighting", target: nil, action: nil)
    let keyButton = NSButton(title: "◆ Key", target: nil, action: nil)
    let keyCount = NSTextField(labelWithString: "no keys")
    let exNote = AnimationBox.note(), motionNote = AnimationBox.note(), lookNote = AnimationBox.note()
    let trackCamera = NSButton(title: "◆ Camera", target: nil, action: nil), trackDome = NSButton(title: "◆ Dome", target: nil, action: nil)
    let trackPart = NSButton(title: "◆ Part", target: nil, action: nil), trackColour = NSButton(title: "◆ Colour", target: nil, action: nil)
    let trackColours = NSButton(title: "Colours…", target: nil, action: nil), trackClear = NSButton(title: "Clear", target: nil, action: nil)
    let trackCount = NSTextField(labelWithString: "no tracks")
    let roll = SliderRow(title: "Roll", unit: "°", lo: -15, hi: 15, k: 10, digits: 1, tip: "Tilt the camera about its sight line")
    let partTurn = SliderRow(title: "Part turn", unit: "°", lo: -180, hi: 180, k: 1, digits: 0, tip: "Degrees the picked part turns about its vertical")
    let partX = SliderRow(title: "Part move X", unit: "mm", lo: -10, hi: 10, k: 10, digits: 1, tip: "Millimetres the picked part slides along X")
    let partY = SliderRow(title: "Part move Y", unit: "mm", lo: -10, hi: 10, k: 10, digits: 1, tip: "Millimetres the picked part rises or sinks")
    let partZ = SliderRow(title: "Part move Z", unit: "mm", lo: -10, hi: 10, k: 10, digits: 1, tip: "Millimetres the picked part slides along Z")
    private weak var panel: ControlsPanel?
    private var shotRow: NSView!

    static func note() -> NSTextField {
        let l = NSTextField(wrappingLabelWithString: "")
        l.font = .systemFont(ofSize: 10); l.textColor = .secondaryLabelColor
        l.maximumNumberOfLines = 3; l.preferredMaxLayoutWidth = 140
        return l
    }

    static func head(_ s: String) -> NSTextField { ControlsPanel.head(s) }

    init(panel p: ControlsPanel) {
        panel = p
        super.init(frame: .zero)
        orientation = .vertical; alignment = .leading; spacing = 6
        for (b, t, a) in [(playButton, "Play every type that is on, together, on the clock", #selector(play(_:))),
                          (stopButton, "Stop, and put the stage back as it was", #selector(stop(_:)))] {
            b.bezelStyle = .push; b.controlSize = .small; b.target = self; b.action = a; tip(b, t)
        }
        playButton.bezelColor = .controlAccentColor
        timeLabel.font = .monospacedDigitSystemFont(ofSize: 10, weight: .regular); timeLabel.textColor = .secondaryLabelColor
        let clock = NSStackView(views: [playButton, stopButton, timeLabel]); clock.spacing = 6
        scrub.minValue = 0; scrub.maxValue = 1000; scrub.controlSize = .small; scrub.isContinuous = true
        scrub.target = self; scrub.action = #selector(scrubbed(_:))
        tip(scrub, "Drag through the animation; the stage follows")
        length.onChange = { [weak self] v, _ in self?.panel?.onAnimLength?(min(240, max(2, v.rounded()))) }
        fpsSeg.controlSize = .small; fpsSeg.segmentDistribution = .fillEqually; fpsSeg.font = .systemFont(ofSize: 11)
        fpsSeg.target = self; fpsSeg.action = #selector(fpsPicked(_:))
        for (i, r) in FilmSettings.rates.enumerated() { fpsSeg.setToolTip(Prefs.tooltips ? "\(r.fps) frames per second · \(r.tip)" : nil, forSegment: i) }
        tip(fpsSeg, "Frames per second")
        fpsSeg.setAccessibilityLabel("Frames per second")
        loopBox.font = .systemFont(ofSize: 12); loopBox.target = self; loopBox.action = #selector(loopPressed(_:))
        tip(loopBox, "The last frame steps into the first")
        for v in [clock, scrub, length, fpsSeg, loopBox] as [NSView] { addArrangedSubview(v) }
        addArrangedSubview(Self.head("CAMERA"))
        for (c, title) in [(AnimSettings.Cam.still, "Still"), (.shot, "Shot"), (.turn, "Turntable"), (.film, "Film keys")] {
            let r = NSButton(radioButtonWithTitle: title, target: self, action: #selector(camPicked(_:)))
            r.font = .systemFont(ofSize: 12); r.tag = AnimSettings.Cam.allCases.firstIndex(of: c)!
            tip(r, c == .still ? "The camera holds where you set it" : c == .shot ? "A ready-made camera move" : c == .turn ? "One full turn around the model" : "The camera follows your ◆ Film keys")
            camRadios[c] = r
            let edit: NSButton? = c == .shot ? p.shotsButton : c == .turn ? p.turnButton : c == .film ? p.filmButton : nil
            let row = NSStackView(views: [r, NSView()] + (edit.map { [$0] } ?? []))
            row.spacing = 6; row.distribution = .fill
            addArrangedSubview(row); row.widthAnchor.constraint(equalTo: widthAnchor).isActive = true
            if c == .shot {
                shotPop.controlSize = .small; shotPop.font = .systemFont(ofSize: 11)
                shotPop.target = self; shotPop.action = #selector(shotPicked(_:))
                tip(shotPop, "The move the camera follows")
                shotRow = shotPop
                addArrangedSubview(shotPop); shotPop.widthAnchor.constraint(equalTo: widthAnchor).isActive = true
            }
        }
        keyButton.bezelStyle = .push; keyButton.controlSize = .small; keyButton.font = .systemFont(ofSize: 11)
        keyButton.target = self; keyButton.action = #selector(keyPressed(_:))
        tip(keyButton, "Add a Film key of the stage as it is now")
        keyButton.setAccessibilityLabel("Add a Film key")
        keyCount.font = .systemFont(ofSize: 10); keyCount.textColor = .secondaryLabelColor
        let keyRow = NSStackView(views: [keyButton, keyCount]); keyRow.spacing = 8
        addArrangedSubview(keyRow)
        addArrangedSubview(Self.head("MOVING"))
        for (b, t, a, edit, note) in [(exBox, "The parts come apart and back with the animation", #selector(exPressed(_:)), p.explodreButton, exNote),
                                      (motionBox, "Rigged clips play with the animation", #selector(motionPressed(_:)), p.motionButton, motionNote),
                                      (lookBox, "The Film keys’ lights, studio and materials play", #selector(lookPressed(_:)), p.lightingButton, lookNote)] {
            b.font = .systemFont(ofSize: 12); b.target = self; b.action = a; tip(b, t)
            let row = NSStackView(views: [b, NSView(), edit]); row.spacing = 6
            addArrangedSubview(row); row.widthAnchor.constraint(equalTo: widthAnchor).isActive = true
            let indented = NSStackView(views: [note]); indented.edgeInsets = NSEdgeInsets(top: 0, left: 18, bottom: 0, right: 0)
            addArrangedSubview(indented); indented.widthAnchor.constraint(equalTo: widthAnchor).isActive = true
            setCustomSpacing(2, after: row)
            if b === exBox { addArrangedSubview(p.explodre); p.explodre.widthAnchor.constraint(equalTo: widthAnchor).isActive = true; setCustomSpacing(10, after: indented) }
        }
        addArrangedSubview(Self.head("TRACKS"))
        for (b, t, a) in [(trackCamera, "Key the camera, roll included, at the clock", #selector(trackCameraPressed(_:))),
                          (trackDome, "Key the studio turn at the clock", #selector(trackDomePressed(_:))),
                          (trackPart, "Key the picked part’s turn and move at the clock", #selector(trackPartPressed(_:))),
                          (trackColour, "Key a picked light or glowing part’s colour", #selector(trackColourPressed(_:))),
                          (trackColours, "Load a file of per-frame light colours", #selector(trackColoursPressed(_:))),
                          (trackClear, "Delete every track key", #selector(trackClearPressed(_:)))] {
            b.bezelStyle = .push; b.controlSize = .small; b.font = .systemFont(ofSize: 11); b.target = self; b.action = a; tip(b, t)
            b.setAccessibilityLabel(b.title)
        }
        trackCount.font = .systemFont(ofSize: 10); trackCount.textColor = .secondaryLabelColor
        roll.onChange = { [weak self] v, final in self?.panel?.onTrack?("roll", ["deg": v, "final": final ? 1 : 0]) }
        let r1 = NSStackView(views: [trackCamera, trackDome]); r1.spacing = 6
        let r2 = NSStackView(views: [trackPart, trackColour]); r2.spacing = 6
        let r3 = NSStackView(views: [trackColours, trackClear, trackCount]); r3.spacing = 6
        for v in [r1, roll, r2, partTurn, partX, partY, partZ, r3] as [NSView] { addArrangedSubview(v) }
        for v in [roll, partTurn, partX, partY, partZ] as [NSView] { v.widthAnchor.constraint(equalTo: widthAnchor).isActive = true }
        for b in [p.shotsButton, p.turnButton, p.filmButton, p.explodreButton, p.motionButton, p.lightingButton] {
            b.title = "Edit…"; b.image = nil; b.bezelStyle = .push; b.controlSize = .small; b.font = .systemFont(ofSize: 11)
            b.setContentHuggingPriority(.required, for: .horizontal)
        }
        for v in [scrub, length, fpsSeg] as [NSView] { v.widthAnchor.constraint(equalTo: widthAnchor).isActive = true }
    }
    required init?(coder: NSCoder) { fatalError() }

    @objc private func play(_ s: Any?) { panel?.onAnimPlay?() }
    @objc private func stop(_ s: Any?) { panel?.onAnimStop?() }
    @objc private func scrubbed(_ s: Any?) { panel?.onAnimScrub?(scrub.doubleValue / 1000) }
    @objc private func fpsPicked(_ s: NSSegmentedControl) { if s.selectedSegment >= 0 { panel?.onAnimFps?(FilmSettings.rates[s.selectedSegment].fps) } }
    @objc private func loopPressed(_ s: NSButton) { panel?.onAnimSwitch?("loop", s.state == .on) }
    @objc private func camPicked(_ s: NSButton) { panel?.onAnimCam?(AnimSettings.Cam.allCases[s.tag]) }
    @objc private func shotPicked(_ s: NSPopUpButton) { if let id = s.selectedItem?.representedObject as? String { panel?.onAnimShot?(id) } }
    @objc private func keyPressed(_ s: Any?) { panel?.onAnimKey?() }
    @objc private func trackCameraPressed(_ s: Any?) { panel?.onTrack?("camera", [:]) }
    @objc private func trackDomePressed(_ s: Any?) { panel?.onTrack?("dome", [:]) }
    @objc private func trackPartPressed(_ s: Any?) {
        panel?.onTrack?("part", ["turn": partTurn.value, "x": partX.value, "y": partY.value, "z": partZ.value])
    }
    @objc private func trackColourPressed(_ s: Any?) { panel?.onTrack?("colour", [:]) }
    @objc private func trackColoursPressed(_ s: Any?) { panel?.onTrack?("colours", [:]) }
    @objc private func trackClearPressed(_ s: Any?) { panel?.onTrack?("clear", [:]) }
    @objc private func exPressed(_ s: NSButton) { panel?.onAnimSwitch?("explodre", s.state == .on) }
    @objc private func motionPressed(_ s: NSButton) { panel?.onAnimSwitch?("motion", s.state == .on) }
    @objc private func lookPressed(_ s: NSButton) { panel?.onAnimSwitch?("look", s.state == .on) }

    /// The drawer as the document has it.
    func sync(_ d: Document) {
        let A = d.anim, nk = d.filmKeys.count, nc = d.animClipParts, exOk = d.animExplodePossible
        keyCount.stringValue = nk == 0 ? "no keys" : nk == 1 ? "1 key" : "\(nk) keys"
        for (c, r) in camRadios { r.state = c == A.cam ? .on : .off }
        camRadios[.film]?.isEnabled = nk >= 2 || A.cam == .film
        let moves = d.animMoves
        let sig = moves.map { $0.id + ":" + $0.name }.joined(separator: "|")
        if shotPop.identifier?.rawValue != "sig:" + sig {
            shotPop.removeAllItems()
            for m in moves { shotPop.addItem(withTitle: m.name); shotPop.lastItem?.representedObject = m.id }
            shotPop.identifier = NSUserInterfaceItemIdentifier("sig:" + sig)
        }
        if let id = A.shot?.id, let i = moves.firstIndex(where: { $0.id == id }) { shotPop.selectItem(at: i) }
        shotPop.isHidden = A.cam != .shot
        length.show(d.film.duration)
        fpsSeg.selectedSegment = FilmSettings.rates.firstIndex { $0.fps == d.film.fps } ?? -1
        loopBox.state = A.loop ? .on : .off
        exBox.state = A.explodre && exOk ? .on : .off; exBox.isEnabled = exOk
        motionBox.state = A.motion ? .on : .off; motionBox.isEnabled = nc > 0
        lookBox.state = A.look ? .on : .off; lookBox.isEnabled = nk >= 2
        let spread = d.ex.motion.spread > 0 ? d.ex.motion.spread : 1
        exNote.stringValue = !exOk ? "needs two parts" : !A.explodre ? "off: holds as the stage shows it"
            : A.cam == .shot ? String(format: "apart with the move, to %.2f", spread)
            : d.animKeysHaveEx ? "follows the Film keys" : String(format: "apart and back, to %.2f", spread)
        motionNote.stringValue = nc == 0 ? "nothing to play: import a rigged GLB"
            : A.motion ? (nc == 1 ? "1 part moves" : "\(nc) parts move") : "off: " + (nc == 1 ? "1 part holds its pose" : "\(nc) parts hold their pose")
        let tk = d.trackKeyCount
        trackCount.stringValue = tk == 0 ? "no tracks" : tk == 1 ? "1 track key" : "\(tk) track keys"
        trackClear.isEnabled = tk > 0
        roll.show(d.viewport?.camera?.roll ?? 0)
        lookNote.stringValue = nk < 2 ? "no Film keys yet" : A.look ? "\(nk) keys: lights, studio, materials" : "off: the look holds"
    }

    func syncClock(playing: Bool, p: Double, duration: Double, session: Bool) {
        playButton.title = playing ? "❚❚ Pause" : "▶ Play"
        stopButton.isEnabled = session || playing
        if !scrub.isHeld { scrub.doubleValue = (p * 1000).rounded() }
        timeLabel.stringValue = String(format: "%.1f / ", p * duration) + Document.animFormatSeconds(duration)
    }
}
