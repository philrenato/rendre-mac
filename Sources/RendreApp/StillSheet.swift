import AppKit

/// Render Still: the web's Render dialog as a sheet. Size (the long edge), aspect, samples, denoise, transparent
/// background, file format; the pixel size and a time estimate under them. Size and aspect are the main panel's IMAGE
/// rows shown again: every change goes back to the window at once (`onSettings`), and the safe box follows the aspect.
@MainActor
final class StillSheet: NSObject {
    let window: NSWindow
    private(set) var settings: StillSettings
    var onAspect: ((Double) -> Void)?
    /// Every change, as it happens: the window keeps one set of still settings, which IMAGE shows too.
    var onSettings: ((StillSettings) -> Void)?
    var onTransparent: ((Bool) -> Void)?
    var onRender: ((StillSettings) -> Void)?
    var onCancel: (() -> Void)?
    var onBatch: ((StillSettings) -> Void)?
    /// The render clock's estimate for these settings on this scene.
    var estimate: ((StillSettings) -> RenderClock.Estimate?)?

    let sizeSeg: NSSegmentedControl
    let aspectSeg: NSSegmentedControl
    private let sppSeg: NSSegmentedControl
    private let sizeField = NSTextField()
    let sizeReadout = NSTextField(labelWithString: "")
    private let denoiseBox = ChoiceButton(checkboxWithTitle: "Denoise", target: nil, action: nil)
    private let alphaBox = ChoiceButton(checkboxWithTitle: "Transparent background", target: nil, action: nil)
    let formatPop = NSPopUpButton(frame: .zero, pullsDown: false)
    let catcherBox = ChoiceButton(checkboxWithTitle: "Shadow catcher floor", target: nil, action: nil)
    let accurateBox = ChoiceButton(checkboxWithTitle: "Accurate", target: nil, action: nil)
    let strength = SliderRow(title: "Shadow strength", unit: "", lo: 0.2, hi: 3, k: 100, digits: 2, tip: "How dark the caught shadow falls")
    let mattesBox = ChoiceButton(checkboxWithTitle: "Per-part mattes", target: nil, action: nil)
    let renderButton = NSButton(title: "Render…", target: nil, action: nil)
    private let cancelButton = NSButton(title: "Cancel", target: nil, action: nil)
    let batchButton = NSButton(title: "+ Batch", target: nil, action: nil)

