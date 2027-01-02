// A rigged glTF model: the skin's joint nodes, its animations and the vertex weights, and the pose a clip puts a mesh in.
// The web edition's rules, in its numerics: samples, joint matrices and posed points are stored as float32 (the web's
// Float32Array scratch), and every sum between those stores is a double (JS numbers), so a pose is the same numbers
// on both. Math.hypot is V8's.
//
// glTF 2.0 skins: a vertex moves by the sum of weight * world(joint) * inverseBind(joint); world(joint) runs through
// every ancestor; the skinned mesh node's own transform is ignored; a normal takes the same blended 3x3 and is
// renormalized. Samplers: LINEAR (a rotation by shortest-path slerp, renormalized), STEP holds the earlier key,
// CUBICSPLINE keeps its value elements and plays as LINEAR. Morph targets (Morph.swift) move a rig's rest pose before
// its skin. A RigClip can also stand for a mesh that only morphs, or for an Alembic mesh (Alembic.swift); both share the
// clock, the rows and the placement. A clip is sampled at
// `Rig.fps`: sample i is time t0 + i/fps, clamped to the clip.
import Foundation

/// Math.hypot as V8 computes it: the largest magnitude scales a Kahan-compensated sum of squares.
@inline(__always) func v8hypot(_ v: Double...) -> Double {
    var mx = 0.0
    for x in v {
        if x.isInfinite { return .infinity }
        if x.isNaN { return .nan }
        mx = max(mx, abs(x))
    }
    if mx == 0 { return 0 }
    var sum = 0.0, comp = 0.0
    for x in v { let n = abs(x) / mx, summand = n * n - comp, pre = sum + summand; comp = (pre - sum) - summand; sum = pre }
    return sum.squareRoot() * mx
}

public struct RigChannel: Sendable {
    public var n: Int
    /// 0 translation, 1 rotation, 2 scale.
    public var path: Int
    public var step: Bool
    public var t: [Float]
    public var v: [Float]
    public init(n: Int, path: Int, step: Bool, t: [Float], v: [Float]) { self.n = n; self.path = path; self.step = step; self.t = t; self.v = v }
}

public struct RigAnim: Sendable {
    public var name: String
    public var t0: Double
    public var dur: Double
    public var ch: [RigChannel]
    public init(name: String, t0: Double, dur: Double, ch: [RigChannel]) { self.name = name; self.t0 = t0; self.dur = dur; self.ch = ch }
}

/// The skin's joint nodes and every ancestor of them, parents before children.
public final class Rig: @unchecked Sendable {
    public static let fps = 30.0
    public var parent: [Int32], T: [Float], R: [Float], S: [Float]
    public var names: [String]
    /// The rig node of each skin joint.
    public var joints: [Int32]
    /// 16 per joint, column-major as glTF stores it.
    public var ibm: [Float]
    public var anims: [RigAnim]
    private var sT: [Float] = [], sR: [Float] = [], sS: [Float] = [], sJ: [Float] = []
    private var sT2: [Float] = [], sR2: [Float] = [], sS2: [Float] = []
    private var sW: [Double] = []
    private var transOnlyCache: Bool?

    public init(parent: [Int32], T: [Float], R: [Float], S: [Float], names: [String], joints: [Int32], ibm: [Float], anims: [RigAnim]) {
        self.parent = parent; self.T = T; self.R = R; self.S = S; self.names = names; self.joints = joints; self.ibm = ibm; self.anims = anims
    }

    /// Samples in a clip of `dur` seconds.
    /// A day: a longer clip is refused where shape keys are read, and counts as a day anywhere else.
    public static let maxSeconds = 86400.0
    public static func clipN(_ dur: Double) -> Int { dur > 0 ? Int((min(dur, maxSeconds) * fps).rounded(.toNearestOrAwayFromZero)) + 1 : 1 }

    /// The clip a rig opens on: one named idle when there is one, else the first.
    public var defaultClip: Int { Self.idleClip(anims.map(\.name)) }

    public static func idleClip(_ names: [String]) -> Int {
        names.firstIndex { n in
            guard n.lowercased().hasPrefix("idle") else { return false }
            let rest = n.dropFirst(4)
            guard let c = rest.first else { return true }
            return !(c.isLetter || c.isNumber || c == "_")
        } ?? 0
    }

    /// True when no animation of the rig turns or resizes a node (only translation channels).
    public var translationOnly: Bool {
        if let c = transOnlyCache { return c }
        let c = anims.allSatisfy { $0.ch.allSatisfy { $0.path == 0 } }
        transOnlyCache = c
        return c
    }

    /// One channel at `time` into out[o...] (3 or 4 floats).
    static func sample(_ c: RigChannel, _ time: Double, _ out: inout [Float], _ o: Int) {
        let t = c.t, v = c.v, w = c.path == 1 ? 4 : 3, last = t.count - 1
        if last < 0 { return }
        if time <= Double(t[0]) || last == 0 { for k in 0 ..< w { out[o + k] = v[k] }; return }
        if time >= Double(t[last]) { for k in 0 ..< w { out[o + k] = v[last * w + k] }; return }
        var lo = 0, hi = last
        while hi - lo > 1 { let m = (lo + hi) >> 1; if Double(t[m]) <= time { lo = m } else { hi = m } }
        let a = lo * w, b = hi * w
        if c.step { for k in 0 ..< w { out[o + k] = v[a + k] }; return }
        let f = (time - Double(t[lo])) / max(1e-12, Double(t[hi]) - Double(t[lo]))
        if w == 3 { for k in 0 ..< 3 { out[o + k] = Float(Double(v[a + k]) + (Double(v[b + k]) - Double(v[a + k])) * f) }; return }
        var bx = Double(v[b]), by = Double(v[b + 1]), bz = Double(v[b + 2]), bw = Double(v[b + 3])
        let ax = Double(v[a]), ay = Double(v[a + 1]), az = Double(v[a + 2]), aw = Double(v[a + 3])
        var d = ax * bx + ay * by + az * bz + aw * bw
        if d < 0 { d = -d; bx = -bx; by = -by; bz = -bz; bw = -bw }   // the short way round
        let s0: Double, s1: Double
        if d > 0.9995 { s0 = 1 - f; s1 = f }
        else { let th = acos(min(1, d)), sn = sin(th); s0 = sin((1 - f) * th) / sn; s1 = sin(f * th) / sn }
        let x = ax * s0 + bx * s1, y = ay * s0 + by * s1, z = az * s0 + bz * s1, q = aw * s0 + bw * s1
        var l = v8hypot(x, y, z, q); if l == 0 { l = 1 }
        out[o] = Float(x / l); out[o + 1] = Float(y / l); out[o + 2] = Float(z / l); out[o + 3] = Float(q / l)
    }

