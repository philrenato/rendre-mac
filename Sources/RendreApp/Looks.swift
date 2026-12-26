import AppKit
import RendreDoc
import RendreScene
import RendreShared

/// A Look: every part's material and visibility under a name (a colorway, a model set). Camera, environment and image
/// style stay with Shots. The scene saves them as `looks`: [{name, parts: [{uid, name, mat, matOverride, visible}]}],
/// `mat` the library record by value (as a part's own `mat`), `matOverride` the part's edited copy. The Floor is never
/// in a Look. A part takes the entry with its uid, else the first with its name; an entry no part takes is ignored.
struct SavedLook: Equatable {
    struct Part: Equatable {
        var uid: String?
        var name: String
        var mat: JSONObject?
        var matOverride: JSONObject?
        var visible: Bool
    }
    var name: String
    var parts: [Part]
    /// "gltf": it came with a model, and the next one takes its place.
    var from: String?

    init(name: String, parts: [Part]) { self.name = name; self.parts = parts }

    init?(json j: JSON) {
        guard let o = j.object, let ps = o["parts"]?.array else { return nil }
        name = o["name"]?.string ?? "Look"
        from = o["from"]?.string == "gltf" ? "gltf" : nil
        parts = ps.compactMap { pj in
            guard let p = pj.object, let n = p["name"]?.string else { return nil }
            let uid: String? = p["uid"]?.string ?? p["uid"]?.double.map { String(Int($0)) }
            return Part(uid: uid, name: n, mat: p["mat"]?.object, matOverride: p["matOverride"]?.object, visible: p["visible"]?.bool ?? true)
        }
    }

    var json: JSON {
        var o = JSONObject()
        o["name"] = .string(name)
        o["parts"] = .array(parts.map { p in
            var e = JSONObject()
            if let u = p.uid { e["uid"] = .string(u) }
            e["name"] = .string(p.name)
            e["mat"] = p.mat.map { .object($0) } ?? .null
            if let ov = p.matOverride { e["matOverride"] = .object(ov) }
            e["visible"] = .bool(p.visible)
            return .object(e)
        })
        if let from { o["from"] = .string(from) }
        return .object(o)
    }

    static func list(_ j: JSON?) -> [SavedLook] { (j?.array ?? []).compactMap(SavedLook.init(json:)) }

    /// The entry a part takes: its uid's, else the first with its name.
    func entry(uid: String?, name: String) -> Part? {
        if let u = uid, let e = parts.first(where: { $0.uid == u }) { return e }
        return parts.first { $0.name == name }
    }

    /// One stripe per shown part in its base color (an edited copy's, else the swatch's), for the strip and the lens.
    func swatch(_ size: NSSize = NSSize(width: 22, height: 14)) -> NSImage {
        let cols: [NSColor] = parts.filter(\.visible).map { p in
            let b = (p.matOverride ?? p.mat)?["base"]?.doubles ?? [0.5, 0.5, 0.5]
            func s(_ i: Int) -> CGFloat { i < b.count && b[i].isFinite ? CGFloat(pow(min(1, max(0, b[i])), 1 / 2.2)) : 0.5 }
            return NSColor(srgbRed: s(0), green: s(1), blue: s(2), alpha: 1)
        }
        return NSImage(size: size, flipped: false) { r in
            let path = NSBezierPath(roundedRect: r.insetBy(dx: 0.5, dy: 0.5), xRadius: 3, yRadius: 3)
            NSColor.tertiaryLabelColor.setFill(); path.fill()
            path.addClip()
            let n = max(1, cols.count), w = r.width / CGFloat(n)
            for (k, c) in cols.enumerated() { c.setFill(); NSRect(x: r.minX + CGFloat(k) * w, y: r.minY, width: w + 0.5, height: r.height).fill() }
            NSColor.separatorColor.setStroke(); path.lineWidth = 1; path.stroke()
            return true
        }
    }
}

