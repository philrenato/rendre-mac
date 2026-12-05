import AppKit

/// A panel floating over the stage: GlassBackground's panel backdrop, rounded; the pre-glass material adds a
/// hairline edge so it reads the same over a white render as over a dark one.
@MainActor
class StagePanel: GlassPanel {
    init(frame: NSRect) {
        super.init(frame: frame, role: .panel, cornerRadius: 10)
        guard !GlassBackground.isGlass else { return }
        wantsLayer = true
        layer?.cornerRadius = 10; layer?.masksToBounds = true
        layer?.borderWidth = 1
        layer?.borderColor = NSColor.separatorColor.cgColor
    }
    required init?(coder: NSCoder) { fatalError() }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        guard !GlassBackground.isGlass else { return }
        effectiveAppearance.performAsCurrentDrawingAppearance { layer?.borderColor = NSColor.separatorColor.cgColor }
    }

    // A press on the panel stays on the panel: passed up, it would reach the stage and pick the part behind it.
    override func mouseDown(with e: NSEvent) {}
    override func mouseDragged(with e: NSEvent) {}
    override func mouseUp(with e: NSEvent) {}
}

/// What a put-away stage panel leaves where it stood: a glass tab with the panel's name and ▸ in the accent color, the
/// whole tab one click target (the web's #rtTreeShow).
@MainActor
final class PanelTab: StagePanel {
    var onClick: (() -> Void)?
    private let label = NSTextField(labelWithString: "")
    private let chevron = NSImageView()
    private var hover = false { didSet { tint() } }

    init(_ name: String, tip t: String) {
        super.init(frame: .zero)
        label.stringValue = name
        label.font = .systemFont(ofSize: 11, weight: .bold)
        chevron.image = NSImage(systemSymbolName: "chevron.right", accessibilityDescription: nil)?.withSymbolConfiguration(.init(pointSize: 10, weight: .bold))
        let row = NSStackView(views: [label, chevron])
        row.orientation = .horizontal; row.spacing = 5
        row.translatesAutoresizingMaskIntoConstraints = false
        addSubview(row)
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12), row.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
            row.topAnchor.constraint(equalTo: topAnchor, constant: 7), row.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -7),
        ])
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self))
        tip(self, t)
        setAccessibilityLabel(t)
        tint()
    }
    required init?(coder: NSCoder) { fatalError() }

    private func tint() {
        label.textColor = hover ? .labelColor : .controlAccentColor
        chevron.contentTintColor = label.textColor
    }
    override func hitTest(_ point: NSPoint) -> NSView? { isHidden || !frame.contains(point) ? nil : self }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseEntered(with e: NSEvent) { hover = true }
    override func mouseExited(with e: NSEvent) { hover = false }
    override func mouseUp(with e: NSEvent) { if bounds.contains(convert(e.locationInWindow, from: nil)) { hover = false; onClick?() } }
    override func resetCursorRects() { addCursorRect(bounds, cursor: .pointingHand) }
    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityRole() -> NSAccessibility.Role? { .button }
    override func accessibilityPerformPress() -> Bool { onClick?(); return true }
}

/// A dialog that floats over the stage (the web's .gdlg cards over a non-blocking backdrop): a title, a close
/// button and a column of rows; the stage behind it still orbits and renders. The title row is its handle: a press
/// there and a drag move the card (the ✕ keeps its own click).
@MainActor
class StageCard: StagePanel {
    static let width: CGFloat = 340
    let body = NSStackView()
    private let scroll = NSScrollView()
    let closeButton = NSButton(title: "", target: nil, action: nil)
    var onClose: (() -> Void)?
    private let titleLabel = NSTextField(labelWithString: "")
    var heading: String { get { titleLabel.stringValue } set { titleLabel.stringValue = newValue } }
    private var head: NSStackView!
    /// Where a drag by the title row asks the card to go: its top-left corner in the stage, y down. The stage that
    /// shows the card sets it and keeps the card inside itself.
    var onMove: ((CGPoint) -> Void)?
    /// The press that started a drag (window point) and the card's top-left (y down) at that moment.
    private var grab: (mouse: NSPoint, origin: CGPoint)?

