import AppKit
import RendreDoc

/// THE SELECTION SET (r00000-462, multi-part materials; the web's rtSelection). One set with a primary: the viewport's
/// selectedPart is the primary (gumball, editor, outline) and groupPick holds every selected part once two or more are
/// picked. Shift- or ⌘-click, on the stage or in PARTS, adds or removes a part; a plain click selects one and clears the
/// set; a set of one is just the primary. The Floor is never in it. Every scene load (delete, duplicate, a scene undo)
/// clears it in adoptQueue, since the indices may name other parts.
extension Document {
    func isSelectable(_ pi: Int) -> Bool {
        guard let r = viewport?.renderer else { return false }
        return pi >= 0 && pi < r.scene.partCount && pi != r.scene.groundPart
    }

    /// The selected parts in index order: the set when it holds two or more, else the primary alone (none: empty).
    func selection() -> [Int] {
        if groupPick.count >= 2 {
            let a = groupPick.filter { isSelectable($0) }.sorted()
            if a.count >= 2 { return a }
        }
        let p = viewport?.selectedPart ?? -1
        return isSelectable(p) ? [p] : []
    }

    private func setPrimary(_ pi: Int) {
        guard let vp = viewport else { return }
        if vp.selectedPart != pi { vp.selectedPart = pi }
        selectionChanged(pi)
    }

    /// ⇧/⌘-click: the part joins the selection or leaves it (click A, ⇧-click B selects both).
    func selToggle(_ pi: Int) {
        guard let vp = viewport, isSelectable(pi) else { return }
        let prim = vp.selectedPart
        if groupPick.isEmpty, prim != pi, isSelectable(prim) { groupPick.insert(prim) }
        if groupPick.contains(pi) || (groupPick.isEmpty && prim == pi) {
            groupPick.remove(pi)
            if vp.selectedPart == pi { setPrimary(groupPick.sorted().last ?? -1) }
        } else {
            groupPick.insert(pi)
            setPrimary(pi)
        }
        if groupPick.count == 1, let only = groupPick.first { groupPick = []; setPrimary(only) }
        refreshParts()
    }

    /// A plain click: one part (or none), the set cleared.
    func selOne(_ pi: Int) {
        if !groupPick.isEmpty { groupPick = []; refreshParts() }
        setPrimary(isSelectable(pi) || pi == viewport?.renderer?.scene.groundPart ? pi : -1)
    }

    /// ⇧/⌘-click on a group's row: its members join the selection.
    func selAdd(_ idx: [Int]) {
        let add = idx.filter { isSelectable($0) }
        guard let last = add.last, let vp = viewport else { return }
        if groupPick.isEmpty, isSelectable(vp.selectedPart) { groupPick.insert(vp.selectedPart) }
        groupPick.formUnion(add)
        if groupPick.count == 1 { groupPick = [] }
        setPrimary(last)
        refreshParts()
    }

    // MARK: many parts at once (each one undo step, one line)

    func oneStep(_ name: String, _ body: () -> Void) {
        undoManager?.beginUndoGrouping()
        body()
        undoManager?.setActionName(name)
        undoManager?.endUndoGrouping()
    }

    /// The part leaves its material link; a mate left alone in it shares nothing, so that link goes too (rtAssign's rule).
    func leaveLink(_ pi: Int) {
        guard let id = partLink[pi] else { return }
        setLink(pi, nil)
        let rest = partLink.filter { $0.value == id }.map(\.key)
        if rest.count == 1, !Self.mutated("leaveLinkKeepsOne") { setLink(rest[0], nil) }
    }