extension Document {
    func wireLooks(_ vp: Viewport) {
        let c = vp.controls, p = c.looks
        c.onLooks = { [weak self, weak c] in guard let self, let c else { return }; c.setLooksOpen(c.looksButton.state == .on); self.refreshLooks() }
        p.onCapture = { [weak self] in self?.captureLook() }
        p.onApply = { [weak self] i in self?.applyLook(at: i) }
        p.onRename = { [weak self] i, n in self?.renameLook(i, n) }
        p.onDelete = { [weak self] i in self?.deleteLook(i) }
        p.onMove = { [weak self] i, d in self?.moveLook(i, by: d) }
        p.onLens = { [weak self] i in self?.lensTakeLook(at: i) }
        p.onRenderAll = { [weak self] in self?.renderAllLooks() }
        refreshLooks()
    }

    func refreshLooks() {
        viewport?.controls.looks.show(looks.map { ($0.name, $0.swatch()) }, canRender: !looks.isEmpty && !stageBusy)
    }

    /// The parts a Look covers: every import (the Floor is never in one).
    var lookParts: [Int] {
        guard let r = viewport?.renderer else { return [] }
        return (0 ..< r.scene.partCount).filter { $0 != r.scene.groundPart }
    }

    /// Part `pi` as a Look entry: the library record its row names (a scene or file row by its fields), its edited copy.
    func lookEntry(_ pi: Int) -> SavedLook.Part {
        let pm = partMaterial(pi)
        let lib = Swatches.shared.catalog?.library
        let mat: JSONObject? = lib.flatMap { pm.libRow < $0.materials.count ? $0.materials[pm.libRow].savedRecord : nil }
            ?? (pm.libRow < matRows.count ? jsonObject(matRows[pm.libRow].fields) : nil)
        return SavedLook.Part(uid: pi < partUids.count ? partUids[pi] : nil, name: pi < partNames.count ? partNames[pi] : "part",
                              mat: mat, matOverride: pm.override.map { jsonObject($0.fields) },
                              visible: Self.mutated("lookDropsVisibility") ? true : isPartVisible(pi))
    }

    func currentLook(named n: String) -> SavedLook { SavedLook(name: n, parts: lookParts.map(lookEntry)) }

    /// Each covered part with the entry it takes.
    func lookTargets(_ look: SavedLook) -> [(part: Int, entry: SavedLook.Part)] {
        let ps = lookParts
        var out: [(Int, SavedLook.Part)] = []
        for (k, pi) in ps.enumerated() {
            let q = Self.mutated("lookAppliesToWrongPart") ? ps[(k + 1) % ps.count] : pi
            let uid = q < partUids.count ? partUids[q] : nil, name = q < partNames.count ? partNames[q] : ""
            if let e = look.entry(uid: uid, name: name) { out.append((pi, e)) }
        }
        return out
    }

    /// What entry `e` puts on part `pi`: the library row its mat names (by name, or the library's rename of it) and its
    /// edited copy. A mat the library does not hold is worn as an edited copy, so Save writes it on the part.
    func lookMaterial(_ e: SavedLook.Part, for pi: Int) -> PartMaterial {
        let old = partMaterial(pi)
        let lib = Swatches.shared.catalog?.library
        func record(_ o: JSONObject) -> MatRecord { MatRecord(fields: Dictionary(uniqueKeysWithValues: o.entries.map { ($0, shadingValue($1)) })) }
        var row: Int?
        if let m = e.mat, let n = m["name"]?.string, let lib {
            let cat = m["cat"]?.string
            row = lib.materials.firstIndex { $0.name == n }
                ?? (cat == "scene" || cat == "scene-ground" ? nil : lib.renamed[n].flatMap { to in lib.materials.firstIndex { $0.name == to } })
            if row == nil, old.libRow < matRows.count, matRows[old.libRow].string("name") == n { row = old.libRow }
        }
        var s = old
        if let r = row {
            if r != old.libRow { s.libRow = r; s.assigned = r < (lib?.materials.count ?? 0) ? r : nil; s.sceneRecord = isScene(r) ? matRows[r] : nil }
            s.override = e.matOverride.map(record)
        } else {
            s.override = e.matOverride.map(record) ?? e.mat.map { Self.overrideRecord(from: record($0)) }
        }
        return s
    }