    init(title: String) {
        super.init(frame: .zero)
        let t = titleLabel
        t.stringValue = title
        t.font = .systemFont(ofSize: 13, weight: .bold)
        closeButton.image = NSImage(systemSymbolName: "xmark", accessibilityDescription: "Close")
        closeButton.isBordered = false; closeButton.bezelStyle = .regularSquare
        closeButton.target = self; closeButton.action = #selector(closePressed(_:))
        tip(closeButton, "Close")
        let head = NSStackView(views: [t, NSView(), closeButton])
        head.orientation = .horizontal
        self.head = head
        body.orientation = .vertical; body.alignment = .leading; body.spacing = 8
        body.translatesAutoresizingMaskIntoConstraints = false
        // The rows scroll only when the card is taller than the stage leaves it (showCard caps the bottom).
        let doc = FlippedView()
        doc.translatesAutoresizingMaskIntoConstraints = false
        doc.addSubview(body)
        scroll.documentView = doc
        // a scroller that comes or goes narrows the clip view without a constraint pass: the rows lay out again at the new width
        scroll.contentView.postsFrameChangedNotifications = true
        NotificationCenter.default.addObserver(forName: NSView.frameDidChangeNotification, object: scroll.contentView, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.relayoutRows() }
        }
        docView = doc
        scroll.drawsBackground = false; scroll.hasVerticalScroller = true; scroll.autohidesScrollers = true
        scroll.translatesAutoresizingMaskIntoConstraints = false
        let fit = scroll.heightAnchor.constraint(equalTo: doc.heightAnchor)
        fit.priority = .init(490)   // below the window's own size: a tall card scrolls, the window never grows
        let col = NSStackView(views: [head, scroll])
        col.orientation = .vertical; col.alignment = .leading; col.spacing = 10
        col.edgeInsets = NSEdgeInsets(top: 12, left: 16, bottom: 16, right: 14)
        col.translatesAutoresizingMaskIntoConstraints = false
        addSubview(col)
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: Self.width),
            col.leadingAnchor.constraint(equalTo: leadingAnchor), col.trailingAnchor.constraint(equalTo: trailingAnchor),
            col.topAnchor.constraint(equalTo: topAnchor), col.bottomAnchor.constraint(equalTo: bottomAnchor),
            head.widthAnchor.constraint(equalTo: col.widthAnchor, constant: -30),
            scroll.widthAnchor.constraint(equalTo: col.widthAnchor, constant: -30),
            doc.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor),
            body.leadingAnchor.constraint(equalTo: doc.leadingAnchor), body.trailingAnchor.constraint(equalTo: doc.trailingAnchor),
            body.topAnchor.constraint(equalTo: doc.topAnchor), body.bottomAnchor.constraint(equalTo: doc.bottomAnchor),
            fit,
        ])
    }
    required init?(coder: NSCoder) { fatalError() }

    private weak var docView: NSView?

    /// The rows lay out again at the width the clip view now gives them.
    func relayoutRows() {
        docView?.needsLayout = true; body.needsLayout = true
        docView?.layoutSubtreeIfNeeded()
    }

    @objc private func closePressed(_ sender: Any?) { onClose?() }

    // MARK: the title row moves the card

    /// The title row's band in card coordinates: the card's full width, from its top edge to just under the title.
    var gripBand: NSRect {
        let r = head.convert(head.bounds, to: self)
        if isFlipped { return NSRect(x: 0, y: 0, width: bounds.width, height: min(bounds.height, r.maxY + 5)) }
        let y0 = max(0, r.minY - 5)
        return NSRect(x: 0, y: y0, width: bounds.width, height: bounds.height - y0)
    }
    private var closeRect: NSRect { closeButton.convert(closeButton.bounds, to: self) }

    /// True when card point `p` is on the title row and not on the ✕.
    func inGrip(_ p: NSPoint) -> Bool {
        guard !Document.mutated("cardNotDraggable") else { return false }
        return gripBand.contains(p) && !closeRect.insetBy(dx: -2, dy: -2).contains(p)
    }

    /// A point on the title row, clear of the title and the ✕, in window coordinates (what a script presses).
    var gripPointInWindow: NSPoint {
        let b = gripBand, c = closeRect
        return convert(NSPoint(x: (b.midX + c.minX) / 2, y: b.midY), to: nil)
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard !isHidden, frame.contains(point) else { return super.hitTest(point) }
        if inGrip(convert(point, from: superview)) { return self }
        return super.hitTest(point)
    }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    /// The card's top-left in its superview, y down.
    private var topLeft: CGPoint {
        guard let sv = superview else { return .zero }
        return CGPoint(x: frame.minX, y: sv.isFlipped ? frame.minY : sv.bounds.height - frame.maxY)
    }

    override func mouseDown(with e: NSEvent) {
        guard inGrip(convert(e.locationInWindow, from: nil)) else { return }
        grab = (e.locationInWindow, topLeft)
        NSCursor.closedHand.push()
    }
    override func mouseDragged(with e: NSEvent) {
        guard let g = grab else { return }
        let dx = e.locationInWindow.x - g.mouse.x, dy = e.locationInWindow.y - g.mouse.y
        onMove?(CGPoint(x: g.origin.x + dx, y: g.origin.y - dy))
    }
    override func mouseUp(with e: NSEvent) {
        guard grab != nil else { return }
        grab = nil
        NSCursor.pop()
        window?.invalidateCursorRects(for: self)
    }
    // a card closed mid-drag gives the cursor back
    override func viewWillMove(toWindow w: NSWindow?) {
        super.viewWillMove(toWindow: w)
        if w == nil, grab != nil { grab = nil; NSCursor.pop() }
    }

    override func resetCursorRects() {
        guard !Document.mutated("cardNotDraggable") else { return }
        let b = gripBand, c = closeRect.insetBy(dx: -2, dy: -2)
        // the band around the ✕: left of it, right of it, and the strips above and below it
        for r in [NSRect(x: b.minX, y: b.minY, width: c.minX - b.minX, height: b.height),
                  NSRect(x: c.maxX, y: b.minY, width: b.maxX - c.maxX, height: b.height),
                  NSRect(x: c.minX, y: b.minY, width: c.width, height: c.minY - b.minY),
                  NSRect(x: c.minX, y: c.maxY, width: c.width, height: b.maxY - c.maxY)] where r.width > 0 && r.height > 0 {
            addCursorRect(r, cursor: .openHand)
        }
    }
    override func layout() {
        super.layout()
        window?.invalidateCursorRects(for: self)
    }

    /// The width rows get inside the card's insets.
    static var inner: CGFloat { width - 30 }

    /// Adds a row stretched to the card's width; `stretch: false` keeps its own width (a checkbox answers clicks on
    /// its box and title only, so it is not widened past them).
    func add(_ v: NSView, stretch: Bool = true) {
        body.addArrangedSubview(v)
        v.translatesAutoresizingMaskIntoConstraints = false
        if stretch { v.widthAnchor.constraint(equalTo: body.widthAnchor).isActive = true }
    }

    static func label(_ s: String) -> NSTextField {
        let l = NSTextField(labelWithString: s)
        l.font = .systemFont(ofSize: 11); l.textColor = .secondaryLabelColor
        return l
    }

    /// A label with a control at the row's trailing edge.
    static func row(_ title: String, _ control: NSView) -> NSStackView {
        let l = label(title)
        l.setContentCompressionResistancePriority(.required, for: .horizontal)
        let r = NSStackView(views: [l, NSView(), control])
        r.orientation = .horizontal
        return r
    }

    static func segmented(_ labels: [String], tips: [String], target: AnyObject, action: Selector) -> NSSegmentedControl {
        let s = NSSegmentedControl(labels: labels, trackingMode: .selectOne, target: target, action: action)
        s.controlSize = .small
        s.font = .systemFont(ofSize: 11)
        s.segmentDistribution = .fillEqually
        for (i, t) in tips.enumerated() where !t.isEmpty { s.setToolTip(Prefs.tooltips ? t : nil, forSegment: i) }
        return s
    }

    static func button(_ title: String, tip text: String, target: AnyObject, action: Selector) -> NSButton {
        let b = NSButton(title: title, target: target, action: action)
        b.bezelStyle = .rounded; b.controlSize = .regular
        tip(b, text)
        return b
    }

    static func toggle(_ title: String, tip text: String, target: AnyObject, action: Selector) -> NSButton {
        let b = NSButton(title: title, target: target, action: action)
        b.setButtonType(.pushOnPushOff); b.bezelStyle = .rounded; b.controlSize = .small
        tip(b, text)
        return b
    }
}