    /// One live look across `idx`, `src`'s winning. Each member leaves its old link first; a mate outside keeps its look.
    func linkSet(_ idx: [Int], src: Int) {
        guard idx.count >= 2, isSelectable(src) else { return }
        for i in idx { leaveLink(i) }
        guard let rec = editableRecord(src) else { return }
        let oa = partMaterial(src)
        var sa = oa; sa.override = rec
        commitPart(src, sa, from: oa, actionName: "Link Material")
        let id = "lg" + String(UInt32.random(in: 0 ... .max), radix: 36)
        setLink(src, id)
        for b in idx where b != src && isSelectable(b) {
            let ob = partMaterial(b)
            var sb = ob; sb.libRow = oa.libRow; sb.override = rec; sb.sceneRecord = nil; sb.assigned = nil
            commitPart(b, sb, from: ob, actionName: "Link Material")
            setLink(b, id)
        }
        refreshParts()
    }

    func lookName(_ pi: Int) -> String {
        if let n = overrides[pi]?.string("name") { return n }
        return effectiveRecord(pi)?.string("name") ?? "this look"
    }

    /// A swatch onto several parts: separate gives each its own copy (later edits stay apart), linked one live look.
    @discardableResult
    func applyToParts(_ indices: [Int], _ mi: Int, linked: Bool) -> Int {
        let idx = Array(Set(indices)).filter { isSelectable($0) }.sorted()
        guard !idx.isEmpty, let lib = Swatches.shared.catalog?.library, mi >= 0, mi < lib.materials.count else { return 0 }
        let link = linked && idx.count >= 2 && !Self.mutated("linkedActsSeparate")
        oneStep("Apply Material") {
            for i in idx { apply(mi, to: i) }
            if link { linkSet(idx, src: idx[0]) }
        }
        let n = idx.count
        viewport?.flash("\(lib.materials[mi].name) → \(n) part\(n > 1 ? "s" : "")" + (n > 1 ? (link ? ", linked" : ", separate") : ""), seconds: 2.4)
        return n
    }

    func linkParts(_ idx: [Int], src: Int) {
        guard idx.count >= 2 else { return }
        oneStep("Link Material") { linkSet(idx, src: src) }
        viewport?.flash("Linked \(idx.count) parts to \(lookName(src)). Editing one edits all.", seconds: 2.8)
    }
    func unlinkParts(_ idx: [Int]) {
        oneStep("Unlink Material") { for i in idx { leaveLink(i) } }
        refreshParts()
        viewport?.flash("Unlinked \(idx.count) parts.", seconds: 2.2)
    }
    func pasteMany(_ idx: [Int]) {
        guard Self.materialClip != nil else { return }
        oneStep("Paste Material") { for i in idx { pasteMaterial(i) } }
        viewport?.flash("Material pasted onto \(idx.count) parts.", seconds: 2.2)
    }
    func resetMany(_ idx: [Int]) {
        oneStep("Reset Material") { for i in idx { resetPartMaterial(i) } }
        viewport?.flash("\(idx.count) parts reset to their swatch.", seconds: 2.2)
    }
    func ghostMany(_ idx: [Int], on: Bool) {
        oneStep(on ? "Ghost" : "Un-ghost") {
            for i in idx where ((effectiveRecord(i)?.num("phantom", 0) ?? 0) > 0.5) != on { toggleGhost(i) }
        }
        viewport?.flash((on ? "Ghost on, " : "Ghost off, ") + "\(idx.count) parts.", seconds: 2.2)
    }
    func showMany(_ idx: [Int], on: Bool) {
        oneStep(on ? "Show" : "Hide") { for i in idx { setPartVisible(i, on) } }
        viewport?.flash((on ? "Shown: " : "Hidden: ") + "\(idx.count) parts.", seconds: 2.2)
    }

