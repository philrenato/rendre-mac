import AppKit

/// The web's PARTS panel (#rtTree) at the stage's bottom-left: one row per part, imports then the Floor. A row's eye
/// shows or hides the part, its name selects it (a second click clears), a double-click on the name renames it and
/// elsewhere on the row opens the editor, a right-click opens the part menu, and the dot at its end is the material's
/// color. A row dragged up or down moves the part in the list (the Floor stays last). While Explodre is open each part but the Floor carries its held/moved mark.
/// ◂ puts the panel away to a PARTS ▸ tab.
@MainActor
final class PartsPanel: StagePanel {
    /// `hold`: "auto", "stay" or "move" while Explodre is open, nil otherwise.
    /// `fixed`: the Floor, which keeps its name.
    /// `part`: the part's index (rows are in list order).
    /// `indent`: a group member under its folder; `picked`: in the pick a group is made from.
    struct Row: Equatable {
        var name: String; var visible: Bool; var color: NSColor; var material: String; var from: String? = nil; var hold: String? = nil; var fixed = false; var part = 0
        var indent = false, picked = false
        /// Cut from the file's exact surfaces: the row says so after the name.
        var exact = false
    }
    /// A group's folder: its members (part indices, in list order) and whether it is shut.
    struct Group: Equatable { var id: String; var name: String; var members: [Int]; var collapsed: Bool }
    /// The LIGHTS folder (after the Floor) and one row per light: `index` -1 is the folder, which stands for the rig.
    struct LightRow: Equatable { var index: Int; var name: String; var on: Bool; var color: NSColor?; var selected: Bool; var collapsed = false }
    /// A label under its part: the part (−1: on no part), its place in the part's list.
    struct LabelEntry: Equatable { var part: Int; var k: Int; var name: String; var hidden: Bool; var selected: Bool; var indent = false }
    enum Entry: Equatable { case part(Row), group(Group), light(LightRow), label(LabelEntry) }

    static let rowHeight: CGFloat = 24
    /// The ring around a row's color dot: light on the panel's dark gray, so a black material or light still reads.
    static let chipRing = NSColor.white.withAlphaComponent(0.45)
    static let maxListHeight: CGFloat = 6.5 * 24
    var onSelect: ((Int) -> Void)?
    /// A press or Return on a row before it selects: true takes it (a light waiting to be aimed).
    var takeRow: ((Int) -> Bool)?
    var onDoubleClick: ((Int) -> Void)?
    var onEye: ((Int, Bool) -> Void)?
    var onHold: ((Int) -> Void)?
    var onRename: ((Int, String) -> Void)?
    var menuFor: ((Int) -> NSMenu?)?
    /// Esc with the list focused: true when an armed pick let go.
    var onEscape: (() -> Bool)?
    /// The group folder the list's keys stand on, having come to it from a part by ←.
    private(set) var headCursor: String? { didSet { for v in groupRows { v.isCursor = v.group.id == headCursor } } }
    /// A dropped row: the part and the part it goes before (nil: after the last import); `canReorder` says whether it may.
    var onReorder: ((Int, Int?) -> Void)?
    var canReorder: ((Int, Int?) -> Bool)?
    /// ⌘- or shift-click on a row: pick it for a group.
    var onPick: ((Int) -> Void)?
    var onGroupToggle: ((String) -> Void)?, onGroupRename: ((String, String) -> Void)?, groupMenuFor: ((String) -> NSMenu?)?, onGroupPick: ((String) -> Void)?
    /// A light row (-1 the folder) clicked, its eye, the folder's disclosure, a light row's menu, a double-click on it.
    var onLightPick: ((Int) -> Void)?, onLightOn: ((Int, Bool) -> Void)?, onLightsToggle: (() -> Void)?, lightMenuFor: ((Int) -> NSMenu?)?
    var onLightEdit: ((Int) -> Void)?
    /// A label row clicked, its eye, its ✕, its menu (part, place in the list).
    var onLabelPick: ((Int, Int) -> Void)?, onLabelEye: ((Int, Int) -> Void)?, onLabelDelete: ((Int, Int) -> Void)?, labelMenuFor: ((Int, Int) -> NSMenu?)?
    private(set) var labelRows: [LabelRowView] = []
    private(set) var groupRows: [GroupRowView] = []
    private(set) var lightRows: [LightRowView] = []
    private var entries: [Entry] = []
    /// The insertion line while a row is dragged, and the slot it marks.
    private let dropLine = NSView()
    private(set) var dropSlot: Int?
    /// The last release: its slot, the part it went before, the pointer's y in the list.
    private(set) var lastDrop: (slot: Int, target: Int?, y: CGFloat)?

    private let list = PartsListView()
    private let scroll = NSScrollView()
    private var listHeight: NSLayoutConstraint!
    private var docHeight: NSLayoutConstraint!
    let collapseButton = NSButton(title: "", target: nil, action: nil)
    /// The tab the collapsed panel leaves on the stage (#rtTreeShow).
    let showButton = PanelTab("PARTS", tip: "Show the parts panel")
    private(set) var rows: [PartRowView] = []
    private(set) var isCollapsed = false
    private var selected = -1

