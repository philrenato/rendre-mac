import AppKit
import RendreDoc
import RendreScene
import RendreShared

/// HDRI Edit (rendre.html's #hdriEdit): the dome under edit beside the document window, the stage lit live by it. A
/// catalogued studio opens on the real lights that built it; any other dome is frozen and takes strobes on top.
/// Closing commits the strobes as env.hdriRecipe (one undo step; the save carries it); Reset returns the session to the
/// studio's own lights. Export writes the dome as an .exr with the recipe inside; Import brings a file's strobes back
/// onto this dome (the Mac keeps catalogued studios only, so a file's pixels never become the dome).
@MainActor
final class HDRIEditor: NSWindowController, NSWindowDelegate {
    private weak var doc: Document?
    let slug: String
    /// The dome's own pixels, before any recipe (EnvPack.image).
    let original: EnvImage
    /// The catalogued studio, when it has one: its ambient bed and its lights.
    private let catalog: (recipe: StudioRaster.Recipe, strobes: [RendreShared.Strobe])?
    private(set) var strobes: [HDRIStrobe] = []
    private(set) var real = false
    private var seq = 1, generation = 0
    private var expanded = Set<String>()
    private(set) var committed = false

    let preview = NSImageView()
    private let note = NSTextField(wrappingLabelWithString: "")
    private let list = NSStackView()
    let addButton = NSButton(title: "+ Strobe", target: nil, action: nil)
    let resetButton = NSButton(title: "Reset", target: nil, action: nil)
    let exportButton = NSButton(title: "Export…", target: nil, action: nil)
    let importButton = NSButton(title: "Import…", target: nil, action: nil)
    /// A script's answer for Export…/Import…'s panel.
    nonisolated(unsafe) static var scriptURL: URL?
    /// Preview recomposites finished (a script waits on it).
    private(set) var composites = 0
    private(set) var compositing = false

