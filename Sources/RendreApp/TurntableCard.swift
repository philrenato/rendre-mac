import AppKit

/// Turntable: the spin's own picks. Length (the animation clock's), Cam Pan and Ease; ▶ Preview plays the turn live with
/// every other type that is on, Render animation… opens the one card that renders.
@MainActor
final class TurntableCard: StageCard {
    private weak var document: Document?
    let duration = SliderRow(title: "Length — one full turn", unit: "s", lo: 2, hi: 240, k: 1, digits: 0, tip: "Seconds for one full turn: the animation’s length")
    private(set) var panButton: NSButton!
    private(set) var easeButton: NSButton!
    let note = StageCard.label("")
    private(set) var previewButton: NSButton!
    private(set) var renderButton: NSButton!

    init(document d: Document) {
        document = d
        super.init(title: "Turntable")
        onClose = { [weak d] in d?.closeTurntable() }
        duration.onChange = { [weak d] v, _ in guard let d else { return }; var f = d.film; f.duration = min(240, max(2, v.rounded())); d.setFilm(f) }
        add(duration)
        panButton = StageCard.toggle("Cam Pan", tip: "Gently pan the camera up and down through the spin", target: self, action: #selector(changed(_:)))
        easeButton = StageCard.toggle("Ease", tip: "Ease the spin: slow → fast → slow", target: self, action: #selector(changed(_:)))
        let cam = NSStackView(views: [panButton, easeButton]); cam.spacing = 8
        add(StageCard.row("Camera", cam))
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
        let floor = d.turntableSpin()?.floorClip == true ? " Cam Pan is held at the floor." : ""
        note.stringValue = (d.anim.cam == .turn ? "The Turntable is the animation’s camera." : "Preview or Render animation makes the Turntable the camera.") + floor
        let busy = d.movieRecording
        previewButton.title = d.turntablePreviewing ? "■ Stop" : "▶ Preview"
        for b in [panButton, easeButton, previewButton, renderButton] as [NSButton] { b.isEnabled = !busy }
        duration.slider.isEnabled = !busy
    }

    @objc private func changed(_ sender: Any?) { document?.setTurnOptions(ease: easeButton.state == .on, camPan: panButton.state == .on) }
    @objc private func preview(_ sender: Any?) { document?.toggleTurntablePreview() }
    @objc private func render(_ sender: Any?) {
        guard let d = document, d.animSetCamera(.turn) else { return }
        d.openAnimRender()
    }
}