    init() {
        super.init(frame: .zero)
        let head = ControlsPanel.head("PARTS")
        collapseButton.image = NSImage(systemSymbolName: "chevron.left", accessibilityDescription: "Collapse")?
            .withSymbolConfiguration(.init(pointSize: 9, weight: .bold))
        collapseButton.isBordered = false; collapseButton.bezelStyle = .regularSquare
        collapseButton.contentTintColor = .quietText
        collapseButton.target = self; collapseButton.action = #selector(collapsePressed(_:))
        tip(collapseButton, "Collapse the parts panel")
        let top = NSStackView(views: [head, NSView(), collapseButton])
        top.orientation = .horizontal
        list.translatesAutoresizingMaskIntoConstraints = false
        scroll.documentView = list
        scroll.drawsBackground = false; scroll.hasVerticalScroller = true; scroll.autohidesScrollers = true
        scroll.translatesAutoresizingMaskIntoConstraints = false
        let col = NSStackView(views: [top, scroll])
        col.orientation = .vertical; col.alignment = .leading; col.spacing = 6
        col.translatesAutoresizingMaskIntoConstraints = false
        addSubview(col)
        listHeight = scroll.heightAnchor.constraint(equalToConstant: Self.rowHeight)
        // the list keeps its rows over the left column's scroller (470), which gives way first on a short stage
        listHeight.priority = .init(480)
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: ControlsPanel.width),
            col.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10), col.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            col.topAnchor.constraint(equalTo: topAnchor, constant: 8), col.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -8),
            top.widthAnchor.constraint(equalTo: col.widthAnchor), scroll.widthAnchor.constraint(equalTo: col.widthAnchor),
            list.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor), listHeight,
        ])
        dropLine.wantsLayer = true; dropLine.layer?.backgroundColor = NSColor.controlAccentColor.cgColor
        dropLine.isHidden = true
        list.addSubview(dropLine)
        docHeight = list.heightAnchor.constraint(equalToConstant: 1)
        docHeight.isActive = true
        showButton.onClick = { [weak self] in self?.setCollapsed(false) }
        showButton.isHidden = true
    }
    required init?(coder: NSCoder) { fatalError() }

    /// Rebuilds the rows when the parts change, else updates each row in place.
    func show(_ data: [Entry], selected sel: Int) {
        func shape(_ e: Entry) -> String {
            switch e {
            case .part(let r): "p\(r.part)|\(r.name)|\(r.indent)"
            case .group(let g): "g\(g.id)|\(g.name)|\(g.members)|\(g.collapsed)"
            case .light(let l): "l\(l.index)|\(l.name)|\(l.collapsed)"
            case .label(let l): "t\(l.part)|\(l.k)|\(l.name)|\(l.indent)"
            }
        }
        if data.map(shape) != entries.map(shape) {
            rows.forEach { $0.removeFromSuperview() }; groupRows.forEach { $0.removeFromSuperview() }; lightRows.forEach { $0.removeFromSuperview() }
            labelRows.forEach { $0.removeFromSuperview() }
            entries = data
            groupRows = data.compactMap { e -> GroupRowView? in
                guard case .group(let g) = e else { return nil }
                let v = GroupRowView(g)
                v.onToggle = { [weak self] id in self?.onGroupToggle?(id) }
                v.onPick = { [weak self] id in self?.onGroupPick?(id) }
                v.onRename = { [weak self] id, n in self?.onGroupRename?(id, n) }
                v.menuFor = { [weak self] id in self?.groupMenuFor?(id) }
                return v
            }
            rows = data.compactMap { e -> PartRowView? in
                guard case .part(let r) = e else { return nil }
                let v = PartRowView(index: r.part, row: r)
                v.onSelect = { [weak self] i in if self?.takeRow?(i) != true { self?.onSelect?(i) } }
                v.onDoubleClick = { [weak self] in self?.onDoubleClick?($0) }
                v.onEye = { [weak self] i, on in self?.onEye?(i, on) }
                v.onHold = { [weak self] i in self?.onHold?(i) }
                v.onRename = { [weak self] i, n in self?.onRename?(i, n) }
                v.menuFor = { [weak self] i in self?.menuFor?(i) }
                v.onDrag = { [weak self] i, y, done in self?.drag(i, y, done) }
                v.onPick = { [weak self] i in self?.onPick?(i) }
                return v
            }
            lightRows = data.compactMap { e -> LightRowView? in
                guard case .light(let l) = e else { return nil }
                let v = LightRowView(l)
                v.onPick = { [weak self] i in self?.onLightPick?(i) }
                v.onEdit = { [weak self] i in self?.onLightEdit?(i) }
                v.onOn = { [weak self] i, on in self?.onLightOn?(i, on) }
                v.onToggle = { [weak self] in self?.onLightsToggle?() }
                v.menuFor = { [weak self] i in self?.lightMenuFor?(i) }
                return v
            }
            labelRows = data.compactMap { e -> LabelRowView? in
                guard case .label(let l) = e else { return nil }
                let v = LabelRowView(l)
                v.onPick = { [weak self] p, k in self?.onLabelPick?(p, k) }
                v.onEye = { [weak self] p, k in self?.onLabelEye?(p, k) }
                v.onDelete = { [weak self] p, k in self?.onLabelDelete?(p, k) }
                v.menuFor = { [weak self] p, k in self?.labelMenuFor?(p, k) }
                return v
            }
            var pr = rows.makeIterator(), gr = groupRows.makeIterator(), lr = lightRows.makeIterator(), tr = labelRows.makeIterator()
            for (i, e) in data.enumerated() {
                let v: NSView = { switch e { case .group: return gr.next()!; case .light: return lr.next()!; case .part: return pr.next()!; case .label: return tr.next()! } }()
                list.addSubview(v)
                v.frame = NSRect(x: 0, y: CGFloat(i) * Self.rowHeight, width: list.bounds.width, height: Self.rowHeight)
                v.autoresizingMask = [.width]
            }
            docHeight.constant = max(1, CGFloat(data.count) * Self.rowHeight)
            listHeight.constant = min(Self.maxListHeight, max(Self.rowHeight, CGFloat(data.count) * Self.rowHeight))
        } else {
            entries = data
            let parts = data.compactMap { e -> Row? in if case .part(let r) = e { return r }; return nil }
            for (v, r) in zip(rows, parts) { v.update(r) }
            let lights = data.compactMap { e -> LightRow? in if case .light(let l) = e { return l }; return nil }
            for (v, l) in zip(lightRows, lights) { v.update(l) }
            let ls = data.compactMap { e -> LabelEntry? in if case .label(let l) = e { return l }; return nil }
            for (v, l) in zip(labelRows, ls) { v.update(l) }
        }
        setSelected(sel)
        for v in groupRows { v.isCursor = v.group.id == headCursor }
    }

    func setSelected(_ pi: Int) {
        if selected != pi { headCursor = nil }
        selected = pi
        for v in rows { v.isSelected = v.index == pi }
        if let v = row(for: pi) { v.scrollToVisible(v.bounds) }
    }

    /// The row showing part `pi`.
    func row(for pi: Int) -> PartRowView? { rows.first { $0.index == pi } }
    /// The row showing label `k` of part `pi`.
    func labelRow(_ pi: Int, _ k: Int) -> LabelRowView? { labelRows.first { $0.entry.part == pi && $0.entry.k == k } }

    // MARK: keyboard and VoiceOver

    /// Part rows in list order (a shut folder's members are not shown).
    private var shownParts: [PartRowView] {
        rows.filter { $0.superview != nil && !$0.isHidden }.sorted { $0.frame.minY < $1.frame.minY }
    }

    func dropHeadCursor() { headCursor = nil }

    /// Folder rows and part rows as listed, for the keys that walk both.
    private var walked: [NSView] {
        (groupRows as [NSView] + shownParts).filter { $0.superview != nil && !$0.isHidden }.sorted { $0.frame.minY < $1.frame.minY }
    }

    /// Selects `v`'s part, or stands on the folder it is.
    private func land(on v: NSView?) {
        if let g = v as? GroupRowView { headCursor = g.group.id; g.scrollToVisible(g.bounds) }
        else if let p = v as? PartRowView { headCursor = nil; if p.index != selected { onSelect?(p.index) } }
    }

    /// A folder under the keys: ← shuts it, → opens it and goes to its first part, ↑ ↓ step to the row beside it,
    /// Return picks its parts.
    private func headKey(_ head: GroupRowView, _ code: UInt16) -> Bool {
        let g = head.group
        switch code {
        case 123: if !g.collapsed { onGroupToggle?(g.id) }
        case 124:
            if g.collapsed { onGroupToggle?(g.id) }
            land(on: g.members.lazy.compactMap { self.row(for: $0) }.first)
        case 125, 126:
            let all = walked
            if let i = all.firstIndex(where: { ($0 as? GroupRowView)?.group.id == g.id }) {
                let to = i + (code == 125 ? 1 : -1)
                if to >= 0, to < all.count { land(on: all[to]) }
            }
        case 36, 76: headCursor = nil; onGroupPick?(g.id)
        default: return false
        }
        return true
    }

    /// The list's keys: ↑ ↓ select the part above or below, ← goes to its folder, Return opens its material, Space
    /// shows or hides it.
    func key(_ e: NSEvent) -> Bool {
        if Document.mutated("partsKeysIgnored") { return false }
        if e.keyCode == 53 { return onEscape?() == true }
        if let id = headCursor, let head = groupRow(id), !Document.mutated("partsSidewaysIgnored") { return headKey(head, e.keyCode) }
        let shown = shownParts
        let at = shown.firstIndex { $0.index == selected }
        switch e.keyCode {
        case 123, 124:
            if Document.mutated("partsSidewaysIgnored") { return false }
            if e.keyCode == 123, let at { headCursor = groupRows.first { $0.group.members.contains(shown[at].index) }?.group.id }
            return true
        case 125, 126:
            guard !shown.isEmpty else { return true }
            let next = at.map { min(shown.count - 1, max(0, $0 + (e.keyCode == 125 ? 1 : -1))) } ?? (e.keyCode == 125 ? 0 : shown.count - 1)
            onSelect?(shown[next].index)
            return true
        case 36, 76:
            if let at, takeRow?(shown[at].index) != true { onDoubleClick?(shown[at].index) }
            return true
        case 49:
            if let at { onEye?(shown[at].index, !shown[at].row.visible) }
            return true
        default: return false
        }
    }

    /// Part `pi` one place up or down the list, as a drag there would put it; false when it can't go.
    @discardableResult
    func move(_ pi: Int, by d: Int) -> Bool {
        guard let slot = entries.firstIndex(where: { if case .part(let r) = $0 { return r.part == pi }; return false }) else { return false }
        // a part's labels ride under it: the rows that move are the part, folder and light rows
        let heads = entries.indices.filter { if case .label = entries[$0] { return false }; return true }
        guard let h = heads.firstIndex(of: slot) else { return false }
        let to: Int
        if d < 0 { guard h > 0 else { return false }; to = heads[h - 1] } else {
            guard h + 1 < heads.count else { return false }
            if case .part(let r) = entries[heads[h + 1]], r.fixed { return false }
            to = h + 2 < heads.count ? heads[h + 2] : entries.count
        }
        let t = target(at: to)
        guard canReorder?(pi, t) ?? true else { return false }
        onReorder?(pi, t)
        return true
    }

    func focusList() { window?.makeFirstResponder(list) }

    /// The folder showing group `id`.
    func groupRow(_ id: String) -> GroupRowView? { groupRows.first { $0.group.id == id } }
    func beginGroupRename(_ id: String) { if isCollapsed { setCollapsed(false) }; groupRow(id)?.beginRename() }

    /// The part a drop at list slot `slot` goes before: the part row there, a folder's first member, nil past the last
    /// import (the Floor's row too).
    private func target(at slot: Int) -> Int? {
        guard slot < entries.count else { return nil }
        switch entries[slot] {
        case .part(let r): return r.fixed ? nil : r.part
        case .group(let g): return g.members.first
        case .light: return nil
        case .label: return target(at: slot + 1)
        }
    }

    /// A row dragged to `y` in the list (flipped): the line at the nearest slot where the part may go; on release the
    /// part goes there.
    private func drag(_ pi: Int, _ y: CGFloat, _ done: Bool) {
        let slot = max(0, min(entries.count, Int((y / Self.rowHeight).rounded())))
        let t = target(at: slot), ok = canReorder?(pi, t) ?? true
        if done {
            lastDrop = (slot, t, y)
            dropLine.isHidden = true; dropSlot = nil
            if ok { onReorder?(pi, t) }
            return
        }
        dropSlot = ok ? slot : nil
        dropLine.frame = NSRect(x: 4, y: CGFloat(slot) * Self.rowHeight - 1, width: list.bounds.width - 8, height: 2)
        dropLine.isHidden = !ok
        list.addSubview(dropLine, positioned: .above, relativeTo: nil)
        if let e = NSApp.currentEvent { list.autoscroll(with: e) }
    }

    /// The name becomes a field: Return or a click away renames, Escape keeps the name.
    func beginRename(_ pi: Int) {
        guard let v = row(for: pi), !v.row.fixed else { return }
        if isCollapsed { setCollapsed(false) }
        v.beginRename()
    }

    /// Put away or shown (the viewport also hides the panel while a still renders).
    var onCollapse: ((Bool) -> Void)?
    func setCollapsed(_ c: Bool) {
        isCollapsed = c
        isHidden = c
        showButton.isHidden = !c
        onCollapse?(c)
    }

    @objc private func collapsePressed(_ s: Any?) { setCollapsed(true) }
}

