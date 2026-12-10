import AppKit

/// The web's look rows in the main panel: CAMERA (angle presets, Wide/Fit/Tight/Poster, the lens in mm, saved Views),
/// IMAGE (the still's size and shape, ImagePanel), and below LOOK / ANIMATION the folds QUALITY (Draft/Studio/Final,
/// bounces, Denoise preview) and DEPTH OF
/// FIELD (Aperture, Focus, Focus on a clicked point), the fold EXPOSURE, the fold IMAGE STYLE (white balance,
/// contrast, saturation, vignette, sharpen) and the fold ADVANCED / LENS (bloom, bloom spread, chromatic aberration).
@MainActor
final class LookPanel {
    let cameraHead = LookPanel.fold("CAMERA", top: true)
    let angleKey = LookPanel.key("ANGLE"), cropKey = LookPanel.key("CROP")
    let angles = NSSegmentedControl(labels: ["Front", "3/4", "Side", "Top", "Hero"], trackingMode: .momentary, target: nil, action: nil)
    let fit = NSSegmentedControl(labels: ["Wide", "Fit", "Tight", "Poster"], trackingMode: .selectOne, target: nil, action: nil)
    let lens = SliderRow(title: "Lens", unit: "mm", lo: 18, hi: 200, k: 1, digits: 0, tip: "Focal length, 35 mm equivalent: the lens, not the crop")
    let shiftV = SliderRow(title: "Shift ↕", unit: "", lo: -OrbitCamera.shiftRange, hi: OrbitCamera.shiftRange, k: 100, digits: 2,
                           tip: "Moves the picture up or down without tilting")
    let shiftH = SliderRow(title: "Shift ↔", unit: "", lo: -OrbitCamera.shiftRange, hi: OrbitCamera.shiftRange, k: 100, digits: 2,
                           tip: "Moves the picture sideways without turning")
    let straighten = NSButton(title: "Auto-straighten", target: nil, action: nil)
    /// Views: the saved camera views (Shots › Stills keeps the same records) and + Save view.
    let views = NSPopUpButton(frame: .zero, pullsDown: false)
    let saveView = NSButton(title: "+ Save view", target: nil, action: nil)
    private(set) var viewsRow: NSStackView!
    /// IMAGE (ImagePanel.swift).
    let image = ImagePanel()

    let qualityFold = LookPanel.fold("QUALITY")
    let quality = NSSegmentedControl(labels: ["Draft", "Studio", "Final"], trackingMode: .selectOne, target: nil, action: nil)
    let bounces = NSSegmentedControl(labels: ["1", "2", "4", "8"], trackingMode: .selectOne, target: nil, action: nil)
    let bounceField = TypedField()
    let denoise = ChoiceButton(checkboxWithTitle: "Denoise preview", target: nil, action: nil)

    let dofFold = LookPanel.fold("DEPTH OF FIELD")
    let aperture = SliderRow(title: "Aperture", unit: "%", lo: 0, hi: 100, k: 1, digits: 0, tip: "Lens aperture: 0 is everything sharp, raise it for shallow focus")
    let focus = SliderRow(title: "Focus", unit: "%", lo: -50, hi: 50, k: 1, digits: 0, tip: "Move the focus plane nearer (−) or farther (+)")
    let focusPick = NSButton(title: "Focus on a Point", target: nil, action: nil)

    let exposureHead = LookPanel.fold("EXPOSURE")
    let exposure = SliderRow(title: "Exposure", unit: "EV", lo: -2, hi: 2, k: 50, digits: 1, tip: "Image brightness: brighten the render or pull the highlights back")

    let styleFold = LookPanel.fold("IMAGE STYLE")
    let whiteBalance = SliderRow(title: "White balance", unit: "K", lo: 3000, hi: 10000, k: 0.02, digits: 0, tip: "Color temperature: lower is cooler, higher warmer, 6500 neutral")
    let contrast = SliderRow(title: "Contrast", unit: "", lo: 0.5, hi: 2, k: 100, digits: 2, tip: "Spread the tones: above 1 punchier, below 1 flatter")
    let saturation = SliderRow(title: "Saturation", unit: "", lo: 0, hi: 2, k: 100, digits: 2, tip: "Color strength: 0 is black and white")
    let vignette = SliderRow(title: "Vignette", unit: "", lo: 0, hi: 1, k: 100, digits: 2, tip: "Darken the corners toward the frame's edge")
    let sharpen = SliderRow(title: "Sharpen", unit: "", lo: 0, hi: 1, k: 100, digits: 2, tip: "Crisper edges on the finished picture")

