import AppKit

/// The web's controls panel (#rtBar) at the stage's top-left, in its order: SCENE (Import…, Add to scene, Clear scene),
/// VIEW (Measure, Markup, Section) and CAMERA, the LOOK / ANIMATION fold (Compare A/B, Lens, Moods and Looks with their strips while on,
/// Explodre and its rows while on,
/// Shots, Film, Turntable…), then Render…, Export… and the convergence line at its foot. As the web's #rtBar: when the stage is too short for it above PARTS,
/// the rows above Render… scroll and the foot stays put; PARTS keeps its height. ◂ puts the panel away to a MAIN ▸ tab.
@MainActor
final class ControlsPanel: StagePanel {
    /// Wide enough that no label, note, button or segmented row in any fold wraps, clips or leaves the column, with the scroller's
    /// gutter taken out of the rows (gate panelfit; reds panelNarrow = 40 pt back, panelCramped = the 204 pt it was).
    static var width: CGFloat { Document.mutated("panelOld") ? 184 : Document.mutated("panelNarrow") ? fitWidth - 40 : Document.mutated("panelCramped") ? 204 : fitWidth }
    static let fitWidth: CGFloat = 252
    /// Every window starts with all its folds shut, so the column fits the stage; one a person opens stays open in that window.
    /// Test scripts start with the usual ones open (they click rows inside them) unless RENDRE_TEST_FOLDS=shut asks for the app's own start.
    static var startsFolded: Bool {
        (TestScript.path == nil || ProcessInfo.processInfo.environment["RENDRE_TEST_FOLDS"] == "shut") && !Document.mutated("foldsOpenAtStart")
    }

    /// Opening a section shuts the others, so the column stays short: SCENE, VIEW, CAMERA, IMAGE, LOOK, ANIMATION, and the
    /// sections inside LOOK among themselves. Test scripts that start with the usual ones open keep them.
    var oneAtATime = ControlsPanel.startsFolded && !Document.mutated("foldsFree")

    let explodreButton = NSButton(title: "Explodre", target: nil, action: nil)
    let measureButton = NSButton(title: "Measure", target: nil, action: nil)
    let markupButton = NSButton(title: "Markup", target: nil, action: nil)
    /// Region (View › Region Render) and the composition guides (View › Composition Guides), as the web's VIEW has them.
    let regionButton = NSButton(title: "Region", target: nil, action: nil)
    let guidesKey = LookPanel.key("GUIDES")
    let guidesSeg = NSSegmentedControl(labels: ["Off", "Thirds", "Center", "Both"], trackingMode: .selectOne, target: nil, action: nil)
    var onRegion: (() -> Void)?, onGuides: ((String) -> Void)?
    /// Section (an advanced tool, shown when Preferences turns it on): the axis, flip and slice under it while on.
    let sectionButton = NSButton(title: "Section", target: nil, action: nil)
    let sectionAxis = NSSegmentedControl(labels: ["X", "Y", "Z"], trackingMode: .selectOne, target: nil, action: nil)
    let sectionFlip = NSButton(title: "", target: nil, action: nil)
    let sectionSlice = SliderRow(title: "Slice", unit: "", lo: -100, hi: 100, k: 1, digits: 0, tip: "Where the plane cuts, across the model")
    private(set) var sectionRow: NSView!
    let explodre = ExplodrePanel()
    /// Filigrana (a .rendre's cage from Unreason): the switch and its three rows, shown only when the scene carries one.
    let filiBox = ChoiceButton(checkboxWithTitle: "Filigrana", target: nil, action: nil)
    let filiLinesBox = ChoiceButton(checkboxWithTitle: "Lines", target: nil, action: nil)
    let filiCreaseBox = ChoiceButton(checkboxWithTitle: "Crease & boundary dashes", target: nil, action: nil)
    let filiMembraneBox = ChoiceButton(checkboxWithTitle: "Membrane", target: nil, action: nil)
    let filiRow = NSStackView()
    /// A switch flipped: "on", "lines", "creaseDashes" or "membrane", and its new state.
    var onFili: ((String, Bool) -> Void)?
    /// CAMERA, IMAGE, QUALITY, DEPTH OF FIELD, EXPOSURE, ADVANCED / LENS (LookPanel.swift).
    let look = LookPanel()
    let importButton = NSButton(title: "Import…", target: nil, action: nil)
    let addToSceneBox = ChoiceButton(checkboxWithTitle: "Add to scene", target: nil, action: nil)
    let clearButton = NSButton(title: "Clear scene", target: nil, action: nil)
    /// The working strip under the panel's first line (WorkStrip.swift).
    let workStrip = WorkStrip(thickness: 2)
    /// Model size: the model's real long edge and where its scale came from (SceneSize.swift).
    let sceneSize = SceneSizeRow()
    let lookFold = LookPanel.fold("LOOK", top: true)
    /// SCENE and VIEW fold as the other drawers do; each holds its rows in one box.
    let sceneFold = LookPanel.fold("SCENE", top: true), viewFold = LookPanel.fold("VIEW", top: true)
    let sceneBox = NSStackView(), viewBox = NSStackView()
    let abButton = NSButton(title: "Compare A/B", target: nil, action: nil)
    let lensButton = NSButton(title: "Lens", target: nil, action: nil)
    let moodsButton = NSButton(title: "Moods", target: nil, action: nil)
    /// The Moods strip (Moods.swift), shown under its button while it is on.
    let moods = MoodsPanel()
    let looksButton = NSButton(title: "Looks", target: nil, action: nil)
    /// The Looks strip (Looks.swift), shown under its button while it is on.
    let looks = LooksPanel()
    let shotsButton = NSButton(title: "Shots", target: nil, action: nil)
    let filmButton = NSButton(title: "Film", target: nil, action: nil)
    let motionButton = NSButton(title: "Motion", target: nil, action: nil)
    let turnButton = NSButton(title: "Turntable…", target: nil, action: nil)
    let lightingButton = NSButton(title: "Edit…", target: nil, action: nil)
    /// RENDER: a still or an animation, each with + to add it to Batch as it is set now, and the animation's summary line.
    let renderButton = NSButton(title: "Still…", target: nil, action: nil)
    let stillBatchButton = NSButton(title: "+", target: nil, action: nil)
    let animRenderButton = NSButton(title: "Animation…", target: nil, action: nil)
    let animBatchButton = NSButton(title: "+", target: nil, action: nil)
    let animSummary = NSTextField(wrappingLabelWithString: "")
    let animFold = LookPanel.fold("ANIMATION", top: true)
    private(set) var animBox: AnimationBox!
    let lookDrawer = NSStackView()
    private(set) var animOpen = false
    var onAnimPlay: (() -> Void)?, onAnimStop: (() -> Void)?, onAnimScrub: ((Double) -> Void)?, onAnimLength: ((Double) -> Void)?
    var onAnimFps: ((Int) -> Void)?, onAnimCam: ((AnimSettings.Cam) -> Void)?, onAnimShot: ((String) -> Void)?, onAnimSwitch: ((String, Bool) -> Void)?
    var onStillBatch: (() -> Void)?, onAnimRender: (() -> Void)?, onAnimBatch: (() -> Void)?, onAnimKey: (() -> Void)?
    /// A TRACKS row: its action ("camera", "dome", "part", "colour", "material", "steep", "colours", "clear", "roll") and the values it carries.
    var onTrack: ((String, [String: Double]) -> Void)?
    let exportButton = NSButton(title: "Export…", target: nil, action: nil)
    let status = NSTextField(labelWithString: "")
    let collapseButton = NSButton(title: "", target: nil, action: nil)
    /// The tab the put-away panel leaves at the stage's top-left.
    let showButton = PanelTab("MAIN", tip: "Show the main panel")
    private(set) var isCollapsed = false
    /// Put away or shown (the viewport also hides the panel while a still renders).
    var onCollapse: ((Bool) -> Void)?

