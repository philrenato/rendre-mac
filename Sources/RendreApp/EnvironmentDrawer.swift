import AppKit
import RendreScene
import RendreShared

/// The environment drawer, in the web's order: Rotation, Height and Intensity (each one slider and one
/// typed field, the web's ranges and steps), Behind the model (surround / flat), Floor shadow and Floor reflection, Background
/// color, Background image (the backplate a still lands on), then the studios as a
/// two-column grid of thumbnails. Built once with its window; it only reflects the document's state.
@MainActor
final class EnvironmentDrawer: GlassPanel {
    /// A studio was clicked.
    var onPick: ((String) -> Void)?
    /// The background color well moved (sRGB 0…1).
    var onBackground: (([Double]) -> Void)?
    /// A control changed the state; `final` is false while a slider is held, true when the value is committed.
    var onEdit: ((EnvironmentState, Bool) -> Void)?

    private(set) var envState = EnvironmentState()
    private let rot = SliderRow(title: "Rotation", unit: "°", lo: 0, hi: 360, k: 1, digits: 0, tip: "Spin the studio around the model")
    private let height = SliderRow(title: "Height", unit: "", lo: -0.5, hi: 0.5, k: 100, digits: 2, tip: "Raise or lower the studio")
    private let intensity = SliderRow(title: "Intensity", unit: "", lo: 0, hi: 6, k: 100, digits: 2, tip: "Brightness of the environment light")
    private let behind = NSButton(title: "surround", target: nil, action: nil)
    let hdriButton = NSButton(title: "Edit HDRI…", target: nil, action: nil)
    @objc private func hdriPressed() { onEditHDRI?() }
    let bgWell = NSColorWell(style: .default)
    /// Floor shadow (look.floorShadow) and Floor reflection (the Floor's own roughness), 0–100 %.
    let floorShadow = SliderRow(title: "Floor shadow", unit: "%", lo: 0, hi: 100, k: 1, digits: 0,
                                tip: "Shadow on a white floor and a shadow-catcher still; 0 is off")
    let floorReflection = SliderRow(title: "Floor reflection", unit: "%", lo: 0, hi: 100, k: 1, digits: 0,
                                    tip: "How much the floor mirrors the model; 0 is matte")
    var onFloorShadow: ((Double, Bool) -> Void)?, onFloorReflection: ((Double, Bool) -> Void)?
    /// Background image: Load… a picture the still composites over, or clear the one set.
    let backplateButton = NSButton(title: "Load…", target: nil, action: nil)
    var onBackplate: (() -> Void)?
    @objc private func backplatePressed() { onBackplate?() }
    /// Photo: the button without one; its name with Swap and Clear, its placement and its blur with one.
    let photoButton = NSButton(title: "Photo", target: nil, action: nil)
    private let photoName = NSTextField(labelWithString: "")
    let photoSwap = NSButton(title: "Swap", target: nil, action: nil), photoClear = NSButton(title: "Clear", target: nil, action: nil)
    let photoLock = NSButton(checkboxWithTitle: "Lock", target: nil, action: nil)
    let photoFit = NSButton(title: "Fit", target: nil, action: nil), photoMatch = NSButton(title: "Match", target: nil, action: nil)
    let photoBlur = SliderRow(title: "Photo blur", unit: "%", lo: 0, hi: 100, k: 1, digits: 0, tip: "How much of the lens blur of infinity the photo takes")
    private var photoRows: [NSView] = []
    var onPhotoChoose: (() -> Void)?, onPhotoClear: (() -> Void)?, onPhotoFit: (() -> Void)?, onPhotoMatch: (() -> Void)?
    var onPhotoLock: ((Bool) -> Void)?, onPhotoBlur: ((Double, Bool) -> Void)?
    @objc private func photoChosen() { onPhotoChoose?() }
    @objc private func photoCleared() { onPhotoClear?() }
    @objc private func photoFitted() { onPhotoFit?() }
    @objc private func photoMatched() { onPhotoMatch?() }
    @objc private func photoLocked() { onPhotoLock?(photoLock.state == .on) }

