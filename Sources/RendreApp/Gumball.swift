import AppKit
import simd
import RendreScene

/// The gumball over the selected part (the web's makeGumball / rtGizmoSync): per axis an arrow that moves, a ring that
/// turns and a cube that resizes; the white center moves in the screen's plane and the amber cube resizes all three.
/// A drag shows the part's box where it will land and a readout; the part is placed on release (_rtGizEnd). A
/// double-click on a handle asks for an exact value (_rtGizNumeric). Clicks anywhere else fall through to the stage.
@MainActor
final class GumballView: NSView {
    enum Kind: String { case move, rotate, scale, free, uniform }
    struct Handle: Equatable { var kind: Kind, axis: Int }

    weak var doc: Document?
    /// The nav cluster's toggle (rt.gumballOn).
    var on = false { didSet { sync() } }
    /// The parts a drag moves, and the pivot it shows at (their centroid).
    private(set) var parts: [Int] = []
    private(set) var pivot: SIMD3<Double>?
    /// A light or the rig is picked: only the arrows and the center show (a light only moves).
    private(set) var lightMode = false
    private var hover: Handle?

    // a drag: the handle, the proxy's start, its transform now (T·R·S about the start), the ray math's anchors
    private var grab: Handle?
    private var p0 = SIMD3<Double>.zero, pos = SIMD3<Double>.zero
    private var rot = simd_quatd(ix: 0, iy: 0, iz: 0, r: 1), scl = SIMD3<Double>(repeating: 1)
    private var aw = SIMD3<Double>.zero, s0 = 0.0, v0 = SIMD3<Double>.zero, offset = SIMD3<Double>.zero
    private var moved = false

    static let colors: [NSColor] = [NSColor(srgbRed: 1, green: 0.416, blue: 0.416, alpha: 1),
                                    NSColor(srgbRed: 0.525, green: 0.941, blue: 0.741, alpha: 1),
                                    NSColor(srgbRed: 0.541, green: 0.651, blue: 1, alpha: 1)]
    static let amber = NSColor(srgbRed: 1, green: 0.827, blue: 0.42, alpha: 1)

    override var isFlipped: Bool { false }
    override var isOpaque: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    private var viewport: Viewport? { superview as? Viewport }

    /// Follows the selection: the gumball sits at the selected part's centroid (its group moves with it).
    func sync() {
        guard grab == nil else { return }
        if on, let d = doc, d.lightPick != nil, d.aimArmed == nil, let p = d.lightPivot() {
            lightMode = true; parts = []; pivot = p; needsDisplay = true; return
        }
        lightMode = false
        guard on, let d = doc, let vp = viewport, let r = vp.renderer, d.isReady, vp.selectedPart >= 0,
              vp.selectedPart < r.scene.partCount, vp.selectedPart != r.scene.groundPart else {
            parts = []; pivot = nil; needsDisplay = true; return
        }
        let pi = vp.selectedPart
        parts = d.partGroup[pi].map { g in d.partGroup.filter { $0.value == g }.map(\.key).sorted() } ?? [pi]
        pivot = d.centroid([pi])
        needsDisplay = true
    }

    // MARK: projection

    /// World size of the gumball: a fixed share of the camera's distance (group.scale).
    private func size(at p: SIMD3<Double>) -> Double {
        guard let c = viewport?.camera else { return 1 }
        return simd_length(c.position - p) * 0.17
    }

    /// A world point in view coordinates; nil behind the camera.
    func project(_ p: SIMD3<Double>) -> NSPoint? {
        guard let vp = viewport, vp.camera != nil, bounds.width > 0, bounds.height > 0 else { return nil }
        return vp.viewPoint(p)   // the view frame's projection (the gumball's view spans the stage)
    }

    private struct Shape { var handle: Handle, poly: [NSPoint], dot: Bool, color: NSColor }