    /// The rig's local joint transforms at `time` seconds into clip `ai` (the rest pose where the clip has no channel).
    private func poseLocal(_ ai: Int, _ time: Double, _ T: inout [Float], _ R: inout [Float], _ S: inout [Float]) {
        T = self.T; R = self.R; S = self.S
        guard ai >= 0, ai < anims.count else { return }
        let a = anims[ai]
        let tm = a.t0 + max(0, min(a.dur, time))
        for c in a.ch {
            if c.path == 0 { Self.sample(c, tm, &T, c.n * 3) } else if c.path == 1 { Self.sample(c, tm, &R, c.n * 4) } else { Self.sample(c, tm, &S, c.n * 3) }
        }
    }

    /// A joint rotation turned toward another by weight `w`, the short way round (both unit length).
    private static func slerpInto(_ R: inout [Float], _ R2: [Float], _ o: Int, _ w: Double) {
        let ax = Double(R[o]), ay = Double(R[o + 1]), az = Double(R[o + 2]), aw = Double(R[o + 3])
        var bx = Double(R2[o]), by = Double(R2[o + 1]), bz = Double(R2[o + 2]), bw = Double(R2[o + 3])
        var d = ax * bx + ay * by + az * bz + aw * bw
        if d < 0 { d = -d; bx = -bx; by = -by; bz = -bz; bw = -bw }
        let s0: Double, s1: Double
        if d > 0.9995 { s0 = 1 - w; s1 = w }
        else { let th = acos(min(1, d)), sn = sin(th); s0 = sin((1 - w) * th) / sn; s1 = sin(w * th) / sn }
        let x = ax * s0 + bx * s1, y = ay * s0 + by * s1, z = az * s0 + bz * s1, q = aw * s0 + bw * s1
        var l = v8hypot(x, y, z, q); if l == 0 { l = 1 }
        R[o] = Float(x / l); R[o + 1] = Float(y / l); R[o + 2] = Float(z / l); R[o + 3] = Float(q / l)
    }

    /// The skinning matrices (3x4 row-major, 12 per joint) of the rig posed by clip `ai` at `time` seconds from its start.
    /// With a second clip `bi` at `tb` and a weight `w` in (0,1], every joint's local translation and scale are lerped and
    /// its rotation slerped from the first pose toward the second before the matrices are built, so the skin is evaluated once.
    func jointMats(_ ai: Int, _ time: Double, _ bi: Int? = nil, _ tb: Double = 0, _ w: Double = 0) -> [Float] {
        let n = parent.count, nJ = joints.count
        if sT.count != n * 3 { sT = [Float](repeating: 0, count: n * 3); sR = [Float](repeating: 0, count: n * 4); sS = [Float](repeating: 0, count: n * 3); sW = [Double](repeating: 0, count: n * 12); sJ = [Float](repeating: 0, count: nJ * 12) }
        poseLocal(ai, time, &sT, &sR, &sS)
        if w > 0, let bi {
            poseLocal(bi, tb, &sT2, &sR2, &sS2)
            for k in 0 ..< n * 3 {
                sT[k] = Float(Double(sT[k]) + (Double(sT2[k]) - Double(sT[k])) * w)
                sS[k] = Float(Double(sS[k]) + (Double(sS2[k]) - Double(sS[k])) * w)
            }
            for i in 0 ..< n { Self.slerpInto(&sR, sR2, i * 4, w) }
        }
        for i in 0 ..< n {
            var x = Double(sR[i * 4]), y = Double(sR[i * 4 + 1]), z = Double(sR[i * 4 + 2]), w = Double(sR[i * 4 + 3])
            var ql = v8hypot(x, y, z, w); if ql == 0 { ql = 1 }
            x /= ql; y /= ql; z /= ql; w /= ql
            let sx = Double(sS[i * 3]), sy = Double(sS[i * 3 + 1]), sz = Double(sS[i * 3 + 2])
            let l00 = (1 - 2 * (y * y + z * z)) * sx, l01 = 2 * (x * y - z * w) * sy, l02 = 2 * (x * z + y * w) * sz, l03 = Double(sT[i * 3])
            let l10 = 2 * (x * y + z * w) * sx, l11 = (1 - 2 * (x * x + z * z)) * sy, l12 = 2 * (y * z - x * w) * sz, l13 = Double(sT[i * 3 + 1])
            let l20 = 2 * (x * z - y * w) * sx, l21 = 2 * (y * z + x * w) * sy, l22 = (1 - 2 * (x * x + y * y)) * sz, l23 = Double(sT[i * 3 + 2])
            let o = i * 12, p = Int(parent[i])
            if p < 0 {
                sW[o] = l00; sW[o + 1] = l01; sW[o + 2] = l02; sW[o + 3] = l03; sW[o + 4] = l10; sW[o + 5] = l11; sW[o + 6] = l12; sW[o + 7] = l13
                sW[o + 8] = l20; sW[o + 9] = l21; sW[o + 10] = l22; sW[o + 11] = l23
            } else {
                let q = p * 12
                for r in 0 ..< 3 {
                    let a0 = sW[q + r * 4], a1 = sW[q + r * 4 + 1], a2 = sW[q + r * 4 + 2], a3 = sW[q + r * 4 + 3]
                    sW[o + r * 4] = a0 * l00 + a1 * l10 + a2 * l20
                    sW[o + r * 4 + 1] = a0 * l01 + a1 * l11 + a2 * l21
                    sW[o + r * 4 + 2] = a0 * l02 + a1 * l12 + a2 * l22
                    sW[o + r * 4 + 3] = a0 * l03 + a1 * l13 + a2 * l23 + a3
                }
            }
        }
        for j in 0 ..< nJ {
            let q = Int(joints[j]) * 12, b = j * 16, o = j * 12
            for r in 0 ..< 3 {
                let a0 = sW[q + r * 4], a1 = sW[q + r * 4 + 1], a2 = sW[q + r * 4 + 2], a3 = sW[q + r * 4 + 3]
                for c in 0 ..< 4 {
                    sJ[o + r * 4 + c] = Float(a0 * Double(ibm[b + c * 4]) + a1 * Double(ibm[b + c * 4 + 1]) + a2 * Double(ibm[b + c * 4 + 2]) + a3 * Double(ibm[b + c * 4 + 3]))
                }
            }
        }
        return sJ
    }

