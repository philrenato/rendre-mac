import AppKit
import UniformTypeIdentifiers

/// ✎ Markup (rtMarkup): arrows, freehand marks and text labels drawn over the stage while it is on, in one of four
/// colors, with Undo and Clear; Save PNG puts them over the stage's picture. A session's sketch: never in the scene.
@MainActor
final class MarkupView: NSView {
    enum Tool: Int { case pen, arrow, text }
    struct Mark { var tool: Tool; var color: NSColor; var pts: [NSPoint]; var text = "" }

    static let colors: [NSColor] = [NSColor(srgbRed: 1, green: 0.239, blue: 0.431, alpha: 1), NSColor(srgbRed: 1, green: 0.824, blue: 0.247, alpha: 1),
                                    NSColor(srgbRed: 0.247, green: 0.839, blue: 1, alpha: 1), .white]
    var tool = Tool.pen
    var color = MarkupView.colors[0]
    private(set) var marks: [Mark] = []
    private var drawing: Mark?
    /// Text placed at a point: asks for the words (a script answers through `scriptText`).
    var askText: ((NSPoint, @escaping (String) -> Void) -> Void)?
    var onChange: (() -> Void)?

    override var isFlipped: Bool { false }
    override var isOpaque: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    func add(_ m: Mark) { marks.append(m); needsDisplay = true; onChange?() }
    func undo() { if !marks.isEmpty { marks.removeLast(); needsDisplay = true; onChange?() } }
    func clear() { marks = []; drawing = nil; needsDisplay = true; onChange?() }

    override func mouseDown(with e: NSEvent) {
        let p = convert(e.locationInWindow, from: nil)
        switch tool {
        case .text:
            let c = color
            askText?(p) { [weak self] s in
                let t = s.trimmingCharacters(in: .whitespaces)
                if !t.isEmpty { self?.add(Mark(tool: .text, color: c, pts: [p], text: t)) }
            }
        case .pen: drawing = Mark(tool: .pen, color: color, pts: [p])
        case .arrow: drawing = Mark(tool: .arrow, color: color, pts: [p, p])
        }
    }
    override func mouseDragged(with e: NSEvent) {
        guard var m = drawing else { return }
        let p = convert(e.locationInWindow, from: nil)
        if m.tool == .pen { m.pts.append(p) } else { m.pts[1] = p }
        drawing = m
        needsDisplay = true
    }
    override func mouseUp(with e: NSEvent) {
        guard let m = drawing else { return }
        drawing = nil
        let long = m.tool == .pen ? m.pts.count > 1 : hypot(m.pts[1].x - m.pts[0].x, m.pts[1].y - m.pts[0].y) > 3
        if long { add(m) } else { needsDisplay = true }
    }

    override func draw(_ dirty: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        for m in marks + (drawing.map { [$0] } ?? []) { Self.draw(m, in: ctx, scale: 1) }
    }

    /// _rtMarkupDrawAction, in a context whose units are the view's points times `scale`.
    static func draw(_ m: Mark, in ctx: CGContext, scale k: CGFloat) {
        ctx.saveGState()
        ctx.setStrokeColor(m.color.cgColor); ctx.setFillColor(m.color.cgColor)
        ctx.setLineWidth(3 * k); ctx.setLineCap(.round); ctx.setLineJoin(.round)
        let pts = m.pts.map { CGPoint(x: $0.x * k, y: $0.y * k) }
        switch m.tool {
        case .pen:
            guard pts.count > 1 else { break }
            ctx.addLines(between: pts); ctx.strokePath()
        case .arrow:
            let a = pts[0], b = pts[1], ang = atan2(b.y - a.y, b.x - a.x), len = 14 * k
            ctx.move(to: a); ctx.addLine(to: b); ctx.strokePath()
            ctx.move(to: b)
            ctx.addLine(to: CGPoint(x: b.x - len * cos(ang - 0.5), y: b.y - len * sin(ang - 0.5)))
            ctx.addLine(to: CGPoint(x: b.x - len * cos(ang + 0.5), y: b.y - len * sin(ang + 0.5)))
            ctx.closePath(); ctx.fillPath()
        case .text:
            let s = NSAttributedString(string: m.text, attributes: [.font: NSFont.systemFont(ofSize: 20 * k, weight: .semibold), .foregroundColor: m.color])
            ctx.setShadow(offset: .zero, blur: 4 * k, color: NSColor.black.withAlphaComponent(0.65).cgColor)
            let line = CTLineCreateWithAttributedString(s)
            ctx.textPosition = CGPoint(x: pts[0].x, y: pts[0].y - 20 * k)
            CTLineDraw(line, ctx)
        }
        ctx.restoreGState()
    }
}

