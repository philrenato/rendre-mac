import AppKit
import simd
import RendreDoc

/// Paint (the web's rtPaintDab): color brushed onto the surface, no UVs. It lives at each triangle's corners as
/// (r, g, b, coverage) in the paint buffer the kernel already reads (the base color mixed toward the paint by its
/// coverage, after patterns and the labels). Past the web: a stroke lays dabs evenly along the pointer's path, a dab
/// takes only the corners that face the brush (never the far wall of a thin part), Strength and an eraser, Fill Part
/// and Clear, a ring under the pointer, one undo step per stroke, and the file keeps it (each part's painted
/// triangles, sparse, under `paint`).
struct PaintBrush: Equatable {
    var color = SIMD3<Double>(1, 0.18, 0.55)
    /// Size and hardness as the web holds them (percent); strength the web's fixed 0.85, now a control.
    var size = 18.0, hardness = 55.0, strength = 85.0
    var erase = false
}

/// A part's triangles for the brush: lean indices, corners and normals as they stand, bucketed in a 24³ grid over
/// its bounds so a dab looks only at the triangles near it.
final class PaintIndex {
    let tris: [Int]
    let pos: [SIMD3<Float>], nrm: [SIMD3<Float>]
    let lo: SIMD3<Float>, hi: SIMD3<Float>, span: Float
    static let G = 24
    private var cells: [[Int32]]

    init(tris: [Int], pos p: [Float], nrm n: [Float]) {
        self.tris = tris
        pos = stride(from: 0, to: p.count - 2, by: 3).map { SIMD3(p[$0], p[$0 + 1], p[$0 + 2]) }
        nrm = stride(from: 0, to: n.count - 2, by: 3).map { SIMD3(n[$0], n[$0 + 1], n[$0 + 2]) }
        var a = SIMD3<Float>(repeating: .infinity), b = -a
        for q in pos { a = simd_min(a, q); b = simd_max(b, q) }
        if !a.x.isFinite { a = .zero; b = .zero }
        lo = a; hi = b
        span = max(b.x - a.x, b.y - a.y, b.z - a.z, 0.2)
        cells = Array(repeating: [], count: Self.G * Self.G * Self.G)
        for k in 0 ..< tris.count {
            var cmin = SIMD3<Int>(repeating: Self.G), cmax = SIMD3<Int>(repeating: -1)
            for c in 0 ..< 3 { let g = cell(pos[k * 3 + c]); cmin = simd_min(cmin, g); cmax = simd_max(cmax, g) }
            for x in cmin.x ... cmax.x { for y in cmin.y ... cmax.y { for z in cmin.z ... cmax.z { cells[(x * Self.G + y) * Self.G + z].append(Int32(k)) } } }
        }
    }

    private func cell(_ q: SIMD3<Float>) -> SIMD3<Int> {
        let e = simd_max(hi - lo, SIMD3(repeating: 1e-6)), g = (q - lo) / e * Float(Self.G)
        return simd_clamp(SIMD3<Int>(Int(g.x), Int(g.y), Int(g.z)), SIMD3(repeating: 0), SIMD3(repeating: Self.G - 1))
    }

    /// The triangles (part-local) whose cells meet the sphere's box.
    func near(_ c: SIMD3<Float>, _ r: Float) -> [Int] {
        if c.x + r < lo.x || c.y + r < lo.y || c.z + r < lo.z || c.x - r > hi.x || c.y - r > hi.y || c.z - r > hi.z { return [] }
        let a = cell(c - SIMD3(repeating: r)), b = cell(c + SIMD3(repeating: r))
        var seen = Set<Int32>(), out: [Int] = []
        for x in a.x ... b.x { for y in a.y ... b.y { for z in a.z ... b.z {
            for k in cells[(x * Self.G + y) * Self.G + z] where seen.insert(k).inserted { out.append(Int(k)) }
        } } }
        return out
    }
}

extension Document {
    nonisolated static let paintKey = "paint"
    /// An exact part's paint as its dab log (14 floats an op, base64): what a new cut replays.
    nonisolated static let paintLogKey = "paintLog"

