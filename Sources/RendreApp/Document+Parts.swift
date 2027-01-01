import AppKit
import RendreDoc
import RendreScene

/// The part menu (rtPartMenuItems, the actions a Mac part has) on a parts row and on a part in the viewport, and part
/// rename. The Floor's menu is its look alone (rtFloorMenuItems).
extension Document {
    /// rtCopyMaterial's clipboard: the row and override the part wore, and the window it came from (a scene's own rows
    /// are numbered per window).
    nonisolated(unsafe) static var materialClip: PartMaterial?
    nonisolated(unsafe) static var materialClipSource: ObjectIdentifier?

    /// `select` false reads the menu without picking the part (Help's index).
    func partMenu(_ pi: Int, select: Bool = true) -> NSMenu? {
        guard let vp = viewport, let r = vp.renderer, pi >= 0, pi < r.scene.partCount else { return nil }
        let menu = NSMenu()
        menu.autoenablesItems = false
        func add(_ title: String, id: String, enabled: Bool = true, _ act: @escaping () -> Void) {
            let i = ClosureMenuItem(title: title, act)
            i.identifier = NSUserInterfaceItemIdentifier("partMenu." + id); i.isEnabled = enabled
            menu.addItem(i)
        }
        if pi == r.scene.groundPart {
            menu.addItem(.sectionHeader(title: "Floor"))
            add("Edit Floor Material…", id: "edit") { [weak self] in self?.openEditor(pi) }
            add(isPartVisible(pi) ? "Hide Floor" : "Show Floor", id: "hide") { [weak self] in
                guard let self else { return }
                self.setPartVisible(pi, !self.isPartVisible(pi))
            }
            menu.addItem(.separator())
            add("Reset Floor", id: "resetFloor") { [weak self] in self?.resetFloor() }
            return menu
        }
        if select {
            // right-click outside the selection: that part alone, as Finder; inside it, the part becomes the primary
            if !groupPick.isEmpty && !groupPick.contains(pi) { selOne(pi) } else if vp.selectedPart != pi { vp.selectedPart = pi; selectionChanged(pi) }
        }
        let S = selection()
        if S.count >= 2 && S.contains(pi) { return manyMenu(pi, S) }
        let ghost = (effectiveRecord(pi)?.num("phantom", 0) ?? 0) > 0.5
        menu.addItem(.sectionHeader(title: pi < partNames.count && !partNames[pi].isEmpty ? partNames[pi] : "Part \(pi + 1)"))
        add("Edit Material…", id: "edit") { [weak self] in self?.openEditor(pi) }
        add("Copy Material", id: "copy") { [weak self] in self?.copyMaterial(pi) }
        add("Paste Material", id: "paste", enabled: Self.materialClip != nil) { [weak self] in self?.pasteMaterial(pi) }
        add("Link Material", id: "link") { [weak self] in
            self?.linkClip = pi
            self?.viewport?.flash("Now right-click another part › Link to Copied Part.", seconds: 2.4)
        }
        add("Link to Copied Part", id: "linkTo", enabled: linkClip != nil && linkClip != pi) { [weak self] in
            guard let self, let a = self.linkClip else { return }; self.linkMaterial(from: a, to: pi)
        }
        add("Unlink Material", id: "unlink", enabled: partLink[pi] != nil) { [weak self] in self?.unlinkMaterial(pi) }
        add("Reset to Swatch", id: "reset", enabled: overrides[pi] != nil) { [weak self] in self?.resetPartMaterial(pi) }
        add(ghost ? "Un-ghost" : "Ghost", id: "ghost") { [weak self] in self?.toggleGhost(pi) }
        menu.addItem(.separator())
        let hasBox = pi < partBoxes.count && partBoxes[pi] != nil
        add("Drop to Floor", id: "drop", enabled: hasBox) { [weak self] in self?.dropToFloor(pi) }
        add("Settle on Floor", id: "settle", enabled: hasBox) { [weak self] in guard let self else { return }; self.settle(self.bodyParts(pi)) }
        add("Frame This", id: "frame", enabled: hasBox) { [weak self] in self?.framePart(pi) }
        if rigs[pi] != nil { add("Motion…", id: "motion") { [weak self] in self?.openMotion(pi) } }
        if clipsMissing[pi] != nil { add("Find Clip File…", id: "findclip", enabled: !jobRunning) { [weak self] in self?.findClip(pi) } }
        if wrigAvailable, rigs[pi]?.clip.track == nil, clipsMissing[pi] == nil { add(wrigTitle([pi]), id: "wriggler", enabled: !jobRunning) { [weak self] in self?.wrigOpen([pi]) } }
        let excluded = pi < partExcluded.count && partExcluded[pi]
        add(excluded ? "Include in Shot Framing" : "Exclude from Shot Framing", id: "framing") { [weak self] in self?.toggleExcludeFromFraming(pi) }
        add(isIsolated(pi) ? "Show All" : "Isolate", id: "isolate") { [weak self] in self?.isolate(pi) }
        add(isPartVisible(pi) ? "Hide" : "Show", id: "hide") { [weak self] in
            guard let self else { return }
            self.setPartVisible(pi, !self.isPartVisible(pi))
        }
        add("Duplicate", id: "duplicate", enabled: hasBox) { [weak self] in self?.duplicatePart(pi) }
        add("Rename…", id: "rename") { [weak self] in self?.viewport?.parts.beginRename(pi) }
        menu.addItem(.separator())
        // with two or more selected the menu is manyMenu (Group N Parts, Explode N Parts); here they wait for a selection
        add("Group Parts", id: "group", enabled: false) { [weak self] in self?.groupPicked() }
        add("Ungroup", id: "ungroup", enabled: partGroup[pi] != nil) { [weak self] in
            if let g = self?.partGroup[pi] { self?.ungroup(g) }
        }
        add(exExploded ? "Collapse Parts" : "Explode Parts", id: "explode", enabled: false) {
            [weak self] in guard let self else { return }; self.exToggle(Array(self.groupPick).sorted())
        }
        menu.addItem(.separator())
        for (a, name) in ["X", "Y", "Z"].enumerated() {
            add("Rotate 90° \(name)", id: "rotate" + name.lowercased(), enabled: hasBox) { [weak self] in self?.rotatePart(pi, axis: a, degrees: 90) }
        }
        add("Rotate By…", id: "rotateBy", enabled: hasBox) { [weak self] in self?.rotateBy(pi) }
        let snap = ClosureMenuItem(title: "Drag-snap 45°") { [weak self] in self?.toggleGizSnap() }
        snap.identifier = NSUserInterfaceItemIdentifier("partMenu.snap"); snap.state = gizSnap ? .on : .off
        menu.addItem(snap)
        menu.addItem(.separator())
        add("Delete", id: "delete") { [weak self] in self?.deletePart(pi) }
        return menu
    }