    /// The rows under Behind the model, built once: Photo, the name row, Placement and Photo blur.
    private func buildPhotoRows() -> [NSView] {
        for (b, a, words) in [(photoButton, #selector(photoChosen), "a photo behind the model, with its shadow on it"),
                              (photoSwap, #selector(photoChosen), "another photo"), (photoClear, #selector(photoCleared), "take the photo out of the scene"),
                              (photoFit, #selector(photoFitted), "the photo back to filling the frame"), (photoMatch, #selector(photoMatched), "set the camera from lines in the photo"),
                              (photoLock, #selector(photoLocked), "off: drag, pinch or wheel places it; Shift + wheel turns it")] {
            if b !== photoLock { b.bezelStyle = .push }
            b.controlSize = .small; b.font = .systemFont(ofSize: 11)
            b.target = self; b.action = a
            tip(b, words)
        }
        photoName.font = .systemFont(ofSize: 11)
        photoName.textColor = .quietText
        photoName.lineBreakMode = .byTruncatingMiddle
        photoName.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let place = NSTextField(labelWithString: "Placement")
        place.font = .systemFont(ofSize: 11)
        place.textColor = .quietText
        photoBlur.onChange = { [weak self] v, f in self?.onPhotoBlur?(v / 100, f) }
        let name = NSStackView(views: [photoName, NSView(), photoSwap, photoClear])
        let placement = NSStackView(views: [place, NSView(), photoLock, photoFit, photoMatch])
        photoRows = [name, placement, photoBlur]
        for r in [name, placement] { r.orientation = .horizontal; r.spacing = 6 }
        return [photoButton] + photoRows
    }

    /// The photo's rows as the record reads, without reporting back.
    func showPhoto(_ p: PhotoRecord?) {
        photoButton.isHidden = p != nil
        for r in photoRows { r.isHidden = p == nil }
        guard let p else { return }
        photoName.stringValue = p.name
        Tooltips.set(photoName, p.name)
        photoLock.state = p.lock ? .on : .off
        photoBlur.show((p.far * 100).rounded())
    }

    /// The Light Rig fold, above the studio controls (placing lights is lighting the scene, as a studio is).
    let rig = LightRigPanel(frame: .zero)
    private let grid = FlippedView()
    private let scroll = NSScrollView()
    private var items: [EnvItem] = []

    init(frame: NSRect) {
        super.init(frame: frame, role: .sidebar)
        translatesAutoresizingMaskIntoConstraints = false

        let title = NSTextField(labelWithString: "Environment")
        title.font = .systemFont(ofSize: 13, weight: .semibold)
        title.translatesAutoresizingMaskIntoConstraints = false

        for (row, f) in [(rot, \EnvironmentState.rot), (height, \EnvironmentState.height), (intensity, \EnvironmentState.intensity)] as [(SliderRow, WritableKeyPath<EnvironmentState, Double>)] {
            row.onChange = { [weak self] v, final in
                guard let self else { return }
                var s = self.envState; s[keyPath: f] = v
                self.onEdit?(s, final)
            }
        }
        let behindLabel = NSTextField(labelWithString: "Behind the model")
        behindLabel.font = .systemFont(ofSize: 11)
        behindLabel.textColor = .quietText
        behind.bezelStyle = .push
        behind.controlSize = .small
        behind.font = .systemFont(ofSize: 11)
        behind.target = self
        behind.action = #selector(toggleBehind)
        tip(behind, "surround: a clean cove · flat: background color, no floor")
        let behindRow = NSStackView(views: [behindLabel, NSView(), behind])
        behindRow.orientation = .horizontal

        let bgLabel = NSTextField(labelWithString: "Background color")
        bgLabel.font = .systemFont(ofSize: 11)
        bgLabel.textColor = .quietText
        bgWell.color = .white
        bgWell.target = self
        bgWell.action = #selector(backgroundChanged)
        tip(bgWell, "The color behind the product; white also turns the floor white")
        NSLayoutConstraint.activate([bgWell.widthAnchor.constraint(equalToConstant: 44), bgWell.heightAnchor.constraint(equalToConstant: 22)])
        let bgRow = NSStackView(views: [bgLabel, NSView(), bgWell])
        bgRow.orientation = .horizontal

        floorShadow.onChange = { [weak self] v, f in self?.onFloorShadow?(v / 100, f) }
        floorReflection.onChange = { [weak self] v, f in self?.onFloorReflection?(v / 100, f) }
        floorShadow.show(100); floorReflection.show(62)
        let bpLabel = NSTextField(labelWithString: "Background image")
        bpLabel.font = .systemFont(ofSize: 11)
        bpLabel.textColor = .quietText
        backplateButton.bezelStyle = .push; backplateButton.controlSize = .small; backplateButton.font = .systemFont(ofSize: 11)
        backplateButton.target = self; backplateButton.action = #selector(backplatePressed)
        tip(backplateButton, "A backplate: the still lands on this picture (Transparent background comes on)")
        backplateButton.setAccessibilityLabel("Background image")
        let bpRow = NSStackView(views: [bpLabel, NSView(), backplateButton])
        bpRow.orientation = .horizontal

        hdriButton.bezelStyle = .push; hdriButton.controlSize = .small; hdriButton.font = .systemFont(ofSize: 11)
        hdriButton.target = self; hdriButton.action = #selector(hdriPressed)
        tip(hdriButton, "Move, tint or add the studio's lights")
        let controls = NSStackView(views: [rot, height, intensity, behindRow] + buildPhotoRows() + [floorShadow, floorReflection, bgRow, bpRow, hdriButton])
        controls.orientation = .vertical
        controls.alignment = .leading
        controls.spacing = 8
        controls.translatesAutoresizingMaskIntoConstraints = false
        for v in controls.arrangedSubviews { v.widthAnchor.constraint(equalTo: controls.widthAnchor).isActive = true }

        let studios = NSTextField(labelWithString: "STUDIOS")
        studios.font = .systemFont(ofSize: 10, weight: .semibold)
        studios.textColor = .quietText
        studios.translatesAutoresizingMaskIntoConstraints = false

        // One scroll for the whole drawer under its title: the Light Rig, the studio controls and the studios.
        buildGrid()
        grid.translatesAutoresizingMaskIntoConstraints = false
        let content = NSStackView(views: [rig, controls, studios, grid])
        content.orientation = .vertical; content.alignment = .leading; content.spacing = 10
        content.setCustomSpacing(14, after: controls); content.setCustomSpacing(6, after: studios)
        content.edgeInsets = NSEdgeInsets(top: 4, left: 0, bottom: 14, right: 0)
        content.translatesAutoresizingMaskIntoConstraints = false
        let doc = FlippedView()
        doc.translatesAutoresizingMaskIntoConstraints = false
        doc.addSubview(content)
        scroll.documentView = doc
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.translatesAutoresizingMaskIntoConstraints = false

        let edge = NSBox()
        edge.boxType = .separator
        edge.translatesAutoresizingMaskIntoConstraints = false

        for v in [edge, title, scroll] as [NSView] { addSubview(v) }
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: MaterialDrawer.width),
            edge.leadingAnchor.constraint(equalTo: leadingAnchor), edge.topAnchor.constraint(equalTo: topAnchor),
            edge.bottomAnchor.constraint(equalTo: bottomAnchor), edge.widthAnchor.constraint(equalToConstant: 1),
            title.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 14),
            title.topAnchor.constraint(equalTo: topAnchor, constant: 12),
            scroll.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 1),
            scroll.trailingAnchor.constraint(equalTo: trailingAnchor),
            scroll.topAnchor.constraint(equalTo: title.bottomAnchor, constant: 8),
            scroll.bottomAnchor.constraint(equalTo: bottomAnchor),
            doc.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor),
            content.leadingAnchor.constraint(equalTo: doc.leadingAnchor), content.trailingAnchor.constraint(equalTo: doc.trailingAnchor),
            content.topAnchor.constraint(equalTo: doc.topAnchor), content.bottomAnchor.constraint(equalTo: doc.bottomAnchor),
            rig.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 13),
            rig.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -12),
            controls.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 13),
            controls.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -12),
            studios.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 14),
            grid.widthAnchor.constraint(equalToConstant: grid.frame.width),
            grid.heightAnchor.constraint(equalToConstant: grid.frame.height),
        ])
        show(EnvironmentState())
        showPhoto(nil)
        NotificationCenter.default.addObserver(forName: EnvLibrary.thumbReady, object: nil, queue: .main) { [weak self] n in
            let slug = n.userInfo?["slug"] as? String
            MainActor.assumeIsolated { self?.items.first { $0.slug == slug }?.setImage(slug.flatMap { EnvLibrary.shared.thumbnail($0) }) }
        }
    }
    required init?(coder: NSCoder) { fatalError() }

    static let columns = 2, gap: CGFloat = 8, inset: CGFloat = 12, thumbH: CGFloat = 54, labelH: CGFloat = 32

    private func buildGrid() {
        let lib = EnvLibrary.shared
        let bar = NSScroller.preferredScrollerStyle == .legacy ? NSScroller.scrollerWidth(for: .regular, scrollerStyle: .legacy) - 4 : 0   // the tiles end before it
        let w = floor((MaterialDrawer.width - 1 - 2 * Self.inset - Self.gap - bar) / CGFloat(Self.columns))
        let h = Self.thumbH + Self.labelH
        for (i, e) in lib.entries.enumerated() {
            let it = EnvItem(slug: e.slug, name: e.name, frame: NSRect(x: Self.inset + CGFloat(i % Self.columns) * (w + Self.gap),
                                                                       y: CGFloat(i / Self.columns) * (h + Self.gap), width: w, height: h))
            it.onClick = { [weak self] in self?.studioClicked(e.slug) }
            it.onDoubleClick = { [weak self] in self?.onEditHDRI?() }
            it.setImage(lib.thumbnail(e.slug))
            grid.addSubview(it)
            items.append(it)
        }
        let rows = (lib.entries.count + Self.columns - 1) / Self.columns
        grid.frame = NSRect(x: 0, y: 0, width: MaterialDrawer.width - 1, height: CGFloat(rows) * (h + Self.gap) + Self.gap)
    }

    /// The click path, also driven by the test script.
    func studioClicked(_ slug: String) { onPick?(slug) }
    var onEditHDRI: (() -> Void)?

    @objc private func toggleBehind() {
        var s = envState; s.visible.toggle(); onEdit?(s, true)
    }

    @objc private func backgroundChanged() {
        guard let c = bgWell.color.usingColorSpace(.sRGB) else { return }
        onBackground?([Double(c.redComponent), Double(c.greenComponent), Double(c.blueComponent)])
    }

    /// Shows a background color without reporting it back.
    func showBackground(_ c: [Double]) {
        guard c.count >= 3 else { return }
        let now = bgWell.color.usingColorSpace(.sRGB)
        if let n = now, abs(Double(n.redComponent) - c[0]) < 1e-4, abs(Double(n.greenComponent) - c[1]) < 1e-4, abs(Double(n.blueComponent) - c[2]) < 1e-4 { return }
        bgWell.color = NSColor(srgbRed: c[0], green: c[1], blue: c[2], alpha: 1)
    }

    /// View › Background Color…: the well's color panel opens.
    func openBackgroundWell() {
        bgWell.scrollToVisible(bgWell.bounds)
        bgWell.activate(true)
        NSColorPanel.shared.makeKeyAndOrderFront(nil)
    }

    /// Floor shadow and reflection as the scene reads; reflection is off while a white background paints the floor.
    func showFloor(shadow: Double, reflection: Double?, whiteFloor: Bool) {
        floorShadow.show((shadow * 100).rounded())
        if let reflection { floorReflection.show((reflection * 100).rounded()) }
        floorReflection.slider.isEnabled = reflection != nil && !whiteFloor
        floorReflection.textField.isEnabled = floorReflection.slider.isEnabled
        Tooltips.set(floorReflection.slider, whiteFloor ? "A white background paints the floor flat: no reflection shows"
                                                       : "How much the floor mirrors the model; 0 is matte")
    }

    /// The backplate's file name on the button, or Load….
    func showBackplate(_ u: URL?) {
        backplateButton.title = u.map { n in let s = n.lastPathComponent; return s.count > 16 ? String(s.prefix(14)) + "…" : s } ?? "Load…"
        backplateButton.state = u != nil ? .on : .off
        Tooltips.set(backplateButton, u == nil ? "A backplate: the still lands on this picture (Transparent background comes on)" : "Clear the background image")
    }

    /// Shows a state without reporting it back.
    func show(_ s: EnvironmentState) {
        envState = s
        rot.show(s.rot); height.show(s.height); intensity.show(s.intensity)
        behind.title = s.visible ? "flat" : "surround"   // the studio is lighting, never the backdrop
        for it in items { it.active = it.slug == s.slug }
    }

    var shownSlugs: [String] { items.map(\.slug) }
    /// Studios whose thumbnail has not arrived.
    var missingThumbnails: [String] { items.filter { !$0.hasImage }.map(\.slug) }

    /// The test script's way to move a control as a drag would: live values, then one commit.
    func drag(_ field: String, to values: [Double]) {
        let row: SliderRow? = ["rot": rot, "height": height, "intensity": intensity][field]
        guard let row, !values.isEmpty else { return }
        for (i, v) in values.enumerated() { row.slide(to: v, final: i == values.count - 1) }
    }

    func type(_ field: String, _ text: String) {
        (["rot": rot, "height": height, "intensity": intensity][field])?.type(text)
    }

    func clickBehind() { toggleBehind() }

    /// The slider of a field, the studio tile of a slug: where a test script's synthesized events land.
    func sliderControl(_ field: String) -> NSSlider? { (["rot": rot, "height": height, "intensity": intensity][field])?.slider }
    func tile(_ slug: String) -> NSView? { items.first { $0.slug == slug } }
    var tiles: [NSView] { items }

}

