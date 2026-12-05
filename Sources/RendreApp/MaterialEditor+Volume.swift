import AppKit
import RendreScene
import RendreShared

/// The web's MEDIUM Fill toggle and FIELD panel (_pbrMediumFill, _fldwire, the layer stack editor, the Time scrub and
/// the five Freeze toggles). The field's numbers live in volInfo, not the material row: the document repacks it on
/// every applied record (Document.refreshVolume).
extension MaterialEditor {
    static let layerLabel = ["fbm": "Billow", "ridged": "Ridged", "detail": "Detail", "curl": "Curl"]

    func buildVolume() {
        let isMedium: (MatRecord) -> Bool = { MatRecord.truthy($0["medium"]) }
        let isField: (MatRecord) -> Bool = { VolumeField.fieldRecord($0) != nil }
        let hasLayers: (MatRecord) -> Bool = { !Vol.layers($0).isEmpty }
        add(ToggleButtonsRow(label: "Fill", when: isMedium, items: [
            .init(id: "vol.even", title: "Even", tip: "The same density everywhere inside the mesh",
                  on: { !isField($0) }, tap: { [unowned self] in self.setSource("homogeneous") }),
            .init(id: "vol.field", title: "Field", tip: "Density follows the mesh's distance field",
                  on: isField, tap: { [unowned self] in self.setSource("field") }),
        ]))
        header("FIELD", tip: "A stack of noise layers over the mesh's distance field", when: isField)
        add(MatSlider(key: "medDissolve", label: "Dissolve", unit: "", posLo: 0, posHi: 100, digits: 2, tip: "Thins the form away to nothing",
                      when: isField, toValue: { $0 / 100 }, toPos: { $0 * 100 },
                      read: { Vol.field($0).num("dissolve", 0) },
                      write: { m, v in Vol.editField(&m) { $0["dissolve"] = .number(v) } }))
        add(MatSlider(key: "medSkin", label: "Softness", unit: "", posLo: 2, posHi: 45, digits: 2, tip: "The width of the falloff to nothing",
                      when: isField, toValue: { $0 / 100 }, toPos: { $0 * 100 },
                      read: { m in let f = Vol.field(m); return max(0.02, f.num("skinOuter", 0) - f.num("skinInner", -0.12)) },
                      write: { m, v in Vol.editField(&m) { f in
                          f["skinInner"] = .number(MatRecord(fields: f).num("skinOuter", 0) - v) } }))
        add(MatSlider(key: "medEdge", label: "Billow", unit: "", posLo: 0, posHi: 35, digits: 2, tip: "How far the volume escapes the mesh",
                      when: isField, toValue: { $0 / 100 }, toPos: { $0 * 100 },
                      read: { Vol.field($0).num("skinOuter", 0) },
                      write: { m, v in Vol.editField(&m) { f in
                          let r = MatRecord(fields: f), w = r.num("skinOuter", 0) - r.num("skinInner", -0.12)
                          f["skinOuter"] = .number(v); f["skinInner"] = .number(v - w) } }))
        add(LayerTabsRow(when: isField))
        add(ToggleButtonsRow(label: nil, when: hasLayers, items: ["fbm", "ridged", "detail", "curl"].map { t in
            .init(id: "vol.type:" + t, title: Self.layerLabel[t]!, tip: ["fbm": "Soft rolling billows", "ridged": "Sharp creased ridges",
                                                                          "detail": "Fine structure inside the form", "curl": "A warp of space; reads as fluid"][t]!,
                  on: { [unowned self] m in Vol.layer(m, self.layerSel)?.string("type") == t }, tap: { [unowned self] in self.setLayerType(t) })
        }))
        layerSlider("medLFreq", "Size", 2, 300, 10, 1, "frequency", 1, "Feature size, as a frequency", when: hasLayers)
        add(MatSlider(key: "medLAmp", label: "Strength", unit: "", posLo: 0, posHi: 150, digits: 2, tip: "How hard this layer acts; on Curl, a distance",
                      when: hasLayers, toValue: { $0 / 100 }, toPos: { $0 * 100 },
                      read: { [unowned self] m in Vol.layer(m, self.layerSel)?.num("amplitude", 0) ?? 0 },
                      write: { [unowned self] m, v in
                          let sel = self.layerSel
                          let curl = Vol.layer(m, sel)?.string("type") == "curl"
                          let a = curl ? min(v, max(0, VolumeField.curlBudget - Vol.curlSpent(m, excluding: sel))) : v
                          Vol.editLayer(&m, sel) { $0["amplitude"] = .number(a) } }))
        layerSlider("medLOct", "Roughness", 1, 6, 1, 0, "octaves", 3, "Octaves of noise stacked", when: hasLayers)
        layerSlider("medLSpd", "Speed", 0, 400, 100, 2, "speed", 1, "How fast this layer evolves", when: hasLayers)
        add(ToggleButtonsRow(label: "Clock", when: hasLayers, items: zip(VolumeField.timebases, ["Detail", "Swirl", "Rise", "Dissolve", "Erode"]).map { id, title in
            .init(id: "vol.clock:" + id, title: title, tip: "Drive this layer from the \(title.lowercased()) clock",
                  on: { [unowned self] m in Vol.layer(m, self.layerSel)?.string("timebase") == id },
                  tap: { [unowned self] in self.editRecord { Vol.editLayer(&$0, self.layerSel) { $0["timebase"] = .string(id) } } })
        }))
        add(ToggleButtonsRow(label: nil, when: isField, toggles: false, items: [
            .init(id: "vol.add", title: "+ Layer", tip: "Add a layer (four at most)", enabled: { Vol.layers($0).count < 4 },
                  tap: { [unowned self] in self.addLayer() }),
            .init(id: "vol.remove", title: "Remove", tip: "Remove this layer", enabled: { Vol.layers($0).count > 1 },
                  tap: { [unowned self] in self.removeLayer() }),
            .init(id: "vol.reseed", title: "Reseed", tip: "Same settings, a different draw", enabled: hasLayers,
                  tap: { [unowned self] in self.editRecord { Vol.editLayer(&$0, self.layerSel) { $0["seed"] = .number(Double(Int.random(in: 0 ..< 1000))) } } }),
        ]))
        add(NoteRow(when: isField) { m in
            let fd = Vol.field(m), spent = VolumeField.maxDisplacement(fd)
            let curl = Vol.layers(m).contains { $0.string("type") == "curl" }
            let over = spent > VolumeField.curlBudget + 1e-6
            return (String(format: "Curl displacement %.2f of %.2f × radius", spent, VolumeField.curlBudget)
                    + (curl ? "" : ", nothing displaced") + (over ? " — over budget: the volume disappears" : ""), over)
        })
        add(MatSlider(key: "medTime", label: "Time", unit: "s", posLo: 0, posHi: 2000, digits: 1, tip: "Scrub the volume's clock",
                      when: isField, toValue: { $0 / 100 }, toPos: { $0 * 100 },
                      read: { [unowned self] _ in self.volTime?() ?? 0 },
                      write: { [unowned self] _, v in self.onVolTime?(v) }))
        add(ToggleButtonsRow(label: "Freeze", when: isField, items: zip(VolumeField.timebases, ["Detail", "Swirl", "Rise", "Dissolve", "Erode"]).map { id, title in
            .init(id: "vol.freeze:" + id, title: title, tip: "Hold the \(title.lowercased()) clock where it is",
                  on: { MatRecord.truthy(Vol.field($0).sub("timebases")?.sub(id)?["frozen"]) },
                  tap: { [unowned self] in self.freeze(id) })
        }))
    }