    let advancedFold = LookPanel.fold("ADVANCED / LENS")
    let bloom = SliderRow(title: "Bloom", unit: "", lo: 0, hi: 1, k: 100, digits: 2, tip: "Soft glow off bright highlights and emitters, 0 = off")
    let bloomSpread = SliderRow(title: "Bloom spread", unit: "", lo: 0, hi: 1, k: 100, digits: 2, tip: "How far the glow reaches: wider is a softer, bigger bloom")
    let aberration = SliderRow(title: "Chromatic aberration", unit: "", lo: 0, hi: 1, k: 100, digits: 2, tip: "Color fringes toward the frame's edges, as a real lens makes")

    var onAngle: ((String) -> Void)?, onFit: ((String) -> Void)?, onLens: ((Double, Bool) -> Void)?
    var onShift: ((Int, Double, Bool) -> Void)?, onStraighten: (() -> Void)?
    var onQuality: ((String) -> Void)?, onBounces: ((Int) -> Void)?, onDenoise: ((Bool) -> Void)?
    var onAperture: ((Double, Bool) -> Void)?, onFocus: ((Double, Bool) -> Void)?, onFocusPick: (() -> Void)?
    var onExposure: ((Double, Bool) -> Void)?
    var onBloom: ((Double, Bool) -> Void)?, onBloomSpread: ((Double, Bool) -> Void)?, onAberration: ((Double, Bool) -> Void)?
    var onWhiteBalance: ((Double, Bool) -> Void)?, onContrast: ((Double, Bool) -> Void)?, onSaturation: ((Double, Bool) -> Void)?
    var onVignette: ((Double, Bool) -> Void)?, onSharpen: ((Double, Bool) -> Void)?
    var onFold: (() -> Void)?
    /// A fold about to open, and just opened (its head).
    var onOpening: ((NSButton) -> Void)?, onOpened: ((NSButton) -> Void)?
    /// A saved view picked (its id), + Save view, or the popup's Rename… / Delete on the current view.
    var onView: ((String) -> Void)?, onSaveView: (() -> Void)?, onRenameView: (() -> Void)?, onDeleteView: (() -> Void)?

    static let angleIds = ["front", "three", "left", "top", "hero"]
    static let fitIds = ["2.6", "1.9", "1.45", "poster"]
    static let qualityIds = ["draft", "studio", "final"]
    static let bounceSteps = [1, 2, 4, 8]
    private let target = Target()

    /// The folds' open state: quality, DOF, advanced, style, camera, exposure, image.
    private(set) var open: [Bool] = [false, false, false, false, true, true, true]

    /// The rows each fold shows when open.
    var qualityRows: [NSView] { [quality, bounceRow, denoise] }
    var dofRows: [NSView] { [aperture, focus, focusPick] }
    var advancedRows: [NSView] { [bloom, bloomSpread, aberration] }
    var styleRows: [NSView] { [whiteBalance, contrast, saturation, vignette, sharpen] }
    var cameraRows: [NSView] { [angleKey, angles, cropKey, fit, lens, shiftV, shiftH, straighten, viewsRow] }
    private(set) var bounceRow: NSView!

    /// Under VIEW: CAMERA, then IMAGE.
    var cameraViews: [NSView] { [cameraHead] + cameraRows + [image.fold] + image.rows }
    /// Below LOOK / ANIMATION.
    var lowerViews: [NSView] { [qualityFold] + qualityRows + [dofFold] + dofRows + [exposureHead, exposure, styleFold] + styleRows + [advancedFold] + advancedRows }