    /// A node matrix (column-major) as translation, rotation, scale; positive scale, a shear is not representable.
    static func decompose(_ m: [Double]) -> (t: [Float], r: [Float], s: [Float]) {
        var sx = v8hypot(m[0], m[1], m[2]); if sx == 0 { sx = 1 }
        var sy = v8hypot(m[4], m[5], m[6]); if sy == 0 { sy = 1 }
        var sz = v8hypot(m[8], m[9], m[10]); if sz == 0 { sz = 1 }
        let r00 = m[0] / sx, r10 = m[1] / sx, r20 = m[2] / sx, r01 = m[4] / sy, r11 = m[5] / sy, r21 = m[6] / sy, r02 = m[8] / sz, r12 = m[9] / sz, r22 = m[10] / sz
        let tr = r00 + r11 + r22
        var x, y, z, w: Double
        if tr > 0 { let s = 0.5 / (tr + 1).squareRoot(); w = 0.25 / s; x = (r21 - r12) * s; y = (r02 - r20) * s; z = (r10 - r01) * s }
        else if r00 > r11 && r00 > r22 { let s = 2 * (1 + r00 - r11 - r22).squareRoot(); w = (r21 - r12) / s; x = 0.25 * s; y = (r01 + r10) / s; z = (r02 + r20) / s }
        else if r11 > r22 { let s = 2 * (1 + r11 - r00 - r22).squareRoot(); w = (r02 - r20) / s; x = (r01 + r10) / s; y = 0.25 * s; z = (r12 + r21) / s }
        else { let s = 2 * (1 + r22 - r00 - r11).squareRoot(); w = (r10 - r01) / s; x = (r02 + r20) / s; y = (r12 + r21) / s; z = 0.25 * s }
        return ([Float(m[12]), Float(m[13]), Float(m[14])], [Float(x), Float(y), Float(z), Float(w)], [Float(sx), Float(sy), Float(sz)])
    }
}

/// The vertex data of one skinned primitive.
public final class RigGeo: @unchecked Sendable {
    public var nV: Int
    public var rest: [Float], restN: [Float]?
    /// Three corners per triangle.
    public var tri: [UInt32]
    /// Four joints and four weights per vertex; weights sum to 1.
    public var jnt: [UInt16], wgt: [Float]
    var P: [Float] = [], N: [Float] = []
    /// Shape keys an animation drives; with them `rest` is the unmoved base.
    public var morph: MorphData?
    /// A mesh that only morphs (no skin): its node's transform, 16 column-major, and the normal matrix, 9.
    public var world: (m: [Double], n: [Double])?

    public init(nV: Int, rest: [Float], restN: [Float]?, tri: [UInt32], jnt: [UInt16], wgt: [Float]) {
        self.nV = nV; self.rest = rest; self.restN = restN; self.tri = tri; self.jnt = jnt; self.wgt = wgt
    }

    /// _rigGeo: P/N VEC3, J/W the first joint and weight sets (any column count), idx nil for an unindexed primitive.
    public static func make(P: [Float], N: [Float]?, J: (data: [Float], ncomp: Int), W: (data: [Float], ncomp: Int), idx: [Int]?) -> RigGeo {
        let nV = P.count / 3
        let rest = Array(P[0 ..< nV * 3]), restN = N.map { Array($0[0 ..< min($0.count, nV * 3)]) }
        let tri: [UInt32] = idx.map { $0.map { UInt32(truncatingIfNeeded: $0) } } ?? (0 ..< (nV - nV % 3)).map { UInt32($0) }
        var jnt = [UInt16](repeating: 0, count: nV * 4), wgt = [Float](repeating: 0, count: nV * 4)
        for v in 0 ..< nV {
            var sum = 0.0
            for k in 0 ..< 4 {
                let wi = v * W.ncomp + k, ji = v * J.ncomp + k
                let w = max(0, k < W.ncomp && wi < W.data.count ? Double(W.data[wi]) : 0)
                wgt[v * 4 + k] = Float(w)
                jnt[v * 4 + k] = k < J.ncomp && ji < J.data.count ? UInt16(exactly: J.data[ji].rounded(.towardZero)) ?? 0 : 0
                sum += w
            }
            if sum > 0 { for k in 0 ..< 4 { wgt[v * 4 + k] = Float(Double(wgt[v * 4 + k]) / sum) } }
            else { wgt[v * 4] = 1; jnt[v * 4] = 0 }   // an unweighted vertex rides the first joint
        }
        return RigGeo(nV: nV, rest: rest, restN: restN, tri: tri, jnt: jnt, wgt: wgt)
    }
}

public struct RigClipInfo: Sendable, Equatable {
    public var name: String
    public var dur: Double
    public var N: Int
    public init(name: String, dur: Double, N: Int) { self.name = name; self.dur = dur; self.N = N }
}

/// One chip of a clip sequence: a clip, how many times it plays (a fraction is allowed; 0 on the last chip repeats it for
/// ever), or `sec` seconds when set (the clip loops inside it), and the seconds it crossfades from the chip before.
public struct SeqItem: Sendable, Equatable {
    public var clip: Int
    public var reps: Double
    public var sec: Double?
    public var blend: Double
    public init(clip: Int, reps: Double = 1, sec: Double? = nil, blend: Double = 0) { self.clip = clip; self.reps = reps; self.sec = sec; self.blend = blend }