    private func layerSlider(_ key: String, _ label: String, _ lo: Double, _ hi: Double, _ k: Double, _ digits: Int, _ f: String, _ def: Double,
                             _ t: String, when: @escaping (MatRecord) -> Bool) {
        add(MatSlider(key: key, label: label, unit: "", posLo: lo, posHi: hi, digits: digits, tip: t, when: when,
                      toValue: { digits == 0 ? $0.rounded() : $0 / k }, toPos: { $0 * k },
                      read: { [unowned self] m in Vol.layer(m, self.layerSel)?.num(f, def) ?? def },
                      write: { [unowned self] m, v in Vol.editLayer(&m, self.layerSel) { $0[f] = .number(digits == 0 ? v.rounded() : v) } }))
    }

    func editRecord(_ change: (inout MatRecord) -> Void) {
        var m = record
        change(&m)
        edited(m, final: true)
    }

    /// _pbrMedSource: Even drops the field; Field on a medium with no layers seeds a starting stack.
    func setSource(_ src: String) {
        guard var md = record.fields["medium"]?.object, md["densitySource"]?.string != src else { return }
        md["densitySource"] = .string(src)
        if src == "field" {
            var fd = md["field"]?.object ?? [:]
            if (fd["layers"]?.array ?? []).isEmpty {
                fd["skinInner"] = .number(-0.06); fd["skinOuter"] = .number(0.16); fd["layers"] = .array(VolumeField.seededLayers)
            }
            md["field"] = .object(VolumeField.canonical(fd))
        } else { md["field"] = .null }
        layerSel = 0
        editRecord { $0.fields["medium"] = .object(md) }
    }