    /// Two or more selected and the right-click is on one of them: the material verbs act on them all, named with the
    /// count; Link is one step (the right-clicked part's look wins, named in the title). Copy reads the right-clicked part.
    func manyMenu(_ pi: Int, _ S: [Int]) -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        func add(_ title: String, id: String, enabled: Bool = true, _ act: @escaping () -> Void) {
            let i = ClosureMenuItem(title: title, act)
            i.identifier = NSUserInterfaceItemIdentifier("partMenu." + id); i.isEnabled = enabled
            menu.addItem(i)
        }
        let n = S.count
        menu.addItem(.sectionHeader(title: "\(n) Parts"))
        let ghost = (effectiveRecord(pi)?.num("phantom", 0) ?? 0) > 0.5
        let id = partLink[pi]
        let oneLink = id != nil && S.allSatisfy { partLink[$0] == id } && partLink.values.filter { $0 == id }.count == n
        let visible = isPartVisible(pi)
        add("Edit Material…", id: "edit") { [weak self] in self?.openEditor(pi) }
        add("Copy Material", id: "copy") { [weak self] in self?.copyMaterial(pi) }
        add("Paste Material onto \(n) Parts", id: "pasteMany", enabled: Self.materialClip != nil) { [weak self] in self?.pasteMany(S) }
        add("Link \(n) Parts to \(lookName(pi))", id: "linkMany", enabled: !oneLink) { [weak self] in self?.linkParts(S, src: pi) }
        add("Unlink \(n) Parts", id: "unlinkMany", enabled: S.contains { partLink[$0] != nil }) { [weak self] in self?.unlinkParts(S) }
        add("Reset \(n) Parts to Swatch", id: "resetMany", enabled: S.contains { overrides[$0] != nil }) { [weak self] in self?.resetMany(S) }
        add((ghost ? "Un-ghost " : "Ghost ") + "\(n) Parts", id: "ghostMany") { [weak self] in self?.ghostMany(S, on: !ghost) }
        add((visible ? "Hide " : "Show ") + "\(n) Parts", id: "hideMany") { [weak self] in self?.showMany(S, on: !visible) }
        let hasBox = pi < partBoxes.count && partBoxes[pi] != nil
        add("Settle on Floor", id: "settle", enabled: hasBox) { [weak self] in guard let self else { return }; self.settle(self.bodyParts(pi)) }
        add("Frame This", id: "frame", enabled: hasBox) { [weak self] in self?.framePart(pi) }
        menu.addItem(.separator())
        add("Group \(n) Parts", id: "group", enabled: !S.contains { partGroup[$0] != nil }) { [weak self] in self?.groupPicked() }
        add("Ungroup", id: "ungroup", enabled: partGroup[pi] != nil) { [weak self] in if let g = self?.partGroup[pi] { self?.ungroup(g) } }
        add((exExploded ? "Collapse " : "Explode ") + "\(n) Parts", id: "explode") { [weak self] in self?.exToggle(S) }
        if wrigAvailable { add(wrigTitle(S, count: true), id: "wriggler", enabled: !jobRunning) { [weak self] in self?.wrigOpen(S) } }
        menu.addItem(.separator())
        add("Delete", id: "delete") { [weak self] in self?.deletePart(pi) }
        return menu
    }

    // MARK: the chooser

    /// A swatch dropped on (or clicked for) two or more selected parts asks Separate or Linked where it landed. Not a
    /// modal: Esc or a click elsewhere cancels; Return takes the remembered choice (Separate the first time, since it
    /// can't surprise a later edit). Says when edited looks will be replaced. `at` is in window coordinates.
    func applyChooser(_ indices: [Int], _ mi: Int, at: NSPoint) {
        closeApplyChooser()
        let idx = indices.filter { isSelectable($0) }
        guard let lib = Swatches.shared.catalog?.library, mi >= 0, mi < lib.materials.count, let cv = viewport?.window?.contentView else { return }
        if idx.count < 2 { if let i = idx.first { apply(mi, to: i) }; return }
        let last: ApplyChooser.Mode = Self.applyMode == "linked" ? .linked : .separate
        let edited = idx.filter { overrides[$0] != nil }.count
        let c = ApplyChooser(material: lib.materials[mi].name, count: idx.count, edited: edited, preferred: last)
        c.onChoose = { [weak self] mode in
            guard let self else { return }
            self.closeApplyChooser()
            Self.applyMode = mode == .linked ? "linked" : "separate"
            self.applyToParts(idx, mi, linked: mode == .linked)
        }
        c.onCancel = { [weak self] in self?.closeApplyChooser(); self?.viewport?.flash("Nothing applied.", seconds: 1.4) }
        c.show(in: cv, at: cv.convert(at, from: nil))
        chooser = c
        chooserTarget = (idx, mi)
    }

    /// The chooser's last answer: a preference, except in a script run, which starts at Separate and keeps it in memory
    /// (a gate never writes the user's defaults).
    nonisolated(unsafe) static var scriptApplyMode: String?
    static var applyMode: String? {
        get { TestScript.path != nil ? scriptApplyMode : UserDefaults.standard.string(forKey: "rendre.applyMode") }
        set { if TestScript.path != nil { scriptApplyMode = newValue } else { UserDefaults.standard.set(newValue, forKey: "rendre.applyMode") } }
    }

    func closeApplyChooser() {
        chooser?.dismiss()
        chooser = nil
        chooserTarget = nil
    }

    /// A swatch for the selection: one part takes it, two or more ask. False when nothing is selected.
    func applyToSelection(_ mi: Int, at: NSPoint?) -> Bool {
        let S = selection()
        if S.count >= 2 {
            let p = at ?? viewport?.window?.mouseLocationOutsideOfEventStream ?? .zero
            applyChooser(S, mi, at: p)
            return true
        }
        if let pi = S.first { apply(mi, to: pi); return true }
        return false
    }

    /// THE DROP RULE (as Finder): on a selected part = every selected part; on an unselected part = that part alone, the
    /// selection kept; on the empty stage = a set of two or more. `sel` and `prim` are the selection when the drag began
    /// (the hover moves the primary). True when something took the material.
    func materialDropped(_ mi: Int, on pi: Int, at windowPoint: NSPoint, sel: [Int], prim: Int) -> Bool {
        let multi = sel.count >= 2
        if multi, pi >= 0 ? (sel.contains(pi) || Self.mutated("dropOnOtherTakesAll")) : true {
            viewport?.selectedPart = prim; selectionChanged(prim)
            applyChooser(sel, mi, at: windowPoint)
            return true
        }
        guard pi >= 0 else { return false }
        apply(mi, to: pi)
        viewport?.selectedPart = prim; selectionChanged(prim)
        return true
    }
}