/// One parts row: eye, the held/moved mark (Explodre open), name, material dot.
@MainActor
final class PartRowView: NSView, NSTextFieldDelegate {
    let index: Int
    private(set) var row: PartsPanel.Row
    let eye = NSButton(title: "", target: nil, action: nil)
    /// The solve is a proposal: · it decides, ■ held (stays put), → moved (comes away even where the solve says it cannot).
    let hold = NSButton(title: "", target: nil, action: nil)
    private var holdWidth: NSLayoutConstraint!
    private var eyeLead: NSLayoutConstraint!
    let label = NSTextField(labelWithString: "")
    let chip = NSView()
    var onSelect: ((Int) -> Void)?, onDoubleClick: ((Int) -> Void)?, onEye: ((Int, Bool) -> Void)?, onHold: ((Int) -> Void)?
    var onRename: ((Int, String) -> Void)?, menuFor: ((Int) -> NSMenu?)?
    /// A drag past 4 pt: the part, the pointer's y in the list, and whether it was released.
    var onDrag: ((Int, CGFloat, Bool) -> Void)?
    var onPick: ((Int) -> Void)?
    private var pressAt: NSPoint?, dragging = false
    /// The rename field while the name is being edited.
    private(set) var field: NSTextField?
    private var cancelled = false
    var isSelected = false { didSet { needsDisplay = true; label.textColor = isSelected ? .white : .labelColor; if row.exact { update(row) } } }