    /// rtCopyMaterial.
    func copyMaterial(_ pi: Int) {
        var c = partMaterial(pi)
        // a scene row worn as it is: its record goes along, so another window can paste it
        let libCount = Swatches.shared.catalog?.library.materials.count ?? 0
        if c.override == nil, c.sceneRecord == nil, c.libRow >= libCount, !Self.mutated("clipKeepsRowOnly") { c.sceneRecord = effectiveRecordOfRow(c.libRow) }
        Self.materialClip = c
        Self.materialClipSource = ObjectIdentifier(self)
        viewport?.flash("Material copied.", seconds: 1.8)
    }

    /// rtPasteMaterial: the part wears the copied row and override. One undo step.
    func pasteMaterial(_ pi: Int) {
        guard var s = Self.materialClip, viewport?.renderer != nil else { return }
        let old = partMaterial(pi)
        // rtPasteMaterial sets assigned: a library row is saved as the part's assignment, and a scene's own row (or an
        // edit of one) travels as an override, since the row is that scene's
        if let o = s.sceneRecord { s.override = o; s.sceneRecord = nil }
        let libCount = Swatches.shared.catalog?.library.materials.count ?? 0
        // another window's scene row means nothing here: the part keeps its own row under the pasted override
        if s.libRow >= libCount, Self.materialClipSource != ObjectIdentifier(self), !Self.mutated("clipKeepsRowOnly") { s.libRow = old.libRow }
        // a scene row is edited in place by the part that owns it (the Floor's by the Floor): another part wears its
        // record as an override over its own row, so a later Reset never leaves two parts on one row
        if isScene(s.libRow), s.libRow != old.libRow, s.override != nil, !Self.mutated("pasteSharesSceneRow") { s.libRow = old.libRow; s.assigned = old.assigned }
        if s.override == nil {
            if s.libRow < libCount { s.assigned = s.libRow }
            else if let m = effectiveRecordOfRow(s.libRow) { s.override = Self.overrideRecord(from: m) }
        }
        commitPart(pi, s, from: old, actionName: "Paste Material")
        viewport?.flash("Material pasted.", seconds: 1.8)
    }

