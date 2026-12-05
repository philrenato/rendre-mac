// [11] LABELS (the web's rtLabelPack): pictures projected onto parts, many per part, each with its own projection
// and finish. A part's labels are its .rendre record's `labels`; the scene's `labels` are labels on no part; the
// pictures are the scene's `labelImages`, one data URL per hash. The trace reads the count and six vec4 a label
// from the uniform at b13 and every picture from one atlas at t11.
import Foundation
import simd
import RendreDoc

public struct Label: Equatable, Sendable {
    public enum Projection: String, CaseIterable, Sendable { case planar, cylindrical, uv, box }
    public enum Finish: String, CaseIterable, Sendable { case printed, foil, etched, embossed }

    /// The picture's hash in `labelImages`, and the name shown in PARTS.
    public var img: String
    public var name: String
    public var proj: Projection = .planar
    public var finish: Finish = .printed
    /// The surface point the label centers on; its normal and up; right = up × normal unless the record says.
    public var center: SIMD3<Double>
    public var normal: SIMD3<Double>
    public var up: SIMD3<Double>
    public var right: SIMD3<Double>?
    /// Cylindrical: a point on the wrap's axis (along `up`), and the wrap's angle (size / radius when absent).
    public var axis: SIMD3<Double>?
    public var arc: Double?
    /// UV: the center in the mesh's own coordinates.
    public var uv: SIMD2<Double>?
    /// Width in scene units (uv: in UV units); height = size · aspect; span: the part's size the Size % reads against.
    public var size: Double
    public var aspect: Double = 1
    public var span: Double = 1
    /// Degrees, counterclockwise on the surface.
    public var rot: Double = 0
    public var opacity: Double = 1
    /// How far along the normal a planar or box label reaches, in its larger side; 0 is through the whole part.
    public var depth: Double = 1
    public var hidden = false
    /// A glow: 0 is none; above it the picture also lights the surface, as a backlit screen does, by this strength.
    public var emissive: Double = 0
    /// Drawn as a screen: this many texels across the label (0: smooth), sampled nearest, and an RGB subpixel stripe mask over
    /// them (0...1) that shows only where a texel spans more than a few pixels of the picture.
    public var pixels = 0
    public var stripe = 0.0
    /// The picture cropped to the circle inscribed in its rectangle.
    public var round = false
    /// A video behind the picture: `img` stays the still the file shows where the video is not (an app without video,
    /// a file that is not there).
    public var video: LabelVideo?
    /// Three corners of the part's mesh (indices into its file-order corner list) and where they were when the label's
    /// frame was set: the label rides whatever has moved them since (the gumball, Settle, an explode). Nil: the label
    /// stays where it is in the scene.
    public var anchor: LabelAnchor?

    public init(img: String, name: String, center: SIMD3<Double>, normal: SIMD3<Double>, up: SIMD3<Double>, size: Double) {
        self.img = img; self.name = name; self.center = center; self.normal = normal; self.up = up; self.size = size
    }

    public var rightAxis: SIMD3<Double> {
        if let r = right { return r }
        let c = simd_cross(up, normal)
        return simd_length(c) > 1e-12 ? simd_normalize(c) : SIMD3(1, 0, 0)
    }
    public var height: Double { size * (aspect > 0 ? aspect : 1) }

    static func v3(_ j: JSON?) -> SIMD3<Double>? {
        guard let d = j?.doubles, d.count >= 3, d[0].isFinite, d[1].isFinite, d[2].isFinite else { return nil }
        return SIMD3(d[0], d[1], d[2])
    }