/// A labeled value: the slider holds integer positions value·k over lo·k…hi·k (the web's range inputs);
/// the field takes a typed value, clamped to the range and snapped to a slider position, as RT_FIELDS does.
@MainActor
final class SliderRow: NSView, NSTextFieldDelegate {
    var onChange: ((Double, Bool) -> Void)?
    private let lo: Double, k: Double, digits: Int
    private(set) var hi: Double
    /// A typed value may reach past the slider's top (the batch budget: slider to 12 h, field to 72 h).
    var fieldHi: Double?
    let slider = TrackingSlider()
    /// The row's name without its unit (Help lists it so).
    let title: String
    private let field = TypedField()

    init(title: String, unit: String, lo: Double, hi: Double, k: Double, digits: Int, tip text: String) {
        self.lo = lo; self.hi = hi; self.k = k; self.digits = digits; self.title = title
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        // a unit sits beside the name, so every value field lines up at the right edge
        let label = NSTextField(labelWithString: unit.isEmpty ? title : title + " " + unit)
        label.font = .systemFont(ofSize: 11)
        label.textColor = .quietText
        field.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        field.alignment = .right
        field.controlSize = .small
        field.delegate = self
        field.target = self
        field.action = #selector(fieldCommitted)
        slider.minValue = (lo * k).rounded(); slider.maxValue = (hi * k).rounded()
        slider.isContinuous = true
        slider.controlSize = .small
        slider.target = self
        slider.action = #selector(slid)
        slider.onRelease = { [weak self] in
            guard let self else { return }
            self.slide(to: self.slider.doubleValue.rounded() / self.k, final: true)
        }
        tip(slider, text); tip(field, text)
        for v in [label, field, slider] { v.translatesAutoresizingMaskIntoConstraints = false; addSubview(v) }
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: leadingAnchor), label.topAnchor.constraint(equalTo: topAnchor, constant: 2),
            field.trailingAnchor.constraint(equalTo: trailingAnchor),
            field.firstBaselineAnchor.constraint(equalTo: label.firstBaselineAnchor), field.widthAnchor.constraint(equalToConstant: 52),
            slider.leadingAnchor.constraint(equalTo: leadingAnchor), slider.trailingAnchor.constraint(equalTo: trailingAnchor),
            slider.topAnchor.constraint(equalTo: field.bottomAnchor, constant: 3), slider.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
    }
    required init?(coder: NSCoder) { fatalError() }

    private func text(_ v: Double) -> String { String(format: "%.\(digits)f", v) }
    /// The value the slider shows now.
    var value: Double { slider.doubleValue / k }
    /// The typed value's field.
    var textField: NSTextField { field }

    /// The slider's top moves (a clip's length); the value shown stays.
    func setTop(_ top: Double) { hi = top; slider.maxValue = (top * k).rounded() }

    func show(_ v: Double) {
        slider.doubleValue = (min(v, hi) * k).rounded()
        if field.currentEditor() == nil { field.stringValue = text(v) }
    }

    /// Live while the pointer holds the knob; the release commits once (TrackingSlider.onRelease). A change
    /// with no pointer held (keyboard, accessibility) commits at once.
    @objc private func slid() {
        slide(to: slider.doubleValue.rounded() / k, final: !slider.isHeld)
    }

    func slide(to v: Double, final: Bool) {
        let p = max(lo * k, min(hi * k, (v * k).rounded()))
        slider.doubleValue = p
        field.stringValue = text(p / k)
        onChange?(p / k, final)
    }

    @objc private func fieldCommitted() { type(field.stringValue) }

    func type(_ s: String) {
        guard let v = Double(s.trimmingCharacters(in: .whitespaces)) else {
            field.stringValue = text(slider.doubleValue / k)   // text that is not a number keeps the current value
            return
        }
        let raw = max(lo * k, min((fieldHi ?? hi) * k, v * k))
        let p = lo * k + ((raw - lo * k)).rounded()
        slider.doubleValue = min(p, hi * k)
        field.stringValue = text(p / k)
        onChange?(p / k, true)
    }
}