    /// A curl layer goes first and keeps inside the bake pad's budget: a warp displaces only the layers above it.
    func setLayerType(_ t: String) {
        editRecord { m in
            var ls = Vol.layers(m).map(\.fields)
            guard layerSel < ls.count, ls[layerSel]["type"]?.string != t else { return }
            ls[layerSel]["type"] = .string(t)
            if t == "curl" {
                let a = MatRecord(fields: ls[layerSel]).or("amplitude", 0)
                ls[layerSel]["amplitude"] = .number(min(a, max(0, VolumeField.curlBudget - Vol.curlSpent(m, excluding: layerSel))))
                if layerSel != 0 { let c = ls.remove(at: layerSel); ls.insert(c, at: 0); layerSel = 0 }
            }
            Vol.editField(&m) { $0["layers"] = .array(ls.map { .object($0) }) }
        }
    }

    func addLayer() {
        editRecord { m in
            var ls = Vol.layers(m).map(\.fields)
            guard ls.count < 4 else { return }
            let base = Vol.layer(m, layerSel)
            ls.append(["type": .string("detail"), "frequency": .number(min(30, (base?.num("frequency", 2.6) ?? 2.6) * 2.5)),
                       "amplitude": .number(0.5), "octaves": .number(3),
                       "timebase": .string(base?.string("timebase") ?? "TURBULENCE"), "speed": .number(base?.or("speed", 1) ?? 1),
                       "drift": .array([.number(0), .number(1), .number(0)]), "seed": .number(Double(Int.random(in: 0 ..< 1000)))])
            layerSel = ls.count - 1
            Vol.editField(&m) { $0["layers"] = .array(ls.map { .object($0) }) }
        }
    }

    func removeLayer() {
        editRecord { m in
            var ls = Vol.layers(m).map(\.fields)
            guard ls.count > 1, layerSel < ls.count else { return }
            ls.remove(at: layerSel); layerSel = max(0, layerSel - 1)
            Vol.editField(&m) { $0["layers"] = .array(ls.map { .object($0) }) }
        }
    }

    /// rtVolFreeze: freezing stores the clock's current time; unfreezing solves the resume offset so nothing jumps.
    func freeze(_ id: String) {
        let fd = Vol.field(record), T = volTime?() ?? 0
        let tb = fd.sub("timebases")?.sub(id) ?? MatRecord(fields: [:])
        let on = !MatRecord.truthy(tb["frozen"])
        let now = VolumeField.time(fd, id, T: T, resume: volResume?() ?? [:])
        if !on { onVolResume?(id, tb.or("tFrozen", 0) - (T * tb.num("speed", 1) + tb.or("offset", 0))) }
        editRecord { m in
            Vol.editField(&m) { f in
                var tbs = f["timebases"]?.object ?? [:], t = tbs[id]?.object ?? [:]
                t["frozen"] = .bool(on)
                if on { t["tFrozen"] = .number(now) }
                tbs[id] = .object(t); f["timebases"] = .object(tbs)
            }
        }
    }
}