    /// _seqClean: nil for fewer than two items; clip indices clamp to the clip count; reps below 0 or not a number read as 1;
    /// blend below 0 reads 0 (at most 30); sec 0 or less reads as repeats mode (at most 3600).
    public static func clean(_ q: [SeqItem]?, clipCount n: Int) -> [SeqItem]? {
        guard let q, q.count >= 2, n > 0 else { return nil }
        return q.map { it in
            var o = SeqItem(clip: max(0, min(n - 1, it.clip)), reps: it.reps.isFinite && it.reps >= 0 ? it.reps : 1,
                            blend: it.blend.isFinite && it.blend > 0 ? min(30, it.blend) : 0)
            if let s = it.sec, s.isFinite, s > 0 { o.sec = min(3600, s) }
            return o
        }
    }
}

/// A sequence laid out on one clock: where each chip starts (seconds), how long it lasts and how far it overlaps the chip before.
public struct SeqLay: Sendable, Equatable {
    public struct Item: Sendable, Equatable {
        public var ci: Int
        /// The clip's real duration (never below one frame).
        public var cd: Double
        public var d: Double
        public var inf: Bool
        public var sec: Bool
        public var b: Double
        public var S: Double
    }
    public var items: [Item]
    public var L: Double
    public var lastInf: Bool
}

/// The pose a sequence time lands on: clip `a` at local time `t`, and while a blend runs clip `b` at `tb` with weight `w`.
public struct SeqPose: Sendable, Equatable {
    public var a: Int
    public var t: Double
    public var b: Int?
    public var tb: Double
    public var w: Double
    public init(a: Int, t: Double, b: Int?, tb: Double, w: Double) { self.a = a; self.t = t; self.b = b; self.tb = tb; self.w = w }
}

/// The retime knobs of a clip; parts of one file share one object, so one clock drives them all.
public final class RigSettings: @unchecked Sendable {
    /// Two or more chips make a sequence; nil is one clip. seq[0].clip is always `clip`.
    public var seq: [SeqItem]?
    public var range: [Int]
    public var speed: Double
    public var offset: Double
    /// "once", "loop" or "stretch".
    public var fit: String
    public var clip: Int
    public init(range: [Int], speed: Double = 1, offset: Double = 0, fit: String = "loop", clip: Int = 0) {
        self.range = range; self.speed = speed; self.offset = offset; self.fit = fit; self.clip = clip
    }
}

/// What an undo step or a queued film holds of a rig's motion: the clock's settings (with any sequence) and the chosen clip.
public struct MotionState: Sendable, Equatable {
    public var range: [Int]
    public var speed: Double, offset: Double
    public var fit: String
    public var clip: Int
    public var seq: [SeqItem]?
    public var cur: Int
    public init(range: [Int], speed: Double, offset: Double, fit: String, clip: Int, seq: [SeqItem]?, cur: Int) {
        self.range = range; self.speed = speed; self.offset = offset; self.fit = fit; self.clip = clip; self.seq = seq; self.cur = cur
    }
    public init(_ s: RigSettings, cur: Int) { self.init(range: s.range, speed: s.speed, offset: s.offset, fit: s.fit, clip: s.clip, seq: s.seq, cur: cur) }
    /// Puts the settings on `s` (the clip count cleans the sequence and the clip choice).
    public func apply(to s: RigSettings, clipCount n: Int) {
        s.range = range; s.speed = speed; s.offset = offset; s.fit = fit
        s.clip = max(0, min(max(0, n - 1), clip))
        s.seq = SeqItem.clean(seq, clipCount: n)
        if let q = s.seq { s.clip = q[0].clip }
    }
}

/// How a rig's frame is placed on the stage: the import's scale and offset, then the edits made on the stage (a 3x4,
/// row-major) applied after it.
public struct RigXform: Sendable, Equatable {
    public var s: Double, cx: Double, cz: Double, by: Double, dx: Double
    public var m: [Double]?
    public init(s: Double, cx: Double, cz: Double, by: Double, dx: Double = 0, m: [Double]? = nil) { self.s = s; self.cx = cx; self.cz = cz; self.by = by; self.dx = dx; self.m = m }
}

/// A rig and the clip it plays: the state a rigged part carries.
public final class RigClip: @unchecked Sendable {
    public var fps: Double
    public var N: Int
    public var cur: Int
    public var clips: [RigClipInfo]
    public let rig: Rig
    public let geo: RigGeo
    public var rigId: String?
    /// An Alembic mesh in place of a skin: its samples are the frames (rig and geo stand empty).
    public let track: AlembicTrack?
    /// Where a morphing part sits in its file: "node/primitive" (and "/k" for a node placed more than once), and its name.
    public var morphPath = "", morphName = ""
    /// Shape keys and no skin.
    public var onlyMorphs: Bool { geo.world != nil }
    /// A deforming translation-only rig takes smooth normals from its posed triangles; false (a gate's red run) leaves
    /// the file's normals unturned.
    nonisolated(unsafe) public static var smoothTranslationOnlyNormals = true

    public init(rig: Rig, geo: RigGeo, cur: Int, rigId: String?) {
        let clips = rig.anims.map { RigClipInfo(name: $0.name, dur: $0.dur, N: Rig.clipN($0.dur)) }
        let c = max(0, min(clips.count - 1, cur))
        self.rig = rig; self.geo = geo; self.clips = clips; self.cur = clips.isEmpty ? 0 : c; self.N = clips.isEmpty ? 1 : clips[c].N
        self.fps = Rig.fps; self.rigId = rigId; track = nil
    }

    /// A mesh that only morphs.
    public init(morphing geo: RigGeo, clips: [RigClipInfo], cur: Int, rigId: String?) {
        let c = max(0, min(clips.count - 1, cur))
        rig = Rig(parent: [], T: [], R: [], S: [], names: [], joints: [], ibm: [], anims: [])
        self.geo = geo; self.clips = clips; self.cur = clips.isEmpty ? 0 : c; N = clips.isEmpty ? 1 : clips[c].N
        fps = Rig.fps; self.rigId = rigId; track = nil
    }