    func wirePaint(_ row: PaintRow) {
        row.onToggle = { [weak self] in self?.togglePaint(nil) }
        row.onColor = { [weak self] c in self?.paintBrush.color = c }
        row.onSize = { [weak self] v in self?.paintBrush.size = v; self?.paintView?.needsDisplay = true }
        row.onHardness = { [weak self] v in self?.paintBrush.hardness = v }
        row.onStrength = { [weak self] v in self?.paintBrush.strength = v }
        row.onErase = { [weak self] e in self?.paintBrush.erase = e; self?.paintView?.needsDisplay = true }
        row.onFill = { [weak self] in guard let self else { return }; self.fillPart(self.editorPart) }
        row.onClearPart = { [weak self] in guard let self else { return }; self.clearPaint(parts: [self.editorPart]) }
        row.onClearAll = { [weak self] in self?.clearPaint(parts: nil) }
        row.show(paintBrush, on: paintOn)
    }

    /// The editor's Paint button and Edit › Paint: the stage takes strokes instead of orbit and selection while on.
    @objc func togglePaint(_ sender: Any?) {
        guard let vp = viewport, vp.renderer != nil else { return }
        paintOn.toggle()
        if paintOn {
            if measureOn { toggleMeasure(nil) }
            if markupView?.superview != nil { toggleMarkup(nil) }
            gumball?.isHidden = true
            let v = paintView ?? PaintView(frame: vp.bounds)
            v.frame = vp.bounds; v.autoresizingMask = [.width, .height]; v.doc = self
            paintView = v
            vp.addSubview(v, positioned: .below, relativeTo: vp.controls)
            vp.window?.invalidateCursorRects(for: v)
            vp.flash("Paint on: drag on the model. Orbit waits until you press Done Painting.", seconds: 3)
        } else {
            paintView?.removeFromSuperview()
            gumball?.isHidden = false
            gumball?.sync()
        }
        editor?.paintRow?.show(paintBrush, on: paintOn)
        if paintOn, let row = editor?.paintRow { row.layoutSubtreeIfNeeded(); row.scrollToVisible(row.bounds) }
    }

    /// The brush's world radius on a part (_rtPaintApplyAt): Size as a share of the part's largest side.
    func paintRadius(_ pi: Int) -> Float {
        max(0.015, (paintIndex(pi)?.span ?? 0.2) * Float(paintBrush.size / 100) * 0.35)
    }

    func paintIndex(_ pi: Int) -> PaintIndex? {
        if let i = paintCache[pi] { return i }
        guard let r = viewport?.renderer, pi >= 0, pi < r.scene.partCount, pi != r.scene.groundPart else { return nil }
        let c = r.scene.paintCorners(part: pi)
        guard !c.tris.isEmpty else { return nil }
        let i = PaintIndex(tris: c.tris, pos: c.pos, nrm: c.nrm)
        paintCache[pi] = i
        return i
    }