/// The Separate / Linked chooser: the drawers' dark gray, a line naming the material and the count, a note when edited
/// looks will be replaced, two buttons. Keys: Esc cancels, Return takes the focused choice, Tab / arrows move it.
@MainActor
final class ApplyChooser: GlassPanel {
    enum Mode { case separate, linked }
    var onChoose: ((Mode) -> Void)?
    var onCancel: (() -> Void)?
    private(set) var focused: Mode
    let preferred: Mode
    let title: NSTextField
    let note: NSTextField?
    let separate: NSButton, linked: NSButton
    private var monitor: Any?

    init(material: String, count: Int, edited: Int, preferred: Mode) {
        self.preferred = preferred
        focused = preferred
        title = NSTextField(labelWithString: "Apply \(material) to \(count) parts")
        title.font = .systemFont(ofSize: 12); title.lineBreakMode = .byTruncatingTail
        note = edited > 0 ? NSTextField(labelWithString: "\(edited) edited look\(edited > 1 ? "s" : "") will be replaced") : nil
        note?.font = .systemFont(ofSize: 11); note?.textColor = .secondaryLabelColor
        separate = NSButton(title: "Separate", target: nil, action: nil)
        linked = NSButton(title: "Linked", target: nil, action: nil)
        super.init(frame: NSRect(x: 0, y: 0, width: 250, height: note == nil ? 70 : 86), role: .panel, cornerRadius: 10)
        identifier = NSUserInterfaceItemIdentifier("applyChooser")
        separate.toolTip = "Each part gets its own copy; editing one leaves the others alone"
        linked.toolTip = "One live look: editing any of them edits all"
        for (b, m) in [(separate, Mode.separate), (linked, Mode.linked)] {
            b.bezelStyle = .rounded; b.controlSize = .regular
            b.target = self; b.action = #selector(pressed(_:)); b.tag = m == .linked ? 1 : 0
            b.identifier = NSUserInterfaceItemIdentifier(m == .linked ? "applyChooser.linked" : "applyChooser.separate")
        }
        setAccessibilityRole(.popover)
        setAccessibilityLabel(title.stringValue)
        let row = NSStackView(views: [separate, linked]); row.distribution = .fillEqually; row.spacing = 6
        let col = NSStackView(views: [title] + (note.map { [$0] } ?? []) + [row])
        col.orientation = .vertical; col.alignment = .leading; col.spacing = 5
        col.edgeInsets = NSEdgeInsets(top: 9, left: 10, bottom: 9, right: 10)
        col.translatesAutoresizingMaskIntoConstraints = false
        addSubview(col)
        NSLayoutConstraint.activate([col.leadingAnchor.constraint(equalTo: leadingAnchor), col.trailingAnchor.constraint(equalTo: trailingAnchor),
                                     col.topAnchor.constraint(equalTo: topAnchor), col.bottomAnchor.constraint(equalTo: bottomAnchor),
                                     row.widthAnchor.constraint(equalTo: col.widthAnchor, constant: -20)])
        markFocus()
    }
    required init?(coder: NSCoder) { fatalError() }