    var onExplodre: (() -> Void)?, onMeasure: (() -> Void)?, onMarkup: (() -> Void)?
    var onSection: (() -> Void)?, onSectionAxis: ((Int) -> Void)?, onSectionFlip: (() -> Void)?, onSectionSlice: ((Double) -> Void)?
    var onImport: (() -> Void)?, onAddToScene: ((Bool) -> Void)?, onClear: (() -> Void)?
    var onCompare: (() -> Void)?, onLens: (() -> Void)?, onMoods: (() -> Void)?, onLooks: (() -> Void)?, onShots: (() -> Void)?, onFilm: (() -> Void)?, onMotion: (() -> Void)?, onTurntable: (() -> Void)?
    var onRender: (() -> Void)?, onExport: (() -> Void)?

    private let lookRows: [NSView]
    private(set) var lookOpen = true
    /// The rows above the foot, in a scroller that gives way before PARTS does.
    let scroll = NSScrollView()
    private let rowsDoc = FlippedView()
    private var rowsHeight: NSLayoutConstraint!
    private var rowsCap: NSLayoutConstraint!
    /// The rows' trailing inset: the scroller's width while the rows scroll, so it never covers a field.
    private var rowsTrail: NSLayoutConstraint!
    private var rowsStack: NSStackView!
    private(set) var footStack: NSStackView!

