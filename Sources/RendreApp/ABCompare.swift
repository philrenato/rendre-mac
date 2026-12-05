import AppKit

/// Compare A / B (the web's rtABBtn): an offline still of the look now (A), the camera held while one thing changes,
/// a second still (B), then the two over the stage with a seam dragged across them. Each capture is a still of the
/// stage's own shape, up to 1440 px wide, at 256 samples, denoised.
enum ABPhase { case idle, capturingA, waitingB, capturingB, showing }

extension Document {
    /// A script run's sample count for the captures.
    nonisolated(unsafe) static var scriptABSamples: Int?

    @objc func compareAB(_ sender: Any?) {
        guard let vp = viewport, vp.renderer != nil, !stageBusy else { return }
        switch abPhase {
        case .idle:
            guard !movieRecording, !batchRunning else { vp.flash("A render is running — let it finish, then compare.", seconds: 4); return }
            closeStageCards()
            abCapture(.capturingA)
        case .waitingB: abCapture(.capturingB)
        default: return
        }
    }

    private func abCapture(_ phase: ABPhase) {
        guard let vp = viewport else { return }
        // the frame's picture (ViewFrame): what a still of this look renders
        let cw = Double(max(vp.bounds.width, 2)), ch = Double(max(vp.bounds.height, 2)), fr = vp.viewFrame.rect
        let fa = fr.height > 0 ? Double(fr.width / fr.height) : cw / ch
        let W = min(1440, Int(cw)), H = max(2, Int((Double(W) / fa).rounded()))
        var st = stillSettings
        st.width = W; st.height = H; st.aspect = fa
        st.samples = Self.scriptABSamples ?? 256; st.denoise = true; st.format = .png8
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("rendre-ab-\(getpid())", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("\(phase == .capturingA ? "A" : "B")-\(UUID().uuidString.prefix(8)).png")
        abPhase = phase
        vp.controls.abButton.title = phase == .capturingA ? "capturing A…" : "capturing B…"
        showABHud(phase == .capturingA ? "Capturing A…" : "Capturing B…", canCapture: false)
        startStill(st, to: url, viewAspect: cw / ch, announce: false, remember: false) { [weak self] res in
            guard let self, let vp = self.viewport else { return }
            let ok = (try? res.get())?.saved == true
            guard ok else {
                vp.flash("A/B compare stopped.", seconds: 3)
                self.abReset(); return
            }
            if phase == .capturingA {
                self.abA = url
                self.abPhase = .waitingB
                vp.cameraLocked = true
                vp.controls.abButton.title = "now capture B"
                self.showABHud("A captured — change a material or the studio (camera is locked). Then capture B.", canCapture: true)
            } else {
                let a = self.abA ?? url
                let b = Self.mutated("abSameCapture") ? a : url
                vp.cameraLocked = false
                vp.controls.abButton.title = "Compare A/B"
                vp.showCard(nil)
                self.abPhase = .showing
                self.abA = nil
                vp.showCompare(a: a, b: b) { [weak self] in self?.abClosed(files: [a, b]) }
            }
        }
    }

    private func showABHud(_ caption: String, canCapture: Bool) {
        guard let vp = viewport else { return }
        let hud = (vp.card as? ABHud) ?? ABHud()
        hud.onCapture = { [weak self] in self?.compareAB(nil) }
        hud.onCancel = { [weak self] in self?.abCancel() }
        hud.set(caption, canCapture: canCapture)
        if vp.card !== hud { vp.showCard(hud) }
    }

    /// ✕ while waiting on B: no comparison, the camera unlocks.
    func abCancel() {
        guard abPhase == .waitingB else { return }
        if let a = abA { try? FileManager.default.removeItem(at: a) }
        abReset()
    }

    private func abReset() {
        abPhase = .idle; abA = nil
        viewport?.cameraLocked = false
        viewport?.controls.abButton.title = "Compare A/B"
        if viewport?.card is ABHud { viewport?.showCard(nil) }
    }

    private func abClosed(files: [URL]) {
        for f in Set(files) { try? FileManager.default.removeItem(at: f) }
        abPhase = .idle
    }
}

/// The A / B HUD (#abHud): what to do next, ⇆ Capture B and ✕.
@MainActor
final class ABHud: StagePanel {
    let caption = NSTextField(wrappingLabelWithString: "")
    let captureButton = NSButton(title: "Capture B", target: nil, action: nil)
    let cancelButton = NSButton(title: "", target: nil, action: nil)
    var onCapture: (() -> Void)?, onCancel: (() -> Void)?

