import AppKit
import RendreDoc
import RendreScene
import UniformTypeIdentifiers

/// File › Export Manifest… (rtExportManifest): the shown parts as saved (placements baked), at the scene's own
/// mm per unit, weighed in the manufacturing material picked in the save panel.
extension Document {
    static let manifestMaterialKey = "manifestMaterial"
    nonisolated(unsafe) static var scriptManifest: (url: URL, material: String)?

    func manifestReport(material key: String) throws -> Manifest.Report? {
        let doc = try RendreDocument.load(data: data(ofType: DocumentTypes.rendre))
        let imports = doc.parts.filter { $0.src == "import" }
        var parts: [(name: String, positions: [Float])] = []
        for (pi, p) in imports.enumerated() where isPartVisible(pi) || Self.mutated("manifestCountsHidden") {
            guard let v = p.mesh?.positions.values, v.count >= 9 else { continue }
            parts.append((p.name ?? "part \(pi + 1)", v))
        }
        let scale = doc.scene["mm"]?.object?["source"]?.string ?? "stage units"
        let mat = Manifest.materials.first { $0.key == key } ?? Manifest.materials[0]
        return Manifest.build(parts: parts, mmPerUnit: mmPerUnit, scale: scale, material: mat)
    }

    @objc func exportManifest(_ sender: Any?) {
        guard let vp = viewport, vp.renderer != nil, let w = window else { return }
        let write: (URL, String) -> Void = { [weak self] url, key in
            guard let self else { return }
            do {
                guard let m = try Working.runNow(vp.controls.workStrip, vp.controls.exportButton, name: "manifest", { try self.manifestReport(material: key) }) else { vp.flash("Nothing on the stage to measure.", seconds: 4); return }
                try m.text.write(to: url, atomically: true, encoding: .utf8)
                let mat = Manifest.materials.first { $0.key == key } ?? Manifest.materials[0]
                vp.flash((m.watertight ? "Watertight ✓" : "⚠ not fully closed, see the manifest") + String(format: " · %.2f cm³ · ", m.volumeCm3)
                         + String(format: m.grams < 10 ? "%.2f" : "%.1f", m.grams) + " g (\(mat.label)): manifest saved.", seconds: 5)
            } catch { vp.flash("\(error)", seconds: 5) }
        }
        if let s = Self.scriptManifest { write(s.url, s.material); return }
        let p = NSSavePanel()
        p.allowedContentTypes = [.plainText]
        p.nameFieldStringValue = proposedName("manifest.txt")
        let pop = NSPopUpButton()
        pop.addItems(withTitles: Manifest.materials.map(\.label))
        let saved = UserDefaults.standard.string(forKey: Self.manifestMaterialKey)
        pop.selectItem(at: Manifest.materials.firstIndex { $0.key == saved } ?? 0)
        tip(pop, "A real manufacturing material for the weight")
        let label = NSTextField(labelWithString: "Weigh in")
        let row = NSStackView(views: [label, pop]); row.spacing = 8
        let note = NSTextField(labelWithString: "A manifest is a text note: real weight, size and watertightness.")
        note.font = .systemFont(ofSize: 11); note.textColor = .secondaryLabelColor
        let col = NSStackView(views: [row, note]); col.orientation = .vertical; col.alignment = .leading; col.spacing = 4
        col.edgeInsets = NSEdgeInsets(top: 8, left: 12, bottom: 8, right: 12)
        p.accessoryView = col
        p.beginSheetModal(for: w) { r in
            MainActor.assumeIsolated {
                guard r == .OK, let u = p.url else { return }
                let key = Manifest.materials[max(0, pop.indexOfSelectedItem)].key
                UserDefaults.standard.set(key, forKey: Self.manifestMaterialKey)
                write(u, key)
            }
        }
    }
}