    /// A record as either edition writes it; nil without a picture, a center or a frame.
    public init?(json j: JSON?) {
        guard let o = j?.object, let img = o["img"]?.string, !img.isEmpty, let c = Self.v3(o["center"]), let u = Self.v3(o["up"]) else { return nil }
        let r = Self.v3(o["right"])
        let n = Self.v3(o["normal"]) ?? r.map { simd_cross($0, u) } ?? SIMD3(0, 0, 1)
        self.init(img: img, name: o["name"]?.string ?? "label", center: c, normal: n, up: u, size: 1)
        right = r
        proj = o["proj"]?.string.flatMap(Projection.init(rawValue:)) ?? .planar
        finish = o["finish"]?.string.flatMap(Finish.init(rawValue:)) ?? .printed
        axis = Self.v3(o["axis"])
        arc = o["arc"]?.double.flatMap { $0 > 0 && $0.isFinite ? $0 : nil }
        if let t = o["uv"]?.doubles, t.count >= 2 { uv = SIMD2(t[0], t[1]) }
        func pos(_ k: String, _ d: Double) -> Double { o[k]?.double.flatMap { $0 > 0 && $0.isFinite ? $0 : nil } ?? d }
        size = pos("size", 0.1); aspect = pos("aspect", 1); span = pos("span", 1)
        rot = o["rot"]?.double.flatMap { $0.isFinite ? max(-180, min(180, $0)) : nil } ?? 0
        opacity = o["opacity"]?.double.flatMap { $0.isFinite ? max(0, min(1, $0)) : nil } ?? 1
        depth = o["depth"]?.double.flatMap { $0 >= 0 && $0.isFinite ? $0 : nil } ?? 1
        hidden = o["hidden"]?.bool == true
        emissive = o["emissive"]?.double.flatMap { $0 > 0 && $0.isFinite ? min($0, 50) : nil } ?? 0
        round = o["round"]?.bool == true
        pixels = o["pixels"]?.double.flatMap { $0 >= 1 && $0.isFinite ? min(4095, $0.rounded()) : nil }.map { Int($0) } ?? 0
        stripe = o["stripe"]?.double.flatMap { $0 > 0 && $0.isFinite ? min(1, $0) : nil } ?? 0
        video = LabelVideo(json: o["video"])
        anchor = LabelAnchor(json: o["anchor"])
    }

    public var json: JSON {
        func a(_ v: SIMD3<Double>) -> JSON { .array([.num(v.x), .num(v.y), .num(v.z)]) }
        var o = JSONObject()
        o["img"] = .string(img); o["name"] = .string(name); o["proj"] = .string(proj.rawValue); o["finish"] = .string(finish.rawValue)
        o["center"] = a(center); o["normal"] = a(normal); o["up"] = a(up)
        if let r = right { o["right"] = a(r) }
        if let x = axis { o["axis"] = a(x) }
        if let x = arc { o["arc"] = .num(x) }
        if let t = uv { o["uv"] = .array([.num(t.x), .num(t.y)]) }
        o["size"] = .num(size); o["aspect"] = .num(aspect); o["span"] = .num(span); o["rot"] = .num(rot)
        o["opacity"] = .num(opacity); o["depth"] = .num(depth)
        if hidden { o["hidden"] = .bool(true) }
        if emissive > 0 { o["emissive"] = .num(emissive) }
        if round { o["round"] = .bool(true) }
        if pixels > 0 { o["pixels"] = .num(Double(pixels)) }
        if stripe > 0 { o["stripe"] = .num(stripe) }
        if let v = video { o["video"] = v.json }
        if let a = anchor { o["anchor"] = a.json }
        return .object(o)
    }

    /// The label where its part now is: its frame carried by the affine that takes the anchor corners from where they
    /// were to `now` (their positions now, in anchor order); itself when they have not moved or it has no anchor.
    public func moved(to now: [SIMD3<Double>]?) -> Label {
        guard let a = anchor, let now, now.count == 3, now != a.at, let (A, t) = LabelAnchor.affine(from: a.at, to: now) else { return self }
        var L = self
        func pt(_ v: SIMD3<Double>) -> SIMD3<Double> { A * v + t }
        func dir(_ v: SIMD3<Double>) -> SIMD3<Double> { let w = A * v; return simd_length(w) > 1e-12 ? simd_normalize(w) : v }
        let r0 = rightAxis, ar = simd_length(A * r0), au = simd_length(A * up)
        L.center = pt(center); L.axis = axis.map(pt)
        L.right = dir(r0); L.up = dir(up); L.normal = dir(normal)
        if ar > 1e-12 && proj != .uv { L.size = size * ar; L.aspect = aspect * au / ar; L.span = span * ar }
        L.anchor = LabelAnchor(corners: a.corners, at: now)
        return L
    }