    func effectiveRecordOfRow(_ row: Int) -> MatRecord? { row >= 0 && row < matRows.count ? matRows[row] : nil }

    /// ↺ Reset to swatch on a part that need not be the editor's.
    func resetPartMaterial(_ pi: Int) {
        let old = partMaterial(pi)
        guard old.override != nil else { return }
        var s = old; s.override = nil
        commitPart(pi, s, from: old, actionName: "Reset Material")
    }

    /// rtToggleGhost: phantom on (with the web's opacities when the record has none) or off. One undo step.
    func toggleGhost(_ pi: Int) {
        guard var m = editableRecord(pi) else { return }
        let on = !(m.num("phantom", 0) > 0.5)
        m.fields["phantom"] = .number(on ? 1 : 0)
        if on && m["frontOp"] == nil { m.fields["frontOp"] = .number(0.08); m.fields["edgeOp"] = .number(0.70); m.fields["falloff"] = .number(3.0) }
        let old = partMaterial(pi)
        var s = old
        if old.override == nil && isScene(old.libRow) { s.sceneRecord = m } else { s.override = m }
        commitPart(pi, s, from: old, actionName: on ? "Ghost" : "Un-ghost")
        viewport?.flash(on ? "Ghost on." : "Ghost off.", seconds: 1.6)
    }

    /// rtFramePart: the camera on the part's box center, at 1.9 × its largest side, from the web's fixed direction.
    func framePart(_ pi: Int) {
        guard let vp = viewport, var c = vp.camera, pi < partBoxes.count, let b = partBoxes[pi] else { return }
        let ctr = (b.mn + b.mx) / 2, d = max(b.mx.x - b.mn.x, b.mx.y - b.mn.y, b.mx.z - b.mn.z, 0.3) * 1.9
        c.target = ctr
        c.position = ctr + SIMD3(d * 0.62, d * 0.45, d * 0.78)
        setCamera(c, actionName: "Frame Part")
    }

    /// _rtIsolated: every other part hidden, this one shown.
    func isIsolated(_ pi: Int) -> Bool {
        guard let r = viewport?.renderer else { return false }
        let others = (0 ..< r.scene.partCount).filter { $0 != pi && $0 != r.scene.groundPart }
        return !others.isEmpty && isPartVisible(pi) && others.allSatisfy { !isPartVisible($0) }
    }

    /// rtIsolate: only this part shows, or (isolated already) every part shows. One undo step.
    func isolate(_ pi: Int) {
        guard let r = viewport?.renderer else { return }
        let on = !isIsolated(pi)
        undoManager?.beginUndoGrouping()
        for q in 0 ..< r.scene.partCount where q != r.scene.groundPart { setPartVisible(q, on ? q == pi : true) }
        undoManager?.setActionName(on ? "Isolate" : "Show All")
        undoManager?.endUndoGrouping()
        viewport?.flash(on ? "Isolated." : "Showing all.", seconds: 1.5)
    }