    /// Every handle as drawn now: arrows and rings as polylines, cubes and the center as dots.
    private func shapes() -> [Shape] {
        guard let c0 = pivot else { return [] }
        let c = grab != nil ? pos : c0, S = size(at: c)
        var out: [Shape] = []
        let axes = (0 ..< 3).map { a -> SIMD3<Double> in var e = SIMD3<Double>.zero; e[a] = 1; return rot.act(e) }
        for a in 0 ..< 3 {
            let e = axes[a], col = Self.colors[a]
            // a ring in the plane across its axis
            let u = axes[(a + 1) % 3], w = axes[(a + 2) % 3]
            let ring = (0 ... 64).compactMap { k -> NSPoint? in
                let t = Double(k) / 64 * 2 * .pi
                return project(c + (u * cos(t) + w * sin(t)) * 0.62 * S)
            }
            if ring.count > 2, !lightMode { out.append(Shape(handle: Handle(kind: .rotate, axis: a), poly: ring, dot: false, color: col)) }
            if let p = project(c), let q = project(c + e * 0.82 * S) { out.append(Shape(handle: Handle(kind: .move, axis: a), poly: [p, q], dot: false, color: col)) }
            if !lightMode, let q = project(c + e * 1.0 * S) { out.append(Shape(handle: Handle(kind: .scale, axis: a), poly: [q], dot: true, color: col)) }
        }
        if !lightMode, let q = project(c + SIMD3(repeating: 0.46 * S)) { out.append(Shape(handle: Handle(kind: .uniform, axis: -1), poly: [q], dot: true, color: Self.amber)) }
        if let q = project(c) { out.append(Shape(handle: Handle(kind: .free, axis: -1), poly: [q], dot: true, color: .white)) }
        return out
    }

    /// The handle under a view point: a dot within 9 pt first, then the nearest line or ring within 7 pt.
    func handle(at q: NSPoint) -> Handle? {
        let sh = shapes()
        var best: (Handle, CGFloat)?
        for s in sh where s.dot {
            let d = hypot(s.poly[0].x - q.x, s.poly[0].y - q.y)
            if d <= 9, best == nil || d < best!.1 { best = (s.handle, d) }
        }
        if let b = best { return b.0 }
        for s in sh where !s.dot {
            for i in 0 ..< s.poly.count - 1 {
                let d = Self.segmentDistance(q, s.poly[i], s.poly[i + 1])
                if d <= 7, best == nil || d < best!.1 { best = (s.handle, d) }
            }
        }
        return best?.0
    }

    /// Where a handle is grabbed: a dot's center, an arrow's shaft at 70%, a ring at 45° (the rings cross at 90°).
    func point(of h: Handle) -> NSPoint? {
        guard let s = shapes().first(where: { $0.handle == h }) else { return nil }
        if s.dot { return s.poly[0] }
        if h.kind == .move { let a = s.poly[0], b = s.poly[1]; return NSPoint(x: a.x + (b.x - a.x) * 0.7, y: a.y + (b.y - a.y) * 0.7) }
        return s.poly[s.poly.count / 8]
    }

    static func segmentDistance(_ p: NSPoint, _ a: NSPoint, _ b: NSPoint) -> CGFloat {
        let ex = b.x - a.x, ey = b.y - a.y, L = ex * ex + ey * ey
        let t = L > 0 ? max(0, min(1, ((p.x - a.x) * ex + (p.y - a.y) * ey) / L)) : 0
        return hypot(p.x - (a.x + ex * t), p.y - (a.y + ey * t))
    }

    // MARK: drawing

    override func hitTest(_ p: NSPoint) -> NSView? {
        guard !isHidden, pivot != nil, let sv = superview else { return nil }
        return grab != nil || handle(at: convert(p, from: sv)) != nil ? self : nil
    }

    override func draw(_ dirty: NSRect) {
        if let d = doc, d.measureOn { drawMeasure(d) }
        guard pivot != nil else { return }
        if grab != nil, let box = landingBox() { drawBox(box) }
        for s in shapes() {
            let lit = s.handle == (grab ?? hover)
            if s.dot {
                let r: CGFloat = (s.handle.kind == .free ? 5.5 : 4.5) * (lit ? 1.3 : 1)
                let rect = NSRect(x: s.poly[0].x - r, y: s.poly[0].y - r, width: 2 * r, height: 2 * r)
                let path = s.handle.kind == .free ? NSBezierPath(ovalIn: rect) : NSBezierPath(roundedRect: rect, xRadius: 1.5, yRadius: 1.5)
                s.color.setFill(); path.fill()
                NSColor.black.withAlphaComponent(0.35).setStroke(); path.lineWidth = 0.75; path.stroke()
            } else {
                let path = NSBezierPath()
                path.move(to: s.poly[0]); for p in s.poly.dropFirst() { path.line(to: p) }
                path.lineWidth = lit ? 3 : 2; path.lineCapStyle = .round
                s.color.withAlphaComponent(lit ? 1 : 0.92).setStroke(); path.stroke()
                if s.handle.kind == .move, s.poly.count == 2 { drawHead(s.poly[0], s.poly[1], s.color) }
            }
        }
        if let g = grab { drawReadout(g) }
    }

