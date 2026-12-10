import AppKit
import RendreShared

/// The materials drawer: a fixed-width sidebar at the viewport's right edge (where the web keeps it),
/// a search field and the library under the web's kinds, each kind's categories inside it, each swatch a path-traced sphere. Click a
/// swatch to apply it to the selected part; drag one onto the model to apply it to the part under the
/// drop. Built once with its window; searching only changes which cells the grid holds.
@MainActor
final class MaterialDrawer: GlassPanel, NSCollectionViewDataSource, NSCollectionViewDelegateFlowLayout, NSSearchFieldDelegate {
    static let width: CGFloat = 300

    /// A swatch was clicked (library index).
    var onApply: ((Int) -> Void)?
    /// A swatch was double-clicked: apply to the selected part and open its editor.
    var onDoubleClick: ((Int) -> Void)?
    /// The library row the selected part wears, outlined in the grid.
    var activeMaterial: Int? { didSet { if activeMaterial != oldValue { refreshActive() } } }

    private let search = NSSearchField()
    var searchField: NSSearchField { search }
    private let grid = NSCollectionView()
    private let scroll = NSScrollView()
    private var sections: [MaterialCatalog.Section] = []
    private var where_: [Int: IndexPath] = [:]
    private let catalog = Swatches.shared.catalog

