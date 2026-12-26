import AppKit
import simd
import RendreScene

/// The Light Rig on the stage, only while its fold is open and nothing renders (the web's #rtRigLay): each light's rim,
/// a dashed line to what it points at and, on the picked light, a ring to drag for its size (the Size slider's own
/// value). Drawn over the picture, never in it.
final class RigOverlayView: NSView {
    weak var doc: Document?

    /// One light as drawn, in view points.
    struct Shape {
        var rim: [NSPoint?]
        var at: [NSPoint]
        var center: NSPoint?
    }

    /// The ring under a drag: the light, its radius when pressed, the center and the pointer's distance from it.
    private var drag: (i: Int, r0: Double, d0: Double, center: NSPoint)?

    var shown: Bool {
        guard let d = doc, let ed = d.envDrawer, !ed.isHidden, ed.rig.open else { return false }
        return !d.lights.isEmpty && !d.jobRunning
    }

    /// The picked light's index; nil with none or the whole rig picked.
    private var picked: Int? { if case .one(let i)? = doc?.lightPick { return i }; return nil }

    func shape(_ i: Int) -> Shape? {
        guard let d = doc, let vp = d.viewport, let r = vp.renderer, let cam = vp.camera, i < d.lights.count else { return nil }
        let l = d.lights[i], b = r.lightBounds
        let pos = LightRig.shownPos(l, b, floorY: d.lightFloorY), radius = LightRig.diskRadius(l, b)
        let at = LightRig.target(l, from: pos, b, aims: r.aimPoints)
        let n = simd_length(at - pos) > 0 ? simd_normalize(at - pos) : SIMD3<Double>(0, -1, 0)
        var u = abs(n.y) < 0.99 ? SIMD3(n.z, 0, -n.x) : SIMD3(0, -n.z, n.y)
        u = simd_normalize(u)
        let w = simd_cross(n, u)
        let rim = (0 ..< 64).map { k -> NSPoint? in
            let a = Double(k) / 32 * .pi
            return vp.viewPoint(pos + (u * cos(a) + w * sin(a)) * radius)
        }
        // a line that passes behind the camera is cut where it does
        var p = pos, q = at
        let f = cam.basis.forward, near = 1e-3
        let zp = simd_dot(p - cam.position, f), zq = simd_dot(q - cam.position, f)
        var line: [NSPoint] = []
        if zp >= near || zq >= near {
            if zp < near { p += (q - p) * ((near - zp) / (zq - zp)) * 1.0001 }
            if zq < near { q += (p - q) * ((near - zq) / (zp - zq)) * 1.0001 }
            if let a = vp.viewPoint(p), let c = vp.viewPoint(q) { line = [a, c] }
        }
        return Shape(rim: rim, at: line, center: vp.viewPoint(pos))
    }

    override func draw(_ dirty: NSRect) {
        guard shown, let d = doc, let vp = d.viewport else { return }
        let dark = vp.safeBoxEdgeGray < 0.5
        let line = dark ? NSColor.white.withAlphaComponent(0.62) : NSColor(srgbRed: 24 / 255, green: 26 / 255, blue: 34 / 255, alpha: 0.62)
        let halo = dark ? NSColor.black.withAlphaComponent(0.35) : NSColor.white.withAlphaComponent(0.4)
        var all = false
        if case .all? = d.lightPick { all = true }
        let order = d.lights.indices.sorted { a, _ in a != picked }
        for i in order {
            guard let s = shape(i) else { continue }
            let l = d.lights[i], sel = all || picked == i
            let fade = sel ? 1 : l.on ? 0.6 : 0.3
            let rim = NSBezierPath()
            var pen = false
            for k in 0 ... s.rim.count {
                guard let p = s.rim[k % s.rim.count] else { pen = false; continue }
                if pen { rim.line(to: p) } else { rim.move(to: p); pen = true }
            }
            rim.lineJoinStyle = .round
            NSColor(srgbRed: l.color[0], green: l.color[1], blue: l.color[2], alpha: 0.12 * fade).setFill()
            rim.fill()
            halo.withAlphaComponent(halo.alphaComponent * fade).setStroke()
            rim.lineWidth = sel ? 4 : 2.5; rim.stroke()
            (sel ? NSColor.controlAccentColor : line.withAlphaComponent(line.alphaComponent * fade)).setStroke()
            rim.lineWidth = sel ? 2 : 1; rim.stroke()
            guard s.at.count == 2 else { continue }
            let dash = NSBezierPath()
            dash.move(to: s.at[0]); dash.line(to: s.at[1])
            dash.setLineDash([5, 5], count: 2, phase: 0)
            (sel ? NSColor.controlAccentColor : line.withAlphaComponent(line.alphaComponent * fade)).setStroke()
            dash.stroke()
        }
        if let k = knob {
            let dot = NSBezierPath(ovalIn: NSRect(x: k.x - 5.5, y: k.y - 5.5, width: 11, height: 11))
            NSColor.controlAccentColor.setFill(); dot.fill()
            NSColor.white.setStroke(); dot.lineWidth = 1.5; dot.stroke()
        }
    }