/// An NSSlider that knows when the pointer holds it: AppKit's tracking loop runs inside mouseDown and
/// returns at the release, whatever event the release arrived in, so the release is reported exactly once.
/// Scroll-wheel events pass up the responder chain unchanged, as NSSlider's and the web's range input's do.
@MainActor
final class TrackingSlider: NSSlider {
    private(set) var isHeld = false
    var onRelease: (() -> Void)?
    /// Set by test scripts: moves the knob in place of AppKit's tracking loop, which can end at once on simulated events.
    static var trackHook: ((TrackingSlider) -> Void)?
    override func mouseDown(with e: NSEvent) {
        isHeld = true
        if let hook = Self.trackHook { hook(self) } else { super.mouseDown(with: e) }
        isHeld = false
        onRelease?()
    }
}

/// A flipped document view, so the grid lays out from the top.
final class FlippedView: NSView { override var isFlipped: Bool { true } }

/// One studio: the thumbnail filling a 54 pt band (the web's object-fit: cover) and its name in up to two lines.
@MainActor
final class EnvItem: NSView, NSDraggingSource {
    let slug: String, name: String
    var onClick: (() -> Void)?
    private var down: NSPoint?
    private var dragging = false
    /// Set by test scripts: receives the item a drag would carry instead of a session being started (SwatchView.dragHook).
    static var dragHook: ((NSDraggingItem) -> Void)?
    var active = false { didSet { updateRing() } }
    private let thumb = CALayer()
    private let label: NSTextField
    private(set) var hasImage = false