    init(index: Int, row: PartsPanel.Row) {
        self.index = index; self.row = row
        super.init(frame: .zero)
        eye.isBordered = false; eye.bezelStyle = .regularSquare
        eye.target = self; eye.action = #selector(eyePressed(_:))
        eye.translatesAutoresizingMaskIntoConstraints = false
        hold.isBordered = false; hold.bezelStyle = .regularSquare
        hold.target = self; hold.action = #selector(holdPressed(_:))
        hold.font = .systemFont(ofSize: 11)
        hold.translatesAutoresizingMaskIntoConstraints = false
        label.font = .systemFont(ofSize: 12); label.oneLine()
        label.translatesAutoresizingMaskIntoConstraints = false
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        chip.wantsLayer = true; chip.layer?.cornerRadius = 6
        chip.layer?.borderWidth = 1
        chip.translatesAutoresizingMaskIntoConstraints = false
        for v in [eye, hold, label, chip] { addSubview(v) }
        holdWidth = hold.widthAnchor.constraint(equalToConstant: 0)
        eyeLead = eye.leadingAnchor.constraint(equalTo: leadingAnchor, constant: row.indent ? 16 : 2)
        NSLayoutConstraint.activate([
            eyeLead, eye.centerYAnchor.constraint(equalTo: centerYAnchor),
            eye.widthAnchor.constraint(equalToConstant: 18), eye.heightAnchor.constraint(equalToConstant: 18),
            hold.leadingAnchor.constraint(equalTo: eye.trailingAnchor, constant: 2), hold.centerYAnchor.constraint(equalTo: centerYAnchor),
            holdWidth, hold.heightAnchor.constraint(equalToConstant: 18),
            label.leadingAnchor.constraint(equalTo: hold.trailingAnchor, constant: 2), label.centerYAnchor.constraint(equalTo: centerYAnchor),
            label.trailingAnchor.constraint(lessThanOrEqualTo: chip.leadingAnchor, constant: -6),
            chip.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -6), chip.centerYAnchor.constraint(equalTo: centerYAnchor),
            chip.widthAnchor.constraint(equalToConstant: 12), chip.heightAnchor.constraint(equalToConstant: 12),
        ])
        update(row)
    }
    required init?(coder: NSCoder) { fatalError() }

    func update(_ r: PartsPanel.Row) {
        row = r
        needsDisplay = true
        if r.exact {
            let one = NSMutableParagraphStyle()
            one.lineBreakMode = .byTruncatingMiddle
            let t = NSMutableAttributedString(string: r.name, attributes: [.font: NSFont.systemFont(ofSize: 12), .foregroundColor: isSelected ? NSColor.white : .labelColor])
            t.append(NSAttributedString(string: "  exact", attributes: [.font: NSFont.systemFont(ofSize: 10),
                                                                        .foregroundColor: isSelected ? NSColor.white.withAlphaComponent(0.7) : .quietText]))
            t.addAttribute(.paragraphStyle, value: one, range: NSRange(location: 0, length: t.length))
            label.attributedStringValue = t
        } else { label.stringValue = r.name }
        label.alphaValue = r.visible ? 1 : 0.45
        eye.image = NSImage(systemSymbolName: r.visible ? "circle.inset.filled" : "circle", accessibilityDescription: r.visible ? "Hide" : "Show")?
            .withSymbolConfiguration(.init(pointSize: 10, weight: .regular))
        eye.contentTintColor = .quietText
        eye.setAccessibilityLabel((r.visible ? "Hide " : "Show ") + r.name)
        tip(eye, r.visible ? "Hide this part" : "Show this part")
        hold.isHidden = r.hold == nil
        holdWidth.constant = r.hold == nil ? 0 : 14
        if let h = r.hold {
            hold.attributedTitle = NSAttributedString(string: h == "stay" ? "\u{25A0}" : h == "move" ? "\u{2192}" : "\u{00B7}", attributes: [.font: NSFont.systemFont(ofSize: 11),
                .foregroundColor: h == "stay" ? NSColor.quietText : h == "move" ? NSColor.labelColor : NSColor.quietText])
            tip(hold, h == "stay" ? "Held: this part stays put" : h == "move" ? "Moved: comes away even where the solve says it cannot"
                                                                              : "The solve decides; click for held, again for moved")
            hold.setAccessibilityLabel(h == "stay" ? "Held" : h == "move" ? "Moved" : "Solve decides")
        }
        tip(self, r.fixed ? r.name : r.name + (r.exact ? " — cut from the file’s exact surfaces" : " — double-click the name to rename"))
        effectiveAppearance.performAsCurrentDrawingAppearance {
            chip.layer?.backgroundColor = r.color.cgColor
            // a light ring, so a dark material's dot (Rubber Black on the handle) shows on the dark panel
            chip.layer?.borderColor = PartsPanel.chipRing.cgColor
        }
        tip(chip, r.from.flatMap(MaterialSource.words).map { r.material + ", " + $0 } ?? r.material)
    }

    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); update(row) }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    /// The eye takes its own clicks; anywhere else on the row (the name, the dot) is the row's.
    override func hitTest(_ point: NSPoint) -> NSView? {
        guard let p = superview.map({ convert(point, from: $0) }), bounds.contains(p) else { return nil }
        if let f = field, f.frame.contains(p) { return f.hitTest(point) ?? f }
        if !hold.isHidden && hold.frame.contains(p) { return hold }
        return eye.frame.contains(p) ? eye : self
    }

    override func draw(_ dirty: NSRect) {
        let r = bounds.insetBy(dx: 0, dy: 1)
        if isSelected {
            NSColor.selectedContentBackgroundColor.setFill()
            NSBezierPath(roundedRect: r, xRadius: 5, yRadius: 5).fill()
        } else if row.picked {
            NSColor.controlAccentColor.withAlphaComponent(0.18).setFill()
            NSBezierPath(roundedRect: r, xRadius: 5, yRadius: 5).fill()
        }
    }

    override func mouseDown(with e: NSEvent) {
        pressAt = e.locationInWindow; dragging = false
        partsPanel?.dropHeadCursor()
        if let l = superview as? PartsListView { window?.makeFirstResponder(l) }
        if !e.modifierFlags.intersection([.command, .shift]).isEmpty, !row.fixed { onPick?(index); return }
        guard e.clickCount >= 2 else { onSelect?(index); return }
        let p = convert(e.locationInWindow, from: nil)
        if !row.fixed, label.frame.insetBy(dx: -2, dy: -4).contains(p) { beginRename() } else { onDoubleClick?(index) }
    }
    override func menu(for event: NSEvent) -> NSMenu? { menuFor?(index) }

    // VoiceOver: the row is one element (press selects, the menu is the part menu) with its actions by name
    override func isAccessibilityElement() -> Bool { !Document.mutated("partsAXIgnored") }
    override func accessibilityRole() -> NSAccessibility.Role? { .button }
    override func accessibilityRoleDescription() -> String? { "part" }
    override func accessibilityLabel() -> String? { row.name }
    override func accessibilityValue() -> Any? {
        ([row.material] + (row.exact ? ["exact surfaces"] : []) + (row.visible ? [] : ["hidden"]) + (isSelected ? ["selected"] : []) + (row.picked ? ["picked"] : [])).joined(separator: ", ")
    }
    override func accessibilityPerformPress() -> Bool { onSelect?(index); return true }
    override func accessibilityPerformShowMenu() -> Bool {
        guard let m = menuFor?(index) else { return false }
        m.popUp(positioning: nil, at: NSPoint(x: label.frame.minX, y: bounds.midY), in: self)
        return true
    }
    override func accessibilityCustomActions() -> [NSAccessibilityCustomAction]? {
        if Document.mutated("partsAXIgnored") { return nil }
        var out = [NSAccessibilityCustomAction(name: "Edit material") { [weak self] in guard let self else { return false }; self.onDoubleClick?(self.index); return true },
                   NSAccessibilityCustomAction(name: row.visible ? "Hide" : "Show") { [weak self] in guard let self else { return false }; self.onEye?(self.index, !self.row.visible); return true }]
        guard !row.fixed else { return out }
        let panel = { [weak self] in self?.partsPanel }
        out += [NSAccessibilityCustomAction(name: "Rename") { [weak self] in self?.beginRename(); return true },
                NSAccessibilityCustomAction(name: "Move up") { [weak self] in guard let self else { return false }; return panel()?.move(self.index, by: -1) ?? false },
                NSAccessibilityCustomAction(name: "Move down") { [weak self] in guard let self else { return false }; return panel()?.move(self.index, by: 1) ?? false },
                NSAccessibilityCustomAction(name: row.picked ? "Remove from Selection" : "Add to Selection") { [weak self] in guard let self else { return false }; self.onPick?(self.index); return true }]
        if !hold.isHidden { out.append(NSAccessibilityCustomAction(name: "Held or moved") { [weak self] in guard let self else { return false }; self.onHold?(self.index); return true }) }
        return out
    }

    func beginRename() {
        guard field == nil, let w = window else { return }
        let f = NSTextField(string: row.name)
        f.font = label.font; f.focusRingType = .none; f.bezelStyle = .roundedBezel; f.controlSize = .small
        f.delegate = self
        f.identifier = NSUserInterfaceItemIdentifier("partRename")
        f.frame = NSRect(x: label.frame.minX - 2, y: (bounds.height - 20) / 2, width: chip.frame.minX - label.frame.minX - 4, height: 20)
        addSubview(f)
        label.isHidden = true
        field = f; cancelled = false
        w.makeFirstResponder(f)
        f.currentEditor()?.selectAll(nil)
    }
    func control(_ c: NSControl, textView: NSTextView, doCommandBy sel: Selector) -> Bool {
        if sel == #selector(NSResponder.cancelOperation(_:)) { cancelled = true; window?.makeFirstResponder(nil); return true }
        return false
    }
    func controlTextDidEndEditing(_ n: Notification) {
        guard let f = field else { return }
        let name = f.stringValue
        field = nil
        f.removeFromSuperview()
        label.isHidden = false
        if !cancelled { onRename?(index, name) }
    }
    override func mouseUp(with e: NSEvent) {
        if dragging, let sv = superview { onDrag?(index, sv.convert(e.locationInWindow, from: nil).y, true) }
        dragging = false; pressAt = nil
    }
    override func mouseDragged(with e: NSEvent) {
        guard !row.fixed, let p0 = pressAt, let sv = superview else { return }
        if !dragging && abs(e.locationInWindow.y - p0.y) > 4 { dragging = true }
        if dragging { onDrag?(index, sv.convert(e.locationInWindow, from: nil).y, false) }
    }

    @objc private func eyePressed(_ s: Any?) { onEye?(index, !row.visible) }
    @objc private func holdPressed(_ s: Any?) { onHold?(index) }
}

