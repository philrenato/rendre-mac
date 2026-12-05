// The render camera's world matrix as three.js r160 derives it: OrbitControls.update() (spherical round
// trip, target clampLength, polar clamp) then Object3D.lookAt -> Quaternion.setFromRotationMatrix ->
// Matrix4.compose. All Double, as JS numbers; the uniform packer rounds to Float32 afterwards.
import Foundation

struct CameraBasis {
    var position: SIMD3<Double>
    var target: SIMD3<Double>
    /// Column-major 4x4, matrixWorld.elements.
    var e: [Double] = Array(repeating: 0, count: 16)

    static func length(_ v: SIMD3<Double>) -> Double { (v.x * v.x + v.y * v.y + v.z * v.z).squareRoot() }
    /// Vector3.normalize: multiply by 1/(length || 1).
    static func normalize(_ v: SIMD3<Double>) -> SIMD3<Double> {
        let l = length(v); let s = 1 / (l != 0 ? l : 1)
        return SIMD3(v.x * s, v.y * s, v.z * s)
    }
    static func cross(_ a: SIMD3<Double>, _ b: SIMD3<Double>) -> SIMD3<Double> {
        SIMD3(a.y * b.z - a.z * b.y, a.z * b.x - a.x * b.z, a.x * b.y - a.y * b.x)
    }

    /// One OrbitControls.update() at rest (no pending rotate/pan/zoom), up = +Y.
    mutating func orbitUpdate(maxPolar: Double, minDistance: Double = 0.06, maxDistance: Double = 24) {
        let off = position - target
        var radius = Self.length(off)
        var theta = 0.0, phi = 0.0
        if radius != 0 {
            theta = atan2(off.x, off.z)
            phi = acos(max(-1, min(1, off.y / radius)))
        }
        phi = max(0, min(maxPolar, phi))
        let eps = 0.000001
        phi = max(eps, min(Double.pi - eps, phi))
        // target.clampLength(0, Infinity)
        let tl = Self.length(target)
        let inv = 1 / (tl != 0 ? tl : 1)
        let keep = max(0, min(Double.infinity, tl))
        target = SIMD3(target.x * inv * keep, target.y * inv * keep, target.z * inv * keep)
        radius = max(minDistance, min(maxDistance, radius * 1))
        let sinPhiRadius = sin(phi) * radius
        let o = SIMD3(sinPhiRadius * sin(theta), cos(phi) * radius, sinPhiRadius * cos(theta))
        position = target + o
    }

    /// Object3D.lookAt for a camera, then matrixWorld = compose(position, quaternion, 1).
    mutating func lookAtAndCompose() {
        var z = position - target
        if z.x * z.x + z.y * z.y + z.z * z.z == 0 { z.z = 1 }
        z = Self.normalize(z)
        let up = SIMD3<Double>(0, 1, 0)
        var x = Self.cross(up, z)
        if x.x * x.x + x.y * x.y + x.z * x.z == 0 {
            z.z += 0.0001
            z = Self.normalize(z)
            x = Self.cross(up, z)
        }
        x = Self.normalize(x)
        let y = Self.cross(z, x)
        let m11 = x.x, m12 = y.x, m13 = z.x
        let m21 = x.y, m22 = y.y, m23 = z.y
        let m31 = x.z, m32 = y.z, m33 = z.z
        let trace = m11 + m22 + m33
        var qx = 0.0, qy = 0.0, qz = 0.0, qw = 1.0
        if trace > 0 {
            let s = 0.5 / (trace + 1.0).squareRoot()
            qw = 0.25 / s; qx = (m32 - m23) * s; qy = (m13 - m31) * s; qz = (m21 - m12) * s
        } else if m11 > m22 && m11 > m33 {
            let s = 2.0 * (1.0 + m11 - m22 - m33).squareRoot()
            qw = (m32 - m23) / s; qx = 0.25 * s; qy = (m12 + m21) / s; qz = (m13 + m31) / s
        } else if m22 > m33 {
            let s = 2.0 * (1.0 + m22 - m11 - m33).squareRoot()
            qw = (m13 - m31) / s; qx = (m12 + m21) / s; qy = 0.25 * s; qz = (m23 + m32) / s
        } else {
            let s = 2.0 * (1.0 + m33 - m11 - m22).squareRoot()
            qw = (m21 - m12) / s; qx = (m13 + m31) / s; qy = (m23 + m32) / s; qz = 0.25 * s
        }
        let x2 = qx + qx, y2 = qy + qy, z2 = qz + qz
        let xx = qx * x2, xy = qx * y2, xz = qx * z2
        let yy = qy * y2, yz = qy * z2, zz = qz * z2
        let wx = qw * x2, wy = qw * y2, wz = qw * z2
        e = [(1 - (yy + zz)), (xy + wz), (xz - wy), 0,
             (xy - wz), (1 - (xx + zz)), (yz + wx), 0,
             (xz + wy), (yz - wx), (1 - (xx + yy)), 0,
             position.x, position.y, position.z, 1]
    }

    /// rtCamFloorGuard's polar limit (the camera is never lifted here: a saved pose above the floor).
    static func floorMaxPolar(position: SIMD3<Double>, target: SIMD3<Double>, groundY: Double) -> Double {
        let floor = groundY + 0.02
        let d = position - target
        var r = length(d); if r == 0 { r = 1 }
        return min(Double.pi / 2, acos(max(-1, min(1, (floor - target.y) / r))))
    }

    /// The pose a loaded scene settles to: rtApplySceneLook's update, then the live loop's update +
    /// floor guard each frame until the pose stops changing. The saved distance is honoured: past the orbit's
    /// limits they widen around it (rtOrbitLimits: 1.25 x out, 0.8 x in), so no distance clamp applies on load.
    static func settled(position p: SIMD3<Double>, target t: SIMD3<Double>, groundY: Double, frames: Int = 64) -> CameraBasis {
        var c = CameraBasis(position: p, target: t)
        var maxPolar = Double.pi / 2
        let d = length(p - t)
        let lo = d > 0 && d < 0.06 ? d * 0.8 : 0.06, hi = d > 24 ? d * 1.25 : 24
        c.orbitUpdate(maxPolar: maxPolar, minDistance: lo, maxDistance: hi)
        for _ in 0..<frames {
            let before = (c.position, c.target)
            c.orbitUpdate(maxPolar: maxPolar, minDistance: lo, maxDistance: hi)
            maxPolar = floorMaxPolar(position: c.position, target: c.target, groundY: groundY)
            if before.0 == c.position && before.1 == c.target { break }
        }
        c.lookAtAndCompose()
        return c
    }
}