    /// A parts row's rename: the name trimmed (empty keeps the old one). One undo step; saved with the scene.
    func renamePart(_ pi: Int, _ name: String) {
        let n = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard pi >= 0, pi < partNames.count, !n.isEmpty, n != partNames[pi], pi != viewport?.renderer?.scene.groundPart else { refreshParts(); return }
        let old = partNames[pi]
        flushPendingEnvUndo()
        undoManager?.registerUndo(withTarget: self) { doc in MainActor.assumeIsolated { doc.renamePart(pi, old) } }
        undoManager?.setActionName("Rename Part")
        setPartName(pi, Self.mutated("renameIgnored") ? old : n)
        refreshParts()
        if pi == editorPart { refreshEditor() }
        autosaveSoon()
    }

    /// The imports' names over the source document's, in partNames order (the Floor keeps its own).
    func writeNames(into doc: RendreDocument) {
        let imports = doc.parts.indices.filter { doc.parts[$0].src == "import" }
        for (pi, k) in imports.enumerated() where pi < partNames.count && doc.parts[k].name != partNames[pi] {
            doc.parts[k].name = partNames[pi]
        }
        // a uid given here (a light aimed at a part that had none) is written; a part's own is left as the file has it
        for (pi, k) in imports.enumerated() where pi < partUids.count && doc.parts[k].raw["uid"] == nil {
            if let u = partUids[pi] { doc.parts[k].uid = u }
        }
    }
}

/// A menu item that runs a closure.
final class ClosureMenuItem: NSMenuItem {
    private let run: () -> Void
    init(title: String, _ run: @escaping () -> Void) {
        self.run = run
        super.init(title: title, action: #selector(fire(_:)), keyEquivalent: "")
        target = self
    }
    required init(coder: NSCoder) { fatalError() }
    @objc private func fire(_ s: Any?) { run() }
}

/// Reordering the parts list: a display order over the part indices (the GPU's order never changes), written as the
/// file's part order on Save (_rtReorderParts).
extension Document {
    /// Every part in list order: the imports by partOrder, then the Floor.
    func displayOrder() -> [Int] {
        guard let r = viewport?.renderer else { return [] }
        let n = min(r.scene.partCount, partNames.count)
        let imports = (0 ..< n).filter { $0 != r.scene.groundPart }
        let order = Set(partOrder) == Set(imports) && partOrder.count == imports.count ? partOrder : imports
        return order + (r.scene.groundPart < n ? [r.scene.groundPart] : [])
    }

    /// Moves part `pi` before part `target` (nil: after the last import). One undo step.
    func movePart(_ pi: Int, before target: Int?) {
        guard let r = viewport?.renderer, pi != r.scene.groundPart, target != pi, canMove(pi, before: target) else { refreshParts(); return }
        var order = Array(displayOrder().filter { $0 != r.scene.groundPart })
        let was = order
        order.removeAll { $0 == pi }
        order.insert(pi, at: target.flatMap { order.firstIndex(of: $0) } ?? order.count)
        guard order != was else { refreshParts(); return }
        setPartOrder(Self.mutated("reorderIgnored") ? partOrder : order, actionName: "Reorder Parts")
    }

    func setPartOrder(_ order: [Int], actionName: String) {
        let old = displayOrder().filter { $0 != viewport?.renderer?.scene.groundPart }
        if old != order {
            flushPendingEnvUndo()
            undoManager?.registerUndo(withTarget: self) { doc in MainActor.assumeIsolated { doc.setPartOrder(old, actionName: actionName) } }
            undoManager?.setActionName(actionName)
        }
        partOrder = order
        refreshParts()
        autosaveSoon()
    }