    init(frame: NSRect) {
        super.init(frame: frame, role: .sidebar)
        translatesAutoresizingMaskIntoConstraints = false

        let title = NSTextField(labelWithString: "Materials")
        title.font = .systemFont(ofSize: 13, weight: .semibold)
        title.textColor = .labelColor
        title.translatesAutoresizingMaskIntoConstraints = false

        search.placeholderAttributedString = NSAttributedString(string: "Search materials", attributes: [.font: NSFont.systemFont(ofSize: 13), .foregroundColor: NSColor.quietText])
        search.sendsSearchStringImmediately = true
        search.delegate = self
        search.target = self
        search.action = #selector(searchChanged(_:))
        search.translatesAutoresizingMaskIntoConstraints = false

        let layout = NSCollectionViewFlowLayout()
        layout.itemSize = NSSize(width: 62, height: 96)   // three lines of a name
        layout.minimumInteritemSpacing = 2
        layout.minimumLineSpacing = 4
        layout.sectionInset = NSEdgeInsets(top: 0, left: 8, bottom: 6, right: 8)
        layout.headerReferenceSize = NSSize(width: Self.width, height: 26)
        grid.collectionViewLayout = layout
        grid.dataSource = self
        grid.delegate = self
        grid.isSelectable = false
        grid.backgroundColors = [.clear]
        grid.register(SwatchItem.self, forItemWithIdentifier: SwatchItem.id)
        grid.register(SectionHeader.self, forSupplementaryViewOfKind: NSCollectionView.elementKindSectionHeader, withIdentifier: SectionHeader.id)
        scroll.documentView = grid
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.translatesAutoresizingMaskIntoConstraints = false

        let edge = NSBox()
        edge.boxType = .separator
        edge.translatesAutoresizingMaskIntoConstraints = false

        for v in [edge, title, search, scroll] as [NSView] { addSubview(v) }
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: Self.width),
            edge.leadingAnchor.constraint(equalTo: leadingAnchor), edge.topAnchor.constraint(equalTo: topAnchor),
            edge.bottomAnchor.constraint(equalTo: bottomAnchor), edge.widthAnchor.constraint(equalToConstant: 1),
            title.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 14),
            title.topAnchor.constraint(equalTo: topAnchor, constant: 12),
            search.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            search.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
            search.topAnchor.constraint(equalTo: title.bottomAnchor, constant: 8),
            scroll.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 1),
            scroll.trailingAnchor.constraint(equalTo: trailingAnchor),
            scroll.topAnchor.constraint(equalTo: search.bottomAnchor, constant: 6),
            scroll.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
        tip(search, "Search by name, color or finish")
        reload(filter: "")
        NotificationCenter.default.addObserver(forName: Swatches.ready, object: nil, queue: .main) { [weak self] n in
            let i = n.userInfo?["index"] as? Int
            MainActor.assumeIsolated { if let i { self?.swatchReady(i) } }
        }
    }

    required init?(coder: NSCoder) { fatalError() }

    @objc private func searchChanged(_ sender: NSSearchField) { reload(filter: sender.stringValue) }

    /// Shows the materials whose name, category, cross-reference, color or finish words hold every typed word.
    func reload(filter: String) {
        sections = catalog?.sections(filter: filter) ?? []
        where_ = [:]
        for (s, sec) in sections.enumerated() { for (k, i) in sec.items.enumerated() { where_[i] = IndexPath(item: k, section: s) } }
        grid.reloadData()
    }

    var shownMaterials: [Int] { sections.flatMap(\.items) }

    /// The click path, also driven by the test script.
    func swatchClicked(_ i: Int) { onApply?(i) }

    private func swatchReady(_ i: Int) {
        guard let ip = where_[i], let item = grid.item(at: ip) as? SwatchItem, item.material == i else { return }
        item.setImage(Swatches.shared.image(i))
    }

    /// Visible swatches still showing the placeholder.
    var visibleMissing: Int {
        grid.visibleItems().compactMap { $0 as? SwatchItem }.filter { Swatches.shared.image($0.material) == nil }.count
    }

    /// The cell view of a library row, scrolled into view; nil when the filter hides it.
    func swatchView(_ i: Int) -> NSView? {
        guard let ip = where_[i] else { return nil }
        grid.scrollToItems(at: [ip], scrollPosition: .centeredVertically)
        grid.layoutSubtreeIfNeeded()
        return grid.item(at: ip)?.view
    }
    var visibleSwatchViews: [NSView] { grid.visibleItems().map(\.view) }
    var scrollView: NSScrollView { scroll }

    /// Each cell whose sphere lies inside the clip view, with whether the picture it shows is blank: no image, or
    /// fewer than a quarter of the silhouette's pixels opaque, or one flat color across them.
    func shownSwatchPictures() -> [(material: Int, blank: Bool)] {
        let clip = scroll.contentView.bounds
        return grid.visibleItems().compactMap { $0 as? SwatchItem }.compactMap { item -> (Int, Bool)? in
            guard let v = item.view as? SwatchView else { return nil }
            let r = grid.convert(v.sphere.frame, from: v)
            guard clip.contains(NSPoint(x: r.midX, y: r.midY)) else { return nil }
            return (item.material, SwatchView.isBlank(v.sphere.image))
        }.sorted { $0.0 < $1.0 }.map { (material: $0.0, blank: $0.1) }
    }

    private func refreshActive() {
        for case let item as SwatchItem in grid.visibleItems() { item.isActive = item.material == activeMaterial }
    }

    // MARK: data source

    func numberOfSections(in collectionView: NSCollectionView) -> Int { sections.count }
    func collectionView(_ collectionView: NSCollectionView, numberOfItemsInSection section: Int) -> Int { sections[section].items.count }

    func collectionView(_ cv: NSCollectionView, itemForRepresentedObjectAt ip: IndexPath) -> NSCollectionViewItem {
        let item = cv.makeItem(withIdentifier: SwatchItem.id, for: ip) as! SwatchItem
        let i = sections[ip.section].items[ip.item]
        item.configure(material: i, label: catalog?.labels[i] ?? "", name: catalog?.library.materials[i].name ?? "")
        item.setImage(Swatches.shared.image(i))
        item.isActive = i == activeMaterial
        item.onClick = { [weak self] in self?.swatchClicked(i) }
        item.onDoubleClick = { [weak self] in self?.onDoubleClick?(i) }
        return item
    }

    func collectionView(_ cv: NSCollectionView, viewForSupplementaryElementOfKind kind: NSCollectionView.SupplementaryElementKind,
                        at ip: IndexPath) -> NSView {
        let h = cv.makeSupplementaryView(ofKind: kind, withIdentifier: SectionHeader.id, for: ip) as! SectionHeader
        let sec = sections[ip.section]
        h.label.stringValue = sec.title
        Tooltips.set(h.label, sec.fullTitle)
        h.kindLabel.stringValue = sec.firstOfKind ? sec.kind.uppercased() : ""
        h.kindLabel.isHidden = !sec.firstOfKind
        return h
    }

    /// A kind's first section carries the kind's header above its own.
    func collectionView(_ cv: NSCollectionView, layout: NSCollectionViewLayout, referenceSizeForHeaderInSection section: Int) -> NSSize {
        NSSize(width: Self.width, height: sections[section].firstOfKind ? SectionHeader.kindHeight : 26)
    }

    /// The kind headers in drawer order (gate).
    var shownKinds: [String] { sections.filter(\.firstOfKind).map(\.kind) }
}