    /// This clip's shape keys, choice and place in the file on a rig read from elsewhere (a scene file's skin record).
    public func wearing(rig: Rig, rigId: String?) -> RigClip {
        let c = RigClip(rig: rig, geo: geo, cur: cur, rigId: rigId)
        c.morphPath = morphPath; c.morphName = morphName
        return c
    }

    /// A part's own clip over the same mesh, for a second part or a second window.
    public func copy() -> RigClip {
        let c = onlyMorphs ? RigClip(morphing: geo, clips: clips, cur: cur, rigId: rigId) : RigClip(rig: rig, geo: geo, cur: cur, rigId: rigId)
        c.morphPath = morphPath; c.morphName = morphName
        return c
    }

    private func morphWeights(_ mo: MorphData, _ time: Double, _ pose: SeqPose?) -> [Double] {
        guard let p = pose else { return mo.weights(cur, time) }
        var w = mo.weights(p.a, p.t)
        if p.w > 0, let b = p.b { let u = mo.weights(b, p.tb); for k in w.indices { w[k] += (u[k] - w[k]) * p.w } }
        return w
    }

    /// The flat points and normals of a part that only morphs, placed by its node, in file space.
    private func morphedAt(_ time: Double, _ pose: SeqPose?, _ morph: MorphData, _ world: (m: [Double], n: [Double]), base: Bool) -> (pos: [Float], nrm: [Float]) {
        let g = geo, M = base ? (P: g.rest, N: g.restN) : morph.apply(morphWeights(morph, time, pose), g.rest, g.restN)
        let m = world.m, q = world.n
        var P = [Float](repeating: 0, count: g.nV * 3), Nn = M.N != nil ? [Float](repeating: 0, count: g.nV * 3) : []
        for v in 0 ..< g.nV {
            let x = Double(M.P[v * 3]), y = Double(M.P[v * 3 + 1]), z = Double(M.P[v * 3 + 2])
            P[v * 3] = Float(m[0] * x + m[4] * y + m[8] * z + m[12]); P[v * 3 + 1] = Float(m[1] * x + m[5] * y + m[9] * z + m[13]); P[v * 3 + 2] = Float(m[2] * x + m[6] * y + m[10] * z + m[14])
            if let XN = M.N {
                let a = Double(XN[v * 3]), b = Double(XN[v * 3 + 1]), c = Double(XN[v * 3 + 2])
                let nx = q[0] * a + q[3] * b + q[6] * c, ny = q[1] * a + q[4] * b + q[7] * c, nz = q[2] * a + q[5] * b + q[8] * c
                var l = v8hypot(nx, ny, nz); if l == 0 { l = 1 }
                Nn[v * 3] = Float(nx / l); Nn[v * 3 + 1] = Float(ny / l); Nn[v * 3 + 2] = Float(nz / l)
            }
        }
        let nC = g.tri.count
        var pos = [Float](repeating: 0, count: nC * 3), nrm = M.N != nil ? [Float](repeating: 0, count: nC * 3) : []
        for c in 0 ..< nC {
            let v = Int(g.tri[c]) * 3, o = c * 3
            pos[o] = P[v]; pos[o + 1] = P[v + 1]; pos[o + 2] = P[v + 2]
            if M.N != nil { nrm[o] = Nn[v]; nrm[o + 1] = Nn[v + 1]; nrm[o + 2] = Nn[v + 2] }
        }
        return (pos, M.N != nil ? nrm : Self.flatNormals(pos))
    }

    public init(track: AlembicTrack, name: String, rigId: String?) {
        let m = track.mesh
        rig = Rig(parent: [], T: [], R: [], S: [], names: [], joints: [], ibm: [], anims: [])
        geo = RigGeo(nV: 0, rest: [], restN: nil, tri: [], jnt: [], wgt: [])
        self.track = track; self.rigId = rigId; fps = m.fps; N = m.N; cur = 0
        clips = [RigClipInfo(name: name, dur: Double(max(0, m.N - 1)) / m.fps, N: m.N)]
    }

    public func choose(_ ci: Int) {
        guard !clips.isEmpty else { return }
        cur = max(0, min(clips.count - 1, ci)); N = clips[cur].N
    }

    // MARK: clip sequences

    /// _seqLay: nil unless the settings hold two or more chips. Item i starts at S(i) = S(i-1) + d(i-1) - b(i); a blend never
    /// exceeds the chip before it less its own blend-in, nor the chip it leads into.
    public func seqLay(_ s: RigSettings?) -> SeqLay? {
        guard track == nil, let q = s?.seq, q.count >= 2, !clips.isEmpty else { return nil }
        let f = fps != 0 ? fps : Rig.fps
        var items: [SeqLay.Item] = []
        for (i, it) in q.enumerated() {
            let ci = max(0, min(clips.count - 1, it.clip)), cd = max(1 / f, clips[ci].dur)
            let sec = (it.sec ?? 0) > 0, inf = !sec && i == q.count - 1 && it.reps == 0
            let d = sec ? it.sec! : inf ? cd : (it.reps > 0 ? it.reps : 1) * cd
            var b = 0.0, S = 0.0
            if let p = items.last { b = max(0, min(it.blend > 0 ? it.blend : 0, p.d - p.b, d)); S = p.S + p.d - b }
            items.append(SeqLay.Item(ci: ci, cd: cd, d: d, inf: inf, sec: sec, b: b, S: S))
        }
        let last = items[items.count - 1]
        return SeqLay(items: items, L: last.S + last.d, lastInf: last.inf)
    }

    /// The local clip time (seconds) of a chip `x` seconds after it starts.
    static func seqLocal(_ o: SeqLay.Item, _ x: Double) -> Double {
        if !(x > 0) { return 0 }
        if !o.inf && x >= o.d - 1e-9 {
            let m = o.d.truncatingRemainder(dividingBy: o.cd)
            return (m < 1e-9 || o.cd - m < 1e-9) ? o.cd : m
        }
        return x.truncatingRemainder(dividingBy: o.cd)
    }

