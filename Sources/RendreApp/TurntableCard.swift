import AppKit

/// Turntable: the spin's own picks. Length (the animation clock's), Cam Pan and Ease; ▶ Preview plays the turn live with
/// every other type that is on, Render animation… opens the one card that renders.
@MainActor
final class TurntableCard: StageCard {
    private weak var document: Document?
    let duration = SliderRow(title: "Length", unit: "s", lo: 2, hi: 240, k: 1, digits: 0, tip: "Seconds for one full turn: the animation’s length")
    private(set) var panButton: NSButton!
    private(set) var easeButton: NSButton!
    let start = SliderRow(title: "Start °", unit: "", lo: -360, hi: 360, k: 1, digits: 0, tip: "Where the turn begins; the view’s own angle until set")
    let end = SliderRow(title: "End °", unit: "", lo: -1080, hi: 1080, k: 1, digits: 0, tip: "Where it stops; Start + 360 until set. Past 360 or below Start turns further or the other way")
    let zoom = SliderRow(title: "Zoom %", unit: "", lo: 25, hi: 400, k: 1, digits: 0, tip: "100 fits the whole model; more is closer")
    private(set) var aimWhole: NSButton!
    private(set) var aimView: NSButton!
    private(set) var pingButton: NSButton!
    private(set) var fromViewButton: NSButton!
    private(set) var resetButton: NSButton!
    let note = StageCard.label("")
    private(set) var previewButton: NSButton!
    private(set) var renderButton: NSButton!

    init(document d: Document) {
        document = d
        super.init(title: "Turntable")
        onClose = { [weak d] in d?.closeTurntable() }
        duration.onChange = { [weak d] v, _ in guard let d else { return }; var f = d.film; f.duration = min(240, max(2, v.rounded())); d.setFilm(f) }
        add(duration)
        start.onChange = { [weak d] v, _ in d?.setTurnSpan("Turntable Start") { $0.turnStart = v } }
        end.onChange = { [weak d] v, _ in d?.setTurnSpan("Turntable End") { $0.turnEnd = v } }
        zoom.onChange = { [weak d] v, _ in d?.setTurnSpan("Turntable Zoom") { $0.turnZoom = min(4, max(0.25, v / 100)) } }
        add(start); add(end); add(zoom)
        aimWhole = StageCard.toggle("Whole", tip: "Turn around the whole model", target: self, action: #selector(aim(_:)))
        aimView = StageCard.toggle("View", tip: "Turn around the point and distance the view has now", target: self, action: #selector(aim(_:)))
        let aims = NSStackView(views: [aimWhole, aimView]); aims.spacing = 8
        add(StageCard.row("Aim", aims))
        panButton = StageCard.toggle("Cam Pan", tip: "Gently pan the camera up and down through the spin", target: self, action: #selector(changed(_:)))
        easeButton = StageCard.toggle("Ease", tip: "Ease the spin: slow → fast → slow", target: self, action: #selector(changed(_:)))
        pingButton = StageCard.toggle("Back & forth", tip: "Turn there and back, so a part turn loops", target: self, action: #selector(changed(_:)))
        let cam = NSStackView(views: [panButton, easeButton, pingButton]); cam.spacing = 8
        add(StageCard.row("Camera", cam))
        fromViewButton = StageCard.button("Set from view", tip: "Start at the view as it is now", target: self, action: #selector(fromView(_:)))
        resetButton = StageCard.button("Reset", tip: "Start from the view, +360°, 100%", target: self, action: #selector(reset(_:)))
        let vr = NSStackView(views: [fromViewButton, resetButton]); vr.distribution = .fillEqually; vr.spacing = 8
        add(vr)
        note.maximumNumberOfLines = 3; note.lineBreakMode = .byWordWrapping
        note.preferredMaxLayoutWidth = StageCard.inner
        add(note)
        previewButton = StageCard.button("▶ Preview", tip: "Play the turn live in the viewport; nothing is saved", target: self, action: #selector(preview(_:)))
        renderButton = StageCard.button("Render animation…", tip: "Open the card that renders every animation type that is on", target: self, action: #selector(render(_:)))
        let go = NSStackView(views: [previewButton, renderButton]); go.distribution = .fillEqually; go.spacing = 8
        add(go)
    }
    required init?(coder: NSCoder) { fatalError() }

    func sync() {
        guard let d = document else { return }
        duration.show(d.film.duration)
        panButton.state = d.anim.turnCamPan ? .on : .off
        easeButton.state = d.anim.turnEase ? .on : .off
        let a = d.anim, spin = d.turntableSpin()
        let viewAz = spin.map { Self.degrees($0.az0) } ?? 0
        let st = a.turnStart ?? viewAz
        start.show(st)
        end.show(a.turnEnd ?? st + 360)
        zoom.show(a.turnZoom * 100)
        aimWhole.state = a.turnAim == nil ? .on : .off
        aimView.state = a.turnAim == nil ? .off : .on
        pingButton.state = a.turnPingPong ? .on : .off
        let floor = d.turntableSpin()?.floorClip == true ? "Cam Pan held at the floor." : ""
        note.stringValue = [d.anim.cam == .turn ? "" : "Not the camera yet.", floor].filter { !$0.isEmpty }.joined(separator: " ")
        note.isHidden = note.stringValue.isEmpty
        let busy = d.movieRecording
        previewButton.title = d.turntablePreviewing ? "■ Stop" : "▶ Preview"
        for b in [panButton, easeButton, pingButton, aimWhole, aimView, fromViewButton, resetButton, previewButton, renderButton] as [NSButton] { b.isEnabled = !busy }
        duration.slider.isEnabled = !busy
        for r in [start, end, zoom] { r.slider.isEnabled = !busy; r.textField.isEnabled = !busy }
    }

    /// The view's own angle shown as 0 ..< 360.
    private static func degrees(_ rad: Double) -> Double { let d = (rad * 180 / .pi).truncatingRemainder(dividingBy: 360); return (d + 360).truncatingRemainder(dividingBy: 360).rounded() }
    @objc private func changed(_ sender: Any?) {
        guard let d = document else { return }
        if (pingButton.state == .on) != d.anim.turnPingPong { d.setTurnSpan("Back and Forth") { $0.turnPingPong = self.pingButton.state == .on } }
        else { d.setTurnOptions(ease: easeButton.state == .on, camPan: panButton.state == .on) }
    }
    @objc private func aim(_ sender: Any?) { document?.turnAimView(sender as? NSButton === aimView) }
    @objc private func fromView(_ sender: Any?) { document?.turnFromView() }
    @objc private func reset(_ sender: Any?) { document?.turnResetSpan() }
    @objc private func preview(_ sender: Any?) { document?.toggleTurntablePreview() }
    @objc private func render(_ sender: Any?) {
        guard let d = document, d.animSetCamera(.turn) else { return }
        d.openAnimRender()
    }
}