    /// One dab where the stage point `p` lands; false when it lands on no part.
    @discardableResult
    func paintDab(at p: NSPoint) -> Bool {
        if IntelClass.blocked("edit.paint", viewport) { return false }
        guard let vp = viewport, let r = vp.renderer, let ray = vp.ray(at: p) else { return false }
        let pi = vp.part(at: p)
        guard pi >= 0, pi != r.scene.groundPart, let t = r.scene.hit(part: pi, origin: ray.origin, dir: ray.dir), let idx = paintIndex(pi),
              let F = try? r.scene.paintFloats() else { return false }
        let hit = ray.origin + ray.dir * t
        let c = SIMD3<Float>(Float(hit.x), Float(hit.y), Float(hit.z)), toEye = -SIMD3<Float>(Float(ray.dir.x), Float(ray.dir.y), Float(ray.dir.z))
        let R = paintRadius(pi), edge0 = R * Float(paintBrush.hardness / 100), strength = Float(paintBrush.strength / 100)
        let col = SIMD3<Float>(Float(paintBrush.color.x), Float(paintBrush.color.y), Float(paintBrush.color.z))
        if paintLogged(pi) {
            var op = PaintOp()
            op.c = c; op.toEye = toEye; op.R = R; op.edge0 = edge0; op.strength = strength; op.color = col; op.erase = paintBrush.erase
            logPaint(pi, op)
        }
        for k in idx.near(c, R) {
            let tri = idx.tris[k]
            for corner in 0 ..< 3 {
                let q = idx.pos[k * 3 + corner], d = simd_distance(q, c)
                guard d < R, Self.mutated("paintThroughWalls") || simd_dot(idx.nrm[k * 3 + corner], toEye) > 0.05 else { continue }
                let f = d <= edge0 ? 1 : max(0, 1 - (d - edge0) / max(R - edge0, 1e-6)), sa = f * strength
                guard sa > 0 else { continue }
                if paintStroke[tri] == nil { paintStroke[tri] = Array(UnsafeBufferPointer(start: F + tri * 12, count: 12)); paintStrokeLocal[tri] = (pi, k) }
                let o = tri * 12 + corner * 4
                if paintBrush.erase { F[o + 3] *= 1 - sa; continue }
                let oa = F[o + 3], na = sa + oa * (1 - sa)
                for ch in 0 ..< 3 { F[o + ch] = (col[ch] * sa + F[o + ch] * oa * (1 - sa)) / max(na, 1e-6) }
                F[o + 3] = na
            }
        }
        vp.materialChanged()
        return true
    }

    /// An exact part's paint is its dab log (Document+Recut): undo, save and a new cut read the log.
    func paintLogged(_ pi: Int) -> Bool { pi < partExact.count && partExact[pi] && recut.base?.exact[pi] != nil && !recutPaintBlocked.contains(pi) }

    /// Paint as undo holds it: a mesh part's triangles by part-local index, an exact part's whole log.
    struct PaintSnap { var tris: [Int: [Int: [Float]]] = [:]; var logs: [Int: [PaintOp]] = [:] }

    /// A stroke's end: the triangles it touched, before and after, as one undo step.
    func endPaintStroke(actionName: String = "Paint") {
        guard !paintStroke.isEmpty || !paintLogBefore.isEmpty, let r = viewport?.renderer, let F = try? r.scene.paintFloats() else {
            paintStroke = [:]; paintStrokeLocal = [:]; paintLogBefore = [:]; return
        }
        var before = PaintSnap(), after = PaintSnap()
        for (t, v) in paintStroke {
            guard let (pi, local) = paintStrokeLocal[t], !paintLogged(pi) else { continue }
            before.tris[pi, default: [:]][local] = v
            after.tris[pi, default: [:]][local] = Array(UnsafeBufferPointer(start: F + t * 12, count: 12))
        }
        for (pi, log) in paintLogBefore { before.logs[pi] = log; after.logs[pi] = paintLogs[pi] ?? [] }
        paintStroke = [:]; paintStrokeLocal = [:]; paintLogBefore = [:]
        registerPaintUndo(from: after, to: before, actionName: actionName)
        updateChangeCount(.changeDone)
    }

    private func registerPaintUndo(from now: PaintSnap, to back: PaintSnap, actionName: String) {
        flushPendingEnvUndo()
        undoManager?.registerUndo(withTarget: self) { doc in
            MainActor.assumeIsolated {
                doc.writePaint(back)
                doc.registerPaintUndo(from: back, to: now, actionName: actionName)
            }
        }
        undoManager?.setActionName(actionName)
    }

    /// Paint written as given: triangles by part, logs replayed.
    func writePaint(_ snap: PaintSnap) {
        guard let vp = viewport, let r = vp.renderer, let F = try? r.scene.paintFloats() else { return }
        for (pi, tris) in snap.tris {
            guard let idx = paintIndex(pi) else { continue }
            for (local, v) in tris where v.count == 12 && local >= 0 && local < idx.tris.count { let t = idx.tris[local]; for i in 0 ..< 12 { F[t * 12 + i] = v[i] } }
        }
        for (pi, log) in snap.logs { paintLogs[pi] = log.isEmpty ? nil : log; replayPaint(pi, F) }
        vp.materialChanged()
    }