    /// _seqPoseAt: the pose `t` seconds along the sequence.
    public static func seqPose(_ lay: SeqLay, _ t0: Double) -> SeqPose {
        let t = max(0, t0), it = lay.items
        var i = 0
        for k in 1 ..< it.count where it[k].S <= t { i = k }
        let o = it[i]
        if i > 0, o.b > 0, t < o.S + o.b {
            let p = it[i - 1]
            return SeqPose(a: p.ci, t: seqLocal(p, t - p.S), b: o.ci, tb: seqLocal(o, t - o.S), w: (t - o.S) / o.b)
        }
        return SeqPose(a: o.ci, t: seqLocal(o, t - o.S), b: nil, tb: 0, w: 0)
    }

    /// _seqTimeAt: the sequence time (seconds) a film position `pShot` lands on, by the row's Fit, Speed and Offset.
    public static func seqTime(_ lay: SeqLay, _ s: RigSettings, pShot: Double, shotDuration: Double) -> Double {
        let shot = max(1e-6, shotDuration > 0 ? shotDuration : 8), fit = s.fit.isEmpty ? "once" : s.fit
        if fit == "stretch" { return min(pShot * lay.L, lay.L - 1e-7) }
        let t = (pShot * shot - s.offset) * (s.speed != 0 ? s.speed : 1)
        if t < 0 { return 0 }
        return (fit == "loop" && !lay.lastInf && lay.L > 0) ? t.truncatingRemainder(dividingBy: lay.L) : t
    }

    /// _rigMeshAt: the flat per-triangle points and normals of the part at a (possibly fractional) sample index, in file
    /// space. `skin: false` leaves the rest pose (a gate's red switch).
    public func meshAt(_ fIdx: Double, skin: Bool = true, pose: SeqPose? = nil) -> (pos: [Float], nrm: [Float]) {
        if let track { return track.mesh.frame(fIdx, blend: track.blend) }
        let g = geo, nV = g.nV, tri = g.tri, nC = tri.count
        let at = max(0, min(Double(N - 1), fIdx)) / (fps != 0 ? fps : Rig.fps)
        if let world = g.world, let morph = g.morph { return morphedAt(at, pose, morph, world, base: !skin) }
        if g.P.count != nV * 3 { g.P = [Float](repeating: 0, count: nV * 3); g.N = [Float](repeating: 0, count: nV * 3) }
        var X = g.rest, XN = g.restN
        if let mo = g.morph { let M = mo.apply(morphWeights(mo, at, pose), g.rest, g.restN); X = M.P; XN = M.N }
        let jn = g.jnt, wt = g.wgt
        let time = max(0, min(Double(N - 1), fIdx)) / (fps != 0 ? fps : Rig.fps)
        if !skin { g.P = X; if let XN { g.N = XN } }
        else {
            let J = pose.map { rig.jointMats($0.a, $0.t, $0.b, $0.tb, $0.w) } ?? rig.jointMats(cur, time)
            var bent = false   // a vertex whose joints are displaced by different amounts: the pose is a deformation, not a rigid move
            for v in 0 ..< nV {
                var m0 = 0.0, m1 = 0.0, m2 = 0.0, m3 = 0.0, m4 = 0.0, m5 = 0.0, m6 = 0.0, m7 = 0.0, m8 = 0.0, m9 = 0.0, m10 = 0.0, m11 = 0.0
                for k in 0 ..< 4 {
                    let w = Double(wt[v * 4 + k]); if w == 0 { continue }
                    let o = Int(jn[v * 4 + k]) * 12
                    m0 += w * Double(J[o]); m1 += w * Double(J[o + 1]); m2 += w * Double(J[o + 2]); m3 += w * Double(J[o + 3])
                    m4 += w * Double(J[o + 4]); m5 += w * Double(J[o + 5]); m6 += w * Double(J[o + 6]); m7 += w * Double(J[o + 7])
                    m8 += w * Double(J[o + 8]); m9 += w * Double(J[o + 9]); m10 += w * Double(J[o + 10]); m11 += w * Double(J[o + 11])
                }
                if !bent && wt[v * 4 + 1] > 0 {
                    let o0 = Int(jn[v * 4]) * 12, o1 = Int(jn[v * 4 + 1]) * 12
                    if abs(Double(J[o0 + 3]) - Double(J[o1 + 3])) + abs(Double(J[o0 + 7]) - Double(J[o1 + 7])) + abs(Double(J[o0 + 11]) - Double(J[o1 + 11])) > 1e-9 { bent = true }
                }
                let x = Double(X[v * 3]), y = Double(X[v * 3 + 1]), z = Double(X[v * 3 + 2])
                g.P[v * 3] = Float(m0 * x + m1 * y + m2 * z + m3); g.P[v * 3 + 1] = Float(m4 * x + m5 * y + m6 * z + m7); g.P[v * 3 + 2] = Float(m8 * x + m9 * y + m10 * z + m11)
                if let XN {
                    let a = Double(XN[v * 3]), b = Double(XN[v * 3 + 1]), c = Double(XN[v * 3 + 2])
                    let nx = m0 * a + m1 * b + m2 * c, ny = m4 * a + m5 * b + m6 * c, nz = m8 * a + m9 * b + m10 * c
                    var l = v8hypot(nx, ny, nz); if l == 0 { l = 1 }
                    g.N[v * 3] = Float(nx / l); g.N[v * 3 + 1] = Float(ny / l); g.N[v * 3 + 2] = Float(nz / l)
                }
            }
            // A rig that only moves joints (no turn or resize channel) deforms by displacing them, and the blended 3x3 of a
            // pure translation is the identity, so the file's normals would never follow the shape. Such a deforming pose
            // takes smooth normals from the posed triangles (area weighted) instead.
            if bent, let XN, rig.translationOnly, Self.smoothTranslationOnlyNormals {
                for i in 0 ..< g.N.count { g.N[i] = 0 }
                var c = 0
                while c + 2 < nC {
                    let a = Int(tri[c]) * 3, b = Int(tri[c + 1]) * 3, d = Int(tri[c + 2]) * 3
                    let ux = Double(g.P[b]) - Double(g.P[a]), uy = Double(g.P[b + 1]) - Double(g.P[a + 1]), uz = Double(g.P[b + 2]) - Double(g.P[a + 2])
                    let vx = Double(g.P[d]) - Double(g.P[a]), vy = Double(g.P[d + 1]) - Double(g.P[a + 1]), vz = Double(g.P[d + 2]) - Double(g.P[a + 2])
                    let fx = uy * vz - uz * vy, fy = uz * vx - ux * vz, fz = ux * vy - uy * vx
                    for q in [a, b, d] { g.N[q] = Float(Double(g.N[q]) + fx); g.N[q + 1] = Float(Double(g.N[q + 1]) + fy); g.N[q + 2] = Float(Double(g.N[q + 2]) + fz) }
                    c += 3
                }
                for v in 0 ..< nV {
                    let nx = Double(g.N[v * 3]), ny = Double(g.N[v * 3 + 1]), nz = Double(g.N[v * 3 + 2])
                    let l = v8hypot(nx, ny, nz)
                    if l > 0 { g.N[v * 3] = Float(nx / l); g.N[v * 3 + 1] = Float(ny / l); g.N[v * 3 + 2] = Float(nz / l) }
                    else { g.N[v * 3] = XN[v * 3]; g.N[v * 3 + 1] = XN[v * 3 + 1]; g.N[v * 3 + 2] = XN[v * 3 + 2] }
                }
            }
        }
        var pos = [Float](repeating: 0, count: nC * 3)
        var nrm = XN != nil ? [Float](repeating: 0, count: nC * 3) : []
        for c in 0 ..< nC {
            let v = Int(tri[c]) * 3, o = c * 3
            pos[o] = g.P[v]; pos[o + 1] = g.P[v + 1]; pos[o + 2] = g.P[v + 2]
            if XN != nil { nrm[o] = g.N[v]; nrm[o + 1] = g.N[v + 1]; nrm[o + 2] = g.N[v + 2] }
        }
        return (pos, XN != nil ? nrm : Self.flatNormals(pos))
    }