    init(doc: Document, slug: String, original: EnvImage, committed recipe: JSON?) {
        self.doc = doc; self.slug = slug; self.original = original
        let lib = try? SharedData.environments(in: AppPaths.shared)
        if let r = lib?.environments.first(where: { $0.slug == slug })?.recipe, let raster = EnvLibrary.shared.recipes[slug] {
            catalog = (raster, r.strobes)
        } else { catalog = nil }
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 420, height: 720), styleMask: [.titled, .closable, .resizable, .utilityWindow],
                            backing: .buffered, defer: false)
        panel.title = "HDRI Edit"
        panel.isFloatingPanel = false; panel.hidesOnDeactivate = false
        panel.minSize = NSSize(width: 300, height: 480)
        super.init(window: panel)
        panel.delegate = self
        if let (s, r) = HDRIEdit.strobes(recipe) { strobes = s; real = r && catalog != nil } else { startFresh() }
        seq = strobes.count + 1
        build()
        rebuildList()
        recomposite()
    }
    required init?(coder: NSCoder) { fatalError() }

    /// rtHdriInstantiateRecipe, else an empty list over the frozen dome.
    private func startFresh() {
        if let c = catalog { strobes = c.strobes.enumerated().map { HDRIStrobe(catalog: $1, n: $0 + 1) }; real = true }
        else { strobes = []; real = false }
    }

    private func build() {
        guard let cv = window?.contentView else { return }
        preview.imageScaling = .scaleProportionallyUpOrDown
        // the picture fits the panel; its 1024-wide intrinsic size must not widen the window
        for o in [NSLayoutConstraint.Orientation.horizontal, .vertical] { preview.setContentCompressionResistancePriority(.init(1), for: o); preview.setContentHuggingPriority(.init(1), for: o) }
        preview.wantsLayer = true; preview.layer?.backgroundColor = NSColor.black.cgColor
        preview.setAccessibilityLabel("The dome, equirectangular")
        tip(preview, "The dome itself; the stage is lit by it live")
        note.font = .systemFont(ofSize: 11); note.textColor = .secondaryLabelColor
        note.preferredMaxLayoutWidth = 260
        note.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        list.orientation = .vertical; list.alignment = .leading; list.spacing = 6
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true; scroll.drawsBackground = false; scroll.autohidesScrollers = true
        let doc = FlippedView(); doc.translatesAutoresizingMaskIntoConstraints = false
        list.translatesAutoresizingMaskIntoConstraints = false
        doc.addSubview(list)
        scroll.documentView = doc
        for (b, sel, t) in [(addButton, #selector(addStrobe), "Add one strobe, aimed at the model"),
                            (resetButton, #selector(reset), "Every strobe back to this dome's own"),
                            (exportButton, #selector(exportEXR), "Save this dome as an .exr with its strobes inside"),
                            (importButton, #selector(importEXR), "Load an .exr; Rendre's strobes inside come back editable")] {
            b.bezelStyle = .push; b.controlSize = .small; b.target = self; b.action = sel; tip(b, t)
        }
        let row1 = NSStackView(views: [addButton, resetButton]), row2 = NSStackView(views: [exportButton, importButton])
        for r in [row1, row2] { r.distribution = .fillEqually }
        let col = NSStackView(views: [preview, note, scroll, row1, row2])
        col.orientation = .vertical; col.alignment = .leading; col.spacing = 8
        col.translatesAutoresizingMaskIntoConstraints = false
        cv.addSubview(col)
        NSLayoutConstraint.activate([
            col.leadingAnchor.constraint(equalTo: cv.leadingAnchor, constant: 12), col.trailingAnchor.constraint(equalTo: cv.trailingAnchor, constant: -12),
            col.topAnchor.constraint(equalTo: cv.topAnchor, constant: 12), col.bottomAnchor.constraint(equalTo: cv.bottomAnchor, constant: -12),
            preview.widthAnchor.constraint(equalTo: col.widthAnchor), preview.heightAnchor.constraint(equalTo: preview.widthAnchor, multiplier: 0.5),
            note.widthAnchor.constraint(equalTo: col.widthAnchor), scroll.widthAnchor.constraint(equalTo: col.widthAnchor),
            row1.widthAnchor.constraint(equalTo: col.widthAnchor), row2.widthAnchor.constraint(equalTo: col.widthAnchor),
            doc.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor),
            list.leadingAnchor.constraint(equalTo: doc.leadingAnchor), list.trailingAnchor.constraint(equalTo: doc.trailingAnchor),
            list.topAnchor.constraint(equalTo: doc.topAnchor), list.bottomAnchor.constraint(equalTo: doc.bottomAnchor),
        ])
        scroll.setContentHuggingPriority(.defaultLow, for: .vertical)
    }

    // MARK: the mixer

    func rebuildList() {
        note.stringValue = real ? "This studio's own lights: every strobe below is one that built it. Close to keep the changes."
            : "This dome is a fixed picture; its own light can't be pulled apart, but strobes added here light on top of it."
        list.arrangedSubviews.forEach { $0.removeFromSuperview() }
        if strobes.isEmpty {
            let n = NSTextField(labelWithString: "No strobes yet: + Strobe adds one, aimed at the model.")
            n.font = .systemFont(ofSize: 11); n.textColor = .tertiaryLabelColor
            list.addArrangedSubview(n); return
        }
        for (i, s) in strobes.enumerated() {
            let r = StrobeRow(s, open: expanded.contains(s.id))
            r.onChange = { [weak self] st in self?.strobes[i] = st; self?.recomposite() }
            r.onToggle = { [weak self] in
                guard let self else { return }
                if self.expanded.contains(s.id) { self.expanded.remove(s.id) } else { self.expanded.insert(s.id) }
                self.rebuildList()
            }
            r.onDelete = { [weak self] in
                guard let self else { return }
                self.strobes.remove(at: i); self.expanded.remove(s.id); self.rebuildList(); self.recomposite()
            }
            list.addArrangedSubview(r)
            r.widthAnchor.constraint(equalTo: list.widthAnchor).isActive = true
        }
    }

    var rows: [StrobeRow] { list.arrangedSubviews.compactMap { $0 as? StrobeRow } }

    @objc func addStrobe() {
        while strobes.contains(where: { $0.id == "s\(seq)" }) { seq += 1 }
        let s = HDRIStrobe.added(seq); seq += 1
        strobes.append(s); expanded.insert(s.id)
        rebuildList(); recomposite()
    }

    /// Click for a Highlight: the last strobe that is on takes the direction (one is added when none is), its row
    /// opened; its name, and whether it was added.
    func aimStrobe(azimuth: Double, elevation: Double) -> (name: String, added: Bool) {
        var made = false
        if !strobes.contains(where: \.enabled) {
            while strobes.contains(where: { $0.id == "s\(seq)" }) { seq += 1 }
            strobes.append(HDRIStrobe.added(seq)); seq += 1; made = true
        }
        let i = strobes.lastIndex(where: \.enabled)!
        strobes[i].azimuth = azimuth; strobes[i].elevation = elevation
        expanded.insert(strobes[i].id)
        rebuildList(); recomposite()
        return (strobes[i].name, made)
    }

    @objc func reset() {
        startFresh(); expanded = []
        seq = strobes.count + 1
        rebuildList(); recomposite()
    }

    // MARK: live

    /// The dome at the preview size, off the main thread (latest wins), then onto the stage and the picture.
    func recomposite() {
        generation += 1
        let gen = generation, strobes = strobes, ambient = real ? catalog?.recipe : nil, base = original
        let W = min(HDRIEdit.previewW, base.width), H = min(HDRIEdit.previewH, base.height)
        compositing = true
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let img = HDRIEdit.compose(original: base, ambient: ambient, strobes: strobes, width: W, height: H)
            let packed = EnvPack.Packed(width: img.width, height: img.height, texels: EnvPack.halfTexels(img), aux: EnvPack.aux(img))
            let thumb = Self.tonemapped(img)
            let box = Unchecked((packed, thumb))
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, gen == self.generation, !self.committed else { return }
                    self.compositing = false; self.composites += 1
                    self.preview.image = box.value.1
                    self.doc?.envPreview(box.value.0)
                }
            }
        }
    }

    /// rtHdriPaintPaneB's Reinhard preview: a swatch of the dome, not the stage's display transform.
    nonisolated static func tonemapped(_ img: EnvImage) -> NSImage {
        let W = img.width, H = img.height
        var px = [UInt8](repeating: 255, count: W * H * 4)
        for i in 0 ..< W * H {
            for c in 0 ..< 3 {
                let v = Double(max(0, img.rgb[i * 3 + c]))
                px[i * 4 + c] = UInt8(max(0, min(255, (255 * pow(v / (1 + v), 1 / 2.2)).rounded())))
            }
        }
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: W, pixelsHigh: H, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                                   isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: W * 4, bitsPerPixel: 32)!
        px.withUnsafeBytes { memcpy(rep.bitmapData!, $0.baseAddress!, px.count) }
        let im = NSImage(size: NSSize(width: W, height: H)); im.addRepresentation(rep)
        return im
    }

    // MARK: commit

    var recipe: JSON { HDRIEdit.recipe(strobes, real: real) }

    /// The window closed (✕, Esc, File › Close of the panel): the strobes become the dome's recipe.
    func windowWillClose(_ n: Notification) { commit() }

    func commit() {
        guard !committed else { return }
        committed = true
        doc?.hdriEditorClosed(self, recipe: Document.mutated("hdriNoCommit") ? doc?.env.hdriRecipe : recipe)
    }

    override func cancelOperation(_ sender: Any?) { window?.performClose(sender) }

    /// The document is closing, or its studio or scene changed: the panel goes without committing.
    func discard() { committed = true; generation += 1; close() }

    // MARK: EXR

    @objc func exportEXR() {
        let img = HDRIEdit.compose(original: original, ambient: real ? catalog?.recipe : nil, strobes: strobes, width: original.width, height: original.height)
        let data = HDRIEdit.exr(img, recipe: recipe)
        let write = { [weak self] (u: URL) in
            do { try data.write(to: u, options: .atomic); self?.doc?.viewport?.flash("Saved \(u.lastPathComponent).", seconds: 2.4) }
            catch { self?.doc?.viewport?.flash("Couldn’t save the dome: \(error.localizedDescription)", seconds: 5) }
        }
        if let u = Self.scriptURL { write(u); return }
        let p = NSSavePanel()
        p.nameFieldStringValue = slug + "-hdri.exr"
        p.allowedContentTypes = [.init(filenameExtension: "exr")!]
        p.beginSheetModal(for: window!) { r in MainActor.assumeIsolated { if r == .OK, let u = p.url { write(u) } } }
    }

    @objc func importEXR() {
        let read = { [weak self] (u: URL) in
            guard let self else { return }
            do {
                // the recipe's strobes come back onto this dome (over its own lights' ambient bed when the recipe is a
                // studio's real one); the file's pixels already hold them, so they are not a base to stack on again
                let (_, rec) = try HDRIEdit.readEXR(try Data(contentsOf: u))
                guard let p = HDRIEdit.strobes(rec) else {
                    self.doc?.viewport?.flash("\(u.lastPathComponent) carries no Rendre recipe; its own lighting can’t be pulled apart.", seconds: 5)
                    return
                }
                self.strobes = p.strobes; self.real = p.real && self.catalog != nil
                self.seq = self.strobes.count + 1; self.expanded = []
                self.rebuildList(); self.recomposite()
                self.doc?.viewport?.flash("Loaded \(p.strobes.count) strobe(s) from the recipe in \(u.lastPathComponent).", seconds: 4)
            } catch { self.doc?.viewport?.flash("Couldn’t read that EXR: \(error)", seconds: 5) }
        }
        if let u = Self.scriptURL { read(u); return }
        let p = NSOpenPanel()
        p.allowedContentTypes = [.init(filenameExtension: "exr")!]
        p.beginSheetModal(for: window!) { r in MainActor.assumeIsolated { if r == .OK, let u = p.url { read(u) } } }
    }
}