    // VoiceOver: a studio is a button (press chooses it) with Edit HDRI as an action
    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityRole() -> NSAccessibility.Role? { .button }
    override func accessibilityRoleDescription() -> String? { "studio" }
    override func accessibilityLabel() -> String? { name }
    override func accessibilityValue() -> Any? { active ? "current" : "" }
    override func accessibilityPerformPress() -> Bool { onClick?(); return true }
    override func accessibilityCustomActions() -> [NSAccessibilityCustomAction]? {
        [NSAccessibilityCustomAction(name: "Edit HDRI") { [weak self] in self?.onClick?(); self?.onDoubleClick?(); return true }]
    }

    init(slug: String, name: String, frame: NSRect) {
        self.slug = slug; self.name = name
        label = NSTextField(wrappingLabelWithString: name)
        super.init(frame: frame)
        wantsLayer = true
        layer?.cornerRadius = 9
        layer?.borderWidth = 1
        layer?.masksToBounds = true
        thumb.frame = NSRect(x: 0, y: frame.height - EnvironmentDrawer.thumbH, width: frame.width, height: EnvironmentDrawer.thumbH)
        thumb.contentsGravity = .resizeAspectFill
        thumb.masksToBounds = true
        layer?.addSublayer(thumb)
        label.font = .systemFont(ofSize: 11)
        label.maximumNumberOfLines = 2
        label.cell?.truncatesLastVisibleLine = true
        label.lineBreakMode = .byWordWrapping
        label.cell?.wraps = true
        label.usesSingleLineMode = false
        label.frame = NSRect(x: 6, y: 1, width: frame.width - 12, height: EnvironmentDrawer.labelH - 2)
        addSubview(label)
        Tooltips.set(self, name)
        updateRing()
    }
    required init?(coder: NSCoder) { fatalError() }

