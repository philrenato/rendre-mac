import AppKit

/// panelFit: every fold of the left column opened (SCENE, VIEW, LOOK with its folds and Moods / Looks strips, ANIMATION with
/// Explodre's rows), then every label, field, button and segment in the column and in PARTS measured: its single-line text must
/// fit its frame and a label must be one line tall. Records `bad` (what failed: the view, its text, need and have) and `checked`.
extension TestScript {
    func panelFitStep(_ a: [String: Any], _ rec: inout [String: Any], _ d: Document) async throws {
        guard let vp = d.viewport else { throw TestError("no viewport") }
        let c = vp.controls
        if let sz = a["size"] as? [Double], sz.count == 2, let w = d.windowControllers.first?.window {
            w.setContentSize(NSSize(width: sz[0], height: sz[1])); try await Task.sleep(nanoseconds: 600_000_000)
        }
        if a["sections"] as? Bool == true { rec["sections"] = try await sectionClicks(c, d); return }
        if a["open"] as? Bool ?? true {
            c.oneAtATime = false   // every section at once, to measure them all
            c.setDrawer(0, true); c.setDrawer(1, true)
            c.setLookOpen(true); c.setAnimationOpen(true)
            for i in 0 ..< c.look.open.count { c.look.setOpen(i, true) }
            c.setExplodreOpen(true); c.setMoodsOpen(true); c.setLooksOpen(true)
            try await Task.sleep(nanoseconds: 800_000_000)
        }
        if a["scrollTo"] as? String == "anim" { c.animBox.scrollToVisible(c.animBox.bounds); try await Task.sleep(nanoseconds: 300_000_000) }
        for p in [c, vp.parts] as [NSView] { p.needsLayout = true; p.layoutSubtreeIfNeeded() }
        var bad: [[String: Any]] = [], checked = 0
        func ancestorsShown(_ v: NSView) -> Bool { !v.isHiddenOrHasHiddenAncestor }
        func walk(_ v: NSView, _ col: String) {
            for s in v.subviews { walk(s, col) }
            guard ancestorsShown(v), v.frame.width > 0 else { return }
            // a control stays inside its column, sideways: the scroller's document, or the panel
            if v is NSControl, let home = v.enclosingScrollView?.documentView ?? (col == "left" ? c : vp.parts) as NSView?, home !== v {
                let r = v.convert(v.alignmentRect(forFrame: v.bounds), to: home)
                if r.minX < -1 || r.maxX > home.bounds.width + 1 {
                    bad.append(["col": col, "kind": "outside", "text": (v as? NSButton)?.title ?? (v as? NSTextField)?.stringValue ?? String(describing: type(of: v)), "need": r.maxX, "have": home.bounds.width, "left": r.minX])
                }
            }
            var need: CGFloat = 0, text = "", multi = false
            if let t = v as? NSTextField, !t.stringValue.isEmpty || t.attributedStringValue.length > 0 {
                text = t.stringValue
                let w = t.attributedStringValue.size().width
                // a label's lines: the text drawn single-line against the frame it is given
                need = ceil(w) + (t.isBezeled || t.isEditable ? 8 : 0)
                if t.isEditable { checked += 1; if need > v.frame.width + 0.5 { bad.append(["col": col, "kind": "field", "text": text, "need": need, "have": v.frame.width]) }; return }
                let line = ceil(t.font.map { $0.ascender - $0.descender + $0.leading } ?? 14)
                multi = v.frame.height > line * 1.5
            } else if let b = v as? NSButton, !(b.title.isEmpty && b.attributedTitle.length == 0) {
                text = b.attributedTitle.length > 0 ? b.attributedTitle.string : b.title
                if !b.isBordered {
                    // a fold head or plain text button: its text and glyph
                    need = ceil(b.attributedTitle.size().width) + (b.image?.size.width ?? 0) + 4
                } else if let pop = b as? NSPopUpButton {
                    text = pop.titleOfSelectedItem ?? ""
                    need = ceil(NSAttributedString(string: text, attributes: [.font: pop.font ?? .systemFont(ofSize: 11)]).size().width) + 22
                } else {
                    // the system's own fitting width less the bezel's slack
                    need = ceil(b.intrinsicContentSize.width) - 6
                }
            } else if let s = v as? NSSegmentedControl {
                // the row as AppKit wants it (its segments' padding included), and as it is
                checked += 1
                if s.intrinsicContentSize.width > s.frame.width + 0.5 {
                    bad.append(["col": col, "kind": "segments", "text": (0 ..< s.segmentCount).map { s.label(forSegment: $0) ?? "" }.joined(separator: "|"), "need": s.intrinsicContentSize.width, "have": s.frame.width])
                }
                for i in 0 ..< s.segmentCount {
                    let w = ceil(NSAttributedString(string: s.label(forSegment: i) ?? "", attributes: s.font.map { [.font: $0] }).size().width) + 5
                    checked += 1
                    let have = s.segmentDistribution == .fillEqually ? s.frame.width / CGFloat(s.segmentCount) : (s.width(forSegment: i) > 0 ? s.width(forSegment: i) : w)
                    if w > have + 0.5 { bad.append(["col": col, "kind": "segment", "text": s.label(forSegment: i) ?? "", "need": w, "have": have]) }
                }
                return
            } else { return }
            checked += 1
            if need > v.frame.width + 0.5 { bad.append(["col": col, "kind": "clipped", "text": text, "need": need, "have": v.frame.width]) }
            else if multi { bad.append(["col": col, "kind": "wraps", "text": text, "need": need, "have": v.frame.width, "height": v.frame.height]) }
        }
        walk(c, "left"); walk(vp.parts, "parts")
        rec["bad"] = bad; rec["checked"] = checked
        let (faint, read) = faintWords(d)
        rec["faint"] = faint; rec["read"] = read
        rec["openFolds"] = [!c.sceneBox.isHidden, !c.viewBox.isHidden, c.lookOpen, c.animOpen].filter { $0 }.count + c.look.open.filter { $0 }.count
        rec["scrolls"] = c.rowsScroll; rec["columnHeight"] = Double(c.frame.height)
        let g = vp.navGaps
        rec["navTop"] = g.top; rec["navBottom"] = g.bottom; rec["stage"] = [vp.bounds.width, vp.bounds.height]
        rec["leftWidth"] = c.frame.width; rec["partsWidth"] = vp.parts.frame.width
    }