    private func drawHead(_ a: NSPoint, _ b: NSPoint, _ c: NSColor) {
        let dx = b.x - a.x, dy = b.y - a.y, L = max(hypot(dx, dy), 1e-6), ux = dx / L, uy = dy / L
        let h: CGFloat = 11, w: CGFloat = 4.5
        let p = NSBezierPath()
        p.move(to: NSPoint(x: b.x + ux * 3, y: b.y + uy * 3))
        p.line(to: NSPoint(x: b.x - ux * h - uy * w, y: b.y - uy * h + ux * w))
        p.line(to: NSPoint(x: b.x - ux * h + uy * w, y: b.y - uy * h - ux * w))
        p.close(); c.setFill(); p.fill()
    }

    /// The moved parts' box (their union) carried by the drag so far, as eight corners.
    private func landingBox() -> [SIMD3<Double>]? {
        guard let d = doc else { return nil }
        var mn = SIMD3<Double>(repeating: .infinity), mx = -mn
        for pi in parts where pi < d.partBoxes.count { if let b = d.partBoxes[pi] { mn = simd_min(mn, b.mn); mx = simd_max(mx, b.mx) } }
        guard mn.x.isFinite else { return nil }
        let M = delta()
        return (0 ..< 8).map { k in Placement.point(M, SIMD3(k & 1 == 0 ? mn.x : mx.x, k & 2 == 0 ? mn.y : mx.y, k & 4 == 0 ? mn.z : mx.z)) }
    }

    private func drawBox(_ c: [SIMD3<Double>]) {
        let p = c.map(project)
        let path = NSBezierPath()
        for (i, j) in [(0, 1), (2, 3), (4, 5), (6, 7), (0, 2), (1, 3), (4, 6), (5, 7), (0, 4), (1, 5), (2, 6), (3, 7)] {
            guard let a = p[i], let b = p[j] else { continue }
            path.move(to: a); path.line(to: b)
        }
        path.lineWidth = 1
        NSColor.white.withAlphaComponent(0.85).setStroke(); path.stroke()
    }

    /// _rtGizReadoutUpdate: the drag so far in the units numeric entry takes.
    func readout() -> String {
        guard let g = grab else { return "" }
        let AX = ["X", "Y", "Z"]
        switch g.kind {
        case .rotate:
            var deg = rot.angle * 180 / .pi * (simd_dot(rot.axis, aw) < 0 ? -1 : 1)
            if deg > 180 { deg -= 360 }
            return String(format: "rotate %@ %@%.1f°", AX[g.axis], deg >= 0 ? "+" : "", deg)
        case .scale: return String(format: "resize %@ %d%%", AX[g.axis], Int((scl[g.axis] * 100).rounded()))
        case .uniform: return String(format: "resize %d%%", Int((scl.x * 100).rounded()))
        case .free: let d = pos - p0; return String(format: "move %.2f, %.2f, %.2f", d.x, d.y, d.z)
        case .move: let d = (pos - p0)[g.axis]; return String(format: "move %@ %@%.2f", AX[g.axis], d >= 0 ? "+" : "", d)
        }
    }

    /// Measure's markers, line and the distance at its middle, and its readout at the top.
    private func drawMeasure(_ d: Document) {
        let pink = NSColor(srgbRed: 1, green: 0.24, blue: 0.53, alpha: 1)
        let pts = d.measurePts.compactMap(project)
        for p in pts { pink.setFill(); NSBezierPath(ovalIn: NSRect(x: p.x - 4, y: p.y - 4, width: 8, height: 8)).fill() }
        if pts.count == 2 {
            let l = NSBezierPath(); l.move(to: pts[0]); l.line(to: pts[1]); l.lineWidth = 1.5; pink.setStroke(); l.stroke()
            let mm = simd_distance(d.measurePts[0], d.measurePts[1]) * d.mmPerUnit
            pill(String(format: "%.2f mm", mm), at: NSPoint(x: (pts[0].x + pts[1].x) / 2, y: (pts[0].y + pts[1].y) / 2 + 14))
        }
        pill(d.measureText(), at: NSPoint(x: bounds.midX, y: bounds.maxY - 40))
    }