/// A group's folder (rtGroupHead): the disclosure ▾/▸ shuts or opens it (so does a click past the name), a double-click
/// on "name (n)" renames it, a right-click opens its menu.
@MainActor
final class GroupRowView: NSView, NSTextFieldDelegate {
    let group: PartsPanel.Group
    let label = NSTextField(labelWithString: "")
    let disclosure = NSButton(title: "", target: nil, action: nil)
    /// The list's keys stand on this folder.
    var isCursor = false { didSet { if isCursor != oldValue { needsDisplay = true } } }
    var onToggle: ((String) -> Void)?, onRename: ((String, String) -> Void)?, menuFor: ((String) -> NSMenu?)?, onPick: ((String) -> Void)?
    private(set) var field: NSTextField?
    private var cancelled = false

    init(_ g: PartsPanel.Group) {
        group = g
        super.init(frame: .zero)
        label.font = .systemFont(ofSize: 12, weight: .semibold); label.oneLine()
        label.stringValue = g.name + " (\(g.members.count))"
        label.translatesAutoresizingMaskIntoConstraints = false
        disclosure.isBordered = false; disclosure.bezelStyle = .regularSquare
        disclosure.image = NSImage(systemSymbolName: g.collapsed ? "chevron.right" : "chevron.down", accessibilityDescription: g.collapsed ? "Open" : "Shut")?
            .withSymbolConfiguration(.init(pointSize: 9, weight: .bold))
        disclosure.contentTintColor = .quietText
        disclosure.target = self; disclosure.action = #selector(toggled(_:))
        disclosure.translatesAutoresizingMaskIntoConstraints = false
        addSubview(disclosure); addSubview(label)
        NSLayoutConstraint.activate([
            disclosure.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 2), disclosure.centerYAnchor.constraint(equalTo: centerYAnchor),
            disclosure.widthAnchor.constraint(equalToConstant: 18), disclosure.heightAnchor.constraint(equalToConstant: 18),
            label.leadingAnchor.constraint(equalTo: disclosure.trailingAnchor, constant: 2), label.centerYAnchor.constraint(equalTo: centerYAnchor),
            label.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -6),
        ])
        tip(disclosure, g.collapsed ? "Open the group" : "Shut the group")
        tip(label, "Double-click to rename the group")
        disclosure.setAccessibilityLabel((g.collapsed ? "Open " : "Shut ") + g.name)
    }

    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityRole() -> NSAccessibility.Role? { .disclosureTriangle }
    override func accessibilityRoleDescription() -> String? { "group" }
    override func accessibilityLabel() -> String? { group.name }
    override func accessibilityValue() -> Any? { "\(group.members.count) parts, " + (group.collapsed ? "shut" : "open") }
    override func isAccessibilityExpanded() -> Bool { !group.collapsed }
    override func accessibilityPerformPress() -> Bool { onToggle?(group.id); return true }
    override func accessibilityPerformShowMenu() -> Bool {
        guard let m = menuFor?(group.id) else { return false }
        m.popUp(positioning: nil, at: NSPoint(x: label.frame.minX, y: bounds.midY), in: self)
        return true
    }
    override func accessibilityCustomActions() -> [NSAccessibilityCustomAction]? {
        [NSAccessibilityCustomAction(name: "Rename") { [weak self] in self?.beginRename(); return true }]
    }
    required init?(coder: NSCoder) { fatalError() }

    override func draw(_ dirty: NSRect) {
        guard isCursor else { return }
        NSColor.keyboardFocusIndicatorColor.setStroke()
        let ring = NSBezierPath(roundedRect: bounds.insetBy(dx: 1, dy: 2), xRadius: 5, yRadius: 5)
        ring.lineWidth = 2; ring.stroke()
    }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? {
        guard let p = superview.map({ convert(point, from: $0) }), bounds.contains(p) else { return nil }
        if let f = field, f.frame.contains(p) { return f.hitTest(point) ?? f }
        return disclosure.frame.contains(p) ? disclosure : self
    }
    override func mouseDown(with e: NSEvent) {
        let p = convert(e.locationInWindow, from: nil)
        if !e.modifierFlags.intersection([.command, .shift]).isEmpty { onPick?(group.id); return }   // ⇧/⌘: the members join the selection
        if label.frame.insetBy(dx: -2, dy: -4).contains(p) { if e.clickCount >= 2 { beginRename() } }
        else if e.clickCount == 1 { onToggle?(group.id) }
    }
    @objc private func toggled(_ s: Any?) { onToggle?(group.id) }
    override func menu(for event: NSEvent) -> NSMenu? { menuFor?(group.id) }

    func beginRename() {
        guard field == nil, let w = window else { return }
        let f = NSTextField(string: group.name)
        f.font = label.font; f.focusRingType = .none; f.bezelStyle = .roundedBezel; f.controlSize = .small
        f.delegate = self
        f.frame = NSRect(x: 2, y: (bounds.height - 20) / 2, width: bounds.width - 8, height: 20)
        addSubview(f)
        label.isHidden = true
        field = f; cancelled = false
        w.makeFirstResponder(f)
        f.currentEditor()?.selectAll(nil)
    }
    func control(_ c: NSControl, textView: NSTextView, doCommandBy sel: Selector) -> Bool {
        if sel == #selector(NSResponder.cancelOperation(_:)) { cancelled = true; window?.makeFirstResponder(nil); return true }
        return false
    }
    func controlTextDidEndEditing(_ n: Notification) {
        guard let f = field else { return }
        let name = f.stringValue
        field = nil
        f.removeFromSuperview()
        label.isHidden = false
        if !cancelled { onRename?(group.id, name) }
    }
}