    /// The Look worn by the stage: materials and visibility, one undo step; nothing registered when nothing changes.
    func applyLook(_ look: SavedLook, actionName: String = "Apply Look") {
        guard viewport?.renderer != nil else { return }
        let plan = lookTargets(look).map { ($0.part, lookMaterial($0.entry, for: $0.part), $0.entry.visible) }
        let changes = plan.filter { partMaterial($0.0) != $0.1 || isPartVisible($0.0) != $0.2 }
        guard !changes.isEmpty else { return }
        undoManager?.beginUndoGrouping()
        for (pi, s, vis) in changes {
            let old = partMaterial(pi)
            if s != old {
                commitPart(pi, s, from: old, actionName: actionName)
                if partLink[pi] != nil { setLink(pi, nil) }
            }
            if isPartVisible(pi) != vis { setPartVisible(pi, vis) }
        }
        undoManager?.setActionName(actionName)
        undoManager?.endUndoGrouping()
        refreshParts()
    }

    func applyLook(at i: Int) {
        guard i >= 0, i < looks.count else { return }
        applyLook(looks[i])
        viewport?.flash(looks[i].name, seconds: 1.6)
    }

    /// The Look put up with no undo step (a contact sheet cell; the scene comes back after).
    func showLook(_ look: SavedLook) {
        for (pi, e) in lookTargets(look) {
            let s = lookMaterial(e, for: pi)
            if s != partMaterial(pi) { applyPart(pi, s) }
            showPart(pi, e.visible)
        }
    }

    /// The list of Looks changed, one undo step back to the list before it.
    func setLooks(_ new: [SavedLook], actionName: String) {
        let old = looks
        guard new != old else { return }
        undoManager?.registerUndo(withTarget: self) { doc in MainActor.assumeIsolated { doc.setLooks(old, actionName: actionName) } }
        undoManager?.setActionName(actionName)
        looks = new
        refreshLooks()
    }

    func captureLook() {
        guard viewport?.renderer != nil, !lookParts.isEmpty else { return }
        let taken = Set(looks.map(\.name))
        var n = looks.count + 1
        while taken.contains("Look \(n)") { n += 1 }
        setLooks(looks + [currentLook(named: "Look \(n)")], actionName: "Capture Look")
        viewport?.flash("Captured Look \(n).", seconds: 1.6)
    }

    func renameLook(_ i: Int, _ name: String) {
        let n = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard i >= 0, i < looks.count, !n.isEmpty else { refreshLooks(); return }
        var l = looks; l[i].name = n; l[i].from = nil   // renamed, it is the person's own
        setLooks(l, actionName: "Rename Look")
    }

    func deleteLook(_ i: Int) {
        guard i >= 0, i < looks.count else { return }
        var l = looks; l.remove(at: i)
        setLooks(l, actionName: "Delete Look")
    }

    func moveLook(_ i: Int, by d: Int) {
        let j = i + d
        guard i >= 0, i < looks.count, j >= 0, j < looks.count else { return }
        var l = looks; l.swapAt(i, j)
        setLooks(l, actionName: "Move Look")
    }

    /// Render all looks: one Batch still per Look at the current camera and Render Still settings, its file named for it.
    func renderAllLooks() {
        guard !looks.isEmpty, let base = currentSnapshot() else { return }
        for look in looks {
            var snap = base
            for (pi, e) in lookTargets(look) {
                if pi < snap.parts.count { snap.parts[pi] = lookMaterial(e, for: pi) }
                if let v = snap.visible, pi < v.count { snap.visible![pi] = e.visible }
            }
            batchAddStill(snapshot: snap, label: batchLabel(look: look.name), announce: false)
        }
        viewport?.flash("Added \(looks.count) look\(looks.count == 1 ? "" : "s") to Batch.", seconds: 1.8)
    }

    /// The lens wears Look `i` inside the circle (it opens when shut).
    func lensTakeLook(at i: Int) {
        guard i >= 0, i < looks.count else { return }
        lensTakeLook(looks[i])
    }

    func lensTakeLook(_ look: SavedLook) {
        guard let vp = viewport, let r = vp.renderer else { return }
        if vp.lens == nil { vp.openLens() }
        guard let l = vp.lens else { return }
        l.material = nil; l.heldMaterial = nil
        l.look = lensLook(look, r)
        refreshLensPanel()
        vp.lensChanged()
    }