    func setImage(_ im: NSImage?) {
        hasImage = im != nil
        thumb.contents = im?.cgImage(forProposedRect: nil, context: nil, hints: nil)
        thumb.backgroundColor = im == nil ? NSColor.quaternaryLabelColor.cgColor : NSColor(srgbRed: 10 / 255, green: 8 / 255, blue: 16 / 255, alpha: 1).cgColor
    }

    private func updateRing() {
        layer?.borderColor = (active ? NSColor.controlAccentColor : NSColor.separatorColor).cgColor
        layer?.borderWidth = active ? 2 : 1
        label.textColor = active ? .labelColor : .quietText
    }
    override func viewDidChangeEffectiveAppearance() { updateRing(); if !hasImage { setImage(nil) } }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    /// The whole tile takes the press, its name label included.
    override func hitTest(_ p: NSPoint) -> NSView? { !isHidden && frame.contains(p) ? self : nil }
    override func mouseDown(with e: NSEvent) { down = e.locationInWindow; dragging = false }
    /// A drag past 7 points carries the studio (onto the lens, or onto the stage to choose it).
    override func mouseDragged(with e: NSEvent) {
        guard let d = down, !dragging else { return }
        let p = e.locationInWindow
        guard hypot(p.x - d.x, p.y - d.y) > 7 else { return }
        dragging = true
        let pi = NSPasteboardItem()
        pi.setString(slug, forType: Viewport.environmentType)
        let di = NSDraggingItem(pasteboardWriter: pi)
        let at = convert(d, from: nil), w: CGFloat = 64, h: CGFloat = 36
        let im = EnvLibrary.shared.thumbnail(slug) ?? NSImage(size: NSSize(width: w, height: h))
        di.setDraggingFrame(NSRect(x: at.x - w / 2, y: at.y - h / 2, width: w, height: h), contents: im)
        if let hook = Self.dragHook { hook(di); return }
        beginDraggingSession(with: [di], event: e, source: self)
    }
    override func mouseUp(with e: NSEvent) {
        defer { down = nil; dragging = false }
        guard !dragging && bounds.contains(convert(e.locationInWindow, from: nil)) else { return }
        if e.clickCount >= 2 { onDoubleClick?() } else { onClick?() }
    }
    /// A double-click opens HDRI Edit on the studio (the first click chose it).
    var onDoubleClick: (() -> Void)?
    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        context == .withinApplication ? .copy : []
    }
    func draggingSession(_ session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) { dragging = false }
}