    /// The label's outline in scene space (a closed polygon): the picture's rectangle under its rotation, bent around
    /// the axis for cylindrical; uv has none.
    public var outline: [SIMD3<Double>]? {
        guard proj != .uv else { return nil }
        let W = size, H = height, rr = rot * .pi / 180, c = cos(rr), s = sin(rr)
        let r = rightAxis, w = simd_cross(up, r)
        let corners: [SIMD2<Double>] = [[-0.5, -0.5], [0.5, -0.5], [0.5, 0.5], [-0.5, 0.5]]
        let n = proj == .cylindrical ? 24 : 1
        let ax = axis ?? center
        var rad = 1.0, wrap = 1.0
        if proj == .cylindrical {
            let d = center - ax, rv = d - up * simd_dot(d, up)
            rad = max(simd_length(rv), 1e-6); wrap = arc ?? W / rad
        }
        var out: [SIMD3<Double>] = []
        for k in 0 ..< 4 {
            let a = corners[k], b = corners[(k + 1) % 4]
            for j in 0 ..< n {
                let t = Double(j) / Double(n), q = a + (b - a) * t
                let xp = q.x * W, yp = q.y * H, x = xp * c - yp * s, y = xp * s + yp * c
                if proj == .cylindrical {
                    let ang = x / W * wrap
                    out.append(ax + up * y + (r * cos(ang) + w * sin(ang)) * rad)
                } else { out.append(center + r * x + up * y) }
            }
        }
        return out
    }

    /// The space the label can land in, as points: its outline swept along the normal by its reach (planar; `whole`
    /// stands for a reach of 0, through the whole part), or from near the axis to twice the radius (cylindrical). A
    /// label's pixels sit inside these points' projection.
    public func volume(whole: Double) -> [SIMD3<Double>]? {
        guard let o = outline else { return nil }
        if proj == .cylindrical {
            let ax = axis ?? center
            return o.flatMap { p -> [SIMD3<Double>] in
                let d = p - ax, along = up * simd_dot(d, up), rad = d - along
                return [ax + along + rad * 0.05, ax + along + rad * 2]
            }
        }
        let reach = depth == 0 ? whole : depth * max(size, height), n = simd_normalize(simd_cross(rightAxis, up))
        return o.flatMap { [$0 + n * reach, $0 - n * reach] }
    }

    /// A file's single scene decal (the 16 floats the web's _decalWrite packed) as one label: printed, at the same
    /// projection, so it renders as it did. `onPart` is false when the part it named is gone: a planar label on none.
    public static func fromDecal(_ dd: JSONObject?, partCount: Int, groundPart: Int) -> (label: Label, part: Int)? {
        guard let dd, dd["on"]?.bool == true, let img = dd["img"]?.string, !img.isEmpty, let ps = dd["params"]?.doubles, ps.count == 16 else { return nil }
        let f = ps.map { Double(Float($0)) }
        let cyl = f[1] > 0.5
        let right = SIMD3(f[8], f[9], f[10]), up = SIMD3(f[12], f[13], f[14]), origin = SIMD3(f[4], f[5], f[6])
        let flatN: SIMD3<Double> = { let c = simd_cross(right, up); return simd_length(c) > 1e-12 ? simd_normalize(c) : SIMD3(0, 0, 1) }()
        var L = Label(img: LabelImages.hash(img), name: dd["name"]?.string ?? "decal", center: origin, normal: cyl ? right : flatN, up: up, size: f[7])
        L.proj = cyl ? .cylindrical : .planar
        L.right = right
        L.aspect = f[7] != 0 ? f[11] / f[7] : 1
        L.span = dd["baseSpan"]?.double.flatMap { $0 > 0 ? $0 : nil } ?? 1
        L.opacity = f[3]; L.depth = 0
        if cyl { L.axis = origin; L.arc = Double(Float(6.28318530718)) }
        let pi = Int(clamping: f[2].rounded(), in: Int(Int32.min) ... Int(Int32.max)) ?? 0
        let part = pi - 1
        guard part >= 0, part < partCount, part != groundPart else {
            L.proj = .planar; L.axis = nil; L.arc = nil; L.normal = flatN
            return (L, -1)
        }
        return (L, part)
    }
}

/// The scene's label pictures by hash: each data URL as saved and its rgba8 pixels (straight alpha, as getImageData).
public struct LabelImages: Equatable, Sendable {
    public struct Picture: Equatable, Sendable { public var data: String; public var px: [UInt8]; public var w: Int; public var h: Int }
    public private(set) var byHash: [String: Picture] = [:]
    public init() {}

    /// FNV-1a over the data URL's bytes: 'i' and eight hex digits (_rtLabelHash).
    public static func hash(_ dataURL: String) -> String {
        var h: UInt32 = 0x811c_9dc5
        for b in dataURL.utf8 { h ^= UInt32(b); h = h &* 16_777_619 }
        let s = String(h, radix: 16)
        return "i" + String(repeating: "0", count: max(0, 8 - s.count)) + s
    }

