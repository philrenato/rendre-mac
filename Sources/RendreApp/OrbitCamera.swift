import Foundation
import simd
import RendreDoc

/// The render camera, moved the way the web's rtOrbit moves it (three.js OrbitControls with
/// rotateSpeed 0.9, minDistance 0.06, maxDistance 24, up +Y, no tumbling under the floor):
/// orbit = spherical theta/phi about the target, pan = target and camera together in the screen
/// plane at the target's depth, zoom = exponential dolly along the sight line. rtCamFloorGuard keeps
/// the eye at groundY + 0.02 or above: a camera below is lifted together with its target, and phi
/// is limited to the angle that still clears the floor at the current radius.
struct OrbitCamera: Equatable {
    var position: SIMD3<Double>
    var target: SIMD3<Double>
    var fovDegrees: Double
    var groundY: Double
    /// Lens shift in frame heights (+x frames to the right, +y up): the image plane moves, the camera does not turn.
    var shift: SIMD2<Double> = .zero
    /// A turn about the sight line in degrees (a dutch angle); 0 for every camera a person moves. Set only by an
    /// animation's camera track.
    var roll = 0.0

    static let rotateSpeed = 0.9, minDistance = 0.06, maxDistance = 24.0, floorEps = 0.02

    var floorY: Double { groundY + Self.floorEps }
    var distance: Double { simd_length(position - target) }

    /// Camera basis as Object3D.lookAt builds it: z = normalize(position − target), x = up × z, y = z × x.
    var basis: (right: SIMD3<Double>, up: SIMD3<Double>, forward: SIMD3<Double>) {
        var z = position - target
        if simd_length_squared(z) == 0 { z = SIMD3(0, 0, 1) }
        z = simd_normalize(z)
        var x = simd_cross(SIMD3<Double>(0, 1, 0), z)
        if simd_length_squared(x) == 0 { z.z += 0.0001; z = simd_normalize(z); x = simd_cross(SIMD3<Double>(0, 1, 0), z) }
        x = simd_normalize(x)
        let y = simd_cross(z, x)
        if roll == 0 { return (x, y, -z) }
        let c = cos(roll * Double.pi / 180), s = sin(roll * Double.pi / 180)
        return (x * c + y * s, y * c - x * s, -z)
    }

    /// The shift as an offset of the frustum's center at unit depth along right and up: shift · 2·tan(fov/2), from the
    /// camera's own field of view, so a still's narrower framing keeps the same picture the safe box shows.
    var shiftTan: SIMD2<Double> { shift * (2 * tan(fovDegrees * Double.pi / 360)) }

    static let shiftRange = 3.0

    /// Estimate Vertical Shift: the eye stays, the sight line levels (the target moves to eye height above or below
    /// itself) and the vertical shift puts the old target back at the frame's center, so world verticals draw vertical.
    /// Nil when the camera looks straight down or up.
    func straightened() -> OrbitCamera? {
        let h = SIMD2(target.x - position.x, target.z - position.z), d = simd_length(h)
        guard d > 1e-6 else { return nil }
        var c = self
        c.target = SIMD3(target.x, position.y, target.z)
        let s = (target.y - position.y) / d / (2 * tan(fovDegrees * Double.pi / 360))
        c.shift.y = max(-Self.shiftRange, min(Self.shiftRange, RendreCamera.round4(s)))
        return c
    }

    /// Preferences › Camera may go below the floor (prefs.camBelowFloor): the orbit and pan pass under the ground.
    nonisolated(unsafe) static var belowFloor = false

    mutating func floorGuard() -> Double {
        if Self.belowFloor { return Double.pi - 1e-4 }
        if position.y < floorY - 1e-6 { let lift = floorY - position.y; position.y += lift; target.y += lift }
        let r = max(distance, 1e-9)
        return min(Double.pi / 2, acos(max(-1, min(1, (floorY - target.y) / r))))
    }