    /// Fill Part: the part wears the brush's color whole (the eraser takes all its paint). One undo step.
    func fillPart(_ pi: Int) {
        guard let idx = paintIndex(pi), let r = viewport?.renderer, let F = try? r.scene.paintFloats() else { return }
        let c = paintBrush.color, a = Float(paintBrush.erase ? 0 : paintBrush.strength / 100)
        if paintLogged(pi) {
            var op = PaintOp()
            op.fill = true; op.color = SIMD3(Float(c.x), Float(c.y), Float(c.z)); op.strength = a; op.erase = paintBrush.erase
            logPaint(pi, op)
        }
        for (local, t) in idx.tris.enumerated() {
            if paintStroke[t] == nil { paintStroke[t] = Array(UnsafeBufferPointer(start: F + t * 12, count: 12)); paintStrokeLocal[t] = (pi, local) }
            for k in 0 ..< 3 { let o = t * 12 + k * 4; F[o] = Float(c.x); F[o + 1] = Float(c.y); F[o + 2] = Float(c.z); F[o + 3] = paintBrush.erase ? 0 : max(F[o + 3], a) }
        }
        viewport?.materialChanged()
        endPaintStroke(actionName: paintBrush.erase ? "Erase Part" : "Fill Part")
    }

    /// Clear Paint: these parts' paint (nil every part's) gone. One undo step.
    func clearPaint(parts: [Int]?) {
        guard let r = viewport?.renderer, r.scene.paintActive, let F = try? r.scene.paintFloats() else { return }
        let ps = parts ?? (0 ..< r.scene.partCount).filter { $0 != r.scene.groundPart }
        for pi in ps {
            guard let idx = paintIndex(pi) else { continue }
            if paintLogged(pi), let log = paintLogs[pi], !log.isEmpty {
                if paintLogBefore[pi] == nil { paintLogBefore[pi] = log }
                paintLogs[pi] = nil
            }
            for (local, t) in idx.tris.enumerated() where (0 ..< 3).contains(where: { F[t * 12 + $0 * 4 + 3] > 0 }) {
                paintStroke[t] = Array(UnsafeBufferPointer(start: F + t * 12, count: 12)); paintStrokeLocal[t] = (pi, local)
                for i in 0 ..< 12 { F[t * 12 + i] = 0 }
            }
        }
        viewport?.materialChanged()
        endPaintStroke(actionName: "Clear Paint")
    }

    // MARK: file

    /// Each import's painted triangles onto its record: `paint` = {tris: base64 UInt32 part-local indices, rgba: base64
    /// Float32, 12 per triangle}; a part with none carries no key.
    func writePaint(into doc: RendreDocument) {
        guard let r = viewport?.renderer else { return }
        let imports = doc.parts.indices.filter { doc.parts[$0].src == "import" }
        for (pi, k) in imports.enumerated() {
            var rec: JSON?
            if paintLogged(pi), let solve = r.scene.solveRest[pi] {
                // drawn from a view cut: the log laid on the solve cut, the mesh the file keeps
                let n = solve.pos.count / 9
                var buf = [Float](repeating: 0, count: n * 12)
                let idx = PaintIndex(tris: Array(0 ..< n), pos: solve.pos, nrm: solve.nrm)
                buf.withUnsafeMutableBufferPointer { F in
                    for op in paintLogs[pi] ?? [] { op.apply(idx, F.baseAddress!, at: Array(0 ..< n), throughWalls: Self.mutated("paintThroughWalls")) }
                }
                var ks: [UInt32] = [], vs: [Float] = []
                for t in 0 ..< n where (0 ..< 3).contains(where: { buf[t * 12 + $0 * 4 + 3] > 0.0005 }) { ks.append(UInt32(t)); vs += buf[t * 12 ..< t * 12 + 12] }
                if !ks.isEmpty {
                    var o = JSONObject()
                    o["tris"] = .string(ks.withUnsafeBytes { Data($0) }.base64EncodedString())
                    o["rgba"] = .string(vs.withUnsafeBytes { Data($0) }.base64EncodedString())
                    rec = .object(o)
                }
            } else if r.scene.paintActive, let idx = paintIndex(pi), let F = try? r.scene.paintFloats() {
                var ks: [UInt32] = [], vs: [Float] = []
                for (local, t) in idx.tris.enumerated() where (0 ..< 3).contains(where: { F[t * 12 + $0 * 4 + 3] > 0.0005 }) {
                    ks.append(UInt32(local)); vs += Array(UnsafeBufferPointer(start: F + t * 12, count: 12))
                }
                if !ks.isEmpty {
                    var o = JSONObject()
                    o["tris"] = .string(ks.withUnsafeBytes { Data($0) }.base64EncodedString())
                    o["rgba"] = .string(vs.withUnsafeBytes { Data($0) }.base64EncodedString())
                    rec = .object(o)
                }
            }
            if Self.mutated("paintNotSaved") { rec = nil }
            doc.parts[k].raw[Self.paintKey] = rec
            let toFile = placements[pi]?.inverse ?? matrix_identity_double4x4
            doc.parts[k].raw[Self.paintLogKey] = paintLogged(pi) && rec != nil ? Self.paintLogJSON((paintLogs[pi] ?? []).map { $0.placed(toFile) }) : nil
        }
    }

