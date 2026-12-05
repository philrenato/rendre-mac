import AppKit
import RendreDoc
import RendreScene

/// SCENE's Model size row: the shown model's long edge in real units (one log slider, 1 mm to 10 m, and one field), the
/// unit it is shown in (mm · cm · in, kept per person, display only), and one line naming where the scale came from.
/// A committed size sets the scene's mm per unit (one undo step, saved in the file); print layers, Measure, the
/// manifest's volume and the GLB's units all read that factor.
@MainActor
final class SceneSizeRow: NSView, NSTextFieldDelegate {
    static let unitKey = "sceneUnit"
    static let units: [(id: String, mm: Double)] = [("mm", 1), ("cm", 10), ("in", 25.4)]
    /// Slider positions: mm = 10^(p / 250), p 0…1000.
    static let steps = 1000.0, perDecade = 250.0

    /// A size committed, in mm.
    var onCommit: ((Double) -> Void)?
    let slider = TrackingSlider()
    let field = NSTextField()
    let unitPopup = NSPopUpButton(frame: .zero, pullsDown: false)
    let source = NSTextField(labelWithString: "")
    let label = NSTextField(labelWithString: "Model size")
    private(set) var shownMM: Double?
    private lazy var fieldWidth = field.widthAnchor.constraint(equalToConstant: 50)

    var unit: (id: String, mm: Double) {
        let id = TestScript.path == nil ? UserDefaults.standard.string(forKey: Self.unitKey) ?? "mm" : (Self.scriptUnit ?? "mm")
        return Self.units.first { $0.id == id } ?? Self.units[0]
    }
    /// A script run's unit (Preferences are not touched by gates).
    static var scriptUnit: String?

    init() {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        label.font = .systemFont(ofSize: 11); label.textColor = .secondaryLabelColor
        field.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        field.alignment = .right; field.controlSize = .small
        field.delegate = self; field.target = self; field.action = #selector(fieldCommitted)
        unitPopup.addItems(withTitles: Self.units.map(\.id))
        unitPopup.controlSize = .mini; unitPopup.font = .systemFont(ofSize: 10); unitPopup.isBordered = false
        unitPopup.target = self; unitPopup.action = #selector(unitPicked)
        slider.minValue = 0; slider.maxValue = Self.steps; slider.isContinuous = true; slider.controlSize = .small
        slider.target = self; slider.action = #selector(slid)
        slider.onRelease = { [weak self] in guard let self else { return }; self.commit(Self.mm(self.slider.doubleValue)) }
        source.font = .systemFont(ofSize: 10); source.textColor = .tertiaryLabelColor; source.lineBreakMode = .byTruncatingTail
        source.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        tip(slider, "The model's long edge; sets its real scale")
        tip(field, "The model's long edge; sets its real scale")
        tip(unitPopup, "Show the size in mm, cm or inches")
        tip(source, "Where the scale came from")
        for v in [label, field, unitPopup, slider, source] as [NSView] { v.translatesAutoresizingMaskIntoConstraints = false; addSubview(v) }
        label.setContentCompressionResistancePriority(.required, for: .horizontal)
        fieldWidth.priority = .defaultHigh
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: leadingAnchor), label.topAnchor.constraint(equalTo: topAnchor, constant: 2),
            unitPopup.trailingAnchor.constraint(equalTo: trailingAnchor, constant: 2), unitPopup.centerYAnchor.constraint(equalTo: field.centerYAnchor),
            unitPopup.widthAnchor.constraint(equalToConstant: 32),
            field.trailingAnchor.constraint(equalTo: unitPopup.leadingAnchor, constant: -2),
            field.firstBaselineAnchor.constraint(equalTo: label.firstBaselineAnchor),
            // the field gives way to its label: never over "Model size" (it covered the label's last letters in a
            // narrow column), 50 pt when the row has room, 40 at the least
            label.trailingAnchor.constraint(lessThanOrEqualTo: field.leadingAnchor, constant: -4),
            fieldWidth, field.widthAnchor.constraint(greaterThanOrEqualToConstant: 40),
            slider.leadingAnchor.constraint(equalTo: leadingAnchor), slider.trailingAnchor.constraint(equalTo: trailingAnchor),
            slider.topAnchor.constraint(equalTo: field.bottomAnchor, constant: 3),
            source.leadingAnchor.constraint(equalTo: leadingAnchor), source.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor),
            source.topAnchor.constraint(equalTo: slider.bottomAnchor, constant: 1), source.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
        show(mm: nil, source: "no model")
    }
    required init?(coder: NSCoder) { fatalError() }

    static func mm(_ p: Double) -> Double { pow(10, max(0, min(steps, p)) / perDecade) }
    static func position(_ mm: Double) -> Double { max(0, min(steps, log10(max(mm, 1e-9)) * perDecade)) }

    private func text(_ mm: Double) -> String {
        let v = mm / unit.mm
        return String(format: v >= 10 ? "%.1f" : "%.2f", v)
    }

    /// The model's long edge (nil: no model shown) and the scale's source line.
    func show(mm: Double?, source s: String) {
        shownMM = mm
        unitPopup.selectItem(withTitle: unit.id)
        for v in [slider, field] as [NSControl] { v.isEnabled = mm != nil }
        if let mm {
            if !slider.isHeld { slider.doubleValue = Self.position(mm) }
            if field.currentEditor() == nil { field.stringValue = text(mm) }
        } else { field.stringValue = "" }
        source.stringValue = s
    }

    @objc private func slid() {
        let mm = Self.mm(slider.doubleValue)
        field.stringValue = text(mm)
        if !slider.isHeld { commit(mm) }
    }

    @objc private func fieldCommitted() { type(field.stringValue) }

    /// A typed size in the shown unit; text that is not a positive number keeps the current size.
    func type(_ s: String) {
        guard let v = Double(s.trimmingCharacters(in: .whitespaces)), v > 0, v.isFinite else {
            if let m = shownMM { field.stringValue = text(m) }
            return
        }
        commit(v * unit.mm)
    }

    private func commit(_ mm: Double) {
        guard shownMM != nil else { return }
        onCommit?(min(max(mm, 0.001), 1e7))
    }

    @objc private func unitPicked() {
        let id = unitPopup.titleOfSelectedItem ?? "mm"
        if TestScript.path == nil { UserDefaults.standard.set(id, forKey: Self.unitKey) } else { Self.scriptUnit = id }
        if let m = shownMM { field.stringValue = text(m) }
    }

    func controlTextDidEndEditing(_ n: Notification) { if n.object as? NSTextField === field { fieldCommitted() } }
}