@MainActor
final class SectionHeader: NSView, NSCollectionViewElement {
    static let id = NSUserInterfaceItemIdentifier("section")
    static let kindHeight: CGFloat = 52
    let label = NSTextField(labelWithString: "")
    let kindLabel = NSTextField(labelWithString: "")
    override init(frame: NSRect) {
        super.init(frame: frame)
        label.font = .systemFont(ofSize: 10, weight: .semibold)
        label.textColor = .quietText
        label.lineBreakMode = .byTruncatingTail
        label.translatesAutoresizingMaskIntoConstraints = false
        kindLabel.font = .systemFont(ofSize: 11.5, weight: .bold)
        kindLabel.textColor = .labelColor
        kindLabel.translatesAutoresizingMaskIntoConstraints = false
        addSubview(label)
        addSubview(kindLabel)
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 14),
            label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
            label.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -5),
            kindLabel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            kindLabel.bottomAnchor.constraint(equalTo: label.topAnchor, constant: -6),
        ])
    }
    required init?(coder: NSCoder) { fatalError() }
}

/// One swatch: the sphere (a neutral disc until its render lands) and the drawer label.
@MainActor
final class SwatchItem: NSCollectionViewItem {
    static let id = NSUserInterfaceItemIdentifier("swatch")
    private(set) var material = -1
    var onClick: (() -> Void)?
    var onDoubleClick: (() -> Void)?
    var isActive = false { didSet { (view as? SwatchView)?.active = isActive } }

    override func loadView() { view = SwatchView(item: self) }

    func configure(material i: Int, label: String, name: String) {
        material = i
        let v = view as! SwatchView
        v.label.attributedStringValue = NSAttributedString(string: SwatchName.broken(label), attributes: SwatchName.attributes)
        v.label.setAccessibilityLabel(label)
        Tooltips.set(v, name)
    }

    func setImage(_ im: NSImage?) { (view as! SwatchView).setImage(im) }
}

@MainActor
final class SwatchView: NSView, NSDraggingSource {
    weak var item: SwatchItem?
    let sphere = NSImageView()
    let label = NSTextField(wrappingLabelWithString: "")
    private var down: NSPoint?
    private var dragging = false
    /// Set by test scripts: receives the item a drag would carry instead of a session being started, since a
    /// session follows the hardware pointer rather than the event stream.
    static var dragHook: ((NSDraggingItem) -> Void)?
    var active = false { didSet { needsDisplay = true; updateRing() } }

    // VoiceOver: a swatch is a button (press applies it to the selected part) with Edit as an action
    override func isAccessibilityElement() -> Bool { !Document.mutated("swatchAXIgnored") }
    override func accessibilityRole() -> NSAccessibility.Role? { .button }
    override func accessibilityRoleDescription() -> String? { "material" }
    override func accessibilityLabel() -> String? { label.stringValue.replacingOccurrences(of: "\n", with: " ") }
    override func accessibilityValue() -> Any? { active ? "on the selected part" : "" }
    override func accessibilityPerformPress() -> Bool { item?.onClick?(); return true }
    override func accessibilityCustomActions() -> [NSAccessibilityCustomAction]? {
        [NSAccessibilityCustomAction(name: "Open in the editor") { [weak self] in self?.item?.onDoubleClick?(); return true }]
    }

    init(item: SwatchItem) {
        self.item = item
        super.init(frame: NSRect(x: 0, y: 0, width: 62, height: 90))
        wantsLayer = true
        layer?.cornerRadius = 9
        layer?.borderWidth = 1
        sphere.imageScaling = .scaleProportionallyUpOrDown
        sphere.wantsLayer = true
        sphere.layer?.cornerRadius = 22
        sphere.layer?.masksToBounds = true
        sphere.translatesAutoresizingMaskIntoConstraints = false
        label.font = .systemFont(ofSize: 11)
        label.textColor = .quietText
        label.alignment = .center
        label.maximumNumberOfLines = 3
        label.lineBreakMode = .byWordWrapping
        label.cell?.truncatesLastVisibleLine = true
        label.preferredMaxLayoutWidth = 62
        label.translatesAutoresizingMaskIntoConstraints = false
        addSubview(sphere); addSubview(label)
        NSLayoutConstraint.activate([
            sphere.topAnchor.constraint(equalTo: topAnchor, constant: 5),
            sphere.centerXAnchor.constraint(equalTo: centerXAnchor),
            sphere.widthAnchor.constraint(equalToConstant: 44), sphere.heightAnchor.constraint(equalToConstant: 44),
            label.topAnchor.constraint(equalTo: sphere.bottomAnchor, constant: 3),
            label.leadingAnchor.constraint(equalTo: leadingAnchor),
            label.trailingAnchor.constraint(equalTo: trailingAnchor),
            label.bottomAnchor.constraint(lessThanOrEqualTo: bottomAnchor, constant: -2),
        ])
        updateRing()
    }
    required init?(coder: NSCoder) { fatalError() }

