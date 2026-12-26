import AppKit
import simd
import RendreDoc

/// MATCH: the camera that took the photo, from two pairs of lines (rendre.html rtMatch). Each pair is parallel in the
/// world, so its two image lines meet at the vanishing point of that direction; the two directions are square to each
/// other, which fixes the focal length when the photo does not state it, and their cross product is the third axis
/// (Caprile & Torre 1990). A line is [x1, y1, x2, y2] in frame heights from the frame's center, y down; the photo's own
/// center is where the optical axis falls, so a photo off center takes Camera Shift.
enum PhotoMatch {
    struct Solved { var forward: SIMD3<Double>, roll: Double, f: Double }

    static let startLines: [[Double]] = [[-0.42, 0.32, -0.2, -0.12], [0.42, 0.32, 0.2, -0.12], [-0.36, 0.14, 0.36, 0.14], [-0.46, 0.36, 0.46, 0.36]]

    private static func unit(_ v: SIMD3<Double>) -> SIMD3<Double>? { let l = simd_length(v); return l > 1e-12 ? v / l : nil }

    /// `f`: focal length in frame heights when known, else 0; `keep`: the one to use when neither the photo nor the lines
    /// give it; `ahead`: the view direction now, which picks the heading out of the four that fit.
    static func solve(lines: [[Double]], center c: SIMD2<Double>, f known: Double, keep: Double, ahead: SIMD3<Double>) -> Solved? {
        func pt(_ x: Double, _ y: Double) -> SIMD3<Double> { SIMD3(x - c.x, c.y - y, 1) }
        func meet(_ p: [Double], _ q: [Double]) -> SIMD3<Double>? {
            guard let l = unit(simd_cross(pt(p[0], p[1]), pt(p[2], p[3]))), let m = unit(simd_cross(pt(q[0], q[1]), pt(q[2], q[3]))) else { return nil }
            return unit(simd_cross(l, m))
        }
        guard let A = meet(lines[0], lines[1]), let B = meet(lines[2], lines[3]) else { return nil }
        var f = known
        if !(f > 0) {
            let w = A.z * B.z, f2 = abs(w) > 1e-4 ? -(A.x * B.x + A.y * B.y) / w : 0
            f = f2 > 0.09 && f2 < 400 ? f2.squareRoot() : keep
        }
        // camera axes: right, up, back
        guard var a = unit(SIMD3(A.x, A.y, -f * A.z)), var b = unit(SIMD3(B.x, B.y, -f * B.z)) else { return nil }
        if abs(simd_dot(a, b)) > 0.8 { return nil }
        guard let p = unit(a + b), let q = unit(a - b) else { return nil }   // the nearest square pair
        a = (p + q) * 0.5.squareRoot(); b = (p - q) * 0.5.squareRoot()
        func up(_ v: SIMD3<Double>) -> SIMD3<Double> { v.y < 0 ? -v : v }
        // a wall's edge: its top leans to the eye when the view is down on the scene; a floor line's never does
        func stands(_ v: SIMD3<Double>) -> Bool { let u = up(v); return u.y > 0.35 && u.z > -0.3 * u.y }
        let Y: SIMD3<Double>, H: SIMD3<Double>
        if stands(a) { Y = up(a); H = b } else if stands(b) { Y = up(b); H = a } else { Y = up(simd_cross(a, b)); H = a }
        var best: (forward: SIMD3<Double>, right: SIMD3<Double>)?
        var near = -2.0
        let g = unit(SIMD3(ahead.x, 0, ahead.z)) ?? SIMD3(0, 0, -1), H2 = simd_cross(Y, H)
        for X in [H, -H, H2, -H2] {
            let Z = simd_cross(X, Y), fwd = SIMD3(-X.z, -Y.z, -Z.z)
            guard let n = unit(SIMD3(fwd.x, 0, fwd.z)) else { continue }
            let k = simd_dot(n, g)
            if k > near { near = k; best = (fwd, SIMD3(X.x, Y.x, Z.x)) }
        }
        guard let best, let r0 = unit(simd_cross(best.forward, SIMD3(0, 1, 0))) else { return nil }
        return Solved(forward: best.forward, roll: atan2(simd_dot(best.right, simd_cross(r0, best.forward)), simd_dot(best.right, r0)) * 180 / .pi, f: f)
    }
}

