import AppKit

/// The still's shape, in SCENE, and its size, in IMAGE under CAMERA: the rows the Render sheet's Aspect and Size also set (one
/// StillSettings per window). Aspect presets or Custom W : H; a long-edge preset or an exact W × H in px, in or cm at a
/// dpi; the lock keeps the aspect while one edge is typed.
@MainActor
final class ImagePanel {
    let fold = LookPanel.fold("IMAGE", top: true)
    let aspect = NSSegmentedControl(labels: StillSettings.aspects.map(\.label) + ["Custom"], trackingMode: .selectOne, target: nil, action: nil)
    let aspectKey = LookPanel.key("ASPECT")
    let ratioW = TypedField(), ratioH = TypedField()
    private(set) var ratioRow: NSStackView!
    let size = NSPopUpButton(frame: .zero, pullsDown: false)
    private(set) var sizeRow: NSStackView!
    let w = TypedField(), h = TypedField()
    let lock = NSButton(title: "", target: nil, action: nil)
    private(set) var whRow: NSStackView!
    let unit = NSPopUpButton(frame: .zero, pullsDown: false)
    let dpi = TypedField()
    private let dpiLabel = NSTextField(labelWithString: "dpi")
    private(set) var unitRow: NSStackView!
    let readout = NSTextField(labelWithString: "")

    /// A change made here, to be kept as the window's still settings.
    var onChange: ((StillSettings) -> Void)?
    private(set) var settings = StillSettings()
    private let target = Target()

    /// The picture's shape, shown in SCENE.
    var shapeRows: [NSView] { [aspectKey, aspect, ratioRow] }
    /// The rows the fold opens and closes.
    var rows: [NSView] { [sizeRow, whRow, unitRow, readout] }

    init() {
        target.panel = self
        aspect.controlSize = .small; aspect.font = .systemFont(ofSize: 11); aspect.segmentDistribution = .fillProportionally
        aspect.target = target; aspect.action = #selector(Target.aspectPicked(_:))
        for (i, a) in StillSettings.aspects.enumerated() { aspect.setToolTip(Prefs.tooltips ? a.tip : nil, forSegment: i) }
        aspect.setToolTip(Prefs.tooltips ? "your own ratio: type W : H" : nil, forSegment: StillSettings.aspects.count)
        tip(aspect, "The picture's shape; the safe box on the stage follows")
        aspect.setAccessibilityLabel("Aspect")

        func field(_ f: NSTextField, _ t: String, width: CGFloat) {
            f.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular); f.controlSize = .small; f.alignment = .right
            f.target = target; f.action = #selector(Target.typed(_:))
            f.widthAnchor.constraint(equalToConstant: width).isActive = true
            tip(f, t)
        }
        field(ratioW, "Aspect width, as in 27 of 27 : 40", width: 50); field(ratioH, "Aspect height, as in 40 of 27 : 40", width: 50)
        ratioW.setAccessibilityLabel("Aspect width"); ratioH.setAccessibilityLabel("Aspect height")
        ratioRow = NSStackView(views: [Self.label("Ratio"), ratioW, Self.dim(":"), ratioH]); ratioRow.spacing = 4

        size.controlSize = .small; size.font = .systemFont(ofSize: 11)
        for e in StillSettings.longEdges { size.addItem(withTitle: e.label); size.lastItem?.toolTip = Prefs.tooltips ? "\(e.px) px long edge · \(e.tip)" : nil }
        size.addItem(withTitle: "Custom"); size.lastItem?.toolTip = Prefs.tooltips ? "the exact W × H below" : nil
        size.target = target; size.action = #selector(Target.sizePicked(_:))
        tip(size, "The picture's long edge in pixels, or an exact W × H")
        sizeRow = NSStackView(views: [Self.label("Size"), size]); sizeRow.spacing = 6

        field(w, "Width; with the lock on the height follows", width: 52); field(h, "Height; with the lock on the width follows", width: 52)
        w.setAccessibilityLabel("Width"); h.setAccessibilityLabel("Height")
        lock.setButtonType(.pushOnPushOff); lock.isBordered = false; lock.bezelStyle = .regularSquare
        lock.target = target; lock.action = #selector(Target.lockPressed(_:))
        lock.setAccessibilityLabel("Lock aspect")
        tip(lock, "Lock aspect: typing one edge sets the other")
        whRow = NSStackView(views: [w, Self.dim("×"), h, lock]); whRow.spacing = 4

        unit.controlSize = .small; unit.font = .systemFont(ofSize: 11)
        unit.addItems(withTitles: SizeUnit.allCases.map(\.rawValue))
        unit.target = target; unit.action = #selector(Target.unitPicked(_:))
        tip(unit, "Type the size in pixels, inches or centimeters")
        unit.setAccessibilityLabel("Units")
        field(dpi, "Print resolution: inches × dpi = pixels", width: 44)
        dpi.setAccessibilityLabel("dpi")
        dpiLabel.font = .systemFont(ofSize: 11); dpiLabel.textColor = .quietText
        unitRow = NSStackView(views: [Self.label("Units"), unit, dpi, dpiLabel]); unitRow.spacing = 4