    /// The picture a data URL holds, kept by hash; nil when it does not decode.
    @discardableResult
    public mutating func add(_ dataURL: String) -> String? {
        let h = Self.hash(dataURL)
        if byHash[h] != nil { return h }
        guard let d = TextureLibrary.bytes(dataURL: dataURL), let p = TextureLibrary.rgba(d) else { return nil }
        byHash[h] = Picture(data: dataURL, px: p.px, w: p.w, h: p.h)
        return h
    }
    public subscript(_ h: String) -> Picture? { byHash[h] }
    /// A picture under a key of its own (a video's frame, a cropped copy): not a scene picture, never saved.
    mutating func put(_ key: String, _ p: Picture) { byHash[key] = p }

    /// The scene's `labelImages`, each decoded.
    public mutating func restore(_ j: JSON?) {
        for (_, v) in j?.object?.entries ?? [] { if let s = v.string { add(s) } }
    }

    /// `labelImages` for these labels' pictures, once each.
    public func json(for labels: [Label]) -> JSON? {
        var o = JSONObject()
        for L in labels where o[L.img] == nil { if let p = byHash[L.img] { o[L.img] = .string(p.data) } }
        return o.count > 0 ? .object(o) : nil
    }
}

public enum LabelPack {
    public static let maxLabels = 32
    /// The b13 uniform: the count (and three pads), then six vec4 a label.
    public static let floatCount = 4 + maxLabels * 24
    public struct Packed: Sendable {
        public var params: [Float]
        public var atlas: [UInt8]
        public var width: Int, height: Int
        /// The pictures the atlas holds, in order: an unchanged key needs no new atlas.
        public var key: String
    }

    /// The drawn labels in order: each part's in its list (parts in index order, the floor's none), then those on no
    /// part; hidden ones and ones whose picture is missing left out; at most maxLabels.
    public static func drawn(parts: [[Label]], world: [Label], images: LabelImages, groundPart: Int) -> [(label: Label, part: Int)] {
        var out: [(Label, Int)] = []
        for (pi, ls) in parts.enumerated() where pi != groundPart { for L in ls where !L.hidden && images[L.img] != nil { out.append((L, pi)) } }
        for L in world where !L.hidden && images[L.img] != nil { out.append((L, -1)) }
        return Array(out.prefix(maxLabels))
    }

    /// Every picture used, in one atlas: a single picture is the atlas as it is; more go on shelves, tallest first,
    /// 2 texels apart.
    public static func atlas(_ hashes: [String], images: LabelImages, limit: Int = 8192) -> (px: [UInt8], w: Int, h: Int, rects: [String: SIMD4<Float>]) {
        let ims = hashes.compactMap { images[$0] }
        guard ims.count == hashes.count, !ims.isEmpty else { return ([0, 0, 0, 0], 1, 1, [:]) }
        if ims.count == 1 { return (ims[0].px, ims[0].w, ims[0].h, [hashes[0]: SIMD4(0, 0, 1, 1)]) }
        let pad = 2
        let order = ims.indices.sorted { ims[$0].h > ims[$1].h || (ims[$0].h == ims[$1].h && $0 < $1) }
        var area = 0, maxW = 0
        for m in ims { area += (m.w + pad) * (m.h + pad); maxW = max(maxW, m.w) }
        let AW = min(limit, max(maxW, 1 << Int(ceil(log2(sqrt(Double(area)))))))
        var x = 0, y = 0, rowH = 0, at = [(Int, Int)](repeating: (0, 0), count: ims.count)
        for i in order {
            let m = ims[i]
            if x > 0 && x + m.w > AW { x = 0; y += rowH + pad; rowH = 0 }
            at[i] = (x, y); x += m.w + pad; rowH = max(rowH, m.h)
        }
        let AH = min(limit, y + rowH)
        var px = [UInt8](repeating: 0, count: AW * AH * 4), rects: [String: SIMD4<Float>] = [:]
        for (i, m) in ims.enumerated() {
            let (ox, oy) = at[i]
            guard oy + m.h <= AH, ox + m.w <= AW else { continue }
            for r in 0 ..< m.h {
                px.replaceSubrange(((oy + r) * AW + ox) * 4 ..< ((oy + r) * AW + ox + m.w) * 4, with: m.px[(r * m.w * 4) ..< ((r + 1) * m.w * 4)])
            }
            rects[hashes[i]] = SIMD4(Float(Double(ox) / Double(AW)), Float(Double(oy) / Double(AH)),
                                     Float(Double(ox + m.w) / Double(AW)), Float(Double(oy + m.h) / Double(AH)))
        }
        return (px, AW, AH, rects)
    }