/// The parts list: it takes keyboard focus when a row is clicked (PartsPanel.key: ↑ ↓, Return, Space).
final class PartsListView: NSView {
    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override func keyDown(with e: NSEvent) {
        if let p = partsPanel, p.key(e) { return }
        super.keyDown(with: e)
    }
    override func drawFocusRingMask() { NSBezierPath(roundedRect: bounds, xRadius: 6, yRadius: 6).fill() }
    override var focusRingMaskBounds: NSRect { visibleRect }
    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityRole() -> NSAccessibility.Role? { .list }
    override func accessibilityLabel() -> String? { "Parts" }
}

extension NSView {
    /// The parts panel this view sits in.
    var partsPanel: PartsPanel? {
        var v = superview
        while let x = v { if let p = x as? PartsPanel { return p }; v = x.superview }
        return nil
    }
}

/// A LIGHTS row: the folder (index -1: its eye turns every light on or off, a click picks the rig, the chevron opens or
/// shuts it) or one light (its eye, a click picks it, the dot its color). A picked light carries the gumball. A
/// double-click opens the row's light (the folder: the rig) in the Environment drawer, as its menu's Edit Light… does.
final class LightRowView: NSView {
    private(set) var light: PartsPanel.LightRow
    let eye = NSButton(title: "", target: nil, action: nil)
    let disclosure = NSButton(title: "", target: nil, action: nil)
    let label = NSTextField(labelWithString: "")
    let chip = NSView()
    var onPick: ((Int) -> Void)?, onOn: ((Int, Bool) -> Void)?, onToggle: (() -> Void)?, menuFor: ((Int) -> NSMenu?)?
    var onEdit: ((Int) -> Void)?