/// A Match in progress: the lines, the camera it began with and the solved one, the eye's height over the floor and
/// where the model's foot stands on the frame.
struct MatchState {
    var lines = PhotoMatch.startLines
    var was: OrbitCamera
    var camera: (solved: PhotoMatch.Solved, center: SIMD2<Double>)?
    var ok = true
    var height = 1.0
    var at = SIMD2<Double>.zero
}

extension Document {
    func openPhotoMatch() {
        if matchView != nil { closePhotoMatch(keep: true); return }
        guard let vp = viewport, let cam = vp.camera, photo?.on == true, !viewHeldForJob, !vp.viewRests() else { return }
        var m = MatchState(was: cam)
        let r = vp.viewFrame.rect
        let k = min(1, Double(r.width / max(r.height, 1)) * 0.92)   // every end inside a narrow photo
        m.lines = PhotoMatch.startLines.map { [$0[0] * k, $0[1], $0[2] * k, $0[3]] }
        (m.at, m.height) = matchSee(cam)
        match = m
        let v = MatchView(document: self)
        vp.addSubview(v)
        matchView = v
        v.follow()
        vp.window?.makeFirstResponder(v)
    }

    /// Done keeps the camera as one undo step and notes what was matched, so the floor's blur follows it; Cancel returns
    /// the camera as it was.
    func closePhotoMatch(keep: Bool) {
        guard let m = match, let vp = viewport else { return }
        match = nil
        matchView?.removeFromSuperview(); matchView = nil
        vp.window?.makeFirstResponder(vp)
        if !keep { vp.camera = m.was; return }
        guard m.camera != nil, let now = vp.camera else { return }
        if now != m.was { registerCameraUndo(m.was, actionName: "Match"); settled = now; animViewMoved() }
        editPhoto(final: true, "Match") { p in
            if !Self.mutated("photoMatchDropped") { p.match = p.matchSignature(camera: now, groundY: now.groundY) }
        }
    }

    func matchReset() {
        guard var m = match, let vp = viewport else { return }
        vp.camera = m.was
        m.lines = PhotoMatch.startLines; m.camera = nil; m.ok = true
        (m.at, m.height) = matchSee(m.was)
        match = m
        matchView?.needsDisplay = true
    }

    private func matchBase(_ c: OrbitCamera) -> SIMD3<Double> {
        guard let b = sceneBounds() else { return SIMD3(0, c.groundY, 0) }
        return SIMD3((b.mn.x + b.mx.x) / 2, c.groundY, (b.mn.z + b.mx.z) / 2)
    }

    /// Where the model's foot stands on the frame now, and the eye's height over the floor.
    func matchSee(_ c: OrbitCamera) -> (SIMD2<Double>, Double) {
        let b = c.basis, B = matchBase(c), w = B - c.position, z = simd_dot(w, b.forward)
        let f = 0.5 / tan(c.fovDegrees * .pi / 360), h = max(0.05, c.position.y - B.y)
        if z < 1e-3 { return (.zero, h) }
        return (SIMD2(simd_dot(w, b.right) / z * f - c.shift.x, -(simd_dot(w, b.up) / z * f - c.shift.y)), h)
    }

    /// The camera at height `height` over the floor, with the model's foot at `at` on the frame; false over the horizon,
    /// where there is no floor.
    @discardableResult
    func matchPut() -> Bool {
        guard let m = match, let solved = m.camera, let vp = viewport, let cam = vp.camera else { return false }
        let v = solved.solved, c = solved.center
        let R = simd_normalize(simd_cross(v.forward, SIMD3(0, 1, 0))), U = simd_cross(R, v.forward)
        let a = v.roll * .pi / 180
        let right = R * cos(a) + U * sin(a), up = U * cos(a) - R * sin(a)
        let d = simd_normalize(v.forward + right * ((m.at.x - c.x) / v.f) + up * ((c.y - m.at.y) / v.f))
        guard d.y < -0.01 else { return false }
        let B = matchBase(cam), P = B + d * (-m.height / d.y), D = max(0.1, simd_dot(B - P, v.forward))
        var next = cam
        next.position = P; next.target = P + v.forward * D
        next.fovDegrees = 2 * atan(0.5 / v.f) * 180 / .pi
        next.shift = SIMD2(-c.x, c.y)
        next.roll = v.roll
        vp.noteDrag()
        vp.camera = next
        return true
    }