    /// One label's six vec4 (the shader's r0…r5) at p[o].
    static func record(_ p: inout [Float], _ o: Int, _ L: Label, part: Int, rect: SIMD4<Float>, outside: Bool, glow: Bool = true, mutate: Set<String> = []) {
        let proj = Label.Projection.allCases.firstIndex(of: L.proj) ?? 0, fin = Label.Finish.allCases.firstIndex(of: L.finish) ?? 0
        let W = L.size > 0 ? L.size : 0.1, H = W * (L.aspect > 0 ? L.aspect : 1)
        let r = L.rightAxis, up = L.up
        let org: SIMD3<Double> = L.proj == .cylindrical ? (L.axis ?? L.center) : L.proj == .uv ? SIMD3(L.uv?.x ?? 0.5, L.uv?.y ?? 0.5, 0) : L.center
        var arc = 0.0
        if L.proj == .cylindrical {
            if let a = L.arc { arc = a } else { let d = L.center - org, rv = d - up * simd_dot(d, up); arc = W / max(simd_length(rv), 1e-6) }
        }
        let rr = L.rot * .pi / 180
        let texels = mutate.contains("labelPixelsIgnored") ? 0 : L.pixels, tenths = mutate.contains("labelStripeIgnored") ? 0 : Int((L.stripe * 10).rounded())
        let v: [Double] = [Double(proj), Double(part + 1), L.opacity + 2 * Double(texels), Double(fin + 4 * tenths),
                           org.x, org.y, org.z, outside ? 2 * W : W,
                           r.x, r.y, r.z, H,
                           up.x, up.y, up.z, arc,
                           Double(rect.x), Double(rect.y), Double(rect.z), Double(rect.w),
                           rr != 0 ? cos(rr) : 1, rr != 0 ? sin(rr) : 0, L.depth == 0 ? 0 : L.depth * max(W, H), glow ? L.emissive : 0]
        for (i, x) in v.enumerated() { p[o + i] = Float(x) }
    }

    /// The b13 uniform and the t11 atlas for these labels, at scene time `time` (a video label shows its frame at that
    /// time). `previous` keeps its atlas when the pictures are the same.
    /// Reds: `overwritesFirst` writes every label into the first slot (one drawn); `outside` packs each width doubled;
    /// `mutate` names a red of the video labels: videoFrameOffByOne, videoFrameDrifts, labelRoundIgnored, labelEmissiveIgnored,
    /// videoMissingDrops.
    public static func pack(parts: [[Label]], world: [Label], images: LabelImages, groundPart: Int, previous: Packed? = nil,
                            overwritesFirst: Bool = false, outside: Bool = false, videos: LabelVideos? = nil, time: Double = 0,
                            mutate: Set<String> = []) -> Packed {
        var list = drawn(parts: parts, world: world, images: images, groundPart: groundPart)
        if mutate.contains("videoMissingDrops") { list = list.filter { $0.label.video == nil || videos?.has($0.label.video!.src) == true } }
        var pics = images
        var keys: [String] = [], hs: [String] = []
        for e in list {
            var key = e.label.img
            let L = e.label
            if L.video != nil || (L.round && !mutate.contains("labelRoundIgnored")) {
                if let d = LabelVideos.derive(L, images: images, videos: videos, time: time, mutate: mutate) { key = d.key; pics.put(key, d.pic) }
            }
            keys.append(key)
            if !hs.contains(key) { hs.append(key) }
        }
        let key = hs.joined(separator: ",")
        let at = atlas(hs, images: pics)
        var p = [Float](repeating: 0, count: floatCount)
        for (i, e) in list.enumerated() {
            guard let rect = at.rects[keys[i]] else { continue }
            record(&p, 4 + (overwritesFirst ? 0 : i) * 24, e.label, part: e.part, rect: rect, outside: outside, glow: !mutate.contains("labelEmissiveIgnored"), mutate: mutate)
        }
        p[0] = Float(overwritesFirst ? min(1, list.count) : list.count)
        if let prev = previous, prev.key == key { return Packed(params: p, atlas: prev.atlas, width: prev.width, height: prev.height, key: key) }
        return Packed(params: p, atlas: at.px, width: at.w, height: at.h, key: key)
    }