extension Document {
    /// The shown model's long edge in mm, nil without one.
    var sceneLongEdgeMM: Double? {
        guard let (mn, mx) = sceneBounds() else { return nil }
        let e = mx - mn, l = max(e.x, e.y, e.z) * mmPerUnit
        return l > 0 && l.isFinite ? l : nil
    }

    /// The source line, short: "mm from the .3dm", "assumed mm", "stage units", "set by hand".
    static func shortScaleSource(_ s: String, fileExtension ext: String?) -> String {
        if s.hasPrefix("assumed") { return "assumed mm" }
        if let r = s.range(of: ", stated by the file") {
            let name = String(s[..<r.lowerBound]).lowercased()
            let abbr: [String: String] = ["millimeters": "mm", "centimeters": "cm", "meters": "m", "metres": "m", "inches": "in",
                                          "feet": "ft", "microns": "µm", "mils": "mil"]
            let u = abbr[name] ?? name
            if let ext, !ext.isEmpty, ext.lowercased() != "rendre" { return "\(u) from the .\(ext.lowercased())" }
            return "\(u) from the file"
        }
        return s
    }

    func refreshSceneSize() {
        guard let row = viewport?.controls.sceneSize else { return }
        let l = sceneLongEdgeMM
        row.show(mm: l, source: l == nil ? "no model" : Self.shortScaleSource(mmSource, fileExtension: mmExt ?? sourceURL?.pathExtension))
    }

    /// SCENE › Model size committed: the scene's mm per unit scaled so the shown model's long edge reads `mm`. One undo step.
    func setSceneSize(mm target: Double) {
        guard let cur = sceneLongEdgeMM, cur > 0, target > 0 else { return }
        let per = Self.mutated("sceneSizeIgnored") ? mmPerUnit : mmPerUnit * target / cur
        commitScale(per, source: "set by hand", from: (mmPerUnit, mmSource))
    }

    /// Registers one undo step back to `old` and applies the factor.
    func commitScale(_ per: Double, source: String, from old: (Double, String)) {
        guard per > 0, per.isFinite, per != old.0 || source != old.1 else { refreshSceneSize(); return }
        flushPendingEnvUndo()
        undoManager?.registerUndo(withTarget: self) { d in
            MainActor.assumeIsolated { d.commitScale(old.0, source: old.1, from: (per, source)) }
        }
        undoManager?.setActionName("Scene Size")
        applyScale(per, source: source)
    }

    /// The factor in force: every material row re-packed (PRINT's layer and line periods are packed per scene unit),
    /// Measure and the Size row redrawn. Save writes it as the scene's mm record.
    func applyScale(_ per: Double, source: String) {
        setMMPerUnit(per, source: source)
        repackAllMaterials()
        refreshSceneSize()
        gumball?.needsDisplay = true
    }
}