    private func pill(_ text: String, at c: NSPoint) {
        let s = NSAttributedString(string: text, attributes: [.font: NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .medium), .foregroundColor: NSColor.white])
        let sz = s.size(), r = NSRect(x: c.x - sz.width / 2 - 10, y: c.y - sz.height / 2 - 4, width: sz.width + 20, height: sz.height + 8)
        NSColor.black.withAlphaComponent(0.6).setFill(); NSBezierPath(roundedRect: r, xRadius: r.height / 2, yRadius: r.height / 2).fill()
        s.draw(at: NSPoint(x: r.minX + 10, y: r.minY + 4))
    }

    private func drawReadout(_ g: Handle) {
        let s = NSAttributedString(string: readout(), attributes: [.font: NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .medium),
                                                                   .foregroundColor: NSColor.white])
        let sz = s.size(), r = NSRect(x: bounds.midX - sz.width / 2 - 10, y: bounds.maxY - sz.height - 52, width: sz.width + 20, height: sz.height + 8)
        NSColor.black.withAlphaComponent(0.6).setFill(); NSBezierPath(roundedRect: r, xRadius: r.height / 2, yRadius: r.height / 2).fill()
        s.draw(at: NSPoint(x: r.minX + 10, y: r.minY + 4))
    }

    // MARK: the drag

    /// The proxy's start-to-now transform: T(pos)·R·S·T(−p0).
    func delta() -> simd_double4x4 {
        Placement.translation(pos) * simd_double4x4(rot) * simd_double4x4(diagonal: SIMD4(scl, 1)) * Placement.translation(-p0)
    }

    /// The closest point on the line P + s·dir to the pointer's ray, as s.
    private func lineParam(_ ray: (origin: SIMD3<Double>, dir: SIMD3<Double>), _ P: SIMD3<Double>, _ dir: SIMD3<Double>) -> Double? {
        let w0 = P - ray.origin, b = simd_dot(dir, ray.dir), d = simd_dot(dir, w0), e = simd_dot(ray.dir, w0), den = 1 - b * b
        return abs(den) < 1e-5 ? nil : (b * e - d) / den
    }

    private func planeHit(_ ray: (origin: SIMD3<Double>, dir: SIMD3<Double>), _ P: SIMD3<Double>, _ n: SIMD3<Double>) -> SIMD3<Double>? {
        let dn = simd_dot(ray.dir, n)
        return abs(dn) < 1e-6 ? nil : ray.origin + ray.dir * (simd_dot(P - ray.origin, n) / dn)
    }

    private func viewRay(_ e: NSEvent) -> (origin: SIMD3<Double>, dir: SIMD3<Double>)? {
        guard let vp = viewport else { return nil }
        return vp.ray(at: vp.convert(e.locationInWindow, from: nil))
    }

    /// G.begin: the handle taken from where the pointer is.
    func begin(_ h: Handle, ray: (origin: SIMD3<Double>, dir: SIMD3<Double>)) {
        guard let c = pivot, let cam = viewport?.camera else { return }
        grab = h; moved = false
        p0 = c; pos = c; rot = simd_quatd(ix: 0, iy: 0, iz: 0, r: 1); scl = SIMD3(repeating: 1)
        switch h.kind {
        case .free: offset = planeHit(ray, p0, cam.basis.forward).map { p0 - $0 } ?? .zero
        case .uniform: aw = simd_normalize(SIMD3(1, 1, 1)); s0 = lineParam(ray, p0, aw) ?? 1e-3
        case .rotate:
            aw = .zero; aw[h.axis] = 1
            v0 = planeHit(ray, p0, aw).map { $0 - p0 } ?? SIMD3(1, 0, 0)
        case .move, .scale:
            aw = .zero; aw[h.axis] = 1
            s0 = lineParam(ray, p0, aw) ?? 1e-3
            if abs(s0) < 1e-3 { s0 = 1e-3 }
        }
        needsDisplay = true
    }

    /// G.drag.
    func drag(ray: (origin: SIMD3<Double>, dir: SIMD3<Double>)) {
        guard let h = grab, let cam = viewport?.camera else { return }
        switch h.kind {
        case .free: if let p = planeHit(ray, p0, cam.basis.forward) { pos = p + offset }
        case .move: if let s = lineParam(ray, p0, aw) { pos = p0 + aw * (s - s0) }
        case .rotate:
            if let p = planeHit(ray, p0, aw) {
                let v1 = p - p0
                var ang = atan2(simd_dot(simd_cross(v0, v1), aw), simd_dot(v0, v1))
                if doc?.gizSnap == true { let inc = Double.pi / 4; ang = (ang / inc).rounded() * inc }
                rot = simd_quatd(angle: ang, axis: aw)
            }
        case .scale:
            if let s = lineParam(ray, p0, aw) { scl[h.axis] = max(0.04, min(40, max(0.05, s / s0))) }
        case .uniform:
            if let s = lineParam(ray, p0, aw) { scl = SIMD3(repeating: max(0.04, min(40, max(0.05, s / s0)))) }
        }
        moved = true
        needsDisplay = true
    }

    /// _rtGizEnd: the drag placed (a tap places nothing).
    func end() {
        guard let h = grab else { return }
        let M = delta(), was = moved
        grab = nil; moved = false
        needsDisplay = true
        guard was, let d = doc, !Placement.isIdentity(M) else { sync(); return }
        if lightMode { d.moveLights(by: pos - p0); return }
        let name = h.kind == .rotate ? "Rotate" : (h.kind == .scale || h.kind == .uniform) ? "Resize" : "Move"
        let word = h.kind == .rotate ? "Rotating…" : (h.kind == .scale || h.kind == .uniform) ? "Resizing…" : "Moving…"
        // a straight move of a part the explode carries aims its travel instead
        if h.kind == .move || h.kind == .free, parts.count == 1, d.partGroup[parts[0]] == nil, d.exAimAnchor(parts[0]) != nil {
            d.exAim(parts[0], by: pos - p0); d.exEdited(); sync(); return
        }
        d.placeBody(parts, M, actionName: name, word: word)
    }

    override func mouseDown(with e: NSEvent) {
        let q = convert(e.locationInWindow, from: nil)
        guard let h = handle(at: q), let ray = viewRay(e) else { return }
        // the center has no value to type: a double-click there opens the part's material, as one on the part does
        if e.clickCount >= 2 {
            if h.kind == .free, !lightMode, let pi = viewport?.selectedPart, pi >= 0 { doc?.openEditor(pi) } else { askValue(h, at: q) }
            return
        }
        begin(h, ray: ray)
    }
    override func mouseDragged(with e: NSEvent) { if let ray = viewRay(e) { drag(ray: ray) } }
    override func mouseUp(with e: NSEvent) { end() }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for t in trackingAreas { removeTrackingArea(t) }
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseMoved, .activeInKeyWindow, .inVisibleRect], owner: self))
    }
    override func mouseMoved(with e: NSEvent) {
        let h = pivot == nil ? nil : handle(at: convert(e.locationInWindow, from: nil))
        if h != hover { hover = h; needsDisplay = true; toolTip = h.map(Self.name) }
    }

    static func name(_ h: Handle) -> String {
        let AX = ["X", "Y", "Z"]
        switch h.kind {
        case .move: return "Move \(AX[h.axis])"
        case .rotate: return "Rotate \(AX[h.axis])"
        case .scale: return "Resize \(AX[h.axis])"
        case .free: return "Free move"
        case .uniform: return "Resize all"
        }
    }

    // MARK: numeric entry

    /// The value asked of a double-clicked handle; the move it names is placed on OK.
    func askValue(_ h: Handle, at q: NSPoint) {
        guard !lightMode, let d = doc, let pi = viewport?.selectedPart, pi >= 0 else { return }
        let AX = ["X", "Y", "Z"]
        let (label, def): (String, Double) = {
            switch h.kind {
            case .rotate: return ("Rotate \(AX[h.axis]) by how many degrees?", 90)
            case .scale: return ("Resize \(AX[h.axis]) to what percent? 200 doubles, 50 halves, −100 mirrors.", 100)
            case .uniform: return ("Resize to what percent? 200 doubles, 50 halves, −100 mirrors.", 100)
            case .move: return ("Nudge \(AX[h.axis]): 1 is small, 100 is about five times its width; negative goes back.", 10)
            case .free: return ("", 0)
            }
        }()
        guard h.kind != .free else { return }
        NumberPopover.ask(label, value: def, from: NSRect(x: q.x - 2, y: q.y - 2, width: 4, height: 4), of: self) { v in
            switch h.kind {
            case .rotate: d.rotatePart(pi, axis: h.axis, degrees: v)
            case .scale: d.scalePart(pi, axis: h.axis, percent: v)
            case .uniform: d.scalePart(pi, axis: -1, percent: v)
            case .move: d.nudgePart(pi, axis: h.axis, amount: v)
            case .free: break
            }
        }
    }
}