    /// A part record's paint as written by writePaint: part-local triangle → 12 floats.
    nonisolated static func readPaint(_ j: JSON?) -> [Int: [Float]]? {
        guard let o = j?.object, let ks = o["tris"]?.string.flatMap({ Data(base64Encoded: $0) }), let vs = o["rgba"]?.string.flatMap({ Data(base64Encoded: $0) }),
              ks.count % 4 == 0, vs.count == ks.count / 4 * 48 else { return nil }
        let K = ks.withUnsafeBytes { Array($0.bindMemory(to: UInt32.self)) }, V = vs.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
        var out: [Int: [Float]] = [:]
        for (i, k) in K.enumerated() { out[Int(k)] = Array(V[i * 12 ..< i * 12 + 12]) }
        return out
    }

    /// A loaded scene's paint onto the GPU (part-local triangles → the lean order).
    func adoptPaint(_ byPart: [Int: [Int: [Float]]]) {
        paintCache = [:]; paintStroke = [:]
        guard !byPart.isEmpty, let r = viewport?.renderer, let F = try? r.scene.paintFloats() else { return }
        for (pi, tris) in byPart {
            guard let idx = paintIndex(pi) else { continue }
            for (local, v) in tris where local < idx.tris.count && v.count == 12 { let t = idx.tris[local]; for i in 0 ..< 12 { F[t * 12 + i] = v[i] } }
        }
        viewport?.materialChanged()
    }
}

/// The stage while painting: every press and drag is a stroke (orbit waits), dabs laid evenly along the pointer's
/// path, a ring under the pointer at the brush's size on the surface.
@MainActor
final class PaintView: NSView {
    weak var doc: Document?
    private var last: NSPoint?
    private var hover: NSPoint?

    override var isOpaque: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func resetCursorRects() { addCursorRect(bounds, cursor: .crosshair) }
    private var stage: Viewport? { superview as? Viewport }

