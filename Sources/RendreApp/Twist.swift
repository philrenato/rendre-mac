import AppKit
import RendreShared

/// Two fingers turned on the trackpad turn the studio (the web's two-finger twist). The gesture starts as the
/// camera's (pinch, pan); once the fingers have turned `threshold` degrees without spreading past `zoomLimit` it is
/// the studio's until it ends, and the camera goes back to where the fingers found it.
struct TwistGesture {
    static let threshold = 8.0, zoomLimit = 0.12
    /// The turn so far in NSEvent's degrees (up is counterclockwise), and the turn when it was taken.
    var sum = 0.0, base = 0.0
    var zoom = 1.0
    var taken = false
    let camera: OrbitCamera?
    /// The recognizers (pinch, rotate) still down.
    var down: Set<Int> = []
    /// The studio's turn to add, in degrees: clockwise on the pad turns it up, which from above is clockwise.
    var turn: Double { Document.mutated("twistBackwards") ? sum - base : base - sum }
}

extension Viewport {
    static let pinchGesture = 0, rotateGesture = 1

    /// One step of either recognizer; false while the gesture is still the camera's, so a pinch goes on to zoom.
    @discardableResult
    func twistStep(rotation: Double, magnification: Double, kind: Int, phase: NSEvent.Phase) -> Bool {
        var g = twist ?? TwistGesture(camera: camera)
        if phase.contains(.began) { g.down.insert(kind) }
        g.sum += rotation
        g.zoom *= max(0.2, 1 + magnification)
        if !g.taken, abs(g.sum) >= (Document.mutated("twistNoDeadZone") ? 0.001 : TwistGesture.threshold),
           abs(g.zoom - 1) <= TwistGesture.zoomLimit, onTwistTake?() == true {
            g.taken = true
            g.base = Document.mutated("twistNoDeadZone") ? 0 : g.sum < 0 ? -TwistGesture.threshold : TwistGesture.threshold
            if let c = g.camera, c != camera { camera = c }
        }
        let ended = !phase.intersection([.ended, .cancelled]).isEmpty
        if ended { g.down.remove(kind) }
        let over = ended && g.down.isEmpty
        if g.taken { onTwist?(g.turn, over) }
        twist = over ? nil : g
        return g.taken
    }
}