/// The field record inside a material record.
enum Vol {
    static func field(_ m: MatRecord) -> MatRecord { VolumeField.fieldRecord(m) ?? MatRecord(fields: [:]) }
    static func layers(_ m: MatRecord) -> [MatRecord] { (field(m)["layers"]?.array ?? []).map { MatRecord(fields: $0.object ?? [:]) } }
    static func layer(_ m: MatRecord, _ i: Int) -> MatRecord? { let l = layers(m); return l.isEmpty ? nil : l[max(0, min(i, l.count - 1))] }
    static func curlSpent(_ m: MatRecord, excluding x: Int) -> Double {
        layers(m).enumerated().reduce(0) { s, e in e.offset != x && e.element.string("type") == "curl" ? s + abs(e.element.or("amplitude", 0)) : s }
    }
    /// rtFieldEdit: the change applied, the record canonical again.
    static func editField(_ m: inout MatRecord, _ change: (inout [String: JSONValue]) -> Void) {
        var md = m.fields["medium"]?.object ?? [:]
        var fd = md["field"]?.object ?? [:]
        change(&fd)
        md["field"] = .object(VolumeField.canonical(fd))
        m.fields["medium"] = .object(md)
    }
    static func editLayer(_ m: inout MatRecord, _ i: Int, _ change: (inout [String: JSONValue]) -> Void) {
        var ls = layers(m).map(\.fields)
        guard !ls.isEmpty else { return }
        let k = max(0, min(i, ls.count - 1))
        change(&ls[k])
        editField(&m) { $0["layers"] = .array(ls.map { .object($0) }) }
    }
}

/// A label and a row of small buttons; toggles light the one(s) the record names.
@MainActor
final class ToggleButtonsRow: EditorRow {
    struct Item {
        let id: String, title: String, tip: String
        var on: (MatRecord) -> Bool = { _ in false }
        var enabled: (MatRecord) -> Bool = { _ in true }
        let tap: () -> Void
    }
    private(set) var buttons: [NSButton] = []
    private let items: [Item]
    init(label: String?, when: @escaping (MatRecord) -> Bool, toggles: Bool = true, items: [Item]) {
        self.items = items
        super.init(when: when)
        let row = NSStackView()
        row.orientation = .horizontal; row.spacing = 4; row.translatesAutoresizingMaskIntoConstraints = false
        for (i, it) in items.enumerated() {
            let b = NSButton(title: it.title, target: self, action: #selector(tapped(_:)))
            b.setButtonType(toggles ? .pushOnPushOff : .momentaryPushIn)
            b.bezelStyle = .push; b.controlSize = .small; b.font = .systemFont(ofSize: 10.5); b.tag = i
            tip(b, it.tip)
            b.identifier = NSUserInterfaceItemIdentifier(it.id)   // after tip, which names the view by its text
            buttons.append(b); row.addArrangedSubview(b)
        }
        addSubview(row)
        var cs = [row.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor), row.bottomAnchor.constraint(equalTo: bottomAnchor)]
        if let label {
            let l = Self.label(label); l.font = .systemFont(ofSize: 10.5); addSubview(l)
            if items.count > 2 {
                cs += [l.leadingAnchor.constraint(equalTo: leadingAnchor), l.topAnchor.constraint(equalTo: topAnchor, constant: 2),
                       row.leadingAnchor.constraint(equalTo: leadingAnchor), row.topAnchor.constraint(equalTo: l.bottomAnchor, constant: 2)]
            } else {
                cs += [l.leadingAnchor.constraint(equalTo: leadingAnchor), l.centerYAnchor.constraint(equalTo: row.centerYAnchor),
                       row.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 126), row.topAnchor.constraint(equalTo: topAnchor, constant: 1)]
            }
        } else { cs += [row.leadingAnchor.constraint(equalTo: leadingAnchor), row.topAnchor.constraint(equalTo: topAnchor, constant: 1)] }
        NSLayoutConstraint.activate(cs)
    }
    required init?(coder: NSCoder) { fatalError() }
    override func refresh(_ m: MatRecord) {
        super.refresh(m)
        for (b, it) in zip(buttons, items) { b.state = it.on(m) ? .on : .off; b.isEnabled = it.enabled(m) }
    }
    @objc private func tapped(_ b: NSButton) {
        guard b.tag < items.count else { return }
        items[b.tag].tap()
        refresh(editor?.record ?? MatRecord(fields: [:]))
    }
}