    /// A scene's labels as saved: each import part's (in order, the floor last with none), those on no part, the
    /// pictures, and a legacy `decal` added as one more label.
    public static func read(document doc: RendreDocument, partCount: Int, groundPart: Int) -> (parts: [[Label]], world: [Label], images: LabelImages) {
        var parts = [[Label]](repeating: [], count: max(0, partCount))
        let imports = doc.parts.filter { $0.src == "import" }
        for (k, p) in imports.enumerated() where k < parts.count && k != groundPart {
            parts[k] = (p.raw["labels"]?.array ?? []).compactMap { Label(json: $0) }
        }
        var world = (doc.scene["labels"]?.array ?? []).compactMap { Label(json: $0) }
        var images = LabelImages()
        images.restore(doc.scene["labelImages"])
        if let m = Label.fromDecal(doc.scene["decal"]?.object, partCount: partCount, groundPart: groundPart),
           let img = doc.scene["decal"]?.object?["img"]?.string, images.add(img) != nil {
            if m.part >= 0 { parts[m.part].append(m.label) } else { world.append(m.label) }
        }
        return (parts, world, images)
    }
}

/// Three mesh corners a label rides, and where they were when its frame was set.
public struct LabelAnchor: Equatable, Sendable {
    public var corners: [Int]
    public var at: [SIMD3<Double>]
    public init(corners: [Int], at: [SIMD3<Double>]) { self.corners = corners; self.at = at }

    init?(json j: JSON?) {
        guard let o = j?.object, let c = o["corners"]?.doubles, c.count == 3, let a = o["at"]?.doubles, a.count == 9, a.allSatisfy(\.isFinite) else { return nil }
        corners = c.map { Int(clamping: $0, in: 0 ... Int(Int32.max)) ?? 0 }
        at = (0 ..< 3).map { SIMD3(a[$0 * 3], a[$0 * 3 + 1], a[$0 * 3 + 2]) }
    }
    var json: JSON {
        var o = JSONObject()
        o["corners"] = .array(corners.map { .num(Double($0)) })
        o["at"] = .array(at.flatMap { [JSON.num($0.x), .num($0.y), .num($0.z)] })
        return .object(o)
    }

    /// Three well-spread corners of a part (x, y, z per corner, file order): the one farthest from the middle, the one
    /// farthest from it, and the one farthest from the line through both. Nil for a part with no area.
    public static func pick(_ p: [Float]) -> [Int]? {
        let n = p.count / 3
        guard n >= 3 else { return nil }
        func v(_ i: Int) -> SIMD3<Double> { SIMD3(Double(p[i * 3]), Double(p[i * 3 + 1]), Double(p[i * 3 + 2])) }
        var c = SIMD3<Double>(repeating: 0)
        for i in 0 ..< n { c += v(i) }
        c /= Double(n)
        var a = 0, best = -1.0
        for i in 0 ..< n { let d = simd_distance_squared(v(i), c); if d > best { best = d; a = i } }
        var b = 0; best = -1
        for i in 0 ..< n { let d = simd_distance_squared(v(i), v(a)); if d > best { best = d; b = i } }
        let ab = v(b) - v(a)
        var k = 0; best = -1
        for i in 0 ..< n { let d = simd_length_squared(simd_cross(ab, v(i) - v(a))); if d > best { best = d; k = i } }
        return best > 1e-20 ? [a, b, k] : nil
    }

    /// The affine (matrix, offset) taking three points to three others: the edges from the first and their cross
    /// product scaled to a length, so a rigid move, a turn and a uniform scale come through exactly.
    static func affine(from p: [SIMD3<Double>], to q: [SIMD3<Double>]) -> (simd_double3x3, SIMD3<Double>)? {
        func frame(_ x: [SIMD3<Double>]) -> simd_double3x3? {
            let e1 = x[1] - x[0], e2 = x[2] - x[0], c = simd_cross(e1, e2), l = simd_length(c)
            guard l > 1e-20 else { return nil }
            return simd_double3x3(columns: (e1, e2, c / sqrt(l)))
        }
        guard let P = frame(p), let Q = frame(q), abs(P.determinant) > 1e-30 else { return nil }
        let A = Q * P.inverse
        return (A, q[0] - A * p[0])
    }
}

extension LabelPack {
    /// Every label where its part now is; `corners(part, indices)` reads a part's corners as they now stand.
    public static func moved(_ parts: [[Label]], corners: (Int, [Int]) -> [SIMD3<Double>]?) -> [[Label]] {
        parts.enumerated().map { pi, ls in ls.map { L in L.anchor.map { L.moved(to: corners(pi, $0.corners)) } ?? L } }
    }
}