    init() {
        super.init(frame: .zero)
        let title = NSTextField(labelWithString: "A / B compare")
        title.font = .systemFont(ofSize: 13, weight: .bold)
        caption.font = .systemFont(ofSize: 12); caption.textColor = .secondaryLabelColor
        caption.preferredMaxLayoutWidth = 300
        captureButton.image = NSImage(systemSymbolName: "arrow.left.arrow.right", accessibilityDescription: nil)
        captureButton.imagePosition = .imageLeading; captureButton.bezelStyle = .push; captureButton.bezelColor = .controlAccentColor
        captureButton.target = self; captureButton.action = #selector(capturePressed(_:))
        tip(captureButton, "Capture the look now as B")
        cancelButton.image = NSImage(systemSymbolName: "xmark", accessibilityDescription: "Cancel")
        cancelButton.isBordered = false; cancelButton.bezelStyle = .regularSquare
        cancelButton.target = self; cancelButton.action = #selector(cancelPressed(_:))
        tip(cancelButton, "Cancel — the camera unlocks")
        let head = NSStackView(views: [title, NSView(), cancelButton]); head.orientation = .horizontal
        let col = NSStackView(views: [head, caption, captureButton])
        col.orientation = .vertical; col.alignment = .leading; col.spacing = 8
        col.translatesAutoresizingMaskIntoConstraints = false
        addSubview(col)
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: 330),
            col.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 14), col.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
            col.topAnchor.constraint(equalTo: topAnchor, constant: 10), col.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -12),
            head.widthAnchor.constraint(equalTo: col.widthAnchor), caption.widthAnchor.constraint(equalTo: col.widthAnchor),
        ])
    }
    required init?(coder: NSCoder) { fatalError() }

    func set(_ text: String, canCapture: Bool) {
        caption.stringValue = text
        captureButton.isHidden = !canCapture
        cancelButton.isHidden = !canCapture
    }

    @objc private func capturePressed(_ s: Any?) { onCapture?() }
    @objc private func cancelPressed(_ s: Any?) { onCancel?() }
}

/// The two captures over the stage (#rtAB): A on the left of the seam, B on its right, both fit to the stage; a press
/// or drag anywhere puts the seam under the pointer; ✕ or Esc closes.
@MainActor
final class ABCompareView: NSView {
    let a: NSImage, b: NSImage
    private(set) var seam: Double = 0.5 { didSet { needsDisplay = true } }
    let closeButton = NSButton(title: "", target: nil, action: nil)
    var onClose: (() -> Void)?