/// A small popover asking for one number (the web's gizNumPop): Return or OK applies, Escape or a click away cancels.
@MainActor
final class NumberPopover: NSViewController, NSPopoverDelegate {
    private let label: String, value: Double, done: (Double) -> Void
    private let field = NSTextField()
    private var popover: NSPopover?
    /// The one open now (a script answers it).
    static weak var current: NumberPopover?

    init(_ label: String, value: Double, done: @escaping (Double) -> Void) {
        self.label = label; self.value = value; self.done = done
        super.init(nibName: nil, bundle: nil)
    }
    required init?(coder: NSCoder) { fatalError() }

    static func ask(_ label: String, value: Double, from rect: NSRect, of view: NSView, done: @escaping (Double) -> Void) {
        let vc = NumberPopover(label, value: value, done: done)
        let p = NSPopover()
        p.behavior = .transient; p.contentViewController = vc; p.delegate = vc
        vc.popover = p
        current = vc
        p.show(relativeTo: rect, of: view, preferredEdge: .maxY)
    }

    override func loadView() {
        let l = NSTextField(wrappingLabelWithString: label)
        l.preferredMaxLayoutWidth = 240
        field.doubleValue = value
        field.formatter = { let f = NumberFormatter(); f.numberStyle = .decimal; f.maximumFractionDigits = 4; return f }()
        field.target = self; field.action = #selector(apply)
        let ok = NSButton(title: "OK", target: self, action: #selector(apply))
        ok.keyEquivalent = "\r"
        let row = NSStackView(views: [field, ok]); row.spacing = 8
        field.widthAnchor.constraint(equalToConstant: 90).isActive = true
        let stack = NSStackView(views: [l, row]); stack.orientation = .vertical; stack.alignment = .leading; stack.spacing = 8
        stack.edgeInsets = NSEdgeInsets(top: 12, left: 12, bottom: 12, right: 12)
        view = stack
    }
    override func viewDidAppear() { super.viewDidAppear(); view.window?.makeFirstResponder(field) }

    @objc func apply() { answer(field.doubleValue) }

    func answer(_ v: Double) {
        popover?.close()
        if v.isFinite { done(v) }
    }
}

/// The orientation compass (rtCompassInit): world X red, Y green, Z blue, turned as the camera turns, never zoomed or
/// panned. Passive: clicks pass through.
@MainActor
final class CompassView: NSView {
    var basis: (right: SIMD3<Double>, up: SIMD3<Double>, forward: SIMD3<Double>)? { didSet { needsDisplay = true } }
    override var isOpaque: Bool { false }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override var intrinsicContentSize: NSSize { NSSize(width: 34, height: 34) }

