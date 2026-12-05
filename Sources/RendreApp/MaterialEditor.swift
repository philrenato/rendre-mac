import AppKit
import RendreScene
import RendreShared

/// The material editor (the web's #pbrPanel): one part's material as a property sheet, in the web's order and
/// grouping, each continuous value one slider and one typed field. The Kind row at the top picks which surface rows
/// show (RT_MAT_KINDS); a row whose value is in use shows under any kind. Controls a material does not use stay
/// hidden, as the web's _pbrDisclosure and pattern fills hide them. Built once with its window; `show`
/// only refreshes values and visibility.
@MainActor
final class MaterialEditor: GlassPanel {
    /// The edited record; `final` is false while a slider is held or a color is still moving.
    var onEdit: ((MatRecord, Bool) -> Void)?
    var onReset: (() -> Void)?
    var onClose: (() -> Void)?
    /// The view direction, for Grain axis ⊙ Set from view.
    var viewDirection: (() -> SIMD3<Double>?)?
    /// Image: the library entry a tex id names (its name and thumbnail), whether the part carries UVs, and Choose….
    var imageInfo: ((String) -> (name: String, thumb: NSImage?)?)?
    var partHasUV: (() -> Bool)?
    var onChooseImage: ((String) -> Void)?
    /// Field media: the scene clock (rt.volTime) and the unfreeze offsets (rt._volResume), which are not the record's.
    var volTime: (() -> Double)?
    var onVolTime: ((Double) -> Void)?
    var volResume: (() -> [String: Double])?
    var onVolResume: ((String, Double) -> Void)?
    /// The layer the stack editor shows (_pbrLaySel).
    var layerSel = 0

    private(set) var record = MatRecord(fields: [:])
    private(set) var part = -1
    /// The library row the part names (an override carries no category): what its kind is derived from.
    private(set) var kindBase: MatRecord?
    let kinds = Swatches.shared.catalog?.kinds
    private(set) var kindRow: PopupRow?
    private let title = NSTextField(labelWithString: "")
    private let sub = NSTextField(labelWithString: "")
    private let empty = NSTextField(labelWithString: "Double-click a part to edit its material.")
    let preview = NSImageView()
    let resetButton = NSButton(title: "Reset to swatch", target: nil, action: nil)
    let closeButton = NSButton()
    private let stack = NSStackView()
    private let scroll = NSScrollView()
    private var rows: [EditorRow] = []
    private(set) var sliders: [String: MatSlider] = [:]
    private(set) var imageRow: ImageRow?
    private(set) var roughMapRow: ImageRow?
    private(set) var normalMapRow: ImageRow?
    private(set) var mappingRow: MappingRow?
    private(set) var labelRow: LabelRow?
    private(set) var paintRow: PaintRow?
    private(set) var patternRow: PatternRow?
    /// The surface's Color row (the base color).
    private(set) var baseColorRow: ColorRow?
    private var colorTimer: Timer?