/// The edge tabs: vertical labels read top to bottom (the web's writing-mode: vertical-rl), the open one in the accent
/// color. A click on the open one puts the sidebar away; then every tab reads in the label color with a ‹ above them.
@MainActor
final class EdgeTabs: NSView {
    static let width: CGFloat = 26
    var onSelect: ((Int) -> Void)?
    var selected = 0 { didSet { lit() } }
    var collapsed = false { didSet { lit(); reopen.isHidden = !collapsed } }
    /// The sidebar's way back while it is put away: a ‹ over the tabs (a click opens the last drawer).
    let reopen = NSButton(title: "", target: nil, action: nil)
    var onReopen: (() -> Void)?
    private func lit() { tabs.enumerated().forEach { $1.isOn = !collapsed && $0 == selected; $1.bright = collapsed } }
    private var tabs: [VerticalTab] = []
    var tabViews: [NSView] { tabs }

    init(titles: [String], tips: [String]) {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        reopen.image = NSImage(systemSymbolName: "chevron.left", accessibilityDescription: nil)?.withSymbolConfiguration(.init(pointSize: 12, weight: .bold))
        reopen.isBordered = false; reopen.bezelStyle = .regularSquare
        reopen.contentTintColor = .controlAccentColor
        reopen.target = self; reopen.action = #selector(reopenPressed(_:))
        reopen.isHidden = true
        reopen.translatesAutoresizingMaskIntoConstraints = false
        tip(reopen, "Show the sidebar")
        reopen.setAccessibilityLabel("Show the sidebar")
        addSubview(reopen)
        NSLayoutConstraint.activate([
            reopen.centerXAnchor.constraint(equalTo: centerXAnchor), reopen.topAnchor.constraint(equalTo: topAnchor, constant: 10),
            reopen.widthAnchor.constraint(equalToConstant: 22), reopen.heightAnchor.constraint(equalToConstant: 22),
        ])
        var prev: NSLayoutYAxisAnchor = topAnchor
        for (i, t) in titles.enumerated() {
            let v = VerticalTab(title: t)
            v.onClick = { [weak self] in self?.onSelect?(i) }
            tip(v, tips[i])
            addSubview(v)
            NSLayoutConstraint.activate([
                v.leadingAnchor.constraint(equalTo: leadingAnchor), v.trailingAnchor.constraint(equalTo: trailingAnchor),
                v.topAnchor.constraint(equalTo: prev, constant: i == 0 ? 40 : 12),
            ])
            prev = v.bottomAnchor
            tabs.append(v)
        }
        selected = 0
        NSLayoutConstraint.activate([widthAnchor.constraint(equalToConstant: Self.width)])
    }
    required init?(coder: NSCoder) { fatalError() }
    @objc private func reopenPressed(_ s: Any?) { onReopen?() }
}