    /// flatNormals: each triangle's face normal on its three corners.
    public static func flatNormals(_ pos: [Float]) -> [Float] {
        var n = [Float](repeating: 0, count: pos.count)
        var i = 0
        while i + 8 < pos.count {
            let ux = Double(pos[i + 3]) - Double(pos[i]), uy = Double(pos[i + 4]) - Double(pos[i + 1]), uz = Double(pos[i + 5]) - Double(pos[i + 2])
            let vx = Double(pos[i + 6]) - Double(pos[i]), vy = Double(pos[i + 7]) - Double(pos[i + 1]), vz = Double(pos[i + 8]) - Double(pos[i + 2])
            var nx = uy * vz - uz * vy, ny = uz * vx - ux * vz, nz = ux * vy - uy * vx
            var l = v8hypot(nx, ny, nz); if l == 0 { l = 1 }
            nx /= l; ny /= l; nz /= l
            for v in 0 ..< 3 { n[i + v * 3] = Float(nx); n[i + v * 3 + 1] = Float(ny); n[i + v * 3 + 2] = Float(nz) }
            i += 9
        }
        return n
    }

    /// _clipApplyXform: the import's scale and offset onto a frame's points.
    public static func applyXform(_ pos: inout [Float], _ xf: RigXform?) {
        guard let xf else { return }
        var i = 0
        while i + 2 < pos.count {
            pos[i] = Float((Double(pos[i]) - xf.cx) * xf.s + xf.dx); pos[i + 1] = Float((Double(pos[i + 1]) - xf.by) * xf.s); pos[i + 2] = Float((Double(pos[i + 2]) - xf.cz) * xf.s)
            i += 3
        }
    }

    /// _rigApplyEdit: the stage edits (a 3x4, row-major) onto points, and normals by the inverse transpose.
    public static func applyEdit(_ pos: inout [Float], _ nrm: inout [Float], _ m: [Double]) {
        let a = m[0], b = m[1], c = m[2], d = m[4], e = m[5], f = m[6], g = m[8], h = m[9], k = m[10]
        var det = a * (e * k - f * h) - b * (d * k - f * g) + c * (d * h - e * g); if det == 0 { det = 1 }
        let n0 = (e * k - f * h) / det, n1 = -(d * k - f * g) / det, n2 = (d * h - e * g) / det
        let n3 = -(b * k - c * h) / det, n4 = (a * k - c * g) / det, n5 = -(a * h - b * g) / det
        let n6 = (b * f - c * e) / det, n7 = -(a * f - c * d) / det, n8 = (a * e - b * d) / det
        var i = 0
        while i + 2 < pos.count {
            let x = Double(pos[i]), y = Double(pos[i + 1]), z = Double(pos[i + 2])
            pos[i] = Float(a * x + b * y + c * z + m[3]); pos[i + 1] = Float(d * x + e * y + f * z + m[7]); pos[i + 2] = Float(g * x + h * y + k * z + m[11])
            if i + 2 < nrm.count {
                let u = Double(nrm[i]), v = Double(nrm[i + 1]), w = Double(nrm[i + 2])
                let nx = n0 * u + n1 * v + n2 * w, ny = n3 * u + n4 * v + n5 * w, nz = n6 * u + n7 * v + n8 * w
                var l = v8hypot(nx, ny, nz); if l == 0 { l = 1 }
                nrm[i] = Float(nx / l); nrm[i + 1] = Float(ny / l); nrm[i + 2] = Float(nz / l)
            }
            i += 3
        }
    }