/// LAYERS n/4 and one tab per layer, innermost first.
@MainActor
final class LayerTabsRow: EditorRow {
    private let count = NSTextField(labelWithString: "")
    private let tabs = NSStackView()
    private(set) var buttons: [NSButton] = []
    override init(when: @escaping (MatRecord) -> Bool) {
        super.init(when: when)
        let h = NSTextField(labelWithString: "LAYERS")
        h.font = .systemFont(ofSize: 9.5, weight: .semibold); h.textColor = .secondaryLabelColor
        count.font = .systemFont(ofSize: 9.5, weight: .semibold)
        tabs.orientation = .horizontal; tabs.spacing = 4
        for v in [h, count, tabs] as [NSView] { v.translatesAutoresizingMaskIntoConstraints = false; addSubview(v) }
        tip(h, "The noise layers the form is built from, innermost first")
        NSLayoutConstraint.activate([
            h.leadingAnchor.constraint(equalTo: leadingAnchor), h.topAnchor.constraint(equalTo: topAnchor, constant: 8),
            count.leadingAnchor.constraint(equalTo: h.trailingAnchor, constant: 4), count.firstBaselineAnchor.constraint(equalTo: h.firstBaselineAnchor),
            tabs.leadingAnchor.constraint(equalTo: leadingAnchor), tabs.topAnchor.constraint(equalTo: h.bottomAnchor, constant: 3),
            tabs.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor), tabs.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
    }
    required init?(coder: NSCoder) { fatalError() }
    override func refresh(_ m: MatRecord) {
        super.refresh(m)
        let ls = Vol.layers(m)
        count.stringValue = "\(ls.count)/4"
        guard let e = editor else { return }
        e.layerSel = max(0, min(e.layerSel, ls.count - 1))
        for b in buttons { b.removeFromSuperview() }
        buttons = ls.enumerated().map { i, l in
            let b = NSButton(title: "\(i + 1) " + (MaterialEditor.layerLabel[l.string("type") ?? ""] ?? l.string("type") ?? ""), target: self, action: #selector(picked(_:)))
            b.setButtonType(.pushOnPushOff); b.bezelStyle = .push; b.controlSize = .small; b.font = .systemFont(ofSize: 10.5)
            b.tag = i; b.state = i == e.layerSel ? .on : .off
            tip(b, i == 0 ? "The innermost layer; a Curl here warps the rest" : "Layer \(i + 1)")
            b.identifier = NSUserInterfaceItemIdentifier("vol.layer:\(i)")
            tabs.addArrangedSubview(b)
            return b
        }
    }
    @objc private func picked(_ b: NSButton) {
        guard let e = editor else { return }
        e.layerSel = b.tag
        e.refreshRows()
    }
}

/// One line of text derived from the record (the curl budget).
@MainActor
final class NoteRow: EditorRow {
    let text = NSTextField(wrappingLabelWithString: "")
    private let make: (MatRecord) -> (String, Bool)
    init(when: @escaping (MatRecord) -> Bool, _ make: @escaping (MatRecord) -> (String, Bool)) {
        self.make = make
        super.init(when: when)
        text.font = .systemFont(ofSize: 10); text.textColor = .secondaryLabelColor; text.translatesAutoresizingMaskIntoConstraints = false
        text.identifier = NSUserInterfaceItemIdentifier("vol.budget")
        addSubview(text)
        NSLayoutConstraint.activate([text.leadingAnchor.constraint(equalTo: leadingAnchor), text.trailingAnchor.constraint(equalTo: trailingAnchor),
                                     text.topAnchor.constraint(equalTo: topAnchor, constant: 2), text.bottomAnchor.constraint(equalTo: bottomAnchor)])
    }
    required init?(coder: NSCoder) { fatalError() }
    override func refresh(_ m: MatRecord) {
        super.refresh(m)
        let (s, over) = make(m)
        text.stringValue = s; text.textColor = over ? .systemRed : .secondaryLabelColor
    }
}