    init(a: NSImage, b: NSImage) {
        self.a = a; self.b = b
        super.init(frame: .zero)
        closeButton.image = NSImage(systemSymbolName: "xmark", accessibilityDescription: "Close")
        closeButton.bezelStyle = .regularSquare; closeButton.isBordered = false
        closeButton.contentTintColor = .white
        closeButton.wantsLayer = true; closeButton.layer?.cornerRadius = 8
        closeButton.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.5).cgColor
        closeButton.target = self; closeButton.action = #selector(closePressed(_:))
        closeButton.translatesAutoresizingMaskIntoConstraints = false
        tip(closeButton, "Close A/B compare")
        addSubview(closeButton)
        NSLayoutConstraint.activate([
            closeButton.topAnchor.constraint(equalTo: topAnchor, constant: 14), closeButton.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -16),
            closeButton.widthAnchor.constraint(equalToConstant: 32), closeButton.heightAnchor.constraint(equalToConstant: 28),
        ])
    }
    required init?(coder: NSCoder) { fatalError() }

    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func cancelOperation(_ sender: Any?) { onClose?() }
    override func keyDown(with e: NSEvent) { if e.keyCode == 53 { onClose?() } else { super.keyDown(with: e) } }
    override func resetCursorRects() { addCursorRect(bounds, cursor: .resizeLeftRight) }

    func setSeam(_ f: Double) { seam = min(1, max(0, f)) }
    override func mouseDown(with e: NSEvent) { setSeam(Double(convert(e.locationInWindow, from: nil).x / max(bounds.width, 1))) }
    override func mouseDragged(with e: NSEvent) { mouseDown(with: e) }
    override func mouseUp(with e: NSEvent) {}

    /// Where an image of `size` sits fit inside the view.
    func fitRect(_ size: NSSize) -> NSRect {
        let s = min(bounds.width / max(size.width, 1), bounds.height / max(size.height, 1))
        let w = size.width * s, h = size.height * s
        return NSRect(x: (bounds.width - w) / 2, y: (bounds.height - h) / 2, width: w, height: h)
    }

    override func draw(_ dirty: NSRect) {
        NSColor(srgbRed: 10 / 255, green: 10 / 255, blue: 12 / 255, alpha: 1).setFill()
        bounds.fill()
        a.draw(in: fitRect(a.size))
        let x = bounds.width * seam
        NSGraphicsContext.saveGraphicsState()
        NSRect(x: x, y: 0, width: bounds.width - x, height: bounds.height).clip()
        b.draw(in: fitRect(b.size))
        NSGraphicsContext.restoreGraphicsState()
        NSColor.controlAccentColor.setFill()
        NSRect(x: x - 1, y: 0, width: 2, height: bounds.height).fill()
        let grip = NSRect(x: x - 22, y: bounds.midY - 22, width: 44, height: 44)
        NSBezierPath(ovalIn: grip).fill()
        let sym = NSImage(systemSymbolName: "arrow.left.and.right", accessibilityDescription: nil)?.withSymbolConfiguration(.init(pointSize: 15, weight: .bold))
        sym?.isTemplate = true
        if let sym {
            let r = NSRect(x: grip.midX - sym.size.width / 2, y: grip.midY - sym.size.height / 2, width: sym.size.width, height: sym.size.height)
            let tinted = NSImage(size: sym.size, flipped: false) { rr in sym.draw(in: rr); NSColor(white: 0.04, alpha: 1).set(); rr.fill(using: .sourceAtop); return true }
            tinted.draw(in: r)
        }
        func pill(_ s: String, at p: NSPoint) {
            let attrs: [NSAttributedString.Key: Any] = [.font: NSFont.monospacedSystemFont(ofSize: 12, weight: .semibold), .foregroundColor: NSColor.white]
            let t = NSAttributedString(string: s, attributes: attrs), sz = t.size()
            let r = NSRect(x: p.x, y: p.y, width: sz.width + 16, height: sz.height + 4)
            NSColor.black.withAlphaComponent(0.55).setFill()
            NSBezierPath(roundedRect: r, xRadius: 7, yRadius: 7).fill()
            t.draw(at: NSPoint(x: r.minX + 8, y: r.minY + 2))
        }
        pill("A", at: NSPoint(x: x - 34, y: bounds.height - 36))
        pill("B", at: NSPoint(x: x + 10, y: bounds.height - 36))
        let hint = NSAttributedString(string: "drag to wipe", attributes: [.font: NSFont.systemFont(ofSize: 12), .foregroundColor: NSColor(white: 0.8, alpha: 1)])
        let hs = hint.size()
        let hr = NSRect(x: bounds.midX - hs.width / 2 - 12, y: 18, width: hs.width + 24, height: hs.height + 10)
        NSColor.black.withAlphaComponent(0.5).setFill()
        NSBezierPath(roundedRect: hr, xRadius: 8, yRadius: 8).fill()
        hint.draw(at: NSPoint(x: hr.minX + 12, y: hr.minY + 5))
    }

    @objc private func closePressed(_ s: Any?) { onClose?() }
}

extension Viewport {
    /// Shows the A / B pair over the stage until ✕ or Esc.
    func showCompare(a: URL, b: URL, onClose: @escaping () -> Void) {
        guard let ia = NSImage(contentsOf: a), let ib = NSImage(contentsOf: b) else { onClose(); return }
        compareView?.removeFromSuperview()
        let v = ABCompareView(a: ia, b: ib)
        v.translatesAutoresizingMaskIntoConstraints = false
        addSubview(v)
        NSLayoutConstraint.activate([
            v.leadingAnchor.constraint(equalTo: leadingAnchor), v.trailingAnchor.constraint(equalTo: trailingAnchor),
            v.topAnchor.constraint(equalTo: topAnchor), v.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
        v.onClose = { [weak self, weak v] in v?.removeFromSuperview(); self?.compareView = nil; onClose() }
        compareView = v
        // laid out now, so a press that arrives before the next display pass lands on the pair, not the stage under it
        layoutSubtreeIfNeeded()
        window?.makeFirstResponder(v)
    }
}