    init(frame: NSRect) {
        super.init(frame: frame, role: .sidebar)
        translatesAutoresizingMaskIntoConstraints = false

        title.font = .systemFont(ofSize: 13, weight: .semibold)
        title.oneLine()
        sub.font = .systemFont(ofSize: 11)
        sub.textColor = .secondaryLabelColor
        sub.lineBreakMode = .byTruncatingTail
        empty.font = .systemFont(ofSize: 11)
        empty.textColor = .secondaryLabelColor
        preview.imageScaling = .scaleProportionallyUpOrDown
        preview.wantsLayer = true
        preview.layer?.cornerRadius = 22
        preview.layer?.masksToBounds = true
        closeButton.image = NSImage(systemSymbolName: "xmark", accessibilityDescription: "Close")
        closeButton.bezelStyle = .regularSquare
        closeButton.isBordered = false
        closeButton.target = self
        closeButton.action = #selector(closeClicked)
        tip(closeButton, "Close the editor")
        resetButton.image = NSImage(systemSymbolName: "arrow.uturn.backward", accessibilityDescription: nil)
        resetButton.imagePosition = .imageLeading
        resetButton.bezelStyle = .push
        resetButton.controlSize = .small
        resetButton.font = .systemFont(ofSize: 11)
        resetButton.target = self
        resetButton.action = #selector(resetClicked)
        tip(resetButton, "Clear every edit on this part")

        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 4
        stack.edgeInsets = NSEdgeInsets(top: 4, left: 14, bottom: 16, right: 12)
        stack.translatesAutoresizingMaskIntoConstraints = false
        let doc = FlippedView()
        doc.translatesAutoresizingMaskIntoConstraints = false
        doc.addSubview(stack)
        scroll.documentView = doc
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.translatesAutoresizingMaskIntoConstraints = false

        let edge = NSBox()
        edge.boxType = .separator
        for v in [edge, preview, title, sub, closeButton, resetButton, empty, scroll] as [NSView] {
            v.translatesAutoresizingMaskIntoConstraints = false
            addSubview(v)
        }
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: MaterialDrawer.width),
            edge.leadingAnchor.constraint(equalTo: leadingAnchor), edge.topAnchor.constraint(equalTo: topAnchor),
            edge.bottomAnchor.constraint(equalTo: bottomAnchor), edge.widthAnchor.constraint(equalToConstant: 1),
            preview.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            preview.topAnchor.constraint(equalTo: topAnchor, constant: 10),
            preview.widthAnchor.constraint(equalToConstant: 44), preview.heightAnchor.constraint(equalToConstant: 44),
            closeButton.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
            closeButton.topAnchor.constraint(equalTo: topAnchor, constant: 12),
            closeButton.widthAnchor.constraint(equalToConstant: 18), closeButton.heightAnchor.constraint(equalToConstant: 18),
            title.leadingAnchor.constraint(equalTo: preview.trailingAnchor, constant: 10),
            title.trailingAnchor.constraint(lessThanOrEqualTo: closeButton.leadingAnchor, constant: -6),
            title.topAnchor.constraint(equalTo: topAnchor, constant: 14),
            sub.leadingAnchor.constraint(equalTo: title.leadingAnchor),
            sub.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -12),
            sub.topAnchor.constraint(equalTo: title.bottomAnchor, constant: 2),
            resetButton.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            resetButton.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
            resetButton.topAnchor.constraint(equalTo: preview.bottomAnchor, constant: 8),
            empty.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 14),
            empty.topAnchor.constraint(equalTo: topAnchor, constant: 16),
            scroll.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 1),
            scroll.trailingAnchor.constraint(equalTo: trailingAnchor),
            scroll.topAnchor.constraint(equalTo: resetButton.bottomAnchor, constant: 6),
            scroll.bottomAnchor.constraint(equalTo: bottomAnchor),
            doc.leadingAnchor.constraint(equalTo: scroll.contentView.leadingAnchor),
            doc.trailingAnchor.constraint(equalTo: scroll.contentView.trailingAnchor),
            doc.topAnchor.constraint(equalTo: scroll.contentView.topAnchor),
            stack.leadingAnchor.constraint(equalTo: doc.leadingAnchor), stack.trailingAnchor.constraint(equalTo: doc.trailingAnchor),
            stack.topAnchor.constraint(equalTo: doc.topAnchor), stack.bottomAnchor.constraint(equalTo: doc.bottomAnchor),
        ])
        build()
        show(part: -1, name: "", material: "", record: MatRecord(fields: [:]), canReset: false)
    }
    required init?(coder: NSCoder) { fatalError() }

    /// Shows a part's material without reporting it back.
    func show(part pi: Int, name: String, material: String, record m: MatRecord, canReset: Bool, kindBase base: MatRecord? = nil) {
        part = pi
        record = m
        kindBase = base
        let has = pi >= 0
        empty.isHidden = has
        for v in [title, sub, preview, scroll] as [NSView] { v.isHidden = !has }
        title.stringValue = name
        sub.stringValue = material
        resetButton.isHidden = !(has && canReset)
        for r in rows { r.refresh(m) }
    }

    func refreshRows() { for r in rows { r.refresh(record) } }

    /// A color well's move still waiting to rest commits now, to the part it was made on (before the editor moves on).
    func flushPendingColor() {
        guard let t = colorTimer, t.isValid else { return }
        t.invalidate(); colorTimer = nil
        onEdit?(record, true)
    }

    func setPreview(_ im: NSImage?) {
        preview.image = im
        preview.layer?.backgroundColor = im == nil ? NSColor.quaternaryLabelColor.cgColor : NSColor.clear.cgColor
    }

    @objc private func resetClicked() { onReset?() }
    @objc private func closeClicked() { onClose?() }

    /// A control produced a new record: applied live, refreshed, and committed once when `final`.
    func edited(_ m: MatRecord, final: Bool) {
        record = m
        for r in rows { r.refresh(m) }
        onEdit?(m, final)
    }

    /// A color well reports every move with no release: the step commits once it has rested.
    fileprivate func colorEdited(_ m: MatRecord) {
        edited(m, final: false)
        colorTimer?.invalidate()
        colorTimer = Timer.scheduledTimer(withTimeInterval: 0.6, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { guard let self else { return }; self.onEdit?(self.record, true) }
        }
    }

    var visibleSliderKeys: [String] { sliders.filter { !$0.value.isHidden && !($0.value.superview?.isHidden ?? true) }.map(\.key).sorted() }

    // MARK: kind

    /// The kind the record would be given with no choice made: its library row's, else its own fields'.
    func derivedKind(_ m: MatRecord) -> String {
        guard let k = kinds else { return "Special" }
        var f = (kindBase ?? m).fields
        f[MaterialKinds.chosenKey] = nil
        return k.derivedKind(of: f)
    }
    /// rtPartKind: the chosen kind (matKind) when the record carries one, else the derived kind.
    func kind(_ m: MatRecord) -> String {
        if let c = m.string(MaterialKinds.chosenKey), kinds?.order.contains(c) == true { return c }
        return derivedKind(m)
    }
    /// Whether a kind-governed row shows over the record (rtKindRowShown).
    func kindShows(_ row: String, _ m: MatRecord) -> Bool {
        if Document.mutated("kindRowsIgnored") { return true }
        guard let k = kinds else { return true }
        return k.rowShown(kind(m), m.fields, row)
    }
    /// The rows the kind shows, by their kind keys (gate).
    /// The section headers showing, by their text (gate).
    var visibleHeaders: [String] { rows.compactMap { $0 as? HeaderRow }.filter { !$0.isHidden }.map(\.text) }
    var visibleKindRows: [String] { Array(Set(rows.filter { $0.kindKey != nil && !$0.isHidden }.compactMap(\.kindKey))).sorted() }

    /// rtSetPartKind: the kind's seed values, and matKind only when the choice differs from the derived kind.
    static func choose(_ kind: String, on m: inout MatRecord, derived: String, kinds: MaterialKinds) {
        for (f, v) in (kinds.seed[kind] ?? [:]).sorted(by: { $0.key < $1.key }) { m.fields[f] = .number(v) }
        if m.or("emisStr", 0) > 0 {   // the Glow slider's rule: emission follows the base color
            let b = m.vec("base") ?? [.number(1), .number(1), .number(1)]
            m.fields["emis"] = .array((0 ..< 3).map { .number(max(MatRecord.at(b, $0), 0.04)) })
        }
        m.fields[MaterialKinds.chosenKey] = nil
        if kind != derived || Document.mutated("kindKeyAlways") { m.fields[MaterialKinds.chosenKey] = .string(kind) }
    }

    // MARK: the sheet

    /// Slider keys a kind governs (RT_MAT_KINDS rows); the grain axis rows answer to one key.
    static let kindKeys: [String: String] = ["metallic": "metallic", "rough": "rough", "bump": "bump", "relief": "relief", "trans": "trans",
        "ior": "ior", "coat": "coat", "thicknessNm": "thicknessNm", "sheen": "sheen", "aniso": "aniso", "sss": "sss", "emisStr": "emisStr",
        "grainAz": "grainAxis", "grainEl": "grainAxis"]

    func add(_ r: EditorRow) {
        r.editor = self
        if r.kindKey == nil {
            if let s = r as? MatSlider { r.kindKey = Self.kindKeys[s.key] } else if r is GrainAxisRow { r.kindKey = "grainAxis" }
        }
        rows.append(r)
        stack.addArrangedSubview(r)
        r.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -26).isActive = true
        if let s = r as? MatSlider { sliders[s.key] = s }
    }

    func header(_ text: String, tip t: String, when: @escaping (MatRecord) -> Bool) {
        add(HeaderRow(text, tip: t, when: when))
    }

    /// A slider over integer positions lo…hi whose value is pos / k (the web's `_matWire` scale).
    func slider(_ key: String, _ label: String, sub s: String? = nil, field f: String, lo: Double, hi: Double, k: Double, digits: Int,
                        def: Double, or: Bool = false, unit: String = "", tip t: String, when: @escaping (MatRecord) -> Bool = { _ in true }) {
        add(MatSlider(key: key, label: label, unit: unit, posLo: lo, posHi: hi, digits: digits, tip: t, when: when,
                      toValue: { $0 / k }, toPos: { $0 * k },
                      read: { m in
                          guard let s else { return or ? m.or(f, def) : m.num(f, def) }
                          return m.sub(s)?.num(f, def) ?? def },
                      write: { m, v in Edit.set(&m, s, f, .number(v)) }))
    }

    private func build() {
        if let k = kinds {
            let kr = PopupRow(label: "Kind", tip: "What it is made of; picks the controls below", when: { _ in true }, items: k.order,
                              read: { [weak self] m in self?.kind(m) ?? "" },
                              write: { [weak self] m, kind in
                                  guard let self, let ks = self.kinds, kind != self.kind(m) else { return }
                                  Self.choose(kind, on: &m, derived: self.derivedKind(m), kinds: ks) })
            kindRow = kr; add(kr)
        }
        let isMedium: (MatRecord) -> Bool = { MatRecord.truthy($0["medium"]) }
        // MEDIUM sits first: a volume replaces the surface, so its controls lead.
        header("MEDIUM · volume", tip: "The mesh becomes the shape of a volume", when: isMedium)
        slider("medDensity", "Density", sub: "medium", field: "densityScale", lo: 0, hi: 500, k: 100, digits: 1, def: 1,
               tip: "How thick the volume is", when: isMedium)
        add(ColorRow(label: "Scatter color", tip: "Black absorbs, bright scatters onward", when: isMedium,
                     read: { $0.sub("medium")?.vec("albedo") }, write: { m, c in Edit.set(&m, "medium", "albedo", c) }))
        add(MatSlider(key: "medG", label: "Directionality", unit: "", posLo: -95, posHi: 95, digits: 2, tip: "Which way light keeps going after it scatters",
                      when: isMedium, toValue: { $0 / 100 }, toPos: { $0 * 100 },
                      read: { m in MatRecord(fields: m.sub("medium")?.sub("phase")?.fields ?? [:]).or("g", 0) },
                      write: { m, v in
                          var md = m.fields["medium"]?.object ?? [:]
                          var ph = md["phase"]?.object ?? ["kind": .string("hg")]
                          ph["kind"] = .string("hg"); ph["g"] = .number(v)
                          md["phase"] = .object(ph); m.fields["medium"] = .object(md) }))
        add(MatSlider(key: "medMaxSc", label: "Scatter depth", unit: "", posLo: 1, posHi: 256, digits: 0, tip: "How many times a ray may scatter inside",
                      when: isMedium, toValue: { $0.rounded() }, toPos: { $0 },
                      read: { $0.sub("medium")?.num("maxScatterEvents", 8) ?? 8 },
                      write: { m, v in Edit.set(&m, "medium", "maxScatterEvents", .number(v.rounded())) }))
        buildVolume()

        // the surface
        let color = ColorRow(label: "Color", tip: "Base color", when: { _ in true },
                             read: { $0.vec("base") }, write: { m, c in m.fields["base"] = c })
        baseColorRow = color
        add(color)
        // IMAGE: a picture times the color; UV where the part carries UVs, Box otherwise
        let pictured: (MatRecord) -> Bool = { MatRecord.truthy($0["tex"]) }
        let ir = ImageRow(); imageRow = ir; add(ir)
        add(MatSlider(key: "texScale", label: "Repeat", unit: "", posLo: 1, posHi: 500, digits: 1, tip: "How many times the image repeats",
                      when: pictured, toValue: { max(0.1, $0 / 10) }, toPos: { $0 * 10 },
                      read: { $0.sub("tex")?.num("scale", 1) ?? 1 },
                      write: { m, v in Edit.set(&m, "tex", "scale", .number(max(0.1, min(50, v)))) }))
        let mr = MappingRow(when: pictured); mappingRow = mr; add(mr)
        let rm = ImageRow(.rough, when: pictured); roughMapRow = rm; add(rm)
        let nm = ImageRow(.normal, when: pictured); normalMapRow = nm; add(nm)
        slider("metallic", "Metal", field: "metallic", lo: 0, hi: 100, k: 100, digits: 2, def: 0, or: true, tip: "0 dielectric, 1 metal")
        slider("rough", "Rough", field: "rough", lo: 0, hi: 100, k: 100, digits: 2, def: 0.4, tip: "0 mirror-sharp, 1 fully matte")
        slider("bump", "Bump", field: "bump", lo: 0, hi: 100, k: 100, digits: 2, def: 0, or: true, tip: "Micro-relief on the surface normal")
        slider("relief", "Relief carve", field: "relief", lo: 0, hi: 100, k: 500, digits: 3, def: 0, or: true, tip: "Carve the recesses as real geometry")
        slider("bumpScale", "Bump scale", field: "bumpScale", lo: 100, hi: 30000, k: 1000, digits: 3, def: 1, tip: "How fine or coarse the bump reads",
               when: { $0.or("bump", 0) > 0 })
        slider("trans", "Glass", field: "trans", lo: 0, hi: 100, k: 100, digits: 2, def: 0, or: true, tip: "Transmission: 1 is clear glass")
        slider("ior", "IOR", field: "ior", lo: 100, hi: 200, k: 100, digits: 2, def: 1.5, or: true, tip: "1.45 glass, 1.33 water")
        let glass: (MatRecord) -> Bool = { $0.or("trans", 0) > 0 }
        slider("dispersion", "Fire", field: "dispersion", lo: 0, hi: 140, k: 100, digits: 2, def: 0, or: true, tip: "How much a gem splits white light", when: glass)
        slider("abbe", "Dispersion (Abbe)", field: "abbe", lo: 0, hi: 100, k: 1, digits: 0, def: 0, or: true, tip: "Lower is more dispersion", when: glass)
        slider("absorb", "Tint depth", field: "absorb", lo: 0, hi: 500, k: 100, digits: 2, def: 1, tip: "How fast color deepens through thickness", when: glass)
        add(CheckRow(label: "Isolated refraction (pavé)", tip: "A stone's ray passes through other gems", when: glass,
                     read: { $0.or("isolate", 0) > 0.5 }, write: { m, on in m.fields["isolate"] = .number(on ? 1 : 0) }))
        slider("coat", "Coat", field: "coat", lo: 0, hi: 100, k: 100, digits: 2, def: 0, or: true, tip: "Clear lacquer over the base")
        slider("coatRough", "Coat finish", field: "coatRough", lo: 0, hi: 100, k: 100, digits: 2, def: 0.05, tip: "0 is mirror-polished lacquer",
               when: { $0.or("coat", 0) > 0 })
        slider("thicknessNm", "Interference", field: "thicknessNm", lo: 0, hi: 1000, k: 1, digits: 0, def: 0, or: true, unit: "nm",
               tip: "A thin-film coating, roughly 100–1000 nm")
        slider("filmIor", "Film IOR", field: "filmIor", lo: 100, hi: 300, k: 100, digits: 2, def: 1.4, tip: "Higher gives stronger color",
               when: { $0.or("thicknessNm", 0) > 0 })
        slider("sheen", "Sheen", field: "sheen", lo: 0, hi: 100, k: 100, digits: 2, def: 0, or: true, tip: "Soft fabric edge-glow")
        slider("aniso", "Brushed", field: "aniso", lo: 0, hi: 100, k: 100, digits: 2, def: 0, or: true, tip: "Smears the highlight into a brushed streak")
        add(GrainAxisRow())
        add(MatSlider(key: "grainAz", label: "Rotation", unit: "°", posLo: 0, posHi: 360, digits: 0, tip: "Turn the grain axis around world-up",
                      when: { _ in true }, toValue: { $0 }, toPos: { $0 },
                      read: { Edit.azEl($0).az }, write: { m, v in Edit.setAzEl(&m, az: v, el: Edit.azEl(m).el) }))
        add(MatSlider(key: "grainEl", label: "Elevation", unit: "°", posLo: -90, posHi: 90, digits: 0, tip: "Tilt from the horizon; 90° is straight up",
                      when: { _ in true }, toValue: { $0 }, toPos: { $0 },
                      read: { Edit.azEl($0).el }, write: { m, v in Edit.setAzEl(&m, az: Edit.azEl(m).az, el: v) }))
        slider("sss", "Translucency", field: "sss", lo: 0, hi: 100, k: 100, digits: 2, def: 0, or: true, tip: "Light glows through past the shadow edge")
        add(MatSlider(key: "emisStr", label: "Glow", unit: "", posLo: 0, posHi: 80, digits: 1, tip: "Emission strength, the color as light",
                      when: { _ in true }, toValue: { $0 / 10 }, toPos: { $0 * 10 },
                      read: { $0.or("emisStr", 0) },
                      write: { m, v in
                          m.fields["emisStr"] = .number(v)
                          let b = m.vec("base") ?? []
                          m.fields["emis"] = .array((0 ..< 3).map { .number(max(MatRecord.at(b, $0), 0.04)) }) }))
        add(CheckRow(kindKey: "emitsLight", label: "Emits light", tip: "Lights its surroundings; flat rectangle or disk faces only",
                     when: { _ in true },
                     read: { MatRecord.truthy($0["emitsLight"]) },
                     write: { m, on in m.fields["emitsLight"] = .bool(on) }))
        add(CheckRow(kindKey: "phantom", label: "Phantom (ghost)", tip: "A non-refracting shell, nearly clear facing you", when: { _ in true },
                     read: { $0.or("phantom", 0) > 0.5 },
                     write: { m, on in
                         m.fields["phantom"] = .number(on ? 1 : 0)
                         if on && m["frontOp"] == nil { m.fields["frontOp"] = .number(0.08); m.fields["edgeOp"] = .number(0.70); m.fields["falloff"] = .number(3.0) } }))
        let ghost: (MatRecord) -> Bool = { $0.or("phantom", 0) > 0.5 }
        slider("frontOp", "Front opacity", field: "frontOp", lo: 0, hi: 100, k: 100, digits: 2, def: 0.08, tip: "How solid the shell looks facing you", when: ghost)
        slider("edgeOp", "Edge opacity", field: "edgeOp", lo: 0, hi: 100, k: 100, digits: 2, def: 0.70, tip: "How solid it looks at the silhouette", when: ghost)
        slider("falloff", "Edge falloff", field: "falloff", lo: 10, hi: 80, k: 10, digits: 1, def: 3.0, tip: "How sharply opacity ramps to the edge", when: ghost)
        let pr0 = PatternRow(); patternRow = pr0; add(pr0)

        // WOVEN
        let woven: (MatRecord) -> Bool = { MatRecord.truthy($0["woven"]) }
        header("WOVEN · cloth", tip: "Two crossed threads, over and under", when: woven)
        add(PopupRow(label: "Structure", tip: "The interlacing order", when: woven, items: ["plain", "twill", "satin", "basket", "rib"],
                     read: { $0.sub("woven")?.string("structure") ?? "plain" }, write: { m, s in Edit.set(&m, "woven", "structure", .string(s)) }))
        add(ColorRow(label: "Warp", tip: "The first thread: the base color", when: woven, read: { $0.vec("base") }, write: { m, c in m.fields["base"] = c }))
        add(ColorRow(label: "Weft", tip: "The second thread", when: woven, read: { $0.sub("woven")?.vec("thread2") ?? [.number(0.5), .number(0.5), .number(0.5)] },
                     write: { m, c in Edit.set(&m, "woven", "thread2", c) }))
        pitch("wPitch", sub: "woven", when: woven, tip: "Thread density; left is finer")
        slider("wContrast", "Depth", sub: "woven", field: "contrast", lo: 0, hi: 100, k: 100, digits: 2, def: 0.5, tip: "How dark the gaps read", when: woven)
        slider("wIrregular", "Yarn", sub: "woven", field: "irregular", lo: 0, hi: 100, k: 100, digits: 2, def: 0.3, tip: "Thread irregularity", when: woven)
        slider("wHue", "Hue", sub: "woven", field: "hue", lo: -50, hi: 50, k: 100, digits: 2, def: 0, tip: "Rotate the whole palette", when: woven)
        slider("wSeed", "Seed", sub: "woven", field: "seed", lo: 0, hi: 50, k: 1, digits: 0, def: 0, tip: "Re-roll the weave", when: woven)

        // GRAIN
        let grain: (MatRecord) -> Bool = { MatRecord.truthy($0["grain"]) }
        header("GRAIN · wood", tip: "Wood grain by world position, no UVs", when: grain)
        add(ColorRow(label: "Ring", tip: "Fiber streak and growth-ring color", when: grain,
                     read: { $0.sub("grain")?.vec("ringCol") ?? [.number(0.3), .number(0.2), .number(0.1)] }, write: { m, c in Edit.set(&m, "grain", "ringCol", c) }))
        slider("gScale", "Scale", sub: "grain", field: "scale", lo: 0, hi: 1000, k: 100, digits: 2, def: 2.5, tip: "Ring and fiber frequency", when: grain)
        slider("gContrast", "Contrast", sub: "grain", field: "contrast", lo: 0, hi: 100, k: 100, digits: 2, def: 0.5, tip: "How sharp the streaks read", when: grain)
        slider("gFiber", "Fiber", sub: "grain", field: "fiber", lo: 0, hi: 200, k: 100, digits: 2, def: 0.8, tip: "Higher is knottier", when: grain)
        slider("gHue", "Hue", sub: "grain", field: "hue", lo: -50, hi: 50, k: 100, digits: 2, def: 0, tip: "Rotate the whole palette", when: grain)
        slider("gSeed", "Seed", sub: "grain", field: "seed", lo: 0, hi: 50, k: 1, digits: 0, def: 0, tip: "Re-roll the grain", when: grain)

        // GRID
        let grid: (MatRecord) -> Bool = { MatRecord.truthy($0["grid"]) }
        header("GRID · mesh", tip: "A lattice in color and relief, not real holes", when: grid)
        add(PopupRow(label: "Shape", tip: "The cell shape", when: grid, items: ["square", "circular", "diamond"],
                     read: { $0.sub("grid")?.string("shape") ?? "square" }, write: { m, s in Edit.set(&m, "grid", "shape", .string(s)) }))
        add(ColorRow(label: "Bar", tip: "The frame color", when: grid,
                     read: { $0.sub("grid")?.vec("barCol") ?? [.number(0.1), .number(0.1), .number(0.1)] }, write: { m, c in Edit.set(&m, "grid", "barCol", c) }))
        pitch("gdPitch", sub: "grid", when: grid, tip: "Cell density; left is finer")
        slider("gdThickness", "Thickness", sub: "grid", field: "thickness", lo: 0, hi: 92, k: 100, digits: 2, def: 0.5, tip: "How much of each cell the bar takes", when: grid)
        slider("gdHue", "Hue", sub: "grid", field: "hue", lo: -50, hi: 50, k: 100, digits: 2, def: 0, tip: "Rotate the whole palette", when: grid)
        slider("gdSeed", "Seed", sub: "grid", field: "seed", lo: 0, hi: 50, k: 1, digits: 0, def: 0, tip: "Re-roll the grid", when: grid)

        // MOTTLE
        let mottle: (MatRecord) -> Bool = { MatRecord.truthy($0["mottle"]) }
        header("MOTTLE · camo", tip: "Organic blotches in three colors", when: mottle)
        add(ColorRow(label: "Tone 2", tip: "The second patch color", when: mottle,
                     read: { $0.sub("mottle")?.vec("tone2") ?? [.number(0.3), .number(0.3), .number(0.2)] }, write: { m, c in Edit.set(&m, "mottle", "tone2", c) }))
        add(ColorRow(label: "Tone 3", tip: "The third patch color", when: mottle,
                     read: { $0.sub("mottle")?.vec("tone3") ?? [.number(0.15), .number(0.15), .number(0.1)] }, write: { m, c in Edit.set(&m, "mottle", "tone3", c) }))
        slider("mtScale", "Scale", sub: "mottle", field: "scale", lo: 0, hi: 1000, k: 100, digits: 2, def: 2.5, tip: "Patch frequency", when: mottle)
        slider("mtIrregular", "Irregular", sub: "mottle", field: "irregular", lo: 0, hi: 200, k: 100, digits: 2, def: 0.8, tip: "How organic the edges read", when: mottle)
        slider("mtSeed", "Seed", sub: "mottle", field: "seed", lo: 0, hi: 50, k: 1, digits: 0, def: 0, tip: "Re-roll the pattern", when: mottle)
        slider("mtSoft", "Softness", sub: "mottle", field: "soft", lo: 0, hi: 100, k: 100, digits: 2, def: 0, tip: "Blend the patch edges", when: mottle)

        // 3D PRINT
        let print: (MatRecord) -> Bool = { MatRecord.truthy($0["print"]) }
        header("3D PRINT · layers", tip: "Layer lines along the grain axis", when: print)
        add(PopupRow(label: "Process", tip: "FDM beads or SLA slices", when: print, items: ["fdm", "sla"], titles: ["FDM", "SLA"],
                     read: { $0.sub("print")?.string("process") ?? "fdm" }, write: { m, s in Edit.set(&m, "print", "process", .string(s)) }))
        slider("prLayer", "Layer", sub: "print", field: "layerMm", lo: 2, hi: 60, k: 100, digits: 2, def: 0.2, unit: "mm", tip: "Layer height", when: print)
        slider("prLine", "Line", sub: "print", field: "lineMm", lo: 20, hi: 120, k: 100, digits: 2, def: 0.42, unit: "mm", tip: "Extrusion line width (FDM)", when: print)
        slider("prContrast", "Contrast", sub: "print", field: "contrast", lo: 0, hi: 100, k: 100, digits: 2, def: 0.35, tip: "How dark the groove reads", when: print)
        slider("prWobble", "Wobble", sub: "print", field: "wobble", lo: 0, hi: 100, k: 100, digits: 2, def: 0.3, tip: "Layer-to-layer unevenness", when: print)
        slider("prSeed", "Seed", sub: "print", field: "seed", lo: 0, hi: 50, k: 1, digits: 0, def: 0, tip: "Re-roll the wobble", when: print)
        // where the print sits (the web's _pbrPrintSet): a choice back at its default removes the key, so the record stays an older print's
        func pr(_ m: MatRecord) -> MatRecord? { m.sub("print") }
        add(PopupRow(label: "Top", tip: "Top faces: straight lines at 45°, or rings about the axis", when: print, items: ["lines45", "concentric"], titles: ["Lines", "Rings"],
                     read: { pr($0)?.string("top") == "concentric" ? "concentric" : "lines45" },
                     write: { m, s in Edit.setOrRemove(&m, "print", "top", s == "concentric" ? .string(s) : nil) }))
        add(PopupRow(label: "Bottom", tip: "The bed-side face: like the top, or smooth glossy glass", when: print,
                     items: ["", "glass"], titles: ["As top", "Glass"],
                     read: { pr($0)?.string("bottom") == "glass" ? "glass" : "" },
                     write: { m, s in Edit.setOrRemove(&m, "print", "bottom", s.isEmpty ? nil : .string(s)) }))
        add(PopupRow(label: "Layers", tip: "Flat layers, or a spiral rising one layer per turn", when: print,
                     items: ["", "spiral"], titles: ["Flat", "Spiral"],
                     read: { pr($0)?["spiral"]?.object != nil ? "spiral" : "" },
                     write: { m, s in Edit.setOrRemove(&m, "print", "spiral", s.isEmpty ? nil : .object(["sign": .number(1), "startDeg": .number(0)])) }))
        add(PopupRow(label: "Follows", tip: "Layers measured from the stage, or from the part’s foot", when: print,
                     items: ["", "part"], titles: ["Stage", "Part"],
                     read: { pr($0)?.string("anchor") == "part" ? "part" : "" },
                     write: { m, s in Edit.setOrRemove(&m, "print", "anchor", s.isEmpty ? nil : .string(s)) }))
        slider("prFirst", "First layer", sub: "print", field: "originMm", lo: 0, hi: 60, k: 100, digits: 2, def: 0, unit: "mm", tip: "The first layer’s height in millimeters; the rest count from its top", when: print)

        // MARBLE
        let marble: (MatRecord) -> Bool = { MatRecord.truthy($0["marble"]) }
        let structure: (MatRecord) -> String = { $0.sub("marble")?.string("structure") ?? "veined" }
        let breccia: (MatRecord) -> Bool = { marble($0) && structure($0) == "breccia" }
        let clasts: (MatRecord) -> Bool = { marble($0) && ["breccia", "speckled"].contains(structure($0)) }
        header("MARMO · marble", tip: "Stone by world position, no UVs", when: marble)
        add(PopupRow(label: "Structure", tip: "How the color is organized", when: marble, items: ["veined", "clouded", "breccia", "speckled", "uniform"],
                     read: structure, write: { m, s in Edit.set(&m, "marble", "structure", .string(s)) }))
        add(ColorRow(label: "Vein", tip: "Vein color", when: marble,
                     read: { $0.sub("marble")?.vec("vein") ?? [.number(0.5), .number(0.5), .number(0.5)] }, write: { m, c in Edit.set(&m, "marble", "vein", c) }))
        add(ColorRow(label: "Clast", tip: "The stone fragments in a breccia", when: breccia,
                     read: { $0.sub("marble")?.vec("clast") ?? $0.vec("base") }, write: { m, c in Edit.set(&m, "marble", "clast", c) }))
        slider("mVScale", "Vein scale", sub: "marble", field: "veinScale", lo: 0, hi: 1000, k: 100, digits: 2, def: 2.5, tip: "Vein frequency", when: marble)
        slider("mVCon", "Vein contrast", sub: "marble", field: "veinContrast", lo: 0, hi: 100, k: 100, digits: 2, def: 0.4, tip: "How sharp the veins read", when: marble)
        slider("mWarp", "Warp", sub: "marble", field: "warp", lo: 0, hi: 200, k: 100, digits: 2, def: 0.8, tip: "Folds the veins, rounds the clasts", when: marble)
        slider("mRedox", "Redox", sub: "marble", field: "redox", lo: 10, hi: 90, k: 100, digits: 2, def: 0.5, tip: "Reduced clasts against oxidized matrix", when: breccia)
        slider("mCScale", "Clast scale", sub: "marble", field: "clastScale", lo: 0, hi: 1400, k: 100, digits: 2, def: 3, tip: "Fragment size", when: clasts)
        slider("mCRand", "Roundness", sub: "marble", field: "clastRand", lo: 0, hi: 100, k: 100, digits: 2, def: 0.9, tip: "How irregular the fragments are", when: clasts)
        slider("mSpeck", "Speckle", sub: "marble", field: "speckle", lo: 0, hi: 100, k: 100, digits: 2, def: 0, tip: "Speckle density", when: clasts)
        slider("mHue", "Hue", sub: "marble", field: "hue", lo: -50, hi: 50, k: 100, digits: 2, def: 0, tip: "Rotate the whole palette", when: marble)
        slider("mSeed", "Seed", sub: "marble", field: "seed", lo: 0, hi: 50, k: 1, digits: 0, def: 0, tip: "Re-roll the stone", when: marble)

        // LABELS (the document drives them, not the record)
        let lr = LabelRow()
        add(lr); labelRow = lr
        // PAINT (scene-level as well: strokes land on whatever part is under the brush)
        let pr = PaintRow()
        add(pr); paintRow = pr
    }

    /// The web's inverted pitch slider: positions 5…400, pitch = (405 − pos) / 10, so left is finer.
    private func pitch(_ key: String, sub s: String, when: @escaping (MatRecord) -> Bool, tip t: String) {
        add(MatSlider(key: key, label: "Pitch", unit: "", posLo: 5, posHi: 400, digits: 1, tip: t, when: when,
                      toValue: { (405 - $0) / 10 }, toPos: { 405 - $0 * 10 },
                      read: { $0.sub(s)?.num("pitch", 18) ?? 18 }, write: { m, v in Edit.set(&m, s, "pitch", .number(v)) }))
    }
}