@MainActor
final class VerticalTab: NSView {
    var onClick: (() -> Void)?
    var isOn = false { didSet { needsDisplay = true } }
    /// The sidebar is put away: the tab reads in the label color so the way back is plain.
    var bright = false { didSet { needsDisplay = true } }
    private let text: NSAttributedString
    private var hover = false { didSet { needsDisplay = true } }

    // VoiceOver: a tab is a radio button named by its title
    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityRole() -> NSAccessibility.Role? { .radioButton }
    override func accessibilityLabel() -> String? { text.string }
    override func accessibilityValue() -> Any? { isOn ? 1 : 0 }
    override func accessibilityPerformPress() -> Bool { onClick?(); return true }

    init(title: String) {
        text = NSAttributedString(string: title, attributes: [.font: NSFont.monospacedSystemFont(ofSize: 11.5, weight: .regular), .kern: 2.0])
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        heightAnchor.constraint(equalToConstant: ceil(text.size().width) + 28).isActive = true
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self))
    }
    required init?(coder: NSCoder) { fatalError() }

    override func draw(_ dirtyRect: NSRect) {
        let r = bounds.insetBy(dx: 0.5, dy: 0.5)
        let path = NSBezierPath()
        let c: CGFloat = 8
        path.move(to: NSPoint(x: r.maxX + 1, y: r.minY))
        path.line(to: NSPoint(x: r.minX + c, y: r.minY))
        path.appendArc(withCenter: NSPoint(x: r.minX + c, y: r.minY + c), radius: c, startAngle: 270, endAngle: 180, clockwise: true)
        path.line(to: NSPoint(x: r.minX, y: r.maxY - c))
        path.appendArc(withCenter: NSPoint(x: r.minX + c, y: r.maxY - c), radius: c, startAngle: 180, endAngle: 90, clockwise: true)
        path.line(to: NSPoint(x: r.maxX + 1, y: r.maxY))
        NSColor.controlBackgroundColor.withAlphaComponent(0.85).setFill()
        path.fill()
        NSColor.separatorColor.setStroke()
        path.stroke()
        if isOn { NSColor.controlAccentColor.setFill(); NSRect(x: r.minX, y: r.minY + c, width: 2.5, height: r.height - 2 * c).fill() }
        let color: NSColor = isOn || hover || bright ? .labelColor : .quietText
        let s = NSMutableAttributedString(attributedString: text)
        s.addAttribute(.foregroundColor, value: color, range: NSRange(location: 0, length: s.length))
        let sz = s.size()
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        ctx.saveGState()
        ctx.translateBy(x: bounds.midX, y: bounds.midY)
        ctx.rotate(by: -.pi / 2)
        s.draw(at: NSPoint(x: -sz.width / 2, y: -sz.height / 2))
        ctx.restoreGState()
    }

    override func mouseEntered(with event: NSEvent) { hover = true }
    override func mouseExited(with event: NSEvent) { hover = false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseUp(with e: NSEvent) { if bounds.contains(convert(e.locationInWindow, from: nil)) { onClick?() } }
}