    private func markFocus() {
        for (b, m) in [(separate, Mode.separate), (linked, Mode.linked)] { b.keyEquivalent = m == focused ? "\r" : "" }
    }

    @objc private func pressed(_ b: NSButton) { onChoose?(b.tag == 1 ? .linked : .separate) }

    /// Shown beside `p` (in `host`'s coordinates), kept inside it; takes the keys until answered.
    func show(in host: NSView, at p: NSPoint) {
        host.addSubview(self, positioned: .above, relativeTo: nil)
        // laid out now, not at the next display: a press before it would find no buttons, only the panel
        let fit = fittingSize
        setFrameSize(NSSize(width: max(frame.width, fit.width), height: max(fit.height, 40)))
        layoutSubtreeIfNeeded()
        let s = frame.size, b = host.bounds
        setFrameOrigin(NSPoint(x: max(8, min(b.maxX - s.width - 8, p.x + 10)), y: max(8, min(b.maxY - s.height - 8, p.y - s.height - 10))))
        window?.makeFirstResponder(self)
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown, .scrollWheel]) { [weak self] e in
            let w = e.window, at = e.locationInWindow, second = e.type == .leftMouseDown && e.clickCount >= 2
            MainActor.assumeIsolated {
                guard let self, self.superview != nil else { return }
                // the second press of a double-click on the swatch that asked: the chooser stays up
                if second, !Document.mutated("dblClickCancels") { return }
                if w === self.window, self.bounds.contains(self.convert(at, from: nil)) { return }
                self.onCancel?()   // a press or a scroll anywhere else cancels
            }
            return e
        }
    }

    func dismiss() {
        if let m = monitor { NSEvent.removeMonitor(m); monitor = nil }
        removeFromSuperview()
    }

    override var acceptsFirstResponder: Bool { true }
    override func keyDown(with e: NSEvent) {
        switch e.keyCode {
        case 53: onCancel?()                                           // Esc
        case 36, 76: onChoose?(focused)                                // Return, Enter
        case 48, 123, 124: focused = focused == .separate ? .linked : .separate; markFocus()   // Tab, ←, →
        default: break   // the app's own keys wait until the chooser is answered
        }
    }
}