    override func draw(_ dirty: NSRect) {
        guard let b = basis else { return }
        let c = NSPoint(x: bounds.midX, y: bounds.midY), R = min(bounds.width, bounds.height) / 2 - 6
        // on the navigation buttons' own disc: bare colour read 1.9:1 on a gray stage
        PanelFill.color.withAlphaComponent(PanelFill.alpha).setFill(); NSBezierPath(ovalIn: NSRect(x: c.x - 15, y: c.y - 15, width: 30, height: 30)).fill()
        // farthest first, so the axis toward the viewer draws on top
        let axes = (0 ..< 3).map { a -> (Int, Double) in var e = SIMD3<Double>.zero; e[a] = 1; return (a, simd_dot(e, b.forward)) }.sorted { $0.1 > $1.1 }
        for (a, _) in axes {
            var e = SIMD3<Double>.zero; e[a] = 1
            let p = NSPoint(x: c.x + CGFloat(simd_dot(e, b.right)) * R * 0.82, y: c.y + CGFloat(simd_dot(e, b.up)) * R * 0.82)
            let col = GumballView.colors[a]
            let line = NSBezierPath(); line.move(to: c); line.line(to: p); line.lineWidth = 1.5
            col.withAlphaComponent(0.9).setStroke(); line.stroke()
            col.setFill(); NSBezierPath(ovalIn: NSRect(x: p.x - 3.5, y: p.y - 3.5, width: 7, height: 7)).fill()
        }
    }
}