    init(_ l: PartsPanel.LightRow) {
        light = l
        super.init(frame: .zero)
        let folder = l.index < 0
        for b in [eye, disclosure] { b.isBordered = false; b.bezelStyle = .regularSquare; b.translatesAutoresizingMaskIntoConstraints = false; addSubview(b) }
        eye.target = self; eye.action = #selector(eyePressed(_:))
        disclosure.target = self; disclosure.action = #selector(toggled(_:))
        disclosure.contentTintColor = .quietText
        disclosure.isHidden = !folder
        label.font = .systemFont(ofSize: 12, weight: folder ? .semibold : .regular); label.oneLine()
        label.translatesAutoresizingMaskIntoConstraints = false
        chip.wantsLayer = true; chip.layer?.cornerRadius = 6; chip.layer?.borderWidth = 1
        chip.translatesAutoresizingMaskIntoConstraints = false
        chip.isHidden = folder
        addSubview(label); addSubview(chip)
        let lead: NSLayoutXAxisAnchor = folder ? disclosure.trailingAnchor : leadingAnchor
        NSLayoutConstraint.activate([
            disclosure.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 2), disclosure.centerYAnchor.constraint(equalTo: centerYAnchor),
            disclosure.widthAnchor.constraint(equalToConstant: 18), disclosure.heightAnchor.constraint(equalToConstant: 18),
            eye.leadingAnchor.constraint(equalTo: lead, constant: folder ? 0 : 16), eye.centerYAnchor.constraint(equalTo: centerYAnchor),
            eye.widthAnchor.constraint(equalToConstant: 18), eye.heightAnchor.constraint(equalToConstant: 18),
            label.leadingAnchor.constraint(equalTo: eye.trailingAnchor, constant: 4), label.centerYAnchor.constraint(equalTo: centerYAnchor),
            label.trailingAnchor.constraint(lessThanOrEqualTo: chip.leadingAnchor, constant: -6),
            chip.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -6), chip.centerYAnchor.constraint(equalTo: centerYAnchor),
            chip.widthAnchor.constraint(equalToConstant: 12), chip.heightAnchor.constraint(equalToConstant: 12),
        ])
        tip(label, folder ? "Pick the whole rig: the gumball moves every light together" : "Pick this light: drag the gumball to move it")
        update(l)
    }
    required init?(coder: NSCoder) { fatalError() }

    func update(_ l: PartsPanel.LightRow) {
        light = l
        label.stringValue = l.name
        label.textColor = l.selected ? .white : .labelColor
        eye.image = NSImage(systemSymbolName: l.on ? "lightbulb.fill" : "lightbulb", accessibilityDescription: l.on ? "On" : "Off")?
            .withSymbolConfiguration(.init(pointSize: 11, weight: .regular))
        eye.contentTintColor = l.selected ? .white : (l.on ? .labelColor : .offText)
        tip(eye, l.index < 0 ? (l.on ? "Turn every light off" : "Turn every light on") : (l.on ? "Turn this light off" : "Turn this light on"))
        disclosure.image = NSImage(systemSymbolName: l.collapsed ? "chevron.right" : "chevron.down", accessibilityDescription: l.collapsed ? "Open" : "Shut")?
            .withSymbolConfiguration(.init(pointSize: 9, weight: .bold))
        if let c = l.color { chip.layer?.backgroundColor = c.withAlphaComponent(l.on ? 1 : 0.45).cgColor; chip.layer?.borderColor = PartsPanel.chipRing.cgColor }
        needsDisplay = true
    }

    override func draw(_ r: NSRect) {
        guard light.selected else { return }
        NSColor.controlAccentColor.setFill()
        NSBezierPath(roundedRect: bounds.insetBy(dx: 0, dy: 1), xRadius: 5, yRadius: 5).fill()
    }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? {
        guard let p = superview.map({ convert(point, from: $0) }), bounds.contains(p) else { return nil }
        if eye.frame.contains(p) { return eye }
        if !disclosure.isHidden, disclosure.frame.contains(p) { return disclosure }
        return self
    }
    override func mouseDown(with e: NSEvent) {
        if e.clickCount >= 2 { onEdit?(light.index) } else { onPick?(light.index) }
    }
    @objc private func eyePressed(_ s: Any?) { onOn?(light.index, !light.on) }
    @objc private func toggled(_ s: Any?) { onToggle?() }
    override func menu(for event: NSEvent) -> NSMenu? { menuFor?(light.index) }
    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityRole() -> NSAccessibility.Role? { .button }
    override func accessibilityLabel() -> String? { light.name + (light.on ? "" : ", off") }
    override func accessibilityPerformPress() -> Bool { onPick?(light.index); return true }
}