    override func mouseDown(with e: NSEvent) {
        guard let vp = stage else { return }
        let p = vp.convert(e.locationInWindow, from: nil)
        doc?.paintDab(at: p)
        last = p; hover = p; needsDisplay = true
    }
    override func mouseDragged(with e: NSEvent) {
        guard let vp = stage, let d = doc else { return }
        let p = vp.convert(e.locationInWindow, from: nil)
        let from = last ?? p, dist = hypot(p.x - from.x, p.y - from.y)
        // dabs a third of the brush apart on screen, so a fast drag leaves no gaps
        let step = max(2, ringRadius(at: p) * 0.33), n = max(1, Int(dist / step))
        for k in 1 ... n { d.paintDab(at: NSPoint(x: from.x + (p.x - from.x) * CGFloat(k) / CGFloat(n), y: from.y + (p.y - from.y) * CGFloat(k) / CGFloat(n))) }
        last = p; hover = p; needsDisplay = true
    }
    override func mouseUp(with e: NSEvent) { last = nil; doc?.endPaintStroke() }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for t in trackingAreas { removeTrackingArea(t) }
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self))
    }
    override func mouseMoved(with e: NSEvent) { hover = convert(e.locationInWindow, from: nil); needsDisplay = true }
    override func mouseExited(with e: NSEvent) { hover = nil; needsDisplay = true }

    /// The brush's radius in points where the pointer meets the surface (its world radius over the hit's depth).
    func ringRadius(at p: NSPoint) -> CGFloat {
        guard let vp = stage, let d = doc, let r = vp.renderer, let cam = vp.camera, let ray = vp.ray(at: p) else { return 12 }
        let pi = vp.part(at: p)
        guard pi >= 0, pi != r.scene.groundPart, let t = r.scene.hit(part: pi, origin: ray.origin, dir: ray.dir) else { return 12 }
        let depth = max(1e-4, t * simd_dot(ray.dir, cam.basis.forward)), tanV = tan(cam.fovDegrees * Double.pi / 360)
        return CGFloat(Double(d.paintRadius(pi)) / (depth * tanV) * vp.panHeight / 2)   // points per 2·tan: the frame's height
    }

    override func draw(_ dirty: NSRect) {
        guard let h = hover, let d = doc else { return }
        let r = ringRadius(at: h)
        let ring = NSBezierPath(ovalIn: NSRect(x: h.x - r, y: h.y - r, width: 2 * r, height: 2 * r))
        ring.lineWidth = 1.5
        NSColor.black.withAlphaComponent(0.35).setStroke(); ring.stroke()
        let inner = NSBezierPath(ovalIn: NSRect(x: h.x - r + 1.5, y: h.y - r + 1.5, width: 2 * r - 3, height: 2 * r - 3))
        inner.lineWidth = 1
        (d.paintBrush.erase ? NSColor.white : NSColor(srgbRed: d.paintBrush.color.x, green: d.paintBrush.color.y, blue: d.paintBrush.color.z, alpha: 1)).setStroke()
        inner.stroke()
        // the hard core the falloff starts outside
        let k = r * CGFloat(d.paintBrush.hardness / 100)
        if k > 2 {
            let core = NSBezierPath(ovalIn: NSRect(x: h.x - k, y: h.y - k, width: 2 * k, height: 2 * k))
            core.lineWidth = 0.75; core.setLineDash([3, 3], count: 2, phase: 0)
            NSColor.white.withAlphaComponent(0.7).setStroke(); core.stroke()
        }
    }
}

/// The editor's PAINT section (#rtPaintPanel): Paint… / Done Painting, Color, Size, Hardness, Strength, Brush or
/// Erase, Fill Part, Clear Part, Clear All.
@MainActor
final class PaintRow: EditorRow {
    var onToggle: (() -> Void)?, onColor: ((SIMD3<Double>) -> Void)?, onSize: ((Double) -> Void)?, onHardness: ((Double) -> Void)?
    var onStrength: ((Double) -> Void)?, onErase: ((Bool) -> Void)?, onFill: (() -> Void)?, onClearPart: (() -> Void)?, onClearAll: (() -> Void)?
    let toggle = NSButton(title: "Paint…", target: nil, action: nil)
    let well = NSColorWell(style: .minimal)
    let mode = NSSegmentedControl(labels: ["Brush", "Erase"], trackingMode: .selectOne, target: nil, action: nil)
    let size = SliderRow(title: "Size", unit: "%", lo: 2, hi: 100, k: 1, digits: 0, tip: "Brush size, as a share of the part")
    let hardness = SliderRow(title: "Hardness", unit: "%", lo: 0, hi: 100, k: 1, digits: 0, tip: "0 a soft airbrush fade, 100 a hard-edged disc")
    let strength = SliderRow(title: "Strength", unit: "%", lo: 1, hi: 100, k: 1, digits: 0, tip: "How much one dab covers")
    let fill = NSButton(title: "Fill Part", target: nil, action: nil)
    let clearPart = NSButton(title: "Clear Part", target: nil, action: nil)
    let clearAll = NSButton(title: "Clear All", target: nil, action: nil)
    private let panel = NSStackView()