    /// A Look as the lens binds it: every covered part's partMats word, and the edited copies packed as rows after the
    /// stage's.
    func lensLook(_ look: SavedLook, _ r: LiveRenderer) -> LensSession.LensLook {
        var words: [Int: UInt32] = [:], rows: [[Float]] = []
        let base = r.scene.materialRowsAllocated
        for (pi, e) in lookTargets(look) {
            let s = lookMaterial(e, for: pi)
            var row = s.libRow
            if let o = s.override { rows.append(pack(o)); row = base + rows.count - 1 }
            words[pi] = UInt32(row) | (e.visible ? 0 : 0x8000_0000)
        }
        return LensSession.LensLook(look: look, words: words, rows: rows)
    }
}

/// The Looks strip under the Looks button: a row per Look (click wears it; ⋯ renames, moves, deletes, or tries it in
/// the Lens), Capture and Render all looks.
@MainActor
final class LooksPanel: NSView, NSTextFieldDelegate {
    let captureButton = NSButton(title: "Capture", target: nil, action: nil)
    let renderAllButton = NSButton(title: "Render all looks", target: nil, action: nil)
    let empty = NSTextField(labelWithString: "Dress the parts, then Capture.")
    private let list = NSStackView()
    private(set) var rows: [LookRow] = []
    var onCapture: (() -> Void)?, onApply: ((Int) -> Void)?, onRename: ((Int, String) -> Void)?, onDelete: ((Int) -> Void)?
    var onMove: ((Int, Int) -> Void)?, onLens: ((Int) -> Void)?, onRenderAll: (() -> Void)?