/// Record edits shared by the rows.
enum Edit {
    /// Writes m[key] or m[sub][key].
    static func set(_ m: inout MatRecord, _ sub: String?, _ key: String, _ v: JSONValue) {
        guard let sub else { m.fields[key] = v; return }
        var o = m.fields[sub]?.object ?? [:]
        o[key] = v
        m.fields[sub] = .object(o)
    }

    /// Writes m[sub][key], or removes it for nil.
    static func setOrRemove(_ m: inout MatRecord, _ sub: String, _ key: String, _ v: JSONValue?) {
        var o = m.fields[sub]?.object ?? [:]
        o[key] = v
        m.fields[sub] = .object(o)
    }

    /// _pbrGrainAxisAzElFromVec, or 0° / 90° for an unset (world-locked) axis.
    static func azEl(_ m: MatRecord) -> (az: Double, el: Double) {
        let a = m.vec("grainAxis") ?? []
        let v = (0 ..< 3).map { MatRecord.at(a, $0) }
        guard v.allSatisfy({ !$0.isNaN }), abs(v[0]) + abs(v[1]) + abs(v[2]) > 1e-6 else { return (0, 90) }
        let len = (v[0] * v[0] + v[1] * v[1] + v[2] * v[2]).squareRoot()
        let el = asin(max(-1, min(1, v[1] / len))) * 180 / .pi
        var az = atan2(v[2] / len, v[0] / len) * 180 / .pi
        if az < 0 { az += 360 }
        return (az.rounded(), el.rounded())
    }