/// One strobe: a header (disclosure, name, On) and, open, its sliders, color and Delete.
@MainActor
final class StrobeRow: NSView {
    private(set) var strobe: HDRIStrobe
    var onChange: ((HDRIStrobe) -> Void)?, onToggle: (() -> Void)?, onDelete: (() -> Void)?
    let onBox = NSButton(checkboxWithTitle: "On", target: nil, action: nil)
    let disclosure = NSButton(title: "", target: nil, action: nil)
    private(set) var sliders: [String: SliderRow] = [:]
    let color = NSColorWell(style: .minimal)

    init(_ s: HDRIStrobe, open: Bool) {
        strobe = s
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true; layer?.cornerRadius = 8; layer?.borderWidth = 0.5; layer?.borderColor = NSColor.separatorColor.cgColor
        disclosure.bezelStyle = .disclosure; disclosure.setButtonType(.onOff); disclosure.state = open ? .on : .off
        disclosure.target = self; disclosure.action = #selector(toggled)
        disclosure.setAccessibilityLabel((open ? "Close " : "Open ") + s.name)
        let name = NSTextField(labelWithString: s.name); name.font = .systemFont(ofSize: 12, weight: .medium); name.lineBreakMode = .byTruncatingTail
        onBox.state = s.enabled ? .on : .off; onBox.target = self; onBox.action = #selector(enabledChanged)
        onBox.setAccessibilityLabel(s.name + " on")
        tip(onBox, "This strobe on or off")
        let head = NSStackView(views: [disclosure, name, NSView(), onBox])
        var views: [NSView] = [head]
        if open {
            let uName = s.kind == "ring" ? "Radius" : s.kind == "wash" ? "Span" : "Size U"
            let vName = s.kind == "ring" ? "Width" : s.kind == "wash" ? "Elev. half-height" : "Size V"
            var specs: [(String, String, String, Double, Double, Double, Int, Double)] = [
                ("intensity", "Intensity", "", 0, 60, 100, 2, s.intensity), ("azimuth", "Rotation", "°", 0, 359, 1, 0, (s.azimuth.truncatingRemainder(dividingBy: 360) + 360).truncatingRemainder(dividingBy: 360)),
                ("elevation", "Elevation", "°", -89, 89, 1, 0, s.elevation), ("sizeU", uName, "°", 0, 180, 1, 0, s.sizeU)]
            if s.kind != "disc" { specs.append(("sizeV", vName, "°", 0, 180, 1, 0, s.sizeV)) }
            specs += [("falloff", "Falloff", "", 0.1, 5, 100, 2, s.falloff), ("edgeSoftness", "Edge soft", "", 0.01, 0.6, 100, 2, s.edgeSoftness)]
            for (key, title, unit, lo, hi, k, digits, v) in specs {
                let r = SliderRow(title: title, unit: unit, lo: lo, hi: hi, k: k, digits: digits, tip: title + " of " + s.name)
                r.show(v)
                r.onChange = { [weak self] v, _ in self?.set(key, v) }
                sliders[key] = r; views.append(r)
            }
            color.color = NSColor(srgbRed: s.color[0], green: s.color[1], blue: s.color[2], alpha: 1)
            color.target = self; color.action = #selector(colorChanged)
            tip(color, "Strobe color")
            let cl = NSTextField(labelWithString: "Color"); cl.font = .systemFont(ofSize: 11); cl.textColor = .secondaryLabelColor
            views.append(NSStackView(views: [cl, NSView(), color]))
            if s.userAdded {
                let del = NSButton(title: "Delete strobe", target: self, action: #selector(deleted))
                del.bezelStyle = .push; del.controlSize = .small; del.contentTintColor = .systemRed
                views.append(del)
            }
        }
        let col = NSStackView(views: views)
        col.orientation = .vertical; col.alignment = .leading; col.spacing = 6
        col.translatesAutoresizingMaskIntoConstraints = false
        addSubview(col)
        NSLayoutConstraint.activate([
            col.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8), col.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            col.topAnchor.constraint(equalTo: topAnchor, constant: 6), col.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -8),
        ])
        for v in views { v.widthAnchor.constraint(equalTo: col.widthAnchor).isActive = true }
    }
    required init?(coder: NSCoder) { fatalError() }

    func set(_ key: String, _ v: Double) {
        switch key {
        case "intensity": strobe.intensity = v
        case "azimuth": strobe.azimuth = v
        case "elevation": strobe.elevation = v
        case "sizeU": strobe.sizeU = v
        case "sizeV": strobe.sizeV = v
        case "falloff": strobe.falloff = v
        case "edgeSoftness": strobe.edgeSoftness = v
        default: return
        }
        onChange?(strobe)
    }
    @objc private func toggled() { onToggle?() }
    @objc func enabledChanged() { strobe.enabled = onBox.state == .on; onChange?(strobe) }
    @objc private func colorChanged() {
        let c = color.color.usingColorSpace(.sRGB) ?? color.color
        strobe.color = [Double(c.redComponent), Double(c.greenComponent), Double(c.blueComponent)]
        onChange?(strobe)
    }
    @objc private func deleted() { onDelete?() }
}
