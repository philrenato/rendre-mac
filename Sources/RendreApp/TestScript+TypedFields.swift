import AppKit
import RendreScene

/// typedFields: numbers typed into the Light Rig and the material editor and left without Return, by real presses: each must land
/// on the light or part it was typed for, or nowhere. Records `cases`: name, ok, what was found.
extension TestScript {
    func typedFieldsStep(_ rec: inout [String: Any], _ d: Document) async throws {
        guard let vp = d.viewport, let w = d.windowControllers.first?.window else { throw TestError("no viewport") }
        w.setContentSize(NSSize(width: 1500, height: 950))
        var out: [[String: Any]] = []
        func note(_ n: String, _ ok: Bool, _ what: String) { out.append(["name": n, "ok": ok, "what": what]) }
        func rest() async throws { try await Task.sleep(nanoseconds: 350_000_000) }
        func type(_ f: NSTextField, _ s: String) throws {
            f.scrollToVisible(f.bounds)
            guard w.makeFirstResponder(f), let ed = f.currentEditor() as? NSTextView else { throw TestError("no field editor") }
            if s.isEmpty { return }
            ed.insertText(s, replacementRange: NSRange(location: 0, length: (ed.string as NSString).length))
        }
        func click(_ v: NSView) async throws { v.scrollToVisible(v.bounds); w.layoutIfNeeded(); try await press(w, [center(v)]); try await rest() }
        func levels() -> [Double] { d.lights.map { ($0.intensity * 100).rounded() / 100 } }
        func rig() throws -> LightRigPanel { guard let r = d.envDrawer?.rig else { throw TestError("no rig") }; return r }

        // the Light Rig: three lights
        d.showTab(0); d.applyLightPreset("three_point"); try await rest()
        let was = levels()
        guard was.count == 3 else { throw TestError("three lights wanted, \(was.count)") }

        try type(try rig().rows[0].intensity.textField, "3.33")
        try await click(try rig().rows[1].onButton)
        note("rigLeave", levels() == [3.33, was[1], was[2]] && !d.lights[1].on, "typed 3.33 on Light 1, pressed Light 2's On: \(was) -> \(levels()), Light 2 on \(d.lights[1].on)")
        d.undoManager?.undo(); try await rest()
        let one = levels() == [3.33, was[1], was[2]] && d.lights[1].on
        d.undoManager?.undo(); try await rest()
        note("rigUndo", one && levels() == was, "one undo for the press, one for the number: \(levels())")

        d.applyLightPreset("three_point"); try await rest()
        try type(try rig().rows[0].intensity.textField, "2.22")
        try await click(try rig().rows[0].removeButton)
        note("rigOwnRemoved", levels() == [was[1], was[2]], "typed 2.22 on Light 1, pressed its ×: \(levels())")
        d.applyLightPreset("three_point"); try await rest()

        try type(try rig().rows[0].intensity.textField, "4.44")
        d.removeLight(0); try await rest(); w.makeFirstResponder(nil); try await rest()
        note("rigGone", levels() == [was[1], was[2]], "Light 1 removed under an open field holding 4.44: \(levels())")

        d.applyLightPreset("three_point"); try await rest()
        let steps = d.undoManager?.undoActionName ?? ""
        try type(try rig().rows[0].intensity.textField, "")
        try await click(try rig().rows[1].intensity.textField); w.makeFirstResponder(nil); try await rest()
        note("rigUntouched", levels() == was && d.undoManager?.undoActionName == steps, "a field entered and left: \(levels()), undo \"\(d.undoManager?.undoActionName ?? "")\"")

        // the material editor: part 0 and part 1
        func rough(_ i: Int) -> Double { d.effectiveRecord(i).map { ($0.num("rough", -1) * 1000).rounded() / 1000 } ?? -2 }
        func field(_ i: Int) async throws -> MatSlider {
            d.openEditor(i); try await rest()
            guard let s = d.editor?.sliders["rough"], !s.isHiddenOrHasHiddenAncestor else { throw TestError("no Roughness row for part \(i)") }
            return s
        }
        guard let other = vp.parts.row(for: 1)?.label else { throw TestError("no row for part 1") }
        let r1 = rough(1)
        try type(try await field(0).field, "0.77")
        try await click(other)
        note("partLeave", rough(0) == 0.77 && rough(1) == r1, "typed 0.77 on part 0, pressed part 1: \(rough(0)), \(rough(1)) (was \(r1))")

        try type(try await field(0).field, "0.66")
        d.openEditor(1); try await rest()
        note("partSwitch", rough(0) == 0.66 && rough(1) == r1 && d.editorPart == 1, "typed 0.66 on part 0, the editor opened on part 1: \(rough(0)), \(rough(1))")

        let s = try await field(0)
        try type(s.field, "0.11")
        d.editor?.show(part: 1, name: "", material: "", record: d.effectiveRecord(1) ?? MatRecord(fields: [:]), canReset: false)
        w.makeFirstResponder(nil); try await rest()
        note("partGone", rough(0) == 0.66 && rough(1) == r1 && s.field.stringValue != "0.11", "the editor moved on under an open field holding 0.11: \(rough(0)), \(rough(1)), the field reads \(s.field.stringValue)")
        // a color still settling when Reset to swatch is pressed is its own step: it never lands after the reset and takes it back
        d.openEditor(0); try await rest()
        if var m = d.effectiveRecord(0), let ed = d.editor {
            m.fields["base"] = .array([.number(0.9), .number(0.1), .number(0.1)])
            ed.colorEdited(m)
            d.resetEditedPart()
            let at = d.overrides[0] == nil
            try await Task.sleep(nanoseconds: 900_000_000)
            note("colorThenReset", at && d.overrides[0] == nil, "reset at once \(at), and still 0.9 s later \(d.overrides[0] == nil)")
        }
        // words Swift reads as numbers are not numbers here
        let sl = SliderRow(title: "t", unit: "", lo: 0, hi: 5, k: 100, digits: 2, tip: "")
        sl.show(1.5)
        for t in ["nan", "inf", "-infinity"] { sl.type(t) }
        note("notANumber", sl.slider.doubleValue == 150, "nan, inf and -infinity typed over 1.5: \(sl.slider.doubleValue / 100)")
        // the Render menu's Recipe in renders and the open Preferences checkbox agree
        if let app = NSApp.delegate as? AppDelegate {
            app.showPreferences(nil); try await rest()
            func box(_ v: NSView?) -> NSButton? { if let b = v as? NSButton, b.title == "Recipe in renders" { return b }; return v?.subviews.lazy.compactMap { box($0) }.first }
            let b = box(NSApp.windows.first { $0.title == "Preferences" }?.contentView), was = b?.state
            app.setEmbedRecipe(was != .on)
            note("recipeBox", b != nil && b?.state != was, "the checkbox \(b == nil ? "is missing" : "followed: \(b?.state != was)")")
            app.setEmbedRecipe(was == .on)
        }
        rec["cases"] = out
    }
}