    /// The lines read again after one moved.
    func matchApply() {
        guard var m = match, let p = photo, let vp = viewport, let cam = vp.camera else { return }
        let c = SIMD2(p.x, p.y), r = vp.viewFrame.rect
        // the photo's stated lens in frame heights: a 35 mm equivalent is of the 43.27 mm diagonal
        let pa = p.w / p.h, H = p.s * max(1, Double(r.width / max(r.height, 1)) / pa)
        let stated = p.f35 > 0 ? p.f35 / 43.2666 * (pa * pa + 1).squareRoot() * H : 0
        let v = PhotoMatch.solve(lines: m.lines, center: c, f: stated, keep: 0.5 / tan(m.was.fovDegrees * .pi / 360), ahead: cam.basis.forward)
        m.ok = v.map { abs($0.roll) <= 45 } ?? false
        if m.ok, let v { m.camera = (v, c) }
        match = m
        if m.ok { match?.ok = matchPut() }
        matchView?.needsDisplay = true
    }

    /// Carries the model's foot to `at`, unless that is over the horizon.
    func matchMove(to at: SIMD2<Double>) {
        guard let was = match?.at else { return }
        match?.at = at
        if !matchPut() { match?.at = was }
    }

    /// The eye's height over the floor: a higher eye draws the model smaller.
    func matchSize(_ height: Double) {
        guard let was = match?.height else { return }
        match?.height = max(0.02, min(200, height))
        if !matchPut() { match?.height = was }
    }

    /// A drag with no line under it moves the model; with no line laid yet the camera stands as it is.
    func matchSeedCamera() {
        guard let m = match, m.camera == nil else { return }
        let c = m.was, f = 0.5 / tan(c.fovDegrees * .pi / 360)
        match?.camera = (PhotoMatch.Solved(forward: c.basis.forward, roll: c.roll, f: f), SIMD2(-c.shift.x, c.shift.y))
    }
}

/// The lines over the photo, their ends to drag, and the bar under them. A drag off the lines carries the model, a
/// scroll or a pinch sizes it; Return keeps the camera, Escape returns it.
@MainActor
final class MatchView: NSView {
    private weak var document: Document?
    private let bar = GlassPanel(frame: .zero, role: .hud)
    private let info = NSTextField(wrappingLabelWithString: "Drag each pair of lines onto two edges that are parallel in the room: one pair green, one pink, square to each other. Then drag the model to its place and scroll to size it.")
    private var held: (line: Int, end: Int, from: [Double], start: SIMD2<Double>)?

    init(document: Document) {
        self.document = document
        super.init(frame: .zero)
        let help = NSButton(title: "i", target: self, action: #selector(toggleInfo))
        let reset = NSButton(title: "Reset", target: self, action: #selector(resetPressed))
        let cancel = NSButton(title: "Cancel", target: self, action: #selector(cancelPressed))
        let done = NSButton(title: "Done", target: self, action: #selector(donePressed))
        for b in [help, reset, cancel, done] { b.bezelStyle = .push; b.controlSize = .small; b.font = .systemFont(ofSize: 11) }
        tip(help, "What to do"); tip(reset, "The lines and the camera as they began"); tip(cancel, "Leave the camera as it was"); tip(done, "Keep this camera")
        let row = NSStackView(views: [help, reset, cancel, done])
        row.spacing = 6
        info.font = .systemFont(ofSize: 11)
        info.isHidden = true
        info.preferredMaxLayoutWidth = 280
        let stack = NSStackView(views: [info, row])
        stack.orientation = .vertical
        stack.edgeInsets = NSEdgeInsets(top: 8, left: 10, bottom: 8, right: 10)
        stack.translatesAutoresizingMaskIntoConstraints = false
        bar.translatesAutoresizingMaskIntoConstraints = false
        bar.addSubview(stack)
        addSubview(bar)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: bar.leadingAnchor), stack.trailingAnchor.constraint(equalTo: bar.trailingAnchor),
            stack.topAnchor.constraint(equalTo: bar.topAnchor), stack.bottomAnchor.constraint(equalTo: bar.bottomAnchor),
            bar.centerXAnchor.constraint(equalTo: centerXAnchor), bar.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -10),
        ])
        setAccessibilityLabel("Match")
    }
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    /// Lies over the frame, wherever the stage puts it.
    func follow() {
        guard let vp = document?.viewport else { return }
        frame = vp.viewFrame.rect
        needsDisplay = true
    }