    /// _clipMeshAt for a rig: the frame at `fIdx`, placed.
    /// With sequence `seq` settings, `fIdx` is the sequence time in frames at the clip rate and the pose is that time's chip or blend.
    public func placedMesh(_ fIdx: Double, _ xf: RigXform?, skin: Bool = true, seq: RigSettings? = nil) -> (pos: [Float], nrm: [Float]) {
        var (p, n) = seqLay(seq).map { lay in meshAt(0, skin: skin, pose: Self.seqPose(lay, fIdx / (fps != 0 ? fps : Rig.fps))) } ?? meshAt(fIdx, skin: skin)
        Self.applyXform(&p, xf)
        if let m = xf?.m { Self.applyEdit(&p, &n, m) }
        return (p, n)
    }

    /// _clipSampleIndexAt: the sample index (fractional) the shot's own progress `pShot` (0...1 over `shotDuration`
    /// seconds) puts a clip at, under range, speed, offset and fit.
    public func sampleIndex(_ s: RigSettings, pShot: Double, shotDuration: Double) -> Double {
        if let lay = seqLay(s) { return Self.seqTime(lay, s, pShot: pShot, shotDuration: shotDuration) * (fps != 0 ? fps : Rig.fps) }
        let r0 = max(0, min(N - 1, s.range[0])), r1 = max(0, min(N - 1, s.range[1]))
        let rangeCount = max(1, r1 - r0)
        let tSec = pShot * max(1e-6, shotDuration > 0 ? shotDuration : 8)
        if s.fit == "stretch" { return Double(r0) + pShot * Double(rangeCount) }
        let fp = fps != 0 ? fps : 24
        let rawIdx = (tSec - s.offset) * (s.speed != 0 ? s.speed : 1) * fp
        if s.fit == "loop" {
            let m = Double(rangeCount + 1)
            let wrapped = (rawIdx.truncatingRemainder(dividingBy: m) + m).truncatingRemainder(dividingBy: m)
            return Double(r0) + wrapped
        }
        if rawIdx < 0 { return Double(r0) }
        if rawIdx > Double(rangeCount) { return Double(r0 + rangeCount) }
        return Double(r0) + rawIdx
    }

    /// The sample ▶ Play shows `elapsed` seconds in: the chosen range looped at the clip's rate times speed.
    public func playIndex(_ s: RigSettings, elapsed: Double) -> Double {
        if let lay = seqLay(s) {
            var ts = elapsed * (s.speed != 0 ? s.speed : 1)
            if !lay.lastInf && lay.L > 0 { ts = ts.truncatingRemainder(dividingBy: lay.L) }
            return ts * (fps != 0 ? fps : Rig.fps)
        }
        let r0 = s.range[0], r1 = s.range[1]
        let raw = elapsed * fps * (s.speed != 0 ? s.speed : 1)
        return r1 > r0 ? Double(r0) + raw.truncatingRemainder(dividingBy: Double(r1 - r0)) : Double(r0)
    }
}

/// Where one motion plays along a film of `dur` seconds, by the rules `RigClip.sampleIndex` poses it by: Stretch spans the
/// whole film; Once plays from Offset for the trimmed length and then holds; Loop plays from Offset and wraps every `period`.
public struct MotionSpan: Sendable, Equatable {
    public var fit: String
    public var dur: Double
    public var start = 0.0, end: Double
    /// Seconds ranges where the first or last sample holds.
    public var hold: [[Double]] = []
    /// Times a loop starts over.
    public var ticks: [Double] = []
    /// The trimmed range at the clip's rate and Speed, played once.
    public var len: Double
    public var period = 0.0

    /// One chip of a sequence along the film: its span, the seconds it crossfades in from the chip before, and whether it
    /// repeats for ever (it then runs to the film's end).
    public struct Chip: Sendable, Equatable {
        public var i: Int, clip: Int
        public var name: String
        public var start: Double, end: Double, blend: Double
        public var inf: Bool
    }
    /// One span per chip when the row plays a sequence.
    public var chips: [Chip] = []

    /// `ignoreOffset` is a gate's red run (the bar drawn from 0 whatever Offset says). With `seq` (the row's layout) and the
    /// clips' `names`, the row is a sequence: Speed scales the whole timeline, Stretch fits one pass to the film, and the
    /// last chip repeating for ever runs to the film's end.
    public init(_ s: RigSettings, fps: Double, dur: Double, ignoreOffset: Bool = false, seq: SeqLay? = nil, names: [String] = []) {
        fit = s.fit.isEmpty ? "once" : s.fit
        self.dur = dur; end = dur
        if let lay = seq {
            let off = (fit == "stretch" || ignoreOffset) ? 0 : max(0, s.offset), spd = s.speed != 0 ? s.speed : 1
            let k = fit == "stretch" ? dur / lay.L : 1 / spd
            let total = lay.L * k
            len = total
            period = fit == "loop" && !lay.lastInf ? total : 0
            for (i, o) in lay.items.enumerated() {
                let a = off + o.S * k, b = o.inf && fit != "stretch" ? dur : off + (o.S + o.d) * k
                chips.append(Chip(i: i, clip: o.ci, name: o.ci < names.count ? names[o.ci] : "", start: min(dur, a), end: min(dur, max(a, b)), blend: o.b * k, inf: o.inf))
            }
            if fit == "stretch" { return }
            start = min(off, dur)
            if start > 0 { hold.append([0, start]) }
            if fit == "once" {
                end = lay.lastInf ? dur : min(dur, off + total)
                if end < dur { hold.append([end, dur]) }
            } else if !lay.lastInf {
                var t = off + total
                while t < dur - 1e-9 { ticks.append(t); t += total }
            }
            return
        }
        let off = ignoreOffset ? 0 : max(0, s.offset), spd = s.speed != 0 ? s.speed : 1, f = fps != 0 ? fps : 24
        let rc = Double(max(1, s.range[1] - s.range[0]))
        len = rc / (f * spd)
        let per = (rc + 1) / (f * spd)
        if fit == "loop" { period = per }
        if fit == "stretch" { return }
        start = min(off, dur)
        if start > 0 { hold.append([0, start]) }
        if fit == "once" {
            end = min(dur, off + len)
            if end < dur { hold.append([end, dur]) }
        } else {
            var t = off + per
            while t < dur - 1e-9 { ticks.append(t); t += per }
        }
    }
}