    func setImage(_ im: NSImage?) {
        sphere.image = im
        sphere.layer?.backgroundColor = im == nil ? NSColor.quaternaryLabelColor.cgColor : NSColor.clear.cgColor
    }

    /// The drawn picture is empty or one flat color (the placeholder disc, a failed or torn render).
    static func isBlank(_ im: NSImage?) -> Bool {
        guard let im, let cg = im.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return true }
        let n = 32
        var px = [UInt8](repeating: 0, count: n * n * 4)
        guard let ctx = CGContext(data: &px, width: n, height: n, bitsPerComponent: 8, bytesPerRow: n * 4,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return true }
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: n, height: n))
        var opaque = 0, lo = 255, hi = 0
        for k in stride(from: 0, to: px.count, by: 4) where px[k + 3] > 200 {
            opaque += 1
            let l = (Int(px[k]) * 3 + Int(px[k + 1]) * 6 + Int(px[k + 2])) / 10
            lo = min(lo, l); hi = max(hi, l)
        }
        return opaque < n * n / 4 || hi - lo < 4
    }

    private func updateRing() { layer?.borderColor = active ? NSColor.controlAccentColor.cgColor : NSColor.clear.cgColor }
    override func viewDidChangeEffectiveAppearance() { updateRing(); setImage(sphere.image) }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    /// The whole cell takes the press: the sphere (an NSImageView, an NSControl) would otherwise take it and
    /// the click would never reach mouseUp here.
    override func hitTest(_ p: NSPoint) -> NSView? { !isHidden && frame.contains(p) ? self : nil }
    override func mouseDown(with e: NSEvent) { down = e.locationInWindow; dragging = false }
    override func mouseDragged(with e: NSEvent) {
        guard let d = down, !dragging, let m = item?.material, m >= 0 else { return }
        let p = e.locationInWindow
        guard hypot(p.x - d.x, p.y - d.y) > 7 else { return }
        dragging = true
        let pi = NSPasteboardItem()
        pi.setString(String(m), forType: Viewport.materialType)
        let di = NSDraggingItem(pasteboardWriter: pi)
        let s: CGFloat = 38
        let at = convert(d, from: nil)
        di.setDraggingFrame(NSRect(x: at.x - s / 2, y: at.y - s / 2, width: s, height: s), contents: sphere.image ?? NSImage(size: NSSize(width: s, height: s)))
        if let hook = Self.dragHook { hook(di); return }
        beginDraggingSession(with: [di], event: e, source: self)
    }
    override func mouseUp(with e: NSEvent) {
        defer { down = nil; dragging = false }
        if !dragging && down != nil { if e.clickCount >= 2 { item?.onDoubleClick?() } else { item?.onClick?() } }
    }

    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        context == .withinApplication ? .copy : []
    }
    func draggingSession(_ session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) { dragging = false }
}

/// A swatch's name under its sphere: centered, and a word too long for the cell breaks with a hyphen.
@MainActor
enum SwatchName {
    static let attributes: [NSAttributedString.Key: Any] = {
        let p = NSMutableParagraphStyle()
        p.alignment = .center; p.lineBreakMode = .byWordWrapping
        return [.font: NSFont.systemFont(ofSize: 11), .foregroundColor: NSColor.quietText, .paragraphStyle: p]
    }()

    /// A label does not hyphenate by itself: a word wider than the cell is broken at its last syllable that fits.
    static func broken(_ name: String, width: CGFloat = 58) -> String {
        func wide(_ s: String) -> Bool { NSAttributedString(string: s, attributes: attributes).size().width > width }
        return name.split(separator: " ").map { w -> String in
            let word = String(w), n = (word as NSString).length
            guard wide(word) else { return word }
            var i = n
            while i > 2 {
                i = CFStringGetHyphenationLocationBeforeIndex(word as CFString, i, CFRange(location: 0, length: n), 0, Locale(identifier: "en_US") as CFLocale, nil)
                guard i > 1 else { break }
                let head = (word as NSString).substring(to: i) + "-"
                if !wide(head) { return head + "\n" + (word as NSString).substring(from: i) }
            }
            return word
        }.joined(separator: " ")
    }
}
