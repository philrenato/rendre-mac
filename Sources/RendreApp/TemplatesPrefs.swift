import AppKit
import RendreShared

/// Preferences › Material templates: one row per rule (the text a part or layer name holds, the library material it
/// gets), a row to add, and Save These as a Template, which writes rules from the front scene's parts.
@MainActor
final class TemplatesSection: NSStackView {
    private let list = NSStackView()
    private var names: [String] = []
    private var observer: NSObjectProtocol?

    init() {
        super.init(frame: .zero)
        orientation = .vertical; alignment = .leading; spacing = 6
        list.orientation = .vertical; list.alignment = .leading; list.spacing = 4
        names = Swatches.shared.catalog?.library.materials.map(\.name) ?? []
        let add = NSButton(title: "Add Rule", target: self, action: #selector(addRule(_:)))
        add.bezelStyle = .rounded; add.controlSize = .small
        tip(add, "A name to look for and the material it gets")
        let save = NSButton(title: "Save These as a Template", target: self, action: #selector(saveScene(_:)))
        save.bezelStyle = .rounded; save.controlSize = .small
        tip(save, "Rules from this scene’s part materials")
        let buttons = NSStackView(views: [add, save]); buttons.spacing = 8
        addArrangedSubview(list)
        addArrangedSubview(buttons)
        rebuild()
        observer = NotificationCenter.default.addObserver(forName: MaterialTemplates.changed, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.rebuildIfIdle() }
        }
    }
    required init?(coder: NSCoder) { fatalError() }

    private var editing = false

    private func rebuildIfIdle() { if !editing { rebuild() } }

    private func rebuild() {
        for v in list.arrangedSubviews { list.removeArrangedSubview(v); v.removeFromSuperview() }
        let rules = MaterialTemplates.rules
        if rules.isEmpty {
            let l = NSTextField(labelWithString: "No rules: imports wear what the file asks for.")
            l.font = .systemFont(ofSize: 11); l.textColor = .secondaryLabelColor
            list.addArrangedSubview(l)
        }
        for (i, r) in rules.enumerated() { list.addArrangedSubview(row(i, r)) }
    }

    private func row(_ i: Int, _ r: MaterialTemplates.Rule) -> NSView {
        let match = NSTextField(string: r.match)
        match.placeholderString = "Name contains"
        match.controlSize = .small; match.font = .systemFont(ofSize: 11)
        match.widthAnchor.constraint(equalToConstant: 110).isActive = true
        match.tag = i; match.target = self; match.action = #selector(matchEdited(_:))
        tip(match, "Part or layer name holds this, any case")
        let arrow = NSTextField(labelWithString: "→")
        let mat = NSComboBox()
        mat.addItems(withObjectValues: names)
        mat.completes = true; mat.numberOfVisibleItems = 14
        mat.stringValue = r.material
        mat.controlSize = .small; mat.font = .systemFont(ofSize: 11)
        mat.widthAnchor.constraint(equalToConstant: 190).isActive = true
        mat.tag = i; mat.target = self; mat.action = #selector(materialEdited(_:))
        tip(mat, "The library material it gets")
        let remove = NSButton(title: "−", target: self, action: #selector(removeRule(_:)))
        remove.bezelStyle = .rounded; remove.controlSize = .small; remove.tag = i
        tip(remove, "Remove this rule")
        let s = NSStackView(views: [match, arrow, mat, remove]); s.spacing = 6
        return s
    }

    private func edit(_ i: Int, _ f: (inout MaterialTemplates.Rule) -> Void) {
        var rules = MaterialTemplates.rules
        guard i >= 0, i < rules.count else { return }
        f(&rules[i])
        editing = true; MaterialTemplates.rules = rules; editing = false
    }

    @objc private func matchEdited(_ s: NSTextField) { edit(s.tag) { $0.match = s.stringValue.trimmingCharacters(in: .whitespaces) } }
    @objc private func materialEdited(_ s: NSComboBox) {
        let cat = Swatches.shared.catalog
        // a typed name resolves through the library (alias, any case) to the name it holds
        let v = s.stringValue.trimmingCharacters(in: .whitespaces)
        let name = cat?.index(named: v).map { cat!.library.materials[$0].name } ?? v
        if name != s.stringValue { s.stringValue = name }
        edit(s.tag) { $0.material = name }
    }
    @objc private func addRule(_ s: Any?) {
        MaterialTemplates.rules = MaterialTemplates.rules + [MaterialTemplates.Rule(match: "", material: names.first ?? "")]
    }
    @objc private func removeRule(_ s: NSButton) {
        var rules = MaterialTemplates.rules
        guard s.tag >= 0, s.tag < rules.count else { return }
        rules.remove(at: s.tag)
        MaterialTemplates.rules = rules
    }
    @objc private func saveScene(_ s: Any?) {
        let doc = (NSDocumentController.shared.currentDocument ?? NSDocumentController.shared.documents.first) as? Document
        guard let doc, doc.viewport?.renderer != nil else { NSSound.beep(); return }
        Self.saveTemplate(from: doc)
    }

    /// Rules from `doc`'s parts merged into the saved ones; how many it wrote.
    @discardableResult static func saveTemplate(from doc: Document) -> Int {
        let r = doc.templateFromScene()
        if !r.isEmpty { MaterialTemplates.rules = MaterialTemplates.merged(MaterialTemplates.rules, with: r) }
        doc.viewport?.flash(r.isEmpty ? "No part wears a library material to save." : "Saved \(r.count) rule\(r.count == 1 ? "" : "s") to Preferences › Material templates.", seconds: 4)
        return r.count
    }
}

extension Document {
    /// A rule per import wearing a library material (not an edited copy, not the untouched default), named after the
    /// part without its reuse number; the first part with a name speaks for it.
    func templateFromScene() -> [MaterialTemplates.Rule] {
        guard let lib = Swatches.shared.catalog?.library, let r = viewport?.renderer else { return [] }
        var out: [MaterialTemplates.Rule] = [], seen = Set<String>()
        for pi in 0 ..< min(partNames.count, r.scene.partCount) where pi != r.scene.groundPart {
            guard partMaterial(pi).override == nil, let row = libraryMaterial(ofPart: pi), row < lib.materials.count else { continue }
            let name = lib.materials[row].name
            if name == "Chrome Mirrored" && assignments[pi] == nil { continue }
            let t = MaterialTemplates.matchText(partNames[pi])
            guard !t.isEmpty, seen.insert(t.lowercased()).inserted else { continue }
            out.append(.init(match: t, material: name))
        }
        return out
    }
}