    /// _pbrGrainAxisVecFromSliders.
    static func setAzEl(_ m: inout MatRecord, az: Double, el: Double) {
        let a = az * .pi / 180, e = el * .pi / 180
        let y = sin(e), r = cos(e)
        m.fields["grainAxis"] = .array([.number(r * cos(a)), .number(y), .number(r * sin(a))])
    }

    /// The web's color input: a linear triple shown as #rrggbb through a 2.2 gamma, and read back the same way.
    static func displayColor(_ a: [JSONValue]?) -> NSColor {
        let c = (0 ..< 3).map { i -> CGFloat in
            let v = a.map { MatRecord.at($0, i) } ?? 0.5
            return CGFloat((255 * pow(max(0, min(1, v.isNaN ? 0 : v)), 1 / 2.2)).rounded() / 255)
        }
        return NSColor(srgbRed: c[0], green: c[1], blue: c[2], alpha: 1)
    }
    static func linear(_ c: NSColor) -> JSONValue {
        let s = c.usingColorSpace(.sRGB) ?? c
        let b = [s.redComponent, s.greenComponent, s.blueComponent].map { (Double($0) * 255).rounded() }
        return .array(b.map { .number(pow($0 / 255, 2.2)) })
    }
}

/// A row of the sheet: refreshes from a record and hides when the record does not use it.
@MainActor
class EditorRow: NSView {
    weak var editor: MaterialEditor?
    let when: (MatRecord) -> Bool
    /// The RT_MAT_KINDS row this control belongs to; nil for rows no kind hides.
    var kindKey: String?
    init(when: @escaping (MatRecord) -> Bool) {
        self.when = when
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
    }
    required init?(coder: NSCoder) { fatalError() }
    func refresh(_ m: MatRecord) { isHidden = !when(m) || (kindKey.map { !(editor?.kindShows($0, m) ?? true) } ?? false) }
    func commit(_ change: (inout MatRecord) -> Void, final: Bool) {
        guard let e = editor else { return }
        var m = e.record
        change(&m)
        e.edited(m, final: final)
    }
    static func label(_ s: String) -> NSTextField {
        let l = NSTextField(labelWithString: s)
        l.font = .systemFont(ofSize: 11)
        l.textColor = .secondaryLabelColor
        l.translatesAutoresizingMaskIntoConstraints = false
        return l
    }
}