        readout.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular); readout.textColor = .quietText
        readout.lineBreakMode = .byTruncatingTail
        show(settings)
    }

    private static func label(_ s: String) -> NSTextField {
        let l = NSTextField(labelWithString: s)
        l.font = .systemFont(ofSize: 11); l.textColor = .quietText
        l.widthAnchor.constraint(equalToConstant: 34).isActive = true
        return l
    }
    private static func dim(_ s: String) -> NSTextField {
        let l = NSTextField(labelWithString: s)
        l.font = .systemFont(ofSize: 11); l.textColor = .quietText
        return l
    }

    /// The rows as `st` reads; a field being typed in keeps its text.
    func show(_ st: StillSettings) {
        if abs(st.aspect - settings.aspect) > 1e-9 { ratioOpen = false }
        settings = st
        let custom = st.aspectPreset == nil || ratioOpen
        aspect.selectedSegment = ratioOpen ? StillSettings.aspects.count : st.aspectPreset ?? StillSettings.aspects.count
        let (rw, rh) = st.ratioText
        let typed = (Self.number(ratioW) ?? 0) / (Self.number(ratioH) ?? 1)
        if !(ratioOpen && abs(typed - st.aspect) < 1e-3) {
            if ratioW.currentEditor() == nil { ratioW.stringValue = rw }
            if ratioH.currentEditor() == nil { ratioH.stringValue = rh }
        }
        ratioRow.isHidden = !custom
        size.selectItem(at: st.sizePreset ?? StillSettings.longEdges.count)
        let (pw, ph) = st.size
        if w.currentEditor() == nil { w.stringValue = st.unit.text(st.unit.value(pw, dpi: st.dpi)) }
        if h.currentEditor() == nil { h.stringValue = st.unit.text(st.unit.value(ph, dpi: st.dpi)) }
        lock.state = st.lockAspect ? .on : .off
        lock.image = NSImage(systemSymbolName: st.lockAspect ? "lock" : "lock.open", accessibilityDescription: st.lockAspect ? "Aspect locked" : "Aspect free")?
            .withSymbolConfiguration(.init(pointSize: 11, weight: .regular))
        lock.contentTintColor = st.lockAspect ? .labelColor : .quietText
        unit.selectItem(at: SizeUnit.allCases.firstIndex(of: st.unit) ?? 0)
        if dpi.currentEditor() == nil { dpi.stringValue = String(Int(st.dpi.rounded())) }
        dpi.isHidden = st.unit == .px; dpiLabel.isHidden = st.unit == .px
        readout.stringValue = st.unit == .px ? "" : "\(pw) × \(ph) px"
        readout.isHidden = st.unit == .px || !isOpen
    }

    private(set) var isOpen = true
    /// Open or folded: the readout shows only when it applies.
    func setOpen(_ o: Bool) {
        isOpen = o
        for v in rows { v.isHidden = !o }
        show(settings)
    }

    /// Custom was picked: its W : H stay up while they are typed, even when one number alone makes a preset.
    private var ratioOpen = false

    private func changed(ratio: Bool = false, _ f: (inout StillSettings) -> Void) {
        var s = settings
        f(&s)
        if ratio { settings.aspect = s.aspect; ratioOpen = true }
        show(s)
        onChange?(s)
    }

    private static func number(_ f: NSTextField) -> Double? {
        Double(f.stringValue.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: ",", with: "."))
    }

    final class Target: NSObject {
        weak var panel: ImagePanel?
        @MainActor @objc func aspectPicked(_ s: NSSegmentedControl) {
            guard let p = panel else { return }
            let i = s.selectedSegment
            if i >= 0 && i < StillSettings.aspects.count { p.ratioOpen = false; p.changed { $0.setAspect(StillSettings.aspects[i].value) } }
            else { p.ratioOpen = true; p.show(p.settings); p.ratioW.window?.makeFirstResponder(p.ratioW) }
        }
        @MainActor @objc func sizePicked(_ b: NSPopUpButton) {
            guard let p = panel else { return }
            let i = b.indexOfSelectedItem
            if i >= 0 && i < StillSettings.longEdges.count { p.changed { $0.setLongEdge(StillSettings.longEdges[i].px) } }
            else { p.changed { s in let (w, h) = s.size; s.width = w; s.height = h } }
        }
        @MainActor @objc func typed(_ f: NSTextField) {
            guard let p = panel else { return }
            guard let v = ImagePanel.number(f), v > 0 else { p.show(p.settings); return }
            if f === p.ratioW || f === p.ratioH {
                let a = (f === p.ratioW ? v : ImagePanel.number(p.ratioW) ?? 1) / (f === p.ratioH ? v : ImagePanel.number(p.ratioH) ?? 1)
                p.changed(ratio: true) { $0.setAspect(a) }
            } else if f === p.w || f === p.h {
                let s = p.settings
                p.changed { $0.typeEdge(f === p.w ? 0 : 1, s.unit.pixels(v, dpi: s.dpi)) }
            } else if f === p.dpi {
                p.changed { $0.setDpi(v.rounded()) }
            }
        }
        @MainActor @objc func lockPressed(_ b: NSButton) { panel?.changed { $0.lockAspect = b.state == .on } }
        @MainActor @objc func unitPicked(_ b: NSPopUpButton) {
            guard let p = panel, b.indexOfSelectedItem >= 0 else { return }
            p.changed { $0.unit = SizeUnit.allCases[b.indexOfSelectedItem] }
        }
    }
}