    /// The picked light's ring, when it is all in front of the camera.
    var ring: [NSPoint]? {
        guard shown, let i = picked, let s = shape(i) else { return nil }
        let r = s.rim.compactMap { $0 }
        return r.count == s.rim.count ? r : nil
    }

    /// The grip: the point of the ring nearest the picture's middle that no panel covers.
    var knob: NSPoint? {
        guard let vp = doc?.viewport, let r = ring else { return nil }
        let m = vp.safeBoxMiddle
        return r.sorted { hypot($0.x - m.x, $0.y - m.y) < hypot($1.x - m.x, $1.y - m.y) }.first { p in
            drag != nil || vp.hitTest(vp.superview?.convert(p, from: vp) ?? p).map { $0 === vp || $0 === self } == true
        }
    }

    private func ringDistance(_ p: NSPoint) -> Double {
        guard let r = ring else { return .infinity }
        var best = Double.infinity
        for k in r.indices {
            let a = r[k], b = r[(k + 1) % r.count], dx = b.x - a.x, dy = b.y - a.y
            let t = max(0, min(1, ((p.x - a.x) * dx + (p.y - a.y) * dy) / max(dx * dx + dy * dy, 1e-9)))
            best = min(best, Double(hypot(a.x + dx * t - p.x, a.y + dy * t - p.y)))
        }
        return best
    }

    /// Only the ring takes the pointer; everywhere else is the stage's.
    override func hitTest(_ point: NSPoint) -> NSView? {
        guard let d = doc, d.aimArmed == nil, !d.focusArmed, !d.highlightArmed else { return nil }
        let p = superview.map { convert(point, from: $0) } ?? point
        return drag != nil || ringDistance(p) <= 9 ? self : nil
    }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override var acceptsFirstResponder: Bool { true }

    override func mouseDown(with e: NSEvent) {
        guard let d = doc, let i = picked, let c = shape(i)?.center else { return }
        let p = convert(e.locationInWindow, from: nil)
        drag = (i, d.lights[i].radius, max(6, Double(hypot(p.x - c.x, p.y - c.y))), c)
        window?.makeFirstResponder(self)
    }

    private func put(_ radius: Double, final: Bool) {
        guard let d = doc, let g = drag, g.i < d.lights.count, !Document.mutated("ringIgnored") else { return }
        var l = d.lights[g.i]
        l.radius = radius
        d.lightEdited(g.i, l, trace: true, final: final)
        needsDisplay = true
    }

    private func radius(_ e: NSEvent) -> Double {
        guard let g = drag else { return 0 }
        let p = convert(e.locationInWindow, from: nil)
        let r = g.r0 * Double(hypot(p.x - g.center.x, p.y - g.center.y)) / g.d0
        return (max(0.02, min(1.5, r)) * 100).rounded() / 100
    }

    override func mouseDragged(with e: NSEvent) { if drag != nil { put(radius(e), final: false) } }
    override func mouseUp(with e: NSEvent) {
        guard drag != nil else { return }
        put(radius(e), final: true)
        drag = nil
        window?.makeFirstResponder(doc?.viewport)
    }

    /// Esc while the ring is held puts the size back.
    override func keyDown(with e: NSEvent) {
        guard e.keyCode == 53, let g = drag else { super.keyDown(with: e); return }
        put(g.r0, final: true)
        drag = nil
        window?.makeFirstResponder(doc?.viewport)
    }
}