    private func spot(_ line: [Double], _ end: Int) -> NSPoint {
        NSPoint(x: line[end * 2] * Double(bounds.height) + Double(bounds.width) / 2, y: line[end * 2 + 1] * Double(bounds.height) + Double(bounds.height) / 2)
    }
    private func units(_ e: NSEvent) -> SIMD2<Double> {
        let p = convert(e.locationInWindow, from: nil), h = Double(max(bounds.height, 1))
        return SIMD2((Double(p.x) - Double(bounds.width) / 2) / h, (Double(p.y) - h / 2) / h)
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let m = document?.match else { return }
        for (i, l) in m.lines.enumerated() {
            let color: NSColor = !m.ok ? .systemRed : i < 2 ? .systemGreen : .systemPink
            let path = NSBezierPath()
            path.move(to: spot(l, 0)); path.line(to: spot(l, 1))
            path.lineWidth = 4; NSColor.black.withAlphaComponent(0.45).setStroke(); path.stroke()
            path.lineWidth = 2; color.setStroke(); path.stroke()
            for end in 0 ... 1 {
                let p = spot(l, end), dot = NSBezierPath(ovalIn: NSRect(x: p.x - 7, y: p.y - 7, width: 14, height: 14))
                dot.lineWidth = 2; color.setStroke(); NSColor.black.withAlphaComponent(0.3).setFill(); dot.fill(); dot.stroke()
            }
        }
    }

    override func mouseDown(with e: NSEvent) {
        guard let d = document, let m = d.match, !d.viewHeldForJob else { return }
        let q = units(e), p = convert(e.locationInWindow, from: nil)
        var best: (Double, Int, Int)?
        // an end first (of ends that crowd together, the nearest), then a line's middle
        for (i, l) in m.lines.enumerated() {
            for end in 0 ... 1 {
                let s = spot(l, end), r = Double(hypot(s.x - p.x, s.y - p.y))
                if r <= 14 && r < (best?.0 ?? .infinity) { best = (r, i, end) }
            }
        }
        if best == nil {
            for (i, l) in m.lines.enumerated() {
                let a = spot(l, 0), b = spot(l, 1), dx = b.x - a.x, dy = b.y - a.y
                let t = max(0, min(1, ((p.x - a.x) * dx + (p.y - a.y) * dy) / max(dx * dx + dy * dy, 1)))
                if hypot(a.x + dx * t - p.x, a.y + dy * t - p.y) <= 8 { best = (0, i, 2); break }
            }
        }
        if let (_, i, end) = best { held = (i, end, m.lines[i], q) }
        else { d.matchSeedCamera(); held = (-1, 0, [m.at.x, m.at.y], q) }
    }

    override func mouseDragged(with e: NSEvent) {
        guard let d = document, let h = held else { return }
        let dq = units(e) - h.start
        if h.line < 0 { d.matchMove(to: SIMD2(h.from[0], h.from[1]) + dq); return }
        var l = h.from
        if h.end != 1 { l[0] += dq.x; l[1] += dq.y }
        if h.end != 0 { l[2] += dq.x; l[3] += dq.y }
        d.match?.lines[h.line] = l
        d.matchApply()
    }

    override func mouseUp(with e: NSEvent) { held = nil }

    override func scrollWheel(with e: NSEvent) {
        guard let d = document, let m = d.match, m.camera != nil, !d.viewHeldForJob else { return }
        let dy = Double(e.scrollingDeltaY) * (e.hasPreciseScrollingDeltas ? 1 : 16) * (e.isDirectionInvertedFromDevice ? -1 : 1)
        d.matchSize(m.height * exp(-dy * 0.0012))
    }

    override func magnify(with e: NSEvent) {
        guard let d = document, let m = d.match, m.camera != nil, !d.viewHeldForJob else { return }
        d.matchSize(m.height / max(0.2, 1 + Double(e.magnification)))
    }

    override func keyDown(with e: NSEvent) {
        if e.keyCode == 53 { document?.closePhotoMatch(keep: false) }
        else if e.keyCode == 36 || e.keyCode == 76 { document?.closePhotoMatch(keep: true) }
        else { super.keyDown(with: e) }
    }

    @objc private func toggleInfo() { info.isHidden.toggle() }
    @objc private func resetPressed() { document?.matchReset() }
    @objc private func cancelPressed() { document?.closePhotoMatch(keep: false) }
    @objc private func donePressed() { document?.closePhotoMatch(keep: true) }
}