    init() {
        lookRows = [abButton, lensButton, moodsButton, looksButton]
        super.init(frame: .zero)
        for (b, sym, t, a) in [(measureButton, "ruler", "Click two points on the surface for the distance in real mm", #selector(measurePressed(_:))),
                               (markupButton, "pencil.tip", "Draw arrows, freehand marks and text labels over the render", #selector(markupPressed(_:))),
                               (regionButton, "rectangle.dashed", "Drag a box: only the box keeps refining", #selector(regionPressed(_:))),
                               (sectionButton, "square.split.diagonal", "Slice the model with a plane to see inside it", #selector(sectionPressed(_:))),
                               (importButton, "square.and.arrow.down", "Import a model: STL, OBJ, glTF, 3DM", #selector(importPressed(_:))),
                               (clearButton, "arrow.counterclockwise", "Clear the scene", #selector(clearPressed(_:))),
                               (abButton, "arrow.left.arrow.right", "Capture the look, change one thing, capture again", #selector(abPressed(_:))),
                               (lensButton, "circle.dashed", "Try a material or environment in a circle", #selector(lensPressed(_:))),
                               (moodsButton, "dice", "A starting look: colors, finishes, studio, lights", #selector(moodsPressed(_:))),
                               (looksButton, "swatchpalette", "Colorways: every part’s material and visibility, saved", #selector(looksPressed(_:))),
                               (renderButton, "arrow.down", "Render one picture at full size", #selector(renderPressed(_:))),
                               (animRenderButton, "arrow.down", "Render every animation type that is on, as Play shows it", #selector(animRenderPressed(_:))),
                               (exportButton, "plus.square", "The re-editable scene, or a GLB for Rhino / Blender", #selector(exportPressed(_:)))] {
            b.image = NSImage(systemSymbolName: sym, accessibilityDescription: nil)?
                .withSymbolConfiguration(.init(pointSize: 11, weight: .semibold))
            b.imagePosition = .imageLeading; b.imageHugsTitle = true
            b.bezelStyle = .push; b.controlSize = .large; b.alignment = .left
            b.target = self; b.action = a
            tip(b, t)
        }
        renderButton.bezelColor = .controlAccentColor
        addToSceneBox.target = self; addToSceneBox.action = #selector(addPressed(_:))
        addToSceneBox.font = .systemFont(ofSize: 12)
        tip(addToSceneBox, "The next Import lands beside what’s on the stage")
        lookFold.target = self; lookFold.action = #selector(foldPressed(_:))
        tip(lookFold, "Compare, lens, moods, looks, quality, exposure")
        animFold.target = self; animFold.action = #selector(animFoldPressed(_:))
        tip(animFold, "Play, camera, explode, motion, lighting")
        wireAnimation()
        status.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        status.textColor = .quietText
        status.lineBreakMode = .byTruncatingTail
        explodreButton.setButtonType(.pushOnPushOff)
        looksButton.setButtonType(.pushOnPushOff)
        moodsButton.setButtonType(.pushOnPushOff)
        measureButton.setButtonType(.pushOnPushOff)
        markupButton.setButtonType(.pushOnPushOff)
        regionButton.setButtonType(.pushOnPushOff)
        guidesSeg.controlSize = .small; guidesSeg.font = .systemFont(ofSize: 11); guidesSeg.segmentDistribution = .fillProportionally
        guidesSeg.target = self; guidesSeg.action = #selector(guidesPicked(_:))
        for (i, t) in ["No guides", "Rule of thirds", "Center cross", "Thirds and center"].enumerated() { guidesSeg.setToolTip(Prefs.tooltips ? t : nil, forSegment: i) }
        tip(guidesSeg, "Composition guides on the frame, never rendered")
        guidesSeg.setAccessibilityLabel("Guides")
        guidesSeg.selectedSegment = Prefs.safeGuideIds.firstIndex(of: Prefs.safeGuides) ?? 0
        sectionButton.setButtonType(.pushOnPushOff)
        sectionAxis.controlSize = .small; sectionAxis.segmentDistribution = .fillEqually; sectionAxis.selectedSegment = 1
        sectionAxis.target = self; sectionAxis.action = #selector(sectionAxisPicked(_:))
        tip(sectionAxis, "The axis the plane cuts across")
        sectionFlip.image = NSImage(systemSymbolName: "arrow.left.arrow.right", accessibilityDescription: "Flip")
        sectionFlip.bezelStyle = .push; sectionFlip.controlSize = .small
        sectionFlip.target = self; sectionFlip.action = #selector(sectionFlipPressed(_:))
        tip(sectionFlip, "Keep the other side")
        sectionSlice.onChange = { [weak self] v, _ in self?.onSectionSlice?(v) }
        let axRow = NSStackView(views: [sectionAxis, sectionFlip]); axRow.spacing = 6
        let sr = NSStackView(views: [axRow, sectionSlice]); sr.orientation = .vertical; sr.alignment = .leading; sr.spacing = 6
        sectionSlice.widthAnchor.constraint(equalTo: sr.widthAnchor).isActive = true
        axRow.widthAnchor.constraint(equalTo: sr.widthAnchor).isActive = true
        sr.isHidden = true
        sectionRow = sr
        explodre.isHidden = true
        for (b, t, indent) in [(filiBox, "The cage from Unreason: gold and diamond points", false),
                               (filiLinesBox, "The cage’s edges, drawn over the render", true),
                               (filiCreaseBox, "Solid at creases, dash-dot on open edges", true),
                               (filiMembraneBox, "A faint glass film across each cage face", true)] {
            b.font = .systemFont(ofSize: 12); b.target = self; b.action = #selector(filiPressed(_:))
            tip(b, t)
            let wrap = NSStackView(views: [b]); wrap.edgeInsets = NSEdgeInsets(top: 0, left: indent ? 14 : 0, bottom: 0, right: 0)
            filiRow.addArrangedSubview(wrap)
        }
        filiRow.orientation = .vertical; filiRow.alignment = .leading; filiRow.spacing = 2
        filiRow.isHidden = true
        looks.isHidden = true
        moods.isHidden = true
        let sep0 = NSBox(), sep1 = NSBox(), sep2 = NSBox(), sepL = NSBox(), sep3 = NSBox()
        for s in [sep0, sep1, sep2, sepL, sep3] { s.boxType = .separator }
        collapseButton.image = NSImage(systemSymbolName: "chevron.left", accessibilityDescription: "Collapse")?
            .withSymbolConfiguration(.init(pointSize: 9, weight: .bold))
        collapseButton.isBordered = false; collapseButton.bezelStyle = .regularSquare
        collapseButton.contentTintColor = .quietText
        collapseButton.target = self; collapseButton.action = #selector(collapsePressed(_:))
        tip(collapseButton, "Collapse the main panel")
        collapseButton.setAccessibilityLabel("Collapse the main panel")
        collapseButton.translatesAutoresizingMaskIntoConstraints = false
        showButton.onClick = { [weak self] in self?.setCollapsed(false) }
        showButton.isHidden = true
        for (box, views) in [(sceneBox, [importButton, addToSceneBox, sceneSize, clearButton] as [NSView]), (viewBox, [measureButton, markupButton, regionButton, guidesKey, guidesSeg, sectionButton, sectionRow!, filiRow])] {
            for v in views { box.addArrangedSubview(v) }
            box.orientation = .vertical; box.alignment = .leading; box.spacing = 6
        }
        viewBox.setCustomSpacing(10, after: regionButton); viewBox.setCustomSpacing(3, after: guidesKey)
        for (i, (f, t)) in [(sceneFold, "Import, size, add to the scene, clear it"), (viewFold, "Measure, markup, region, guides, section")].enumerated() {
            f.tag = i; f.target = self; f.action = #selector(drawerPressed(_:)); tip(f, t)
            setDrawer(i, !Self.startsFolded)
        }
        func takeOnLeave(_ v: NSView) { (v as? TypedField)?.takesOnLeave = true; v.subviews.forEach(takeOnLeave) }
        (look.cameraViews + look.lowerViews + [sectionSlice]).forEach(takeOnLeave)
        animBox = AnimationBox(panel: self)
        lookDrawer.orientation = .vertical; lookDrawer.alignment = .leading; lookDrawer.spacing = 6
        for v in [abButton, lensButton, moodsButton, moods, looksButton, looks, sepL] + look.lowerViews { lookDrawer.addArrangedSubview(v) }
        lookDrawer.setCustomSpacing(8, after: moodsButton); lookDrawer.setCustomSpacing(10, after: moods)
        lookDrawer.setCustomSpacing(8, after: looksButton); lookDrawer.setCustomSpacing(10, after: looks); lookDrawer.setCustomSpacing(8, after: sepL)
        var stacked: [NSView] = [sceneFold, sceneBox, sep0, viewFold, viewBox]
        stacked += look.cameraViews
        stacked += [sep1, lookFold, lookDrawer, sep3, animFold, animBox]
        let rows = NSStackView(views: stacked)
        rows.orientation = .vertical; rows.alignment = .leading; rows.spacing = 6
        rows.setCustomSpacing(10, after: viewBox)
        rows.setCustomSpacing(10, after: sceneBox); rows.setCustomSpacing(8, after: sep0)
        rows.setCustomSpacing(10, after: look.lens); rows.setCustomSpacing(8, after: sep1); rows.setCustomSpacing(8, after: sep3)
        rows.setCustomSpacing(10, after: lookDrawer)
        rows.setCustomSpacing(10, after: look.viewsRow)
        rows.setCustomSpacing(3, after: look.angleKey); rows.setCustomSpacing(3, after: look.cropKey); rows.setCustomSpacing(10, after: look.angles)
        look.onFold = { [weak self] in self?.needsLayout = true }
        look.onOpening = { [weak self] f in self?.shutOthers(than: f) }
        look.onOpened = { [weak self] f in self?.bringIntoView(f) }
        rows.translatesAutoresizingMaskIntoConstraints = false
        for b in [stillBatchButton, animBatchButton] {
            b.bezelStyle = .push; b.controlSize = .large; b.target = self
            b.setContentHuggingPriority(.required, for: .horizontal)
            b.widthAnchor.constraint(equalToConstant: 34).isActive = true
        }
        stillBatchButton.action = #selector(stillBatchPressed(_:)); animBatchButton.action = #selector(animBatchPressed(_:))
        tip(stillBatchButton, "Add this still to Batch as it is set now"); tip(animBatchButton, "Add this animation to Batch as it is set now")
        let renderHead = Self.head("RENDER")
        let stillRow = NSStackView(views: [renderButton, stillBatchButton]), animRow = NSStackView(views: [animRenderButton, animBatchButton])
        for r in [stillRow, animRow] { r.spacing = 6; r.distribution = .fill }
        animSummary.font = .systemFont(ofSize: 10); animSummary.textColor = .quietText
        animSummary.maximumNumberOfLines = 3; animSummary.preferredMaxLayoutWidth = Self.width - 20
        let foot = NSStackView(views: [sep2, renderHead, stillRow, animRow, animSummary, exportButton, status])
        foot.orientation = .vertical; foot.alignment = .leading; foot.spacing = 6
        foot.setCustomSpacing(10, after: sep2); foot.setCustomSpacing(4, after: renderHead); foot.setCustomSpacing(8, after: animSummary)
        foot.translatesAutoresizingMaskIntoConstraints = false
        rowsDoc.translatesAutoresizingMaskIntoConstraints = false
        rowsDoc.addSubview(rows)
        scroll.documentView = rowsDoc
        scroll.drawsBackground = false; scroll.hasVerticalScroller = true; scroll.autohidesScrollers = true
        scroll.scrollerStyle = .legacy;   // drawn while there is more below, never over a control
        scroll.scrollerInsets = NSEdgeInsets(top: 20, left: 0, bottom: 0, right: 0);   // clear of ‹
        scroll.verticalScrollElasticity = .none
        scroll.automaticallyAdjustsContentInsets = false; scroll.contentInsets = NSEdgeInsets()   // else a title-bar inset shifts the rows
        scroll.translatesAutoresizingMaskIntoConstraints = false
        addSubview(scroll); addSubview(foot)
        addSubview(collapseButton)   // over the rows' scroller, on the SCENE line
        addSubview(workStrip)
        for v in [lookDrawer, animBox, sep3, sceneBox, viewBox, sceneSize, measureButton, markupButton, regionButton, guidesSeg, sectionButton, sectionRow!, moods, looks, sep0, importButton, clearButton, sep1, sepL] + lookRows
            + [look.angles, look.fit, look.lens, look.shiftV, look.shiftH, look.quality, look.bounceRow!, look.aperture, look.focus, look.focusPick, look.exposure,
               look.bloom, look.bloomSpread, look.aberration, look.whiteBalance, look.contrast, look.saturation, look.vignette,
               look.sharpen, look.viewsRow!, look.image.aspect, look.image.sizeRow!, look.image.readout] as [NSView] { v.widthAnchor.constraint(equalTo: rows.widthAnchor).isActive = true }
        for v in [sep2, stillRow, animRow, animSummary, exportButton, status] { v.widthAnchor.constraint(equalTo: foot.widthAnchor).isActive = true }
        // the scroller asks for all its rows, and gives way (below PARTS's list) when the stage is short
        rowsHeight = scroll.heightAnchor.constraint(equalTo: rows.heightAnchor)
        rowsHeight.priority = .init(470)
        rowsCap = scroll.heightAnchor.constraint(lessThanOrEqualToConstant: 100_000)
        rowsTrail = rows.trailingAnchor.constraint(equalTo: rowsDoc.trailingAnchor)
        rowsStack = rows; footStack = foot
        for st in [rows, foot] { st.setHuggingPriority(.required, for: .vertical) }
        // a row that settles its height later (a wrapped note) moves the edges: fit again
        rowsDoc.postsFrameChangedNotifications = true
        NotificationCenter.default.addObserver(forName: NSView.frameDidChangeNotification, object: rowsDoc, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.needsLayout = true }
        }
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: Self.width),
            scroll.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10), scroll.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -3),   // its scroller stands in the margin
            scroll.topAnchor.constraint(equalTo: topAnchor, constant: 10),
            scroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 60),
            scroll.heightAnchor.constraint(lessThanOrEqualTo: rows.heightAnchor),
            rowsHeight, rowsCap,
            rowsDoc.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor),
            rows.leadingAnchor.constraint(equalTo: rowsDoc.leadingAnchor), rowsTrail,
            rows.topAnchor.constraint(equalTo: rowsDoc.topAnchor), rows.bottomAnchor.constraint(equalTo: rowsDoc.bottomAnchor),
            foot.topAnchor.constraint(equalTo: scroll.bottomAnchor, constant: 10),
            foot.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10), foot.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
            foot.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -10),
            collapseButton.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            collapseButton.centerYAnchor.constraint(equalTo: topAnchor, constant: 21),   // on the SCENE line, unscrolled
            workStrip.topAnchor.constraint(equalTo: topAnchor, constant: 27), workStrip.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            workStrip.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
        ])
        setLookOpen(!Self.startsFolded)
        setAnimationOpen(false)
    }
    required init?(coder: NSCoder) { fatalError() }

    func setCollapsed(_ c: Bool) {
        isCollapsed = c
        onCollapse?(c)
    }
    @objc private func collapsePressed(_ s: Any?) { setCollapsed(true) }

    /// The column's height available on the stage (the viewport says: down to PARTS).
    var room: (() -> CGFloat)?

    override func layout() {
        super.layout()
        if let r = room?() { fit(room: r) }
    }

    /// rtBarFit: given the column's room on the stage, the scroller's height is cut at the deepest row edge that fits,
    /// so its resting cut never halves a row; no cap when everything fits.
    func fit(room: CGFloat) {
        rowsStack.layoutSubtreeIfNeeded(); footStack.layoutSubtreeIfNeeded()
        let total = rowsStack.fittingSize.height
        let avail = room - 10 - 10 - 10 - footStack.fittingSize.height
        var cap: CGFloat = 100_000
        if avail < total {
            let H = rowsStack.bounds.height
            // a tall row (the Moods or Looks strip, Explodre's rows) cuts between its own controls, never above the whole of it
            func controls(_ v: NSView) -> [NSView] { v.isHidden ? [] : (v is NSControl || v is SliderRow || v is SceneSizeRow ? [v] : v.subviews.flatMap(controls)) }
            var edges: [CGFloat] = []
            for v in rowsStack.arrangedSubviews where !v.isHidden && !(v is NSBox) {   // a rule at the cut would double the foot's
                edges.append(H - v.frame.minY)
                if v.frame.height > 80 { edges += controls(v).map { H - $0.convert($0.bounds, to: rowsStack).minY } }
            }
            cap = max(60, edges.filter { $0 <= avail }.max() ?? avail)
        }
        if abs(rowsCap.constant - cap) > 0.5 { rowsCap.constant = cap }
        let trail: CGFloat = avail < total ? -4 : -7   // beside the scroller, or on the foot's edge
        if rowsTrail.constant != trail { rowsTrail.constant = trail }
    }

    /// The rows are taller than the stage leaves for them.
    var rowsScroll: Bool { rowsStack.fittingSize.height > scroll.frame.height + 1 }

    static func head(_ s: String) -> NSTextField {
        let l = NSTextField(labelWithString: s)
        l.font = PanelText.headFont; l.textColor = .labelColor
        return l
    }

    /// The section heads in the column's order, each with whether it is open and how it shuts.
    private var sections: [(head: NSButton, open: Bool, shut: () -> Void)] {
        [(sceneFold, !sceneBox.isHidden, { self.setDrawer(0, false) }), (viewFold, !viewBox.isHidden, { self.setDrawer(1, false) }),
         (look.cameraHead, look.open[4], { self.look.setOpen(4, false) }), (look.image.fold, look.open[6], { self.look.setOpen(6, false) }),
         (lookFold, lookOpen, { self.setLookOpen(false) }), (animFold, animOpen, { self.setAnimationOpen(false) })]
    }
    private var lookSections: [(head: NSButton, open: Bool, shut: () -> Void)] {
        look.lowerFolds.map { i, f in (f, look.open[i], { self.look.setOpen(i, false) }) }
    }

    /// A section is about to open: its neighbors shut, a number still being typed in one of them taken first.
    private func shutOthers(than head: NSButton) {
        guard oneAtATime else { return }
        let others = (lookSections.contains { $0.head === head } ? lookSections : sections).filter { $0.head !== head && $0.open }
        guard !others.isEmpty else { return }
        if let field = (window?.firstResponder as? NSText)?.delegate as? NSView, field.isDescendant(of: rowsDoc) { window?.makeFirstResponder(nil) }
        others.forEach { $0.shut() }
    }

    /// A section just opened: its head and rows come into view, from the head down when they are taller than the column.
    private func bringIntoView(_ head: NSButton) {
        guard oneAtATime, window != nil else { return }
        needsLayout = true; layoutSubtreeIfNeeded()
        superview?.layoutSubtreeIfNeeded()
        // the rows down to the next head (or the end of the stack that holds this one)
        guard let stack = head.superview as? NSStackView, let at = stack.arrangedSubviews.firstIndex(of: head) else { return }
        var r = head.convert(head.bounds, to: rowsDoc)
        for v in stack.arrangedSubviews[(at + 1)...] {
            if v is FoldButton { break }
            if !v.isHidden { r = r.union(v.convert(v.bounds, to: rowsDoc)) }
        }
        r.size.height = min(r.height, scroll.contentView.bounds.height)
        rowsDoc.scrollToVisible(r)
    }

    /// The fold's header reads as the section heads do, its chevron down while open.
    func setLookOpen(_ open: Bool) {
        let opens = open && !lookOpen
        if opens { shutOthers(than: lookFold) }
        defer { if opens { bringIntoView(lookFold) } }
        lookOpen = open
        lookFold.image = NSImage(systemSymbolName: open ? "chevron.down" : "chevron.right", accessibilityDescription: open ? "Collapse" : "Expand")?
            .withSymbolConfiguration(.init(pointSize: 8, weight: .bold))
        lookDrawer.isHidden = !open
        needsLayout = true
    }

    /// ANIMATION open or folded, its chevron down while open.
    func setAnimationOpen(_ open: Bool) {
        let opens = open && !animOpen
        if opens { shutOthers(than: animFold) }
        defer { if opens { bringIntoView(animFold) } }
        animOpen = open
        animFold.image = NSImage(systemSymbolName: open ? "chevron.down" : "chevron.right", accessibilityDescription: open ? "Collapse" : "Expand")?
            .withSymbolConfiguration(.init(pointSize: 8, weight: .bold))
        animBox.isHidden = !open
        needsLayout = true
    }

    private func wireAnimation() {
        for (b, a) in [(shotsButton, #selector(shotsPressed(_:))), (filmButton, #selector(filmPressed(_:))), (lightingButton, #selector(filmPressed(_:))),
                       (motionButton, #selector(motionPressed(_:))), (turnButton, #selector(turnPressed(_:))), (explodreButton, #selector(explodrePressed(_:)))] {
            b.target = self; b.action = a
        }
        tip(shotsButton, "Pick a move, scrub it, weigh it"); tip(turnButton, "Start, End, Zoom, Cam Pan and Ease for the spin")
        tip(filmButton, "Capture ◆ keys for the camera, lights and materials"); tip(lightingButton, "Capture ◆ keys for the camera, lights and materials")
        tip(motionButton, "Every moving part: choose, retime, solo, play all"); tip(explodreButton, "Spread, pattern, order and feel of the explode")
    }

    /// The drawer and the summary under RENDER, as the document has them.
    func syncAnimation(_ d: Document) {
        animBox.sync(d)
        animSummary.stringValue = d.animSummary
        needsLayout = true
    }

    func syncAnimationClock(playing: Bool, p: Double, duration: Double, session: Bool) {
        animBox.syncClock(playing: playing, p: p, duration: duration, session: session)
    }

    /// rtConvState: the honest convergence word by sample count, then the count.
    static func convergence(_ spp: Int) -> String {
        spp >= 4096 ? "converged" : spp >= 512 ? "clean" : spp >= 96 ? "settling" : spp > 0 ? "resolving" : "starting"
    }

    func setStatus(spp: Int?) {
        guard let spp else { status.stringValue = ""; return }
        let s = NSMutableAttributedString(string: "\(Self.convergence(spp)) · ", attributes: [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .regular), .foregroundColor: NSColor.quietText])
        s.append(NSAttributedString(string: "\(spp) sample\(spp == 1 ? "" : "s")", attributes: [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .bold), .foregroundColor: NSColor.labelColor]))
        status.attributedStringValue = s
    }

    /// The Explodre button lit and its rows shown (opening LOOK / ANIMATION, where they live), or both put away.
    func setExplodreOpen(_ on: Bool) {
        explodreButton.state = on ? .on : .off
        // only as its rows first show: the solve landing later leaves the section a person has moved on to
        if on && !animOpen && explodre.isHidden { setAnimationOpen(true) }
        explodre.isHidden = !on
    }

    /// rtFiliSyncUI: the row shows only with a cage; the three rows dim while it is off, Crease while Lines is off.
    func showFili(on: Bool?, lines: Bool = true, crease: Bool = true, membrane: Bool = false) {
        filiRow.isHidden = on == nil
        guard let on else { return }
        filiBox.state = on ? .on : .off
        filiLinesBox.state = lines ? .on : .off; filiCreaseBox.state = crease ? .on : .off; filiMembraneBox.state = membrane ? .on : .off
        filiLinesBox.isEnabled = on; filiMembraneBox.isEnabled = on; filiCreaseBox.isEnabled = on && lines
        needsLayout = true
    }

    /// The Moods button lit and its strip shown (opening LOOK / ANIMATION), or both put away.
    func setMoodsOpen(_ on: Bool) {
        moodsButton.state = on ? .on : .off
        if on && !lookOpen { setLookOpen(true) }
        moods.isHidden = !on
        needsLayout = true
    }

    /// The Looks button lit and its strip shown (opening LOOK / ANIMATION), or both put away.
    func setLooksOpen(_ on: Bool) {
        looksButton.state = on ? .on : .off
        if on && !lookOpen { setLookOpen(true) }
        looks.isHidden = !on
        needsLayout = true
    }

    var buttons: [NSView] { [explodreButton, filiBox, filiLinesBox, filiCreaseBox, filiMembraneBox, importButton, addToSceneBox, clearButton, lookFold, animFold, renderButton, stillBatchButton, animRenderButton, animBatchButton, exportButton, shotsButton, filmButton, lightingButton, motionButton, turnButton] + lookRows }

    @objc private func explodrePressed(_ s: Any?) { onExplodre?() }
    @objc private func filiPressed(_ s: NSButton) {
        let key = s === filiBox ? "on" : s === filiLinesBox ? "lines" : s === filiCreaseBox ? "creaseDashes" : "membrane"
        onFili?(key, s.state == .on)
    }
    @objc private func measurePressed(_ s: Any?) { onMeasure?() }
    @objc private func markupPressed(_ s: Any?) { onMarkup?() }
    @objc private func regionPressed(_ s: Any?) { onRegion?() }
    @objc private func guidesPicked(_ s: NSSegmentedControl) { if s.selectedSegment >= 0 { onGuides?(Prefs.safeGuideIds[s.selectedSegment]) } }
    func showRegion(_ on: Bool) { regionButton.state = on ? .on : .off }
    func showGuides(_ id: String) { guidesSeg.selectedSegment = Prefs.safeGuideIds.firstIndex(of: id) ?? 0 }
    @objc private func sectionPressed(_ s: Any?) { onSection?() }
    @objc private func sectionAxisPicked(_ s: NSSegmentedControl) { onSectionAxis?(s.selectedSegment) }
    @objc private func sectionFlipPressed(_ s: Any?) { onSectionFlip?() }

    /// Section's button shows only with the tool turned on in Preferences; its rows while it cuts.
    func showSection(available: Bool, on: Bool, axis: Int, slice: Double) {
        sectionButton.isHidden = !available
        sectionButton.state = on ? .on : .off
        sectionRow.isHidden = !(available && on)
        sectionAxis.selectedSegment = axis
        sectionSlice.show(slice)
        needsLayout = true
    }
    @objc private func importPressed(_ s: Any?) { onImport?() }
    @objc private func addPressed(_ s: NSButton) { onAddToScene?(s.state == .on) }
    @objc private func clearPressed(_ s: Any?) { onClear?() }
    @objc private func foldPressed(_ s: Any?) { setLookOpen(!lookOpen) }
    @objc private func animFoldPressed(_ s: Any?) { setAnimationOpen(!animOpen) }
    @objc private func stillBatchPressed(_ s: Any?) { onStillBatch?() }
    @objc private func animRenderPressed(_ s: Any?) { onAnimRender?() }
    @objc private func animBatchPressed(_ s: Any?) { onAnimBatch?() }
    @objc private func drawerPressed(_ s: NSButton) { setDrawer(s.tag, sceneBox.isHidden && s.tag == 0 || viewBox.isHidden && s.tag == 1) }

    /// SCENE (0) or VIEW (1) open or folded, its chevron down while open.
    func setDrawer(_ i: Int, _ open: Bool) {
        let (f, box) = i == 0 ? (sceneFold, sceneBox) : (viewFold, viewBox)
        let opens = open && box.isHidden
        if opens { shutOthers(than: f) }
        defer { if opens { bringIntoView(f) } }
        box.isHidden = !open
        f.image = NSImage(systemSymbolName: open ? "chevron.down" : "chevron.right", accessibilityDescription: open ? "Collapse" : "Expand")?
            .withSymbolConfiguration(.init(pointSize: 8, weight: .bold))
        needsLayout = true
    }
    @objc private func abPressed(_ s: Any?) { onCompare?() }
    @objc private func lensPressed(_ s: Any?) { onLens?() }
    @objc private func moodsPressed(_ s: Any?) { onMoods?() }
    @objc private func looksPressed(_ s: Any?) { onLooks?() }
    @objc private func shotsPressed(_ s: Any?) { onShots?() }
    @objc private func filmPressed(_ s: Any?) { onFilm?() }
    @objc private func motionPressed(_ s: Any?) { onMotion?() }
    @objc private func turnPressed(_ s: Any?) { onTurntable?() }
    @objc private func renderPressed(_ s: Any?) { onRender?() }
    @objc private func exportPressed(_ s: Any?) { onExport?() }
}

/// The Export & save card (#rtExportDlg): the scene file, Load scene and the GLB hand-off behind one door.
@MainActor
final class ExportCard: StageCard {
    let saveButton: NSButton, loadButton: NSButton, shareButton: NSButton, glbButton: NSButton
    var onSave: (() -> Void)?, onLoad: (() -> Void)?, onShare: (() -> Void)?, onGLB: (() -> Void)?

    init() {
        saveButton = NSButton(title: "Save scene", target: nil, action: nil)
        loadButton = NSButton(title: "Load scene…", target: nil, action: nil)
        shareButton = NSButton(title: "Copy share link", target: nil, action: nil)
        glbButton = NSButton(title: "To Rhino / Blender", target: nil, action: nil)
        super.init(title: "Export & save")
        for (b, sym, t, a) in [(saveButton, "arrow.down", "A re-editable .rendre: model, materials, floor, lighting, imported meshes", #selector(savePressed(_:))),
                               (loadButton, "arrow.up.doc", "A .rendre you saved earlier, or drag one onto the viewport", #selector(loadPressed(_:))),
                               (shareButton, "link", "A link holding this render’s setup, no backend", #selector(sharePressed(_:))),
                               (glbButton, "arrow.up", "A GLB handoff: named real-scale parts, PBR materials, camera, lighting", #selector(glbPressed(_:)))] {
            b.image = NSImage(systemSymbolName: sym, accessibilityDescription: nil)?.withSymbolConfiguration(.init(pointSize: 11, weight: .semibold))
            b.imagePosition = .imageLeading; b.imageHugsTitle = true
            b.bezelStyle = .push; b.controlSize = .large; b.alignment = .left
            b.target = self; b.action = a
            tip(b, t)
            add(b)
        }
        saveButton.bezelColor = .controlAccentColor
    }
    required init?(coder: NSCoder) { fatalError() }

    @objc private func savePressed(_ s: Any?) { onSave?() }
    @objc private func loadPressed(_ s: Any?) { onLoad?() }
    @objc private func sharePressed(_ s: Any?) { onShare?() }
    @objc private func glbPressed(_ s: Any?) { onGLB?() }
}