    init(settings: StillSettings) {
        self.settings = settings
        sizeSeg = NSSegmentedControl(labels: StillSettings.longEdges.map(\.label), trackingMode: .selectOne, target: nil, action: nil)
        aspectSeg = NSSegmentedControl(labels: StillSettings.aspects.map(\.label), trackingMode: .selectOne, target: nil, action: nil)
        sppSeg = NSSegmentedControl(labels: StillSettings.sampleCounts.map(String.init), trackingMode: .selectOne, target: nil, action: nil)
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 520, height: 300), styleMask: [.titled], backing: .buffered, defer: false)
        super.init()
        window.title = "Render Still"
        build()
        sync()
        resize()
    }

    private func label(_ s: String) -> NSTextField {
        let l = NSTextField(labelWithString: s)
        l.alignment = .right
        l.font = .systemFont(ofSize: NSFont.systemFontSize)
        return l
    }

    private func build() {
        for (i, e) in StillSettings.longEdges.enumerated() { sizeSeg.setToolTip(Prefs.tooltips ? e.tip : nil, forSegment: i) }
        for (i, a) in StillSettings.aspects.enumerated() { aspectSeg.setToolTip(Prefs.tooltips ? a.tip : nil, forSegment: i) }
        let sppTips = ["Draft quality", "Studio quality", "Final quality", "Past Final · slow", "Cleanest · slowest"]
        for (i, t) in sppTips.enumerated() { sppSeg.setToolTip(Prefs.tooltips ? t : nil, forSegment: i) }
        for c in [sizeSeg, aspectSeg, sppSeg] { c.target = self; c.action = #selector(changed(_:)) }
        sizeField.formatter = { let f = NumberFormatter(); f.allowsFloats = false; f.minimum = 16; f.maximum = NSNumber(value: StillSettings.maxLongEdge); return f }()
        sizeField.alignment = .right
        sizeField.target = self; sizeField.action = #selector(typedSize(_:))
        sizeField.widthAnchor.constraint(equalToConstant: 70).isActive = true
        tip(sizeField, "Type an exact long edge in pixels")
        sizeReadout.textColor = .quietText
        sizeReadout.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        denoiseBox.target = self; denoiseBox.action = #selector(changed(_:))
        tip(denoiseBox, "Clean the grain from the finished still")
        alphaBox.target = self; alphaBox.action = #selector(alphaChanged(_:))
        tip(alphaBox, "Cut the background out (alpha); hides the floor")
        catcherBox.target = self; catcherBox.action = #selector(changed(_:))
        tip(catcherBox, "Keep only the floor's shadow, to set the product on any background")
        accurateBox.target = self; accurateBox.action = #selector(changed(_:))
        tip(accurateBox, "Traces the floor twice: clean on an uneven floor, keeps reflections")
        strength.onChange = { [weak self] v, _ in self?.settings.shadowStrength = v }
        strength.widthAnchor.constraint(equalToConstant: 260).isActive = true
        mattesBox.target = self; mattesBox.action = #selector(changed(_:))
        tip(mattesBox, "The beauty plus one cutout per part, in a folder beside the still")
        formatPop.addItems(withTitles: StillFormat.allCases.map(\.title))
        formatPop.autoenablesItems = false
        for (i, f) in StillFormat.allCases.enumerated() where !f.available {
            formatPop.item(at: i)?.isEnabled = false; formatPop.item(at: i)?.toolTip = HDRPhoto.needs
        }
        formatPop.target = self; formatPop.action = #selector(changed(_:))
        tip(formatPop, "PNG or TIFF for print, JPEG for the web; HDR photo glows on an HDR screen; EXR keeps the light unclipped")
        renderButton.keyEquivalent = "\r"; renderButton.bezelStyle = .rounded
        renderButton.target = self; renderButton.action = #selector(render(_:))
        tip(renderButton, "Choose where to save, then render")
        cancelButton.keyEquivalent = "\u{1b}"; cancelButton.bezelStyle = .rounded
        cancelButton.target = self; cancelButton.action = #selector(cancel(_:))
        batchButton.bezelStyle = .rounded
        batchButton.target = self; batchButton.action = #selector(addToBatch(_:))
        tip(batchButton, "Add this render to Batch instead of rendering now")

        let sizeRow = NSStackView(views: [sizeSeg, sizeField]); sizeRow.spacing = 8
        sizeRow.setClippingResistancePriority(.required, for: .horizontal)
        sizeRow.widthAnchor.constraint(greaterThanOrEqualToConstant: sizeSeg.intrinsicContentSize.width + 8 + 70).isActive = true
        let grid = NSGridView(views: [
            [label("Size"), sizeRow],
            [NSGridCell.emptyContentView, sizeReadout],
            [label("Aspect"), aspectSeg],
            [label("Samples"), sppSeg],
            [NSGridCell.emptyContentView, denoiseBox],
            [NSGridCell.emptyContentView, alphaBox],
            [NSGridCell.emptyContentView, catcherBox],
            [NSGridCell.emptyContentView, accurateBox],
            [NSGridCell.emptyContentView, strength],
            [NSGridCell.emptyContentView, mattesBox],
            [label("Format"), formatPop],
        ])
        grid.rowSpacing = 9; grid.columnSpacing = 10
        grid.column(at: 0).xPlacement = .trailing
        grid.row(at: 1).topPadding = -4
        for i in 0 ..< grid.numberOfRows { grid.row(at: i).yPlacement = .center }   // a name level with its control
        let buttons = NSStackView(views: [batchButton, cancelButton, renderButton]); buttons.spacing = 10
        buttons.setHuggingPriority(.required, for: .horizontal)   // at the trailing edge, where a sheet's buttons sit
        let heading = NSTextField(labelWithString: "Render")
        heading.font = .systemFont(ofSize: 15, weight: .bold)
        let root = NSStackView(views: [heading, grid, buttons])
        root.orientation = .vertical; root.alignment = .trailing; root.spacing = 18
        root.setCustomSpacing(14, after: heading)
        root.setClippingResistancePriority(.required, for: .horizontal)
        root.setClippingResistancePriority(.required, for: .vertical)
        heading.leadingAnchor.constraint(equalTo: root.leadingAnchor).isActive = true
        root.translatesAutoresizingMaskIntoConstraints = false
        let cv = NSView()
        cv.addSubview(root)
        NSLayoutConstraint.activate([
            root.leadingAnchor.constraint(equalTo: cv.leadingAnchor, constant: 20), root.trailingAnchor.constraint(equalTo: cv.trailingAnchor, constant: -20),
            root.topAnchor.constraint(equalTo: cv.topAnchor, constant: 18), root.bottomAnchor.constraint(equalTo: cv.bottomAnchor, constant: -18),
        ])
        window.contentView = cv
        self.root = root
        resize()
    }

    private var root: NSStackView?
    /// The sheet as tall as its rows (Strength shows with the catcher).
    private func resize() {
        guard let root else { return }
        window.contentView?.layoutSubtreeIfNeeded()
        let fit = root.fittingSize
        window.setContentSize(NSSize(width: fit.width + 40, height: fit.height + 36))
    }

    private func sync() {
        sizeSeg.selectedSegment = settings.sizePreset ?? -1
        aspectSeg.selectedSegment = settings.aspectPreset ?? -1
        sppSeg.selectedSegment = StillSettings.sampleCounts.firstIndex(of: settings.samples) ?? -1
        sizeField.integerValue = max(settings.size.w, settings.size.h)
        denoiseBox.state = settings.denoise ? .on : .off
        alphaBox.state = settings.transparent ? .on : .off
        formatPop.selectItem(at: StillFormat.allCases.firstIndex(of: settings.format) ?? 0)
        // the catcher works on display pixels and part ids (PNG, JPEG, TIFF); the mattes folder is PNGs
        let display = settings.format.isDisplay, png = settings.format == .png8 || settings.format == .png16
        catcherBox.isEnabled = display; mattesBox.isEnabled = png
        catcherBox.state = settings.shadowCatcher && display ? .on : .off
        accurateBox.state = settings.shadowAccurate ? .on : .off
        accurateBox.isEnabled = display && settings.shadowCatcher
        strength.isHidden = !(display && settings.shadowCatcher)
        (strength.superview as? NSGridView)?.cell(for: strength)?.row?.isHidden = strength.isHidden   // no empty band where it was
        strength.show(settings.shadowStrength)
        mattesBox.state = settings.mattes && png ? .on : .off
        var line = settings.sizeLine
        if let e = estimate?(settings) {
            let s = e.seconds
            line += "  ·  about " + (s < 90 ? "\(max(1, Int(s.rounded()))) s" : "\(Int(s / 60)) min") + (e.rough ? " (rough)" : "")
        }
        sizeReadout.stringValue = line
    }

    /// The window's settings changed elsewhere (never while the sheet is up, which holds the window): shown again.
    func show(_ st: StillSettings) { settings = st; sync(); resize() }

    @objc private func changed(_ sender: Any?) {
        if (sender as? NSSegmentedControl) === sizeSeg, sizeSeg.selectedSegment >= 0 { settings.setLongEdge(StillSettings.longEdges[sizeSeg.selectedSegment].px) }
        if (sender as? NSSegmentedControl) === aspectSeg, aspectSeg.selectedSegment >= 0 {
            let a = StillSettings.aspects[aspectSeg.selectedSegment].value
            if a != settings.aspect || settings.width != nil { settings.setAspect(a); onAspect?(a) }
        }
        if sppSeg.selectedSegment >= 0 { settings.samples = StillSettings.sampleCounts[sppSeg.selectedSegment] }
        settings.denoise = denoiseBox.state == .on
        settings.format = StillFormat.allCases[max(0, formatPop.indexOfSelectedItem)]
        settings.shadowCatcher = catcherBox.state == .on
        settings.shadowAccurate = accurateBox.state == .on
        settings.mattes = mattesBox.state == .on
        sync()
        resize()
        onSettings?(settings)
    }

    /// A typed long edge: the exact size scales to it, keeping its shape.
    @objc private func typedSize(_ sender: NSTextField) {
        let v = sender.integerValue
        let (w, h) = settings.size
        if v >= 16 && v <= StillSettings.maxLongEdge && v != max(w, h) {
            if settings.width != nil { settings.scaleLongEdge(v) } else { settings.setLongEdge(v) }
            onSettings?(settings)
        }
        sync()
    }

    @objc private func alphaChanged(_ sender: Any?) {
        settings.transparent = alphaBox.state == .on
        onTransparent?(settings.transparent)
        sync()
    }

    @objc func render(_ sender: Any?) {
        typedSize(sizeField)
        onRender?(settings)
    }
    @objc private func cancel(_ sender: Any?) { onCancel?() }
    @objc func addToBatch(_ sender: Any?) {
        typedSize(sizeField)
        onBatch?(settings)
    }
}