/// The markup toolbar at the stage's foot: Pen · Arrow · Text, four colors, Undo, Clear marks, Save PNG, close.
@MainActor
final class MarkupBar: NSView {
    let tools = NSSegmentedControl(labels: ["Pen", "Arrow", "Text"], trackingMode: .selectOne, target: nil, action: nil)
    private(set) var swatches: [NSButton] = []
    let undoButton = NSButton(title: "Undo", target: nil, action: nil)
    let clearButton = NSButton(title: "Clear Marks", target: nil, action: nil)
    let saveButton = NSButton(title: "Save PNG…", target: nil, action: nil)
    let closeButton = NSButton(title: "", target: nil, action: nil)
    var onTool: ((Int) -> Void)?, onColor: ((Int) -> Void)?, onUndo: (() -> Void)?, onClear: (() -> Void)?, onSave: (() -> Void)?, onClose: (() -> Void)?

    init() {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        tools.selectedSegment = 0; tools.target = self; tools.action = #selector(toolPicked(_:))
        tip(tools, "Draw freehand, an arrow, or place a text label")
        for (i, c) in MarkupView.colors.enumerated() {
            let b = NSButton(title: "", target: self, action: #selector(colorPicked(_:)))
            b.tag = i; b.isBordered = false; b.wantsLayer = true
            b.layer?.backgroundColor = c.cgColor; b.layer?.cornerRadius = 9; b.layer?.borderColor = NSColor.white.cgColor
            b.layer?.borderWidth = i == 0 ? 2 : 0.5
            b.widthAnchor.constraint(equalToConstant: 18).isActive = true; b.heightAnchor.constraint(equalToConstant: 18).isActive = true
            b.setAccessibilityLabel(["Pink", "Yellow", "Cyan", "White"][i])
            swatches.append(b)
        }
        for (b, t, a) in [(undoButton, "Undo the last mark", #selector(undoPressed(_:))), (clearButton, "Clear all marks", #selector(clearPressed(_:))),
                          (saveButton, "Save the stage’s picture with your marks on top", #selector(savePressed(_:))), (closeButton, "Close markup", #selector(closePressed(_:)))] {
            b.bezelStyle = .push; b.controlSize = .regular; b.target = self; b.action = a; tip(b, t)
        }
        saveButton.bezelColor = .controlAccentColor
        closeButton.image = NSImage(systemSymbolName: "xmark", accessibilityDescription: "Close markup")
        let row = NSStackView(views: [tools] + swatches + [undoButton, clearButton, saveButton, closeButton])
        row.spacing = 8; row.edgeInsets = NSEdgeInsets(top: 8, left: 10, bottom: 8, right: 10)
        row.translatesAutoresizingMaskIntoConstraints = false
        let glass = GlassBackground.make(.hud, cornerRadius: 12)
        GlassBackground.install(glass, in: self)
        addSubview(row)
        NSLayoutConstraint.activate([row.leadingAnchor.constraint(equalTo: leadingAnchor), row.trailingAnchor.constraint(equalTo: trailingAnchor),
                                     row.topAnchor.constraint(equalTo: topAnchor), row.bottomAnchor.constraint(equalTo: bottomAnchor)])
    }
    required init?(coder: NSCoder) { fatalError() }

    @objc private func toolPicked(_ s: NSSegmentedControl) { onTool?(s.selectedSegment) }
    @objc private func colorPicked(_ b: NSButton) {
        for s in swatches { s.layer?.borderWidth = s === b ? 2 : 0.5 }
        onColor?(b.tag)
    }
    @objc private func undoPressed(_ s: Any?) { onUndo?() }
    @objc private func clearPressed(_ s: Any?) { onClear?() }
    @objc private func savePressed(_ s: Any?) { onSave?() }
    @objc private func closePressed(_ s: Any?) { onClose?() }
}

extension Document {
    /// The ✎ Markup button and View › Markup: the overlay and its toolbar on the stage, or both put away (the marks
    /// stay for the session).
    @objc func toggleMarkup(_ sender: Any?) {
        guard let vp = viewport, vp.renderer != nil else { return }
        if markupView == nil {
            let v = MarkupView(frame: vp.bounds)
            v.autoresizingMask = [.width, .height]
            v.askText = { [weak self] p, done in self?.askMarkupText(at: p, done) }
            let bar = MarkupBar()
            bar.onTool = { [weak v] i in v?.tool = MarkupView.Tool(rawValue: i) ?? .pen }
            bar.onColor = { [weak v] i in v?.color = MarkupView.colors[i] }
            bar.onUndo = { [weak v] in v?.undo() }
            bar.onClear = { [weak v] in v?.clear() }
            bar.onSave = { [weak self] in self?.saveMarkup() }
            bar.onClose = { [weak self] in self?.toggleMarkup(nil) }
            markupView = v; markupBar = bar
        }
        guard let v = markupView, let bar = markupBar else { return }
        let on = v.superview == nil
        if on {
            if measureOn { toggleMeasure(nil) }
            if vp.selectedPart >= 0 { vp.selectedPart = -1; selectionChanged(-1) }
            v.frame = vp.bounds
            vp.addSubview(v, positioned: .below, relativeTo: vp.controls)
            vp.addSubview(bar)
            NSLayoutConstraint.activate([bar.centerXAnchor.constraint(equalTo: vp.centerXAnchor), bar.bottomAnchor.constraint(equalTo: vp.bottomAnchor, constant: -22)])
        } else { v.removeFromSuperview(); bar.removeFromSuperview() }
        vp.controls.markupButton.state = on ? .on : .off
    }

    /// The words for a text mark, in a sheet.
    func askMarkupText(at p: NSPoint, _ done: @escaping (String) -> Void) {
        if let s = Self.scriptMarkupText { done(s); return }
        guard let w = windowControllers.first?.window else { return }
        let a = NSAlert()
        a.messageText = "Label"
        let f = NSTextField(frame: NSRect(x: 0, y: 0, width: 240, height: 24))
        a.accessoryView = f
        a.addButton(withTitle: "Place"); a.addButton(withTitle: "Cancel")
        a.window.initialFirstResponder = f
        a.beginSheetModal(for: w) { r in if r == .alertFirstButtonReturn { done(f.stringValue) } }
    }
    nonisolated(unsafe) static var scriptMarkupText: String?
    nonisolated(unsafe) static var scriptMarkupURL: URL?

    /// rtExportMarkupPNG: the stage's picture with the marks drawn at its pixel scale, to a PNG the person names.
    func saveMarkup() {
        guard let vp = viewport, let v = markupView, let w = windowControllers.first?.window else { return }
        guard let img = vp.currentImage() else { NSSound.beep(); return }
        let marks = v.marks, k = CGFloat(img.width) / max(vp.bounds.width, 1)
        let write = { [weak self] (u: URL) in
            do {
                let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("rendre-markup-\(UUID().uuidString).png")
                try Document.writeImage(img, to: tmp)
                defer { try? FileManager.default.removeItem(at: tmp) }
                guard let src = CGImageSourceCreateWithURL(tmp as CFURL, nil), let base = CGImageSourceCreateImageAtIndex(src, 0, nil),
                      let ctx = CGContext(data: nil, width: base.width, height: base.height, bitsPerComponent: 8, bytesPerRow: 0,
                                          space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return }
                ctx.draw(base, in: CGRect(x: 0, y: 0, width: base.width, height: base.height))
                for m in marks { MarkupView.draw(m, in: ctx, scale: k) }
                guard let out = ctx.makeImage(), let dst = CGImageDestinationCreateWithURL(u as CFURL, UTType.png.identifier as CFString, 1, nil) else { return }
                CGImageDestinationAddImage(dst, out, nil)
                guard CGImageDestinationFinalize(dst) else { throw CocoaError(.fileWriteUnknown) }
                self?.viewport?.flash("Saved with \(marks.count) mark\(marks.count == 1 ? "" : "s") on top.", seconds: 4)
            } catch { self?.viewport?.flash("Couldn’t save the markup: \(error)", seconds: 5) }
        }
        if let u = Self.scriptMarkupURL { write(u); return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.png]
        panel.nameFieldStringValue = proposedName("png").replacingOccurrences(of: ".png", with: "-markup.png")
        panel.beginSheetModal(for: w) { r in
            guard r == .OK, let u = panel.url else { return }
            MainActor.assumeIsolated { write(u) }
        }
    }
}