    /// dx, dy in points; `height` = viewport height in points (OrbitControls scales by clientHeight).
    mutating func orbit(dx: Double, dy: Double, height: Double) {
        let maxPolar = floorGuard()
        let off = position - target
        let r = max(simd_length(off), 1e-9)
        var theta = atan2(off.x, off.z)
        var phi = acos(max(-1, min(1, off.y / r)))
        theta -= 2 * Double.pi * dx / height * Self.rotateSpeed
        phi -= 2 * Double.pi * dy / height * Self.rotateSpeed
        let eps = 1e-4
        phi = max(eps, min(maxPolar - eps, phi))
        position = target + SIMD3(r * sin(phi) * sin(theta), r * cos(phi), r * sin(phi) * cos(theta))
    }

    /// OrbitControls' autoRotate: the eye turns `angle` radians about the target's vertical (rotateLeft).
    mutating func spin(_ angle: Double) {
        let off = position - target
        let c = cos(angle), s = sin(angle)
        position = target + SIMD3(off.x * c - off.z * s, off.y, off.x * s + off.z * c)
    }

    /// rtPanView: content follows the hand (drag right moves the scene right).
    mutating func pan(dx: Double, dy: Double, height: Double) {
        let k = 2 * max(distance, 1e-9) * tan(fovDegrees * Double.pi / 360) / height
        let b = basis
        let d = b.right * (-dx * k) + b.up * (dy * k)
        position += d; target += d
        _ = floorGuard()
    }

    /// rtOrbitLimits: the distance limits follow the product's bounding radius r (24 and 0.06 for anything
    /// torch-sized, 30 and 0.08 radii past that); a held distance past them widens them to 1.25 x it, or in to 0.8 x it.
    static func limits(subjectRadius r: Double, held: Double = 0) -> (lo: Double, hi: Double) {
        let lo = min(minDistance, r > 0 ? 0.08 * r : minDistance), hi = max(maxDistance, 30 * r)
        return (held > 0 && held < lo ? held * 0.8 : lo, held > hi ? held * 1.25 : hi)
    }

    /// The held distance after the camera is at `d`: a camera set from data (a scene, a look, a shot) past the limits
    /// is held there, so the first zoom does not snap. A gesture stays inside the limits, so it never sets one; the
    /// tolerance keeps a zoom that stopped at a widened limit from widening it again.
    static func held(_ held: Double, distance d: Double, subjectRadius r: Double) -> Double {
        let (lo, hi) = limits(subjectRadius: r, held: held)
        return d > 0 && (d > hi * (1 + 1e-9) || d < lo * (1 - 1e-9)) ? d : held
    }

    /// Multiplies the distance by `factor` (< 1 moves in), inside `limits`.
    mutating func dolly(_ factor: Double, subjectRadius r: Double = 0, held: Double = 0) {
        let off = position - target
        let (lo, hi) = Self.limits(subjectRadius: r, held: held)
        let d = max(lo, min(hi, max(simd_length(off), 1e-9) * factor))
        position = target + simd_normalize(off) * d
        // a shorter radius along a shallow sight line can put the eye under the floor: re-solve phi
        let maxPolar = floorGuard()
        let r = distance
        let o = position - target
        var phi = acos(max(-1, min(1, o.y / r)))
        if phi > maxPolar { phi = maxPolar; let theta = atan2(o.x, o.z)
            position = target + SIMD3(r * sin(phi) * sin(theta), r * cos(phi), r * sin(phi) * cos(theta)) }
    }
}

extension Document {
    /// A cam record's `shift`: [x, y] in frame heights, 4 decimals (RendreCamera.shift); absent or malformed is zero.
    static func shiftJSON(_ s: SIMD2<Double>) -> JSON { .array([.num(RendreCamera.round4(s.x)), .num(RendreCamera.round4(s.y))]) }
    static func shift(fromJSON j: JSON?) -> SIMD2<Double> {
        guard let a = j?.doubles, a.count == 2, a[0].isFinite, a[1].isFinite else { return .zero }
        return SIMD2(a[0], a[1])
    }
}