    /// Each section head clicked in turn, then those inside LOOK, then help's LOOK topics: which are open after, whether the head
    /// shows in the column, and whether the column scrolls. Last, a number being typed as another section opens, and Explodre's
    /// solve landing after a person has moved on.
    private func sectionClicks(_ c: ControlsPanel, _ d: Document) async throws -> [[String: Any]] {
        let top: [(String, NSButton, () -> Bool)] = [("SCENE", c.sceneFold, { !c.sceneBox.isHidden }), ("VIEW", c.viewFold, { !c.viewBox.isHidden }),
            ("CAMERA", c.look.cameraHead, { c.look.open[LookPanel.cameraAt] }), ("IMAGE", c.look.image.fold, { c.look.open[LookPanel.imageAt] }), ("LOOK", c.lookFold, { c.lookOpen }), ("ANIMATION", c.animFold, { c.animOpen })]
        let inner: [(String, NSButton, () -> Bool)] = c.look.lowerFolds.map { i, f in (f.attributedTitle.string, f, { c.look.open[i] }) }
        var out: [[String: Any]] = []
        func note(_ what: String, _ head: NSView?) async throws {
            try await Task.sleep(nanoseconds: 250_000_000)
            var r: [String: Any] = ["did": what, "top": top.filter { $0.2() }.map(\.0), "inner": inner.filter { $0.2() }.map(\.0), "scrolls": c.rowsScroll, "height": Double(c.frame.height)]
            if let h = head { r["headShows"] = !h.isHiddenOrHasHiddenAncestor && h.visibleRect.height > h.bounds.height - 1 }
            out.append(r)
        }
        for s in top + [top[0], top[0]] { s.1.performClick(nil); try await note(s.0, s.1) }
        top[4].1.performClick(nil)
        for s in inner { s.1.performClick(nil); try await note(s.0, s.1) }
        top[2].1.performClick(nil)
        for t in ["look.quality", "look.styleFold", "look.angles"] { try await note("help " + t, d.helpControl(t)) }
        let f = c.look.lens.textField
        if let w = f.window {
            let took = w.makeFirstResponder(f), ed = f.currentEditor()
            ed?.selectAll(nil); (ed as? NSTextView)?.insertText("71", replacementRange: ed?.selectedRange ?? NSRange())
            let typing = "\(took) \(ed?.string ?? "no editor") was \(c.look.lens.slider.doubleValue)"
            top[1].1.performClick(nil)
            try await note("typed", nil); out[out.count - 1]["lens"] = c.look.lens.slider.doubleValue; out[out.count - 1]["typing"] = typing + " field " + f.stringValue
        }
        c.setExplodreOpen(true); top[2].1.performClick(nil); c.setExplodreOpen(true)
        try await note("explodre lands", top[2].1)
        c.setExplodreOpen(false)
        return out
    }