    init() {
        super.init(when: { _ in true })
        let head = NSTextField(labelWithString: "PAINT")
        head.font = .systemFont(ofSize: 10, weight: .semibold); head.textColor = .quietText
        tip(head, "Brush a color directly onto the surface: no UVs")
        for b in [toggle, fill, clearPart, clearAll] { b.bezelStyle = .push; b.controlSize = .small; b.font = .systemFont(ofSize: 11); b.target = self }
        toggle.setButtonType(.pushOnPushOff)
        toggle.action = #selector(toggled); fill.action = #selector(filled); clearPart.action = #selector(clearedPart); clearAll.action = #selector(clearedAll)
        tip(toggle, "Drag on the model to paint it directly"); tip(fill, "Cover this part in the brush’s color (the eraser clears it)")
        tip(clearPart, "Remove this part’s paint"); tip(clearAll, "Remove every part’s paint")
        well.target = self; well.action = #selector(colored); tip(well, "Brush color")
        mode.controlSize = .small; mode.font = .systemFont(ofSize: 11); mode.selectedSegment = 0; mode.target = self; mode.action = #selector(moded)
        tip(mode, "Brush lays color on, Erase takes it off")
        size.onChange = { [weak self] v, _ in self?.onSize?(v) }
        hardness.onChange = { [weak self] v, _ in self?.onHardness?(v) }
        strength.onChange = { [weak self] v, _ in self?.onStrength?(v) }
        let top = NSStackView(views: [well, mode]); top.spacing = 6
        well.widthAnchor.constraint(equalToConstant: 44).isActive = true
        let clears = NSStackView(views: [fill, clearPart, clearAll]); clears.spacing = 4; clears.distribution = .fillEqually
        panel.orientation = .vertical; panel.alignment = .leading; panel.spacing = 5
        for v in [top, size, hardness, strength, clears] as [NSView] {
            v.translatesAutoresizingMaskIntoConstraints = false
            panel.addArrangedSubview(v)
            v.widthAnchor.constraint(equalTo: panel.widthAnchor).isActive = true
        }
        for v in [head, toggle, panel] as [NSView] { v.translatesAutoresizingMaskIntoConstraints = false; addSubview(v) }
        NSLayoutConstraint.activate([
            head.leadingAnchor.constraint(equalTo: leadingAnchor), head.topAnchor.constraint(equalTo: topAnchor, constant: 8),
            toggle.leadingAnchor.constraint(equalTo: leadingAnchor), toggle.trailingAnchor.constraint(equalTo: trailingAnchor),
            toggle.topAnchor.constraint(equalTo: head.bottomAnchor, constant: 4),
            panel.leadingAnchor.constraint(equalTo: leadingAnchor), panel.trailingAnchor.constraint(equalTo: trailingAnchor),
            panel.topAnchor.constraint(equalTo: toggle.bottomAnchor, constant: 5), panel.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
        panel.isHidden = true
    }
    required init?(coder: NSCoder) { fatalError() }

    func show(_ b: PaintBrush, on: Bool) {
        toggle.state = on ? .on : .off
        toggle.title = on ? "Done Painting" : "Paint…"
        panel.isHidden = !on
        well.color = NSColor(srgbRed: b.color.x, green: b.color.y, blue: b.color.z, alpha: 1)
        mode.selectedSegment = b.erase ? 1 : 0
        size.show(b.size); hardness.show(b.hardness); strength.show(b.strength)
    }

    @objc private func toggled() { onToggle?() }
    @objc private func colored() {
        let c = well.color.usingColorSpace(.sRGB) ?? well.color
        onColor?(SIMD3(Double(c.redComponent), Double(c.greenComponent), Double(c.blueComponent)))
    }
    @objc private func moded() { onErase?(mode.selectedSegment == 1) }
    @objc private func filled() { onFill?() }
    @objc private func clearedPart() { onClearPart?() }
    @objc private func clearedAll() { onClearAll?() }
}