    init() {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        for (b, sym, t, a) in [(captureButton, "plus", "Save the parts’ materials and visibility as a look", #selector(capturePressed(_:))),
                               (renderAllButton, "square.stack.3d.up", "One Batch still per look, at this camera", #selector(renderAllPressed(_:)))] {
            b.image = NSImage(systemSymbolName: sym, accessibilityDescription: nil)?.withSymbolConfiguration(.init(pointSize: 10, weight: .semibold))
            b.imagePosition = .imageLeading; b.imageHugsTitle = true
            b.bezelStyle = .push; b.controlSize = .small; b.font = .systemFont(ofSize: 11)
            b.target = self; b.action = a
            tip(b, t)
        }
        empty.font = .systemFont(ofSize: 11); empty.textColor = .quietText
        list.orientation = .vertical; list.alignment = .leading; list.spacing = 3
        let col = NSStackView(views: [list, empty, captureButton, renderAllButton])
        col.orientation = .vertical; col.alignment = .leading; col.spacing = 5
        col.translatesAutoresizingMaskIntoConstraints = false
        addSubview(col)
        for v in [list, captureButton, renderAllButton] { v.widthAnchor.constraint(equalTo: col.widthAnchor).isActive = true }
        NSLayoutConstraint.activate([
            col.leadingAnchor.constraint(equalTo: leadingAnchor), col.trailingAnchor.constraint(equalTo: trailingAnchor),
            col.topAnchor.constraint(equalTo: topAnchor), col.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
    }
    required init?(coder: NSCoder) { fatalError() }

    func show(_ looks: [(name: String, image: NSImage)], canRender: Bool) {
        while rows.count > looks.count { rows.removeLast().removeFromSuperview() }
        while rows.count < looks.count {
            let r = LookRow(index: rows.count)
            r.onApply = { [weak self] i in self?.onApply?(i) }
            r.onRename = { [weak self] i, n in self?.onRename?(i, n) }
            r.onDelete = { [weak self] i in self?.onDelete?(i) }
            r.onMove = { [weak self] i, d in self?.onMove?(i, d) }
            r.onLens = { [weak self] i in self?.onLens?(i) }
            list.addArrangedSubview(r)
            r.widthAnchor.constraint(equalTo: list.widthAnchor).isActive = true
            rows.append(r)
        }
        for (k, l) in looks.enumerated() { rows[k].show(name: l.name, image: l.image, count: looks.count) }
        list.isHidden = looks.isEmpty
        empty.isHidden = !looks.isEmpty
        renderAllButton.isEnabled = canRender
    }

    @objc private func capturePressed(_ s: Any?) { onCapture?() }
    @objc private func renderAllPressed(_ s: Any?) { onRenderAll?() }
}

/// One Look in the strip: its swatch and name (a click wears it), ⋯ for the rest; Rename edits the name in place.
@MainActor
final class LookRow: NSView, NSTextFieldDelegate {
    let index: Int
    let applyButton = NSButton(title: "", target: nil, action: nil)
    let moreButton = NSButton(title: "", target: nil, action: nil)
    let field = NSTextField(string: "")
    private var count = 0
    var onApply: ((Int) -> Void)?, onRename: ((Int, String) -> Void)?, onDelete: ((Int) -> Void)?
    var onMove: ((Int, Int) -> Void)?, onLens: ((Int) -> Void)?

    init(index: Int) {
        self.index = index
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        applyButton.bezelStyle = .push; applyButton.controlSize = .small; applyButton.font = .systemFont(ofSize: 11)
        applyButton.imagePosition = .imageLeading; applyButton.alignment = .left; applyButton.imageHugsTitle = true
        applyButton.lineBreakMode = .byTruncatingTail
        applyButton.target = self; applyButton.action = #selector(applyPressed(_:))
        tip(applyButton, "Wear this look")
        moreButton.image = NSImage(systemSymbolName: "ellipsis", accessibilityDescription: "Look options")
        moreButton.bezelStyle = .push; moreButton.controlSize = .small
        moreButton.target = self; moreButton.action = #selector(morePressed(_:))
        tip(moreButton, "Rename, move, delete, or try in the lens")
        field.font = .systemFont(ofSize: 11); field.controlSize = .small; field.isHidden = true
        field.delegate = self
        for v in [applyButton, moreButton, field] as [NSView] { v.translatesAutoresizingMaskIntoConstraints = false; addSubview(v) }
        applyButton.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        NSLayoutConstraint.activate([
            applyButton.leadingAnchor.constraint(equalTo: leadingAnchor), applyButton.topAnchor.constraint(equalTo: topAnchor),
            applyButton.bottomAnchor.constraint(equalTo: bottomAnchor),
            moreButton.leadingAnchor.constraint(equalTo: applyButton.trailingAnchor, constant: 3), moreButton.trailingAnchor.constraint(equalTo: trailingAnchor),
            moreButton.centerYAnchor.constraint(equalTo: applyButton.centerYAnchor), moreButton.widthAnchor.constraint(equalToConstant: 28),
            field.leadingAnchor.constraint(equalTo: applyButton.leadingAnchor), field.trailingAnchor.constraint(equalTo: applyButton.trailingAnchor),
            field.centerYAnchor.constraint(equalTo: applyButton.centerYAnchor),
        ])
    }
    required init?(coder: NSCoder) { fatalError() }

    func show(name: String, image: NSImage, count n: Int) {
        applyButton.title = name; applyButton.image = image
        applyButton.setAccessibilityLabel("Look: \(name)")
        count = n
    }

    @objc private func applyPressed(_ s: Any?) { onApply?(index) }

    @objc private func morePressed(_ s: Any?) {
        let m = NSMenu()
        func add(_ t: String, _ enabled: Bool = true, _ f: @escaping () -> Void) {
            let i = NSMenuItem(title: t, action: #selector(LookMenuTarget.fire(_:)), keyEquivalent: "")
            let tg = LookMenuTarget(f); i.target = tg; i.representedObject = tg; i.isEnabled = enabled
            m.addItem(i)
        }
        m.autoenablesItems = false
        add("Rename…") { [weak self] in self?.beginRename() }
        add("Try in Lens") { [weak self] in guard let self else { return }; self.onLens?(self.index) }
        add("Move Up", index > 0) { [weak self] in guard let self else { return }; self.onMove?(self.index, -1) }
        add("Move Down", index < count - 1) { [weak self] in guard let self else { return }; self.onMove?(self.index, 1) }
        m.addItem(.separator())
        add("Delete") { [weak self] in guard let self else { return }; self.onDelete?(self.index) }
        m.popUp(positioning: nil, at: NSPoint(x: 0, y: moreButton.bounds.height + 2), in: moreButton)
    }

    func beginRename() {
        field.stringValue = applyButton.title
        field.isHidden = false; applyButton.isHidden = true
        window?.makeFirstResponder(field)
    }

    func controlTextDidEndEditing(_ n: Notification) {
        guard !field.isHidden else { return }
        field.isHidden = true; applyButton.isHidden = false
        onRename?(index, field.stringValue)
    }
}

/// A menu item's action as a closure.
@MainActor
final class LookMenuTarget: NSObject {
    let f: () -> Void
    init(_ f: @escaping () -> Void) { self.f = f }
    @objc func fire(_ s: Any?) { f() }
}