    /// Every label in the window (each drawer's too, shown or not) whose words read under 4.5:1 on the panels' gray over a white
    /// studio, the worst stage, or are set under 10 pt.
    private func faintWords(_ d: Document) -> ([[String: Any]], Int) {
        guard let root = d.windowControllers.first?.window?.contentView else { return ([], 0) }
        func lin(_ v: CGFloat) -> Double { let x = Double(v); return x <= 0.04045 ? x / 12.92 : pow((x + 0.055) / 1.055, 2.4) }
        func lum(_ c: [CGFloat]) -> Double { 0.2126 * lin(c[0]) + 0.7152 * lin(c[1]) + 0.0722 * lin(c[2]) }
        func rgb(_ c: NSColor, in v: NSView) -> [CGFloat]? {
            var o: NSColor?
            v.effectiveAppearance.performAsCurrentDrawingAppearance { o = NSColor(cgColor: c.cgColor)?.usingColorSpace(.sRGB) }
            return o.map { [$0.redComponent, $0.greenComponent, $0.blueComponent, $0.alphaComponent] }
        }
        let fill = PanelFill.color, a = PanelFill.alpha
        let back = [fill.redComponent, fill.greenComponent, fill.blueComponent].map { $0 * a + 1 - a }
        var bad: [[String: Any]] = [], n = 0
        func walk(_ v: NSView) {
            for s in v.subviews { walk(s) }
            var runs: [(String, NSColor, NSFont)] = []
            let t: NSAttributedString?
            if let f = v as? NSTextField, !f.isEditable, f.isEnabled { t = f.attributedStringValue } else if let b = v as? FoldButton { t = b.attributedTitle } else { t = nil }
            guard let t, t.length > 0 else { return }
            t.enumerateAttributes(in: NSRange(location: 0, length: t.length)) { at, r, _ in
                let c = at[.foregroundColor] as? NSColor ?? (v as? NSTextField)?.textColor ?? .labelColor
                runs.append((t.attributedSubstring(from: r).string, c, at[.font] as? NSFont ?? .systemFont(ofSize: 11)))
            }
            for (s, c, f) in runs where !s.trimmingCharacters(in: .whitespaces).isEmpty {
                guard let p = rgb(c, in: v) else { continue }
                n += 1
                let l0 = lum((0 ..< 3).map { p[$0] * p[3] + back[$0] * (1 - p[3]) }), l1 = lum(back)
                let ratio = (max(l0, l1) + 0.05) / (min(l0, l1) + 0.05)
                if ratio < 4.5 || f.pointSize < 10 { bad.append(["text": String(s.prefix(40)), "ratio": (ratio * 100).rounded() / 100, "pt": f.pointSize, "in": String(describing: type(of: v.superview ?? v))]) }
            }
        }
        walk(root)
        return (bad, n)
    }
}