    /// The imports written in list order over a composed document (every per-part write before this one went by
    /// position). Returns, per part, its index before the move; nil when the order is the source's.
    func orderParts(_ doc: RendreDocument) -> [Int]? {
        let imports = doc.parts.indices.filter { doc.parts[$0].src == "import" }
        guard partOrder.count == imports.count, partOrder != Array(0 ..< imports.count),
              Set(partOrder) == Set(0 ..< imports.count) else { return nil }
        var parts = doc.parts, perm = Array(doc.parts.indices)
        for (k, slot) in imports.enumerated() {
            parts[slot] = doc.parts[imports[partOrder[k]]]
            perm[slot] = imports[partOrder[k]]
        }
        doc.parts = parts
        return perm
    }
}

/// Groups: picked rows (⌘- or shift-click) grouped from the part menu, a folder per group in the list at its first
/// member's place, Ungroup and a group's rename. Membership rides each part's groupId, names the scene's groups.
extension Document {
    /// rtTogglePick (the Floor is never picked).
    func togglePick(_ pi: Int) {
        guard pi != viewport?.renderer?.scene.groundPart else { return }
        if groupPick.contains(pi) { groupPick.remove(pi) } else { groupPick.insert(pi) }
        refreshParts()
    }

    /// rtGroupParts: the picked parts not in a group already become "Group N". One undo step.
    func groupPicked() {
        let members = groupPick.filter { partGroup[$0] == nil && $0 != viewport?.renderer?.scene.groundPart }.sorted()
        guard members.count >= 2 else { return }
        var n = 1
        while groupNames.values.contains("Group \(n)") { n += 1 }
        let gid = "g" + String(UInt32.random(in: 0 ... .max), radix: 36)
        var g = partGroup, names = groupNames
        for pi in members where !Self.mutated("groupIgnored") { g[pi] = gid }
        names[gid] = "Group \(n)"
        groupPick = []
        setGroups(g, names, actionName: "Group Parts")
        viewport?.flash("Grouped \(members.count) parts: \(names[gid]!).", seconds: 2.4)
    }

    /// rtUngroupParts. One undo step.
    func ungroup(_ gid: String) {
        var g = partGroup, names = groupNames
        for (pi, x) in g where x == gid { g[pi] = nil }
        names[gid] = nil
        setGroups(g, names, actionName: "Ungroup")
        groupCollapsed.remove(gid)
    }

    /// rtRenameGroup: an empty name keeps the old one. One undo step.
    func renameGroup(_ gid: String, _ name: String) {
        let n = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !n.isEmpty, groupNames[gid] != n else { refreshParts(); return }
        var names = groupNames; names[gid] = n
        setGroups(partGroup, names, actionName: "Rename Group")
    }

    func setGroups(_ g: [Int: String], _ names: [String: String], actionName: String) {
        let (og, on) = (partGroup, groupNames)
        if og != g || on != names {
            flushPendingEnvUndo()
            undoManager?.registerUndo(withTarget: self) { doc in MainActor.assumeIsolated { doc.setGroups(og, on, actionName: actionName) } }
            undoManager?.setActionName(actionName)
        }
        partGroup = g; groupNames = names
        refreshParts()
        autosaveSoon()
    }

    func toggleGroupCollapsed(_ gid: String) {
        if groupCollapsed.contains(gid) { groupCollapsed.remove(gid) } else { groupCollapsed.insert(gid) }
        refreshParts()
    }

    /// A folder's menu: Explode (or Collapse), Rename, Ungroup, and its parts to Wriggler.
    func groupMenu(_ gid: String) -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        let members = partGroup.filter { $0.value == gid }.map(\.key).sorted()
        var items: [(String, String, () -> Void)] = [(exExploded ? "Collapse Group" : "Explode Group", "explode", { [weak self] in self?.exToggle(members) }),
                                                     ("Rename…", "rename", { [weak self] in self?.viewport?.parts.beginGroupRename(gid) }),
                                                     ("Ungroup", "ungroup", { [weak self] in self?.ungroup(gid) })]
        if wrigAvailable, !members.isEmpty { items.append((wrigTitle(members), "wriggler", { [weak self] in self?.wrigOpen(members) })) }
        for (title, id, act) in items {
            let i = ClosureMenuItem(title: title, act)
            i.identifier = NSUserInterfaceItemIdentifier("partMenu." + id)
            if id == "wriggler" { i.isEnabled = !jobRunning }
            menu.addItem(i)
        }
        return menu
    }