/// One label under its part: eye, name, ✕; a click selects it, the menu moves, hides and deletes it.
@MainActor
final class LabelRowView: NSView {
    private(set) var entry: PartsPanel.LabelEntry
    let eye = NSButton(title: "", target: nil, action: nil)
    let label = NSTextField(labelWithString: "")
    let delete = NSButton(title: "", target: nil, action: nil)
    var onPick: ((Int, Int) -> Void)?, onEye: ((Int, Int) -> Void)?, onDelete: ((Int, Int) -> Void)?, menuFor: ((Int, Int) -> NSMenu?)?

    init(_ e: PartsPanel.LabelEntry) {
        entry = e
        super.init(frame: .zero)
        for b in [eye, delete] { b.isBordered = false; b.bezelStyle = .regularSquare; b.target = self; b.translatesAutoresizingMaskIntoConstraints = false; addSubview(b) }
        eye.action = #selector(eyePressed(_:)); delete.action = #selector(deletePressed(_:))
        delete.image = NSImage(systemSymbolName: "xmark", accessibilityDescription: "Delete")?.withSymbolConfiguration(.init(pointSize: 8, weight: .semibold))
        delete.contentTintColor = .quietText
        tip(delete, "Delete this label")
        label.font = .systemFont(ofSize: 11); label.oneLine()
        label.translatesAutoresizingMaskIntoConstraints = false
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        addSubview(label)
        NSLayoutConstraint.activate([
            eye.leadingAnchor.constraint(equalTo: leadingAnchor, constant: e.indent ? 30 : 18), eye.centerYAnchor.constraint(equalTo: centerYAnchor),
            eye.widthAnchor.constraint(equalToConstant: 16), eye.heightAnchor.constraint(equalToConstant: 16),
            label.leadingAnchor.constraint(equalTo: eye.trailingAnchor, constant: 3), label.centerYAnchor.constraint(equalTo: centerYAnchor),
            label.trailingAnchor.constraint(lessThanOrEqualTo: delete.leadingAnchor, constant: -4),
            delete.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -4), delete.centerYAnchor.constraint(equalTo: centerYAnchor),
            delete.widthAnchor.constraint(equalToConstant: 16), delete.heightAnchor.constraint(equalToConstant: 16),
        ])
        update(e)
    }
    required init?(coder: NSCoder) { fatalError() }

    func update(_ e: PartsPanel.LabelEntry) {
        entry = e
        label.stringValue = e.name
        label.textColor = e.selected ? .white : .quietText
        label.alphaValue = e.hidden ? 0.45 : 1
        eye.image = NSImage(systemSymbolName: e.hidden ? "circle" : "circle.inset.filled", accessibilityDescription: e.hidden ? "Show" : "Hide")?
            .withSymbolConfiguration(.init(pointSize: 9, weight: .regular))
        eye.contentTintColor = .quietText
        tip(eye, e.hidden ? "Show this label" : "Hide this label")
        tip(self, e.name)
        needsDisplay = true
    }

    override func draw(_ r: NSRect) {
        guard entry.selected else { return }
        NSColor.selectedContentBackgroundColor.setFill()
        NSBezierPath(roundedRect: bounds.insetBy(dx: 0, dy: 1), xRadius: 5, yRadius: 5).fill()
    }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? {
        guard let p = superview.map({ convert(point, from: $0) }), bounds.contains(p) else { return nil }
        if eye.frame.contains(p) { return eye }
        if delete.frame.contains(p) { return delete }
        return self
    }
    override func mouseDown(with e: NSEvent) { onPick?(entry.part, entry.k) }
    override func menu(for event: NSEvent) -> NSMenu? { menuFor?(entry.part, entry.k) }
    @objc private func eyePressed(_ s: Any?) { onEye?(entry.part, entry.k) }
    @objc private func deletePressed(_ s: Any?) { onDelete?(entry.part, entry.k) }

    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityRole() -> NSAccessibility.Role? { .button }
    override func accessibilityRoleDescription() -> String? { "label" }
    override func accessibilityLabel() -> String? { entry.name }
    override func accessibilityPerformPress() -> Bool { onPick?(entry.part, entry.k); return true }
}

extension NSTextField {
    /// A row label: one line however long the name (a STEP part's can run to 60 characters), cut in the middle so a
    /// repeat's number and a trailing tag stay in view; the row's tooltip carries the whole name.
    func oneLine() {
        usesSingleLineMode = true
        maximumNumberOfLines = 1
        cell?.wraps = false
        cell?.isScrollable = false
        lineBreakMode = .byTruncatingMiddle
        cell?.lineBreakMode = .byTruncatingMiddle
        setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
    }
}