    init() {
        target.panel = self
        for (seg, tips) in [(angles, ["Straight on", "Three-quarter view", "From the side", "From above", "A low hero angle"]),
                            (fit, ["Loose crop: room around the model", "Standard product fit", "Tight crop: fills the frame",
                                   "Poster: the model spans 72% of the frame’s short side"]),
                            (quality, ["Fast: 2 bounces, 256 samples", "Balanced: 4 bounces, 512 samples", "Hero-clean: 8 bounces, 1024 samples"]),
                            (bounces, ["1 bounce: fast draft, glass goes dark", "2 bounces: default", "4 bounces: balanced", "8 bounces: glass and gems"])] {
            seg.controlSize = .small; seg.font = .systemFont(ofSize: 11); seg.segmentDistribution = .fillEqually
            seg.target = target; seg.action = #selector(Target.segment(_:))
            for (i, t) in tips.enumerated() { seg.setToolTip(Prefs.tooltips ? t : nil, forSegment: i) }
        }
        for seg in [angles, fit] { seg.segmentDistribution = .fillProportionally }   // "3/4" gives its slack to "Front"
        fit.selectedSegment = 1; quality.selectedSegment = 1; bounces.selectedSegment = 1
        quality.setAccessibilityLabel("Quality"); bounces.setAccessibilityLabel("Bounces")
        tip(angles, "Frame the model from a preset angle"); tip(fit, "How much of the frame the model fills; keeps your angle")
        tip(quality, "Quality preset: Draft is fast, Final is hero-clean"); tip(bounces, "Light bounces: 2 default, 4 balanced, more for glass and gems")
        bounceField.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular); bounceField.controlSize = .small
        bounceField.alignment = .right; bounceField.integerValue = 2
        bounceField.target = target; bounceField.action = #selector(Target.bounceTyped(_:))
        tip(bounceField, "An exact bounce count, 1–32")
        let or = NSTextField(labelWithString: "or"); or.font = .systemFont(ofSize: 10); or.textColor = .quietText
        let br = NSStackView(views: [bounces, or, bounceField]); br.spacing = 5
        bounceField.widthAnchor.constraint(equalToConstant: 34).isActive = true
        bounceRow = br
        denoise.font = .systemFont(ofSize: 12); denoise.state = .on
        denoise.target = target; denoise.action = #selector(Target.denoise(_:))
        tip(denoise, "Cleans up the grainy early frames; the final render is untouched")
        focusPick.bezelStyle = .push; focusPick.controlSize = .small
        focusPick.image = NSImage(systemSymbolName: "scope", accessibilityDescription: nil)?.withSymbolConfiguration(.init(pointSize: 10, weight: .regular))
        focusPick.imagePosition = .imageLeading; focusPick.imageHugsTitle = true; focusPick.alignment = .left
        focusPick.target = target; focusPick.action = #selector(Target.focusPick(_:))
        tip(focusPick, "Click a point on the model and focus snaps to that depth")
        lens.onChange = { [weak self] v, f in self?.onLens?(v, f) }
        shiftV.onChange = { [weak self] v, f in self?.onShift?(1, v, f) }
        shiftH.onChange = { [weak self] v, f in self?.onShift?(0, v, f) }
        straighten.bezelStyle = .push; straighten.controlSize = .small
        straighten.target = target; straighten.action = #selector(Target.straighten(_:))
        tip(straighten, "Levels the camera so vertical edges stay vertical")
        views.controlSize = .small; views.font = .systemFont(ofSize: 11)
        views.target = target; views.action = #selector(Target.viewPicked(_:))
        tip(views, "Saved camera views: pick one to put the camera back exactly")
        views.setAccessibilityLabel("Views")
        saveView.bezelStyle = .push; saveView.controlSize = .small
        saveView.target = target; saveView.action = #selector(Target.saveView(_:))
        tip(saveView, "Keep this camera as a named view")
        let vl = NSTextField(labelWithString: "Views"); vl.font = .systemFont(ofSize: 11); vl.textColor = .quietText
        let pickRow = NSStackView(views: [vl, views]); pickRow.spacing = 4
        viewsRow = NSStackView(views: [pickRow, saveView]); viewsRow.orientation = .vertical; viewsRow.alignment = .leading; viewsRow.spacing = 6
        pickRow.widthAnchor.constraint(equalTo: viewsRow.widthAnchor).isActive = true
        views.setContentHuggingPriority(.defaultLow, for: .horizontal)
        views.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        showViews([], current: nil)
        aperture.onChange = { [weak self] v, f in self?.onAperture?(v, f) }
        focus.onChange = { [weak self] v, f in self?.onFocus?(v, f) }
        exposure.onChange = { [weak self] v, f in self?.onExposure?(v, f) }
        bloom.onChange = { [weak self] v, f in self?.onBloom?(v, f) }
        bloomSpread.onChange = { [weak self] v, f in self?.onBloomSpread?(v, f) }
        aberration.onChange = { [weak self] v, f in self?.onAberration?(v, f) }
        whiteBalance.onChange = { [weak self] v, f in self?.onWhiteBalance?(v, f) }
        contrast.onChange = { [weak self] v, f in self?.onContrast?(v, f) }
        saturation.onChange = { [weak self] v, f in self?.onSaturation?(v, f) }
        vignette.onChange = { [weak self] v, f in self?.onVignette?(v, f) }
        sharpen.onChange = { [weak self] v, f in self?.onSharpen?(v, f) }
        for (i, f) in folds.enumerated() {
            f.tag = i; f.target = target; f.action = #selector(Target.fold(_:))
            tip(f, ["Quality preset, light bounces, preview denoise", "Aperture and focus", "Bloom and chromatic aberration",
                    "Grade the finished picture: never re-renders", "Angle, framing, lens, shift, saved views", "Image brightness",
                    "Size, aspect and print size of the render"][i])
        }
        if ControlsPanel.startsFolded { open = open.map { _ in false } }
        applyFolds()
    }

    /// A control's key above it: smaller and quieter than a section head.
    static func key(_ s: String) -> NSTextField {
        let l = NSTextField(labelWithAttributedString: NSAttributedString(string: s, attributes: [
            .font: NSFont.systemFont(ofSize: 10, weight: .medium), .foregroundColor: NSColor.quietText, .kern: 0.6]))
        l.setAccessibilityElement(false)
        return l
    }

    /// `top`: one of the column's own sections; without it, a section inside one.
    static func fold(_ title: String, top: Bool = false) -> NSButton {
        let b = FoldButton(title: "", target: nil, action: nil)
        b.isBordered = false; b.bezelStyle = .regularSquare
        b.imagePosition = .imageTrailing; b.imageHugsTitle = true
        b.attributedTitle = NSAttributedString(string: title, attributes: [.font: top ? PanelText.headFont : PanelText.subheadFont,
                                                                           .foregroundColor: top ? NSColor.labelColor : .quietText])
        b.contentTintColor = .quietText
        b.heightAnchor.constraint(greaterThanOrEqualToConstant: 22).isActive = true
        return b
    }

    private var folds: [NSButton] { [qualityFold, dofFold, advancedFold, styleFold, cameraHead, exposureHead, image.fold] }
    /// The folds inside LOOK, each with its place in `open`.
    var lowerFolds: [(Int, NSButton)] { [0, 1, 5, 3, 2].map { ($0, folds[$0]) } }

    func setOpen(_ i: Int, _ o: Bool) {
        let opens = o && !open[i]
        if opens { onOpening?(folds[i]) }
        open[i] = o
        applyFolds()
        onFold?()
        if opens { onOpened?(folds[i]) }
    }

    private func applyFolds() {
        for (i, (f, rows)) in [(qualityFold, qualityRows), (dofFold, dofRows), (advancedFold, advancedRows), (styleFold, styleRows), (cameraHead, cameraRows), (exposureHead, [exposure])].enumerated() {
            f.image = NSImage(systemSymbolName: open[i] ? "chevron.down" : "chevron.right", accessibilityDescription: open[i] ? "Collapse" : "Expand")?
                .withSymbolConfiguration(.init(pointSize: 8, weight: .bold))
            for v in rows { v.isHidden = !open[i] }
        }
        image.fold.image = NSImage(systemSymbolName: open[6] ? "chevron.down" : "chevron.right", accessibilityDescription: open[6] ? "Collapse" : "Expand")?
            .withSymbolConfiguration(.init(pointSize: 8, weight: .bold))
        image.setOpen(open[6])
    }

    /// The saved views by name, then Rename… and Delete for the current one.
    func showViews(_ list: [(id: String, name: String)], current: String?) {
        views.removeAllItems()
        views.superview?.isHidden = list.isEmpty   // the menu shows once there is a view to pick
        for v in list { views.addItem(withTitle: v.name); views.lastItem?.representedObject = v.id }
        let cur = list.first { $0.id == current }
        if let cur {
            views.menu?.addItem(.separator())
            views.addItem(withTitle: "Rename “\(cur.name)”…"); views.lastItem?.representedObject = "rename"
            views.addItem(withTitle: "Delete “\(cur.name)”"); views.lastItem?.representedObject = "delete"
            views.selectItem(at: list.firstIndex { $0.id == current }!)
        } else if !list.isEmpty {
            views.insertItem(withTitle: "Pick a view", at: 0); views.item(at: 0)?.isEnabled = false
            views.selectItem(at: 0)
        }
        views.autoenablesItems = false
    }

    /// The rows as the look reads.
    func show(lensMM: Double, shift: SIMD2<Double>, fit f: String?, quality q: String?, bounces b: Int, denoise d: Bool, aperture a: Double, focus fo: Double,
              exposureEV: Double, bloom bl: Double, spread: Double, aberration ca: Double, style: ImageStyle) {
        lens.show(lensMM)
        shiftV.show(shift.y); shiftH.show(shift.x)
        fit.selectedSegment = f.flatMap { Self.fitIds.firstIndex(of: $0) } ?? -1
        quality.selectedSegment = q.flatMap { Self.qualityIds.firstIndex(of: $0) } ?? -1
        bounces.selectedSegment = Self.bounceSteps.firstIndex(of: b) ?? -1
        if bounceField.currentEditor() == nil { bounceField.integerValue = b }
        denoise.state = d ? .on : .off
        aperture.show(a); focus.show(fo)
        exposure.show(exposureEV)
        bloom.show(bl); bloomSpread.show(spread); aberration.show(ca)
        whiteBalance.show(style.wb); contrast.show(style.contrast); saturation.show(style.saturation)
        vignette.show(style.vignette); sharpen.show(style.sharpen)
    }

    func setFocusArmed(_ on: Bool) {
        focusPick.title = on ? "Click the Model…" : "Focus on a Point"
        focusPick.state = on ? .on : .off
    }

    /// Selector targets (the panel is not an NSObject).
    final class Target: NSObject {
        weak var panel: LookPanel?
        @MainActor @objc func segment(_ s: NSSegmentedControl) {
            guard let p = panel, s.selectedSegment >= 0 else { return }
            if s === p.angles { p.onAngle?(LookPanel.angleIds[s.selectedSegment]) }
            else if s === p.fit { p.onFit?(LookPanel.fitIds[s.selectedSegment]) }
            else if s === p.quality { p.onQuality?(LookPanel.qualityIds[s.selectedSegment]) }
            else if s === p.bounces { p.onBounces?(LookPanel.bounceSteps[s.selectedSegment]) }
        }
        @MainActor @objc func bounceTyped(_ f: NSTextField) {
            guard let p = panel else { return }
            let v = Int(f.stringValue.trimmingCharacters(in: .whitespaces)) ?? -1
            if v < 1 { f.integerValue = LookPanel.bounceSteps[max(0, p.bounces.selectedSegment)]; return }
            p.onBounces?(min(32, v))
        }
        @MainActor @objc func denoise(_ b: NSButton) { panel?.onDenoise?(b.state == .on) }
        @MainActor @objc func focusPick(_ b: NSButton) { panel?.onFocusPick?() }
        @MainActor @objc func straighten(_ b: NSButton) { panel?.onStraighten?() }
        @MainActor @objc func fold(_ b: NSButton) { guard let p = panel else { return }; p.setOpen(b.tag, !p.open[b.tag]) }
        @MainActor @objc func viewPicked(_ b: NSPopUpButton) {
            guard let p = panel, let id = b.selectedItem?.representedObject as? String else { return }
            switch id {
            case "rename": p.onRenameView?()
            case "delete": p.onDeleteView?()
            default: p.onView?(id)
            }
        }
        @MainActor @objc func saveView(_ b: NSButton) { panel?.onSaveView?() }
    }
}