    /// Each import's groupId, and the scene's group names (only groups with members).
    func writeGroups(into doc: RendreDocument) {
        let imports = doc.parts.indices.filter { doc.parts[$0].src == "import" }
        for (pi, k) in imports.enumerated() {
            let g = partGroup[pi].map { JSON.string($0) }
            if doc.parts[k].groupId != g { doc.parts[k].groupId = g }
        }
        var o = JSONObject()
        for gid in Set(partGroup.values).sorted() { o[gid] = .string(groupNames[gid] ?? "Group") }
        doc.scene["groups"] = o.count == 0 ? nil : .object(o)
    }

    /// The parts list in order: imports by partOrder, a group's folder at its first member with its members under it
    /// (unless shut), then the Floor.
    func partEntries() -> [PartsPanel.Entry] { partRowEntries() + lightEntries() }

    /// The LIGHTS folder after the Floor, its lights under it unless it is shut (the web's Lights folder in #rtTree).
    func lightEntries() -> [PartsPanel.Entry] {
        guard !lights.isEmpty else { return [] }
        var out: [PartsPanel.Entry] = [.light(PartsPanel.LightRow(index: -1, name: "LIGHTS (\(lights.count))", on: lights.contains { $0.on }, color: nil,
                                                                   selected: lightPick == .all, collapsed: lightsCollapsed))]
        if !lightsCollapsed {
            for (i, l) in lights.enumerated() {
                let c = l.color.count == 3 ? NSColor(srgbRed: CGFloat(min(1, max(0, l.color[0]))), green: CGFloat(min(1, max(0, l.color[1]))),
                                                     blue: CGFloat(min(1, max(0, l.color[2]))), alpha: 1) : .white
                out.append(.light(PartsPanel.LightRow(index: i, name: "Light \(i + 1)", on: l.on, color: c, selected: lightPick == .one(i))))
            }
        }
        return out
    }

    func partRowEntries() -> [PartsPanel.Entry] {
        let rows = partRows()
        let byPart = Dictionary(uniqueKeysWithValues: rows.map { ($0.part, $0) })
        var out: [PartsPanel.Entry] = [], done = Set<String>()
        func labelRows(_ pi: Int, indent: Bool) -> [PartsPanel.Entry] {
            labels.list(pi).enumerated().map { k, L in
                .label(PartsPanel.LabelEntry(part: pi, k: k, name: L.name, hidden: L.hidden, selected: labelSel == LabelRef(part: pi, k: k), indent: indent))
            }
        }
        for r in rows {
            guard let gid = partGroup[r.part] else { out.append(.part(r)); out += labelRows(r.part, indent: false); continue }
            guard !done.contains(gid) else { continue }
            done.insert(gid)
            let members = rows.filter { partGroup[$0.part] == gid }.map(\.part)
            let shut = groupCollapsed.contains(gid)
            out.append(.group(PartsPanel.Group(id: gid, name: groupNames[gid] ?? "Group", members: members, collapsed: shut)))
            if !shut { for m in members { if var x = byPart[m] { x.indent = true; out.append(.part(x)); out += labelRows(m, indent: true) } } }
        }
        out += labelRows(-1, indent: false)
        return out
    }

    /// Whether part `pi` may go before `target` (nil: after the last import): a grouped part stays among its group.
    func canMove(_ pi: Int, before target: Int?) -> Bool {
        guard let g = partGroup[pi] else { return true }
        if let t = target { return partGroup[t] == g }
        let last = displayOrder().last { $0 != viewport?.renderer?.scene.groundPart }
        return last.map { partGroup[$0] == g } ?? false
    }
}