@MainActor
final class HeaderRow: EditorRow {
    let text: String
    init(_ text: String, tip t: String, when: @escaping (MatRecord) -> Bool) {
        self.text = text
        super.init(when: when)
        let l = NSTextField(labelWithString: text)
        l.font = .systemFont(ofSize: 9.5, weight: .semibold)
        l.textColor = .secondaryLabelColor
        l.translatesAutoresizingMaskIntoConstraints = false
        tip(l, t)
        addSubview(l)
        NSLayoutConstraint.activate([
            l.leadingAnchor.constraint(equalTo: leadingAnchor), l.topAnchor.constraint(equalTo: topAnchor, constant: 8),
            l.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
    }
    required init?(coder: NSCoder) { fatalError() }
}

/// One slider and one typed field. The slider holds integer positions; a drag is live and commits once at the
/// release. A typed value is clamped to the slider's range and stored as typed (the web's _matWire field).
@MainActor
final class MatSlider: EditorRow, NSTextFieldDelegate {
    let key: String
    let slider = TrackingSlider()
    let field = NSTextField()
    private let posLo: Double, posHi: Double, digits: Int
    let toValue: (Double) -> Double, toPos: (Double) -> Double
    private let read: (MatRecord) -> Double, write: (inout MatRecord, Double) -> Void

    init(key: String, label: String, unit: String, posLo: Double, posHi: Double, digits: Int, tip t: String, when: @escaping (MatRecord) -> Bool,
         toValue: @escaping (Double) -> Double, toPos: @escaping (Double) -> Double,
         read: @escaping (MatRecord) -> Double, write: @escaping (inout MatRecord, Double) -> Void) {
        self.key = key; self.posLo = posLo; self.posHi = posHi; self.digits = digits
        self.toValue = toValue; self.toPos = toPos; self.read = read; self.write = write
        super.init(when: when)
        let l = Self.label(label)
        field.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        field.alignment = .right
        field.controlSize = .small
        field.delegate = self
        field.target = self
        field.action = #selector(fieldCommitted)
        field.translatesAutoresizingMaskIntoConstraints = false
        let u = Self.label(unit)
        slider.minValue = posLo; slider.maxValue = posHi
        slider.isContinuous = true
        slider.controlSize = .small
        slider.target = self
        slider.action = #selector(slid)
        slider.onRelease = { [weak self] in self?.slide(final: true) }
        slider.translatesAutoresizingMaskIntoConstraints = false
        tip(slider, t); tip(field, t)
        for v in [l, field, u, slider] { addSubview(v) }
        // one line, as the web's #pbrPanel .rsl: label and value in a 122 pt column, the slider fills the rest
        l.font = .systemFont(ofSize: 10.5)
        l.lineBreakMode = .byTruncatingTail
        l.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        NSLayoutConstraint.activate([
            heightAnchor.constraint(greaterThanOrEqualToConstant: 22),
            l.leadingAnchor.constraint(equalTo: leadingAnchor), l.centerYAnchor.constraint(equalTo: centerYAnchor),
            l.trailingAnchor.constraint(lessThanOrEqualTo: field.leadingAnchor, constant: -3),
            u.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 122 - (unit.isEmpty ? 0 : (unit.count > 1 ? 18 : 9))),
            u.firstBaselineAnchor.constraint(equalTo: l.firstBaselineAnchor),
            u.widthAnchor.constraint(equalToConstant: unit.isEmpty ? 0 : (unit.count > 1 ? 18 : 9)),
            field.trailingAnchor.constraint(equalTo: u.leadingAnchor, constant: unit.isEmpty ? 0 : -1),
            field.centerYAnchor.constraint(equalTo: centerYAnchor), field.widthAnchor.constraint(equalToConstant: 44),
            slider.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 130), slider.trailingAnchor.constraint(equalTo: trailingAnchor),
            slider.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }
    required init?(coder: NSCoder) { fatalError() }

    private func text(_ v: Double) -> String { String(format: "%.\(digits)f", v) }
    var value: Double { editor.map { read($0.record) } ?? .nan }

    override func refresh(_ m: MatRecord) {
        super.refresh(m)
        let v = read(m)
        if !slider.isHeld { slider.doubleValue = toPos(v).rounded() }
        if field.currentEditor() == nil { field.stringValue = text(v) }
    }

    @objc private func slid() { slide(final: !slider.isHeld) }

    private func slide(final: Bool) {
        let p = max(posLo, min(posHi, slider.doubleValue.rounded()))
        let v = toValue(p)
        commit({ write(&$0, v) }, final: final)
    }

    @objc private func fieldCommitted() { type(field.stringValue) }

    func type(_ s: String) {
        guard let typed = Double(s.trimmingCharacters(in: .whitespaces)), typed.isFinite else {
            field.stringValue = text(value)   // text that is not a number keeps the current value
            return
        }
        let a = toValue(posLo), b = toValue(posHi)
        let v = max(min(a, b), min(max(a, b), typed))
        field.stringValue = text(v)
        commit({ write(&$0, v) }, final: true)
    }
}

@MainActor
final class ColorRow: EditorRow {
    let well = NSColorWell(style: .minimal)
    private let read: (MatRecord) -> [JSONValue]?, write: (inout MatRecord, JSONValue) -> Void
    init(label: String, tip t: String, when: @escaping (MatRecord) -> Bool, read: @escaping (MatRecord) -> [JSONValue]?,
         write: @escaping (inout MatRecord, JSONValue) -> Void) {
        self.read = read; self.write = write
        super.init(when: when)
        let l = Self.label(label)
        well.translatesAutoresizingMaskIntoConstraints = false
        well.target = self
        well.action = #selector(changed)
        tip(well, t)
        addSubview(l); addSubview(well)
        NSLayoutConstraint.activate([
            l.leadingAnchor.constraint(equalTo: leadingAnchor), l.centerYAnchor.constraint(equalTo: well.centerYAnchor),
            well.trailingAnchor.constraint(equalTo: trailingAnchor), well.topAnchor.constraint(equalTo: topAnchor),
            well.bottomAnchor.constraint(equalTo: bottomAnchor), well.widthAnchor.constraint(equalToConstant: 56),
            well.heightAnchor.constraint(equalToConstant: 20),
        ])
    }
    required init?(coder: NSCoder) { fatalError() }
    override func refresh(_ m: MatRecord) {
        super.refresh(m)
        well.color = Edit.displayColor(read(m))
    }
    @objc private func changed() {
        guard let e = editor else { return }
        var m = e.record
        write(&m, Edit.linear(well.color))
        e.colorEdited(m)
    }
}

@MainActor
final class CheckRow: EditorRow {
    let box: NSButton
    private let read: (MatRecord) -> Bool, write: (inout MatRecord, Bool) -> Void
    init(kindKey k: String? = nil, label: String, tip t: String, when: @escaping (MatRecord) -> Bool, read: @escaping (MatRecord) -> Bool,
         write: @escaping (inout MatRecord, Bool) -> Void) {
        self.read = read; self.write = write
        box = NSButton(checkboxWithTitle: label, target: nil, action: nil)
        super.init(when: when)
        kindKey = k
        box.font = .systemFont(ofSize: 11)
        box.controlSize = .small
        box.target = self
        box.action = #selector(toggled)
        box.translatesAutoresizingMaskIntoConstraints = false
        tip(box, t)
        addSubview(box)
        NSLayoutConstraint.activate([
            box.leadingAnchor.constraint(equalTo: leadingAnchor), box.topAnchor.constraint(equalTo: topAnchor), box.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
    }
    required init?(coder: NSCoder) { fatalError() }
    override func refresh(_ m: MatRecord) { super.refresh(m); box.state = read(m) ? .on : .off }
    @objc private func toggled() { let on = box.state == .on; commit({ write(&$0, on) }, final: true) }
}

@MainActor
final class PopupRow: EditorRow {
    let popup = NSPopUpButton()
    private let items: [String]
    private let read: (MatRecord) -> String, write: (inout MatRecord, String) -> Void
    init(label: String, tip t: String, when: @escaping (MatRecord) -> Bool, items: [String], titles: [String]? = nil,
         read: @escaping (MatRecord) -> String, write: @escaping (inout MatRecord, String) -> Void) {
        self.items = items; self.read = read; self.write = write
        super.init(when: when)
        let l = Self.label(label)
        popup.controlSize = .small
        popup.font = .systemFont(ofSize: 11)
        popup.addItems(withTitles: titles ?? items)
        popup.target = self
        popup.action = #selector(picked)
        popup.translatesAutoresizingMaskIntoConstraints = false
        tip(popup, t)
        addSubview(l); addSubview(popup)
        NSLayoutConstraint.activate([
            l.leadingAnchor.constraint(equalTo: leadingAnchor), l.centerYAnchor.constraint(equalTo: popup.centerYAnchor),
            popup.trailingAnchor.constraint(equalTo: trailingAnchor), popup.topAnchor.constraint(equalTo: topAnchor),
            popup.bottomAnchor.constraint(equalTo: bottomAnchor), popup.widthAnchor.constraint(equalToConstant: 120),
        ])
    }
    required init?(coder: NSCoder) { fatalError() }
    override func refresh(_ m: MatRecord) { super.refresh(m); popup.selectItem(at: items.firstIndex(of: read(m)) ?? 0) }
    @objc private func picked() {
        let i = popup.indexOfSelectedItem
        guard i >= 0, i < items.count else { return }
        commit({ write(&$0, items[i]) }, final: true)
    }
}

/// Grain axis: its state, ⊙ Set from view (the view direction) and ✕ Clear (world-locked).
@MainActor
final class GrainAxisRow: EditorRow {
    private let state = NSTextField(labelWithString: "")
    init() {
        super.init(when: { _ in true })
        let l = NSTextField(labelWithString: "GRAIN AXIS")
        l.font = .systemFont(ofSize: 9.5, weight: .semibold); l.textColor = .secondaryLabelColor
        l.translatesAutoresizingMaskIntoConstraints = false
        state.font = .systemFont(ofSize: 11)
        state.translatesAutoresizingMaskIntoConstraints = false
        let set = NSButton(title: "Set from view", target: self, action: #selector(setFromView))
        let clear = NSButton(title: "Clear", target: self, action: #selector(clearAxis))
        for b in [set, clear] { b.bezelStyle = .push; b.controlSize = .small; b.font = .systemFont(ofSize: 11); b.translatesAutoresizingMaskIntoConstraints = false }
        tip(set, "The view direction becomes the grain axis")
        tip(clear, "Back to world-locked")
        tip(l, "A direction for Aniso, Woven threads and print layers")
        for v in [l, state, set, clear] as [NSView] { addSubview(v) }
        NSLayoutConstraint.activate([
            l.leadingAnchor.constraint(equalTo: leadingAnchor), l.topAnchor.constraint(equalTo: topAnchor, constant: 8),
            state.leadingAnchor.constraint(equalTo: l.trailingAnchor, constant: 6), state.firstBaselineAnchor.constraint(equalTo: l.firstBaselineAnchor),
            set.leadingAnchor.constraint(equalTo: leadingAnchor), set.topAnchor.constraint(equalTo: l.bottomAnchor, constant: 4),
            clear.leadingAnchor.constraint(equalTo: set.trailingAnchor, constant: 6), clear.centerYAnchor.constraint(equalTo: set.centerYAnchor),
            set.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
    }
    required init?(coder: NSCoder) { fatalError() }
    override func refresh(_ m: MatRecord) {
        super.refresh(m)
        let a = m.vec("grainAxis") ?? []
        let set = a.count >= 3 && (0 ..< 3).map { abs(MatRecord.at(a, $0)) }.reduce(0, +) > 1e-6
        state.stringValue = set ? "set" : "world-locked"
    }
    @objc private func setFromView() {
        guard let d = editor?.viewDirection?() else { return }
        commit({ $0.fields["grainAxis"] = .array([.number(d.x), .number(d.y), .number(d.z)]) }, final: true)
    }
    @objc private func clearAxis() { commit({ $0.fields["grainAxis"] = .array([.number(0), .number(0), .number(0)]) }, final: true) }
}

/// Pattern: one popup naming the material's procedural pattern (None, or one of the six). Choosing one replaces
/// whatever pattern the record carries (one at a time, as the library's rows carry them) with the web's rtAdd*
/// defaults; None takes it off. Each choice is one undo step. Hidden on a medium that carries no pattern, since a
/// volume replaces the surface; shown on one that does, so the pattern can still come off.
@MainActor
final class PatternRow: EditorRow {
    let popup = NSPopUpButton()
    static let kinds = ["marble", "woven", "grain", "grid", "mottle", "print"]
    static let titles = ["None", "Marble", "Woven", "Grain", "Grid", "Mottle", "3D print"]
    /// The Bump each pattern's add raises an unbumped material to.
    static let seededBump: [String: Double] = ["woven": 0.4, "grain": 0.4, "grid": 0.35, "print": 0.55]
    init() {
        super.init(when: { m in !MatRecord.truthy(m["medium"]) || PatternRow.current(m) != nil })
        let l = Self.label("Pattern")
        popup.controlSize = .small
        popup.font = .systemFont(ofSize: 11)
        popup.addItems(withTitles: Self.titles)
        popup.target = self
        popup.action = #selector(picked)
        popup.identifier = NSUserInterfaceItemIdentifier("pattern")
        popup.translatesAutoresizingMaskIntoConstraints = false
        tip(popup, "A procedural pattern on this material; None removes it")
        tip(l, "Marble, Woven, Grain, Grid, Mottle or 3D print layers")
        addSubview(l); addSubview(popup)
        NSLayoutConstraint.activate([
            l.leadingAnchor.constraint(equalTo: leadingAnchor), l.centerYAnchor.constraint(equalTo: popup.centerYAnchor),
            popup.trailingAnchor.constraint(equalTo: trailingAnchor), popup.topAnchor.constraint(equalTo: topAnchor, constant: 4),
            popup.bottomAnchor.constraint(equalTo: bottomAnchor), popup.widthAnchor.constraint(equalToConstant: 120),
        ])
    }
    required init?(coder: NSCoder) { fatalError() }
    /// The pattern the record carries, nil for none.
    static func current(_ m: MatRecord) -> String? { kinds.first { MatRecord.truthy(m[$0]) } }
    override func refresh(_ m: MatRecord) {
        super.refresh(m)
        popup.selectItem(at: Self.current(m).flatMap { Self.kinds.firstIndex(of: $0) }.map { $0 + 1 } ?? 0)
    }
    @objc private func picked() {
        let i = popup.indexOfSelectedItem
        guard i >= 0, i <= Self.kinds.count, let e = editor else { return }
        let kind: String? = i == 0 ? nil : Self.kinds[i - 1]
        guard kind != Self.current(e.record) else { return }
        let base = e.kindBase
        commit({ Self.choose(kind, on: &$0, base: base) }, final: true)
    }

    /// Takes off every pattern the record carries, then adds `kind` (nil leaves none). A Bump still at the value the
    /// removed pattern's add seeded goes back to the library row's own (0 when it has none) before the new one seeds.
    static func choose(_ kind: String?, on m: inout MatRecord, base: MatRecord?) {
        if kind == nil && Document.mutated("patternNoneKeeps") { return }
        for k in kinds where MatRecord.truthy(m[k]) {
            if let seeded = seededBump[k], m.or("bump", 0) == seeded {
                let own = base?.or("bump", 0) ?? 0
                m.fields["bump"] = own > 0 ? .number(own) : nil
            }
            m.fields[k] = nil
        }
        if let kind { add(kind, to: &m) }
    }

    /// rtAddPattern, rtAddWoven, rtAddGrain, rtAddGrid, rtAddMottle, rtAddPrint.
    static func add(_ kind: String, to m: inout MatRecord) {
        let b = m.vec("base") ?? [.number(0.5), .number(0.5), .number(0.5)]
        let base = (0 ..< 3).map { MatRecord.at(b, $0) }
        func arr(_ f: (Double) -> Double) -> JSONValue { .array(base.map { .number(f($0)) }) }
        let seed = JSONValue.number(Double(Int.random(in: 0 ..< 50)))
        func bumpAtLeast(_ v: Double) { if !(m.or("bump", 0) > 0) { m.fields["bump"] = .number(v) } }
        switch kind {
        case "marble":
            m.fields["marble"] = .object(["structure": .string("veined"), "vein": arr { min(1, $0 * 1.3 + 0.12) }, "clast": arr { $0 },
                                          "veinScale": .number(2.5), "veinContrast": .number(0.4), "warp": .number(0.8), "redox": .number(0.5),
                                          "speckle": .number(0), "clastScale": .number(3), "clastRand": .number(0.9), "hue": .number(0), "seed": seed])
        case "woven":
            m.fields["woven"] = .object(["thread2": arr { min(1, $0 * 0.75 + 0.05) }, "pitch": .number(18), "contrast": .number(0.3),
                                         "irregular": .number(0.3), "hue": .number(0), "seed": seed])
            bumpAtLeast(0.4)
        case "grain":
            m.fields["grain"] = .object(["ringCol": arr { max(0, $0 * 0.4) }, "scale": .number(2.5), "contrast": .number(0.5),
                                         "fiber": .number(0.8), "hue": .number(0), "seed": seed])
            bumpAtLeast(0.4)
        case "grid":
            m.fields["grid"] = .object(["shape": .string("square"), "barCol": arr { max(0, $0 * 0.3) }, "pitch": .number(18),
                                        "thickness": .number(0.5), "hue": .number(0), "seed": seed])
            bumpAtLeast(0.35)
        case "mottle":
            let lum = (base[0] + base[1] + base[2]) / 3
            m.fields["mottle"] = .object(["tone2": arr { max(0, min(1, $0 + (lum < 0.5 ? 0.22 : -0.18))) },
                                          "tone3": arr { max(0, min(1, $0 + (lum < 0.5 ? -0.03 : -0.35))) },
                                          "scale": .number(2.5), "irregular": .number(0.8), "seed": seed])
        default:
            m.fields["print"] = .object(["process": .string("fdm"), "layerMm": .number(0.2), "lineMm": .number(0.42), "contrast": .number(0.45),
                                         "wobble": .number(0.3), "seed": seed])
            bumpAtLeast(0.55)
        }
    }
}

/// Image (or one of its maps): thumbnail, Choose… (the picture's name once one is on), and ✕ to take it off. ✕ takes
/// off only its own picture; the last one off takes `tex` with it.
@MainActor
final class ImageRow: EditorRow {
    let slot: MapSlot
    let thumb = NSImageView()
    let choose = NSButton(title: "Choose…", target: nil, action: nil)
    let clear = NSButton(title: "✕", target: nil, action: nil)
    init(_ slot: MapSlot = .image, when: @escaping (MatRecord) -> Bool = { _ in true }) {
        self.slot = slot
        super.init(when: when)
        let l = Self.label(slot == .image ? "Image" : slot == .rough ? "Rough map" : "Normal map")
        thumb.imageScaling = .scaleProportionallyUpOrDown
        thumb.wantsLayer = true; thumb.layer?.cornerRadius = 5; thumb.layer?.masksToBounds = true
        for b in [choose, clear] { b.bezelStyle = .push; b.controlSize = .small; b.font = .systemFont(ofSize: 11); b.target = self }
        choose.action = #selector(chooseClicked); clear.action = #selector(clearClicked)
        choose.identifier = NSUserInterfaceItemIdentifier(slot.rawValue + "Choose"); clear.identifier = NSUserInterfaceItemIdentifier(slot.rawValue + "Clear")
        choose.lineBreakMode = .byTruncatingMiddle
        switch slot {
        case .image: tip(choose, "A picture on this material, or drop one on the part"); tip(clear, "Remove the image")
        case .rough: tip(choose, "Light is rough, dark is glossy"); tip(clear, "Remove the roughness map")
        case .normal: tip(choose, "Fine relief from a tangent-space normal map"); tip(clear, "Remove the normal map")
        }
        for v in [l, thumb, choose, clear] as [NSView] { v.translatesAutoresizingMaskIntoConstraints = false; addSubview(v) }
        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 26),
            l.leadingAnchor.constraint(equalTo: leadingAnchor), l.centerYAnchor.constraint(equalTo: centerYAnchor),
            thumb.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 96), thumb.centerYAnchor.constraint(equalTo: centerYAnchor),
            thumb.widthAnchor.constraint(equalToConstant: 26), thumb.heightAnchor.constraint(equalToConstant: 26),
            choose.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 126), choose.centerYAnchor.constraint(equalTo: centerYAnchor),
            choose.trailingAnchor.constraint(equalTo: clear.leadingAnchor, constant: -2),
            clear.trailingAnchor.constraint(equalTo: trailingAnchor), clear.centerYAnchor.constraint(equalTo: centerYAnchor),
            clear.widthAnchor.constraint(equalToConstant: 32),
        ])
    }
    required init?(coder: NSCoder) { fatalError() }
    override func refresh(_ m: MatRecord) {
        super.refresh(m)
        let e = m.sub("tex")?.string(slot.key).flatMap { editor?.imageInfo?($0) }
        thumb.isHidden = e == nil; thumb.image = e?.thumb
        choose.title = e.map { $0.name.count > 14 ? String($0.name.prefix(13)) + "…" : $0.name } ?? "Choose…"
        clear.isHidden = e == nil
    }
    @objc private func chooseClicked() { editor?.onChooseImage?(slot.rawValue) }
    @objc private func clearClicked() {
        let slot = slot
        commit({ m in
            guard var t = m.sub("tex")?.fields else { return }
            t[slot.key] = nil
            if slot == .rough { t["metal"] = nil }
            m.fields["tex"] = ["id", "rough", "normal"].contains { t[$0] != nil } ? .object(t) : nil
        }, final: true)
    }
}

/// LABELS (the web's #rtLabelAdd / #rtLabelPanel): + Label… puts a picture on this part; the selected label's
/// Projection, Finish, Size, Opacity, Rotation, Click to place and ✕ show once one on this part is selected.
@MainActor
final class LabelRow: EditorRow {
    var onAdd: (() -> Void)?, onProj: ((Int) -> Void)?, onFinish: ((Int) -> Void)?
    var onSize: ((Double, Bool) -> Void)?, onOpacity: ((Double, Bool) -> Void)?, onRotation: ((Double, Bool) -> Void)?
    var onPick: (() -> Void)?, onRemove: (() -> Void)?
    var onVideo: (() -> Void)?, onRound: ((Bool) -> Void)?, onLoop: ((Bool) -> Void)?
    var onGlow: ((Double, Bool) -> Void)?, onOffset: ((Double, Bool) -> Void)?
    var onPixels: ((Double, Bool) -> Void)?, onStripe: ((Double, Bool) -> Void)?
    var onMode: ((Int) -> Void)?, onMoment: ((Double, Bool) -> Void)?, onFrame: ((Int) -> Void)?, onRate: ((Double, Bool) -> Void)?
    var onChapter: ((Int) -> Void)?, onKey: (() -> Void)?, onKeyRemove: ((Int) -> Void)?, onKeysClear: (() -> Void)?
    let add = NSButton(title: "+ Label…", target: nil, action: nil)
    let name = NSTextField(labelWithString: "")
    let proj = NSSegmentedControl(labels: ["Planar", "Cylinder", "UV", "Box"], trackingMode: .selectOne, target: nil, action: nil)
    let finish = NSSegmentedControl(labels: ["Printed", "Foil", "Etched", "Embossed"], trackingMode: .selectOne, target: nil, action: nil)
    let size = SliderRow(title: "Size", unit: "%", lo: 5, hi: 240, k: 1, digits: 0, tip: "How big the label is on the part")
    let opacity = SliderRow(title: "Opacity", unit: "%", lo: 0, hi: 100, k: 1, digits: 0, tip: "Label opacity over the material")
    let rotation = SliderRow(title: "Rotation", unit: "°", lo: -180, hi: 180, k: 1, digits: 0, tip: "Turn the label on the surface")
    let glow = SliderRow(title: "Glow", unit: "", lo: 0, hi: 20, k: 10, digits: 1, tip: "Lights the surface like a backlit screen; 0 is off")
    let offset = SliderRow(title: "Offset", unit: "s", lo: -30, hi: 120, k: 10, digits: 1, tip: "Where on the clock the video starts")
    let mode = NSSegmentedControl(labels: ["Follow", "Keyed"], trackingMode: .selectOne, target: nil, action: nil)
    let moment = SliderRow(title: "Time", unit: "s", lo: 0, hi: 60, k: 100, digits: 2, tip: "Which moment of the video shows")
    let frameField = NSTextField()
    let rate = SliderRow(title: "Rate", unit: "×", lo: 0.1, hi: 4, k: 100, digits: 2, tip: "How fast the video runs against the clock")
    let chapters = NSPopUpButton(frame: .zero, pullsDown: true)
    let keyBtn = NSButton(title: "◆", target: nil, action: nil)
    let keysPop = NSPopUpButton(frame: .zero, pullsDown: true)
    private var chapterCount = 0
    let pixels = SliderRow(title: "Pixels", unit: "", lo: 0, hi: 720, k: 1, digits: 0, tip: "Pixels across the screen look; 0 is smooth")
    let stripe = SliderRow(title: "Stripe", unit: "%", lo: 0, hi: 100, k: 1, digits: 0, tip: "RGB subpixel stripes, seen in close-ups")
    let video = NSButton(title: "Video…", target: nil, action: nil)
    let round = NSButton(title: "◯", target: nil, action: nil)
    let loop = NSButton(title: "↻", target: nil, action: nil)
    let pick = NSButton(title: "Click to place", target: nil, action: nil)
    let remove = NSButton(title: "✕", target: nil, action: nil)
    private let panel = NSStackView()
    private var videoViews: [NSView] = []

    init() {
        super.init(when: { _ in true })
        let head = NSTextField(labelWithString: "LABELS")
        head.font = .systemFont(ofSize: 9.5, weight: .semibold); head.textColor = .secondaryLabelColor
        tip(head, "Pictures on this part: logos, marks, labels")
        for b in [add, pick, remove, video, round, loop] { b.bezelStyle = .push; b.controlSize = .small; b.font = .systemFont(ofSize: 11); b.target = self }
        add.action = #selector(addClicked); pick.action = #selector(pickClicked); remove.action = #selector(removeClicked)
        video.action = #selector(videoClicked); round.action = #selector(roundClicked); loop.action = #selector(loopClicked)
        pick.setButtonType(.pushOnPushOff); round.setButtonType(.pushOnPushOff); loop.setButtonType(.pushOnPushOff)
        for (c, a) in [(proj, #selector(projPicked)), (finish, #selector(finishPicked))] {
            c.controlSize = .small; c.font = .systemFont(ofSize: 10.5); c.target = self; c.action = a; c.selectedSegment = 0
            c.segmentDistribution = .fillEqually
        }
        name.font = .systemFont(ofSize: 11); name.textColor = .secondaryLabelColor; name.lineBreakMode = .byTruncatingMiddle
        name.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        size.onChange = { [weak self] v, f in self?.onSize?(v, f) }
        opacity.onChange = { [weak self] v, f in self?.onOpacity?(v, f) }
        rotation.onChange = { [weak self] v, f in self?.onRotation?(v, f) }
        glow.onChange = { [weak self] v, f in self?.onGlow?(v, f) }
        pixels.fieldHi = 4095
        pixels.onChange = { [weak self] v, f in self?.onPixels?(v, f) }
        stripe.onChange = { [weak self] v, f in self?.onStripe?(v, f) }
        moment.onChange = { [weak self] v, f in self?.onMoment?(v, f) }
        rate.onChange = { [weak self] v, f in self?.onRate?(v, f) }
        mode.controlSize = .small; mode.font = .systemFont(ofSize: 10.5); mode.target = self; mode.action = #selector(modePicked)
        mode.segmentDistribution = .fillEqually; mode.selectedSegment = 0
        frameField.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular); frameField.controlSize = .small; frameField.alignment = .right
        frameField.target = self; frameField.action = #selector(frameEntered); frameField.placeholderString = "frame"
        for p in [chapters, keysPop] { p.controlSize = .small; p.font = .systemFont(ofSize: 11); p.target = self }
        chapters.action = #selector(chapterPicked); keysPop.action = #selector(keyPicked)
        keyBtn.bezelStyle = .push; keyBtn.controlSize = .small; keyBtn.font = .systemFont(ofSize: 11); keyBtn.target = self; keyBtn.action = #selector(keyClicked)
        tip(mode, "Follow runs with the clock; Keyed sets time by keys")
        tip(frameField, "Frame number"); tip(chapters, "Jump to a named moment"); tip(keyBtn, "Key the video's time here, at the clock's time")
        tip(keysPop, "The keys; pick one to remove it")
        offset.onChange = { [weak self] v, f in self?.onOffset?(v, f) }
        tip(video, "A video for this label"); tip(round, "Crop the picture to a circle"); tip(loop, "Play the video round and round")
        tip(add, "A PNG, JPG, SVG or video on this part")
        tip(proj, "How the picture reaches the surface"); tip(finish, "What the label is made of")
        tip(pick, "Click the part where the label goes"); tip(remove, "Remove this label")
        let actions = NSView()
        for v in [pick, remove] as [NSView] { v.translatesAutoresizingMaskIntoConstraints = false; actions.addSubview(v) }
        let marks = NSView()
        for v in [video, round, loop] as [NSView] { v.translatesAutoresizingMaskIntoConstraints = false; marks.addSubview(v) }
        marks.setContentHuggingPriority(.required, for: .vertical)
        NSLayoutConstraint.activate([
            marks.heightAnchor.constraint(equalToConstant: 26),
            video.leadingAnchor.constraint(equalTo: marks.leadingAnchor), video.centerYAnchor.constraint(equalTo: marks.centerYAnchor),
            round.leadingAnchor.constraint(equalTo: video.trailingAnchor, constant: 2), round.centerYAnchor.constraint(equalTo: marks.centerYAnchor),
            round.widthAnchor.constraint(equalToConstant: 34),
            loop.leadingAnchor.constraint(equalTo: round.trailingAnchor, constant: 2), loop.centerYAnchor.constraint(equalTo: marks.centerYAnchor),
            loop.widthAnchor.constraint(equalToConstant: 34),
        ])
        panel.orientation = .vertical; panel.alignment = .leading; panel.spacing = 5
        let when = NSView()
        for v in [chapters, keyBtn, keysPop, frameField] as [NSView] { v.translatesAutoresizingMaskIntoConstraints = false; when.addSubview(v) }
        NSLayoutConstraint.activate([
            when.heightAnchor.constraint(equalToConstant: 26),
            chapters.leadingAnchor.constraint(equalTo: when.leadingAnchor), chapters.centerYAnchor.constraint(equalTo: when.centerYAnchor), chapters.widthAnchor.constraint(equalToConstant: 52),
            keyBtn.leadingAnchor.constraint(equalTo: chapters.trailingAnchor, constant: 4), keyBtn.centerYAnchor.constraint(equalTo: when.centerYAnchor), keyBtn.widthAnchor.constraint(equalToConstant: 34),
            keysPop.leadingAnchor.constraint(equalTo: keyBtn.trailingAnchor, constant: 2), keysPop.centerYAnchor.constraint(equalTo: when.centerYAnchor), keysPop.widthAnchor.constraint(equalToConstant: 52),
            frameField.trailingAnchor.constraint(equalTo: when.trailingAnchor), frameField.centerYAnchor.constraint(equalTo: when.centerYAnchor), frameField.widthAnchor.constraint(equalToConstant: 56),
        ])
        videoViews = [mode, moment, when, rate]
        for v in [name, proj, finish, size, opacity, rotation, glow, pixels, stripe, marks, mode, moment, when, rate, offset, actions] as [NSView] {
            v.translatesAutoresizingMaskIntoConstraints = false
            panel.addArrangedSubview(v)
            v.widthAnchor.constraint(equalTo: panel.widthAnchor).isActive = true
        }
        for v in [head, add, panel] as [NSView] { v.translatesAutoresizingMaskIntoConstraints = false; addSubview(v) }
        NSLayoutConstraint.activate([
            head.leadingAnchor.constraint(equalTo: leadingAnchor), head.topAnchor.constraint(equalTo: topAnchor, constant: 8),
            add.leadingAnchor.constraint(equalTo: leadingAnchor), add.trailingAnchor.constraint(equalTo: trailingAnchor),
            add.topAnchor.constraint(equalTo: head.bottomAnchor, constant: 4),
            panel.leadingAnchor.constraint(equalTo: leadingAnchor), panel.trailingAnchor.constraint(equalTo: trailingAnchor),
            panel.topAnchor.constraint(equalTo: add.bottomAnchor, constant: 5), panel.bottomAnchor.constraint(equalTo: bottomAnchor),
            actions.heightAnchor.constraint(equalToConstant: 26),
            pick.leadingAnchor.constraint(equalTo: actions.leadingAnchor), pick.centerYAnchor.constraint(equalTo: actions.centerYAnchor),
            pick.trailingAnchor.constraint(equalTo: remove.leadingAnchor, constant: -2),
            remove.trailingAnchor.constraint(equalTo: actions.trailingAnchor), remove.centerYAnchor.constraint(equalTo: actions.centerYAnchor),
            remove.widthAnchor.constraint(equalToConstant: 32),
        ])
        panel.isHidden = true
    }
    required init?(coder: NSCoder) { fatalError() }

    /// The panel shows the selected label when it is on this part (nil hides it).
    func show(_ L: Label?, armed: Bool) {
        panel.isHidden = L == nil
        guard let L else { pick.state = .off; pick.title = "Click to place"; return }
        name.stringValue = L.name
        proj.selectedSegment = Label.Projection.allCases.firstIndex(of: L.proj) ?? 0
        finish.selectedSegment = Label.Finish.allCases.firstIndex(of: L.finish) ?? 0
        let span = L.proj == .uv ? 1 : L.span
        size.show((L.size / max(span, 1e-9) * 200).rounded()); opacity.show((L.opacity * 100).rounded()); rotation.show(L.rot.rounded())
        glow.show(L.emissive)
        pixels.show(Double(L.pixels)); stripe.show((L.stripe * 100).rounded())
        round.state = L.round ? .on : .off
        let hasVideo = L.video != nil
        let keyed = L.video?.mode == .keyed
        loop.isHidden = !hasVideo || keyed; offset.isHidden = !hasVideo || keyed; rate.isHidden = !hasVideo || keyed
        for v in videoViews where v !== rate { v.isHidden = !hasVideo }
        loop.state = L.video?.loop ?? true ? .on : .off
        offset.show(L.video?.offset ?? 0)
        rate.show(abs(L.video?.rate ?? 1))
        mode.selectedSegment = keyed ? 1 : 0
        video.title = hasVideo ? "Video ✓" : "Video…"
        pick.state = armed ? .on : .off
        pick.title = armed ? "Click the part…" : "Click to place"
    }
    var panelShown: Bool { !panel.isHidden }

    @objc private func addClicked() { onAdd?() }
    @objc private func projPicked() { onProj?(proj.selectedSegment) }
    @objc private func finishPicked() { onFinish?(finish.selectedSegment) }
    @objc private func pickClicked() { onPick?() }
    @objc private func removeClicked() { onRemove?() }
    /// The moment shown (clip seconds), the clip's length and frame rate, its chapters, and the keys, as the panel reads them.
    func showMoment(_ sec: Double, length: Double, fps: Double, chapters list: [String], keys: [String]) {
        moment.setTop(max(0.1, length)); moment.show(sec)
        if frameField.currentEditor() == nil { frameField.stringValue = String(Int((sec * fps + 1e-6).rounded(.down))) }
        if chapterCount != list.count || chapters.itemTitles.dropFirst().map({ $0 }) != list {
            chapters.removeAllItems(); chapters.addItem(withTitle: "☰"); for n in list { chapters.addItem(withTitle: n) }
            chapterCount = list.count
        }
        chapters.isHidden = list.isEmpty
        keysPop.removeAllItems(); keysPop.addItem(withTitle: "Keys \(keys.count)")
        for k in keys { keysPop.addItem(withTitle: "✕ " + k) }
        if !keys.isEmpty { keysPop.menu?.addItem(.separator()); keysPop.addItem(withTitle: "Clear all") }
        keysPop.isHidden = keys.isEmpty
    }
    @objc private func modePicked() { onMode?(mode.selectedSegment) }
    @objc private func frameEntered() { if let n = Int(frameField.stringValue.trimmingCharacters(in: .whitespaces)) { onFrame?(n) } }
    @objc private func chapterPicked() { let i = chapters.indexOfSelectedItem - 1; if i >= 0 { onChapter?(i) } }
    @objc private func keyClicked() { onKey?() }
    @objc private func keyPicked() {
        let i = keysPop.indexOfSelectedItem
        guard i >= 1 else { return }
        if keysPop.selectedItem?.title == "Clear all" { onKeysClear?() } else { onKeyRemove?(i - 1) }
    }
    @objc private func videoClicked() { onVideo?() }
    @objc private func roundClicked() { onRound?(round.state == .on) }
    @objc private func loopClicked() { onLoop?(loop.state == .on) }
}

/// Mapping: UV (the model's own layout, off on a part without UVs) or Box (projected from the sides), and Flip,
/// which turns the picture over top to bottom in UV mode.
@MainActor
final class MappingRow: EditorRow {
    let seg = NSSegmentedControl(labels: ["UV", "Box"], trackingMode: .selectOne, target: nil, action: nil)
    let flip = NSButton(title: "Flip", target: nil, action: nil)
    override init(when: @escaping (MatRecord) -> Bool) {
        super.init(when: when)
        let l = Self.label("Mapping")
        seg.controlSize = .small; seg.font = .systemFont(ofSize: 11); seg.target = self; seg.action = #selector(picked)
        seg.identifier = NSUserInterfaceItemIdentifier("imageMapping")
        flip.setButtonType(.pushOnPushOff); flip.bezelStyle = .push; flip.controlSize = .small; flip.font = .systemFont(ofSize: 11)
        flip.target = self; flip.action = #selector(flipped); flip.identifier = NSUserInterfaceItemIdentifier("imageFlip")
        tip(seg, "UV: the model's own layout · Box: projected from the sides"); tip(flip, "Turn the picture over top to bottom")
        for v in [l, seg, flip] as [NSView] { v.translatesAutoresizingMaskIntoConstraints = false; addSubview(v) }
        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 24),
            l.leadingAnchor.constraint(equalTo: leadingAnchor), l.centerYAnchor.constraint(equalTo: centerYAnchor),
            seg.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 126), seg.centerYAnchor.constraint(equalTo: centerYAnchor),
            seg.trailingAnchor.constraint(equalTo: flip.leadingAnchor, constant: -6),
            flip.trailingAnchor.constraint(equalTo: trailingAnchor), flip.centerYAnchor.constraint(equalTo: centerYAnchor),
            flip.widthAnchor.constraint(equalToConstant: 52),
        ])
    }
    required init?(coder: NSCoder) { fatalError() }
    private var hasUV: Bool { editor?.partHasUV?() ?? false }
    override func refresh(_ m: MatRecord) {
        super.refresh(m)
        let t = m.sub("tex"), uv = hasUV && t?.string("mode") != "box"
        seg.setEnabled(hasUV, forSegment: 0)
        seg.selectedSegment = uv ? 0 : 1
        flip.isEnabled = uv
        flip.state = uv && (t.map { MatRecord.truthy($0["flip"]) } ?? false) ? .on : .off
    }
    @objc private func picked() {
        let mode = seg.selectedSegment == 0 && hasUV ? "uv" : "box"
        commit({ Edit.set(&$0, "tex", "mode", .string(mode)) }, final: true)
    }
    @objc private func flipped() {
        if Document.mutated("imageFlipIgnored") { refresh(editor?.record ?? MatRecord(fields: [:])); return }
        let on = !(editor?.record.sub("tex").map { MatRecord.truthy($0["flip"]) } ?? false)
        commit({ Edit.set(&$0, "tex", "flip", .bool(on)) }, final: true)
    }
}
