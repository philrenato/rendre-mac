import CoreGraphics
import Foundation
import ImageIO
import Metal
import simd
import UniformTypeIdentifiers
import RendreDoc
import RendreGPU
import RendreShared

/// The photo behind the model, as look.photo saves it (rendre.html rt.photo): the JSON itself, so a key this build does
/// not know stays with the scene.
struct PhotoRecord: Equatable, Sendable {
    private(set) var json: JSONObject

    static let maxEdge = 4096
    static let newRefl = 0.15

    /// rtPhotoFrom: a picture carried inside the record, its numbers in range; anything else is no photo.
    init?(json j: JSON?) {
        guard var o = j?.object, let url = o["url"]?.string, Self.isPictureURL(url),
              let w = o["w"]?.double, let h = o["h"]?.double, w > 0, h > 0 else { return nil }
        func n(_ k: String, _ d: Double, _ lo: Double, _ hi: Double) {
            let v = o[k]?.double
            o[k] = .num(v.map { $0.isFinite ? max(lo, min(hi, $0)) : d } ?? d)
        }
        o["on"] = .bool(o["on"]?.bool ?? true)
        o["name"] = .string(String((o["name"]?.string ?? "photo").prefix(200)))
        n("x", 0, -50, 50); n("y", 0, -50, 50); n("s", 1, 0.05, 20); n("r", 0, -180, 180)
        n("refl", Self.newRefl, 0, 1); n("far", 1, 0, 1)
        o["lock"] = .bool(o["lock"]?.bool ?? true)
        if let f = o["f35"]?.double, f > 0 { o["f35"] = .num(min(f, 2000)) } else { o["f35"] = nil }
        if let m = o["match"]?.doubles, m.count == 11, o["match"]?.array?.count == 11, m.allSatisfy(\.isFinite) {} else { o["match"] = nil }
        json = o
    }

    /// RT_PHOTO_NEW around a picture.
    init(url: String, name: String, width: Int, height: Int, f35: Double) {
        var o = JSONObject()
        o["on"] = .bool(true); o["x"] = .num(0); o["y"] = .num(0); o["s"] = .num(1); o["r"] = .num(0)
        o["refl"] = .num(Self.newRefl); o["far"] = .num(1); o["lock"] = .bool(true)
        o["url"] = .string(url); o["name"] = .string(name); o["w"] = .num(Double(width)); o["h"] = .num(Double(height))
        if f35 > 0 { o["f35"] = .num(f35) }
        json = o
    }

    static func isPictureURL(_ s: String) -> Bool {
        s.range(of: #"^data:image/(png|jpeg|webp|gif|bmp|avif);base64,"#, options: .regularExpression) != nil
    }

    private func num(_ k: String) -> Double { json[k]?.double ?? 0 }
    var url: String { json["url"]?.string ?? "" }
    var name: String { json["name"]?.string ?? "photo" }
    var w: Double { num("w") }
    var h: Double { num("h") }
    var f35: Double { num("f35") }
    var on: Bool { get { json["on"]?.bool ?? true } set { json["on"] = .bool(newValue) } }
    var x: Double { get { num("x") } set { json["x"] = .num(max(-50, min(50, newValue))) } }
    var y: Double { get { num("y") } set { json["y"] = .num(max(-50, min(50, newValue))) } }
    var s: Double { get { num("s") } set { json["s"] = .num(max(0.05, min(20, newValue))) } }
    var r: Double { get { num("r") } set { json["r"] = .num(max(-180, min(180, newValue))) } }
    var refl: Double { get { num("refl") } set { json["refl"] = .num(max(0, min(1, newValue))) } }
    var far: Double { get { num("far") } set { json["far"] = .num(max(0, min(1, newValue))) } }
    var lock: Bool { get { json["lock"]?.bool ?? true } set { json["lock"] = .bool(newValue) } }
    var match: [Double]? {
        get { json["match"]?.doubles }
        set { json["match"] = newValue.map { .array($0.map { .num($0) }) } }
    }

    /// Whether going from `old` to this record changes what the tracer reads (the lens blur and the lock do not).
    func retraces(from old: PhotoRecord) -> Bool {
        url != old.url || on != old.on || refl != old.refl || x != old.x || y != old.y || s != old.s || r != old.r
    }

    /// rtPhotoMatchSig: the eye's height, tilt and lens and the photo's place.
    func matchSignature(camera c: OrbitCamera, groundY: Double) -> [Double] {
        let b = c.basis
        return [c.position.y - groundY, b.right.y, b.up.y, -b.forward.y, c.fovDegrees / 60, c.shift.x, c.shift.y, x, y, s, r / 60]
    }

    /// While what Match set holds, the floor in the photo is the model's floor.
    func matched(camera c: OrbitCamera, groundY: Double) -> Bool {
        guard let m = match, !Document.mutated("photoBlurFlat") else { return false }
        let n = matchSignature(camera: c, groundY: groundY)
        return m.count == n.count && m.indices.allSatisfy { abs(m[$0] - n[$0]) <= 2e-3 * ($0 == 0 ? max(1, abs(m[0])) : 1) }
    }
}

/// A photo's picture on the GPU: rgba8 as stored, with its mip chain, and a 96x64 copy the light of the room is read from.
final class PhotoImage: @unchecked Sendable {
    let url: String
    let texture: MTLTexture
    let small: [UInt8]

    private static let lock = NSLock()
    nonisolated(unsafe) private static var cache: [PhotoImage] = []

    static func load(_ url: String, device: MTLDevice) -> PhotoImage? {
        lock.lock(); defer { lock.unlock() }
        if let p = cache.first(where: { $0.url == url }) { return p }
        guard let p = PhotoImage(url: url, device: device) else { return nil }
        cache.append(p)
        if cache.count > 4 { cache.removeFirst() }
        return p
    }

    /// The picture of a data URL or of a file's bytes, upright (its EXIF orientation applied).
    static func decode(_ data: Data) -> CGImage? {
        guard let src = CGImageSourceCreateWithData(data as CFData, nil),
              let p = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
              let w = p[kCGImagePropertyPixelWidth] as? Int, let h = p[kCGImagePropertyPixelHeight] as? Int, w > 0, h > 0 else { return nil }
        let o: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
                                  kCGImageSourceThumbnailMaxPixelSize: max(w, h)]
        return CGImageSourceCreateThumbnailAtIndex(src, 0, o as CFDictionary)
    }

    static func data(ofURL url: String) -> Data? {
        guard let comma = url.firstIndex(of: ",") else { return nil }
        return Data(base64Encoded: String(url[url.index(after: comma)...]), options: .ignoreUnknownCharacters)
    }

    static func pixels(_ image: CGImage, _ w: Int, _ h: Int) -> (bytes: [UInt8], image: CGImage)? {
        var px = [UInt8](repeating: 0, count: w * h * 4)
        let made: CGImage? = px.withUnsafeMutableBytes { raw in
            guard let c = CGContext(data: raw.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                    space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
            c.interpolationQuality = .high
            c.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
            return c.makeImage()
        }
        return made.map { (px, $0) }
    }

    private init?(url: String, device: MTLDevice) {
        guard let d = Self.data(ofURL: url), var image = Self.decode(d),
              image.width <= 16384, image.height <= 16384, let sm = Self.pixels(image, 96, 64) else { return nil }
        var w = image.width, h = image.height
        let td = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm, width: w, height: h, mipmapped: true)
        td.usage = .shaderRead; td.storageMode = GPUStorage.textureMode(device)
        guard let t = device.makeTexture(descriptor: td) else { return nil }
        for level in 0 ..< t.mipmapLevelCount {
            if level > 0 { w = max(1, w >> 1); h = max(1, h >> 1) }
            guard let (px, next) = Self.pixels(image, w, h) else { return nil }
            image = next
            do {
                try px.withUnsafeBytes {
                    try GPUStorage.write(t, region: MTLRegionMake2D(0, 0, w, h), level: level, slice: 0, bytes: $0.baseAddress!,
                                         bytesPerRow: w * 4, bytesPerImage: w * h * 4)
                }
            } catch { return nil }
        }
        self.url = url; texture = t; small = sm.bytes
    }

    /// A picture file as a record: the bytes kept as they are when a browser reads them and they fit, else a JPEG at
    /// most PhotoRecord.maxEdge long.
    static func record(file data: Data, name: String) -> PhotoRecord? {
        guard let image = decode(data), let src = CGImageSourceCreateWithData(data as CFData, nil),
              let type = CGImageSourceGetType(src).flatMap({ UTType($0 as String) }) else { return nil }
        var w = image.width, h = image.height, keep = data
        var mime = type.preferredMIMEType ?? ""
        let webReads = ["image/png", "image/jpeg", "image/webp", "image/gif", "image/bmp", "image/avif"].contains(mime)
        if max(w, h) > PhotoRecord.maxEdge || !webReads {
            let k = min(1, Double(PhotoRecord.maxEdge) / Double(max(w, h)))
            w = max(1, Int((Double(w) * k).rounded())); h = max(1, Int((Double(h) * k).rounded()))
            let out = NSMutableData()
            guard let px = pixels(image, w, h), let dest = CGImageDestinationCreateWithData(out, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
            CGImageDestinationAddImage(dest, px.image, [kCGImageDestinationLossyCompressionQuality: 0.93] as CFDictionary)
            guard CGImageDestinationFinalize(dest) else { return nil }
            keep = out as Data; mime = "image/jpeg"
        }
        return PhotoRecord(url: "data:\(mime);base64,\(keep.base64EncodedString())", name: name, width: w, height: h, f35: lensMM(data))
    }

    /// The 35 mm equivalent focal length a picture's EXIF states, else 0.
    static func lensMM(_ data: Data) -> Double {
        guard let src = CGImageSourceCreateWithData(data as CFData, nil),
              let p = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
              let exif = p[kCGImagePropertyExifDictionary] as? [CFString: Any],
              let mm = (exif[kCGImagePropertyExifFocalLenIn35mmFilm] as? NSNumber)?.doubleValue else { return 0 }
        return mm >= 4 && mm <= 2000 ? mm : 0
    }
}

/// Where the photo's frame lies in the picture being traced or presented, and the camera that sees it.
struct PhotoPlacement: Equatable {
    var camera: OrbitCamera
    /// Half the frame's height at unit depth.
    var tanFov: Double
    /// The frame's center and height in target pixels, row 0 at the top, and its width over its height.
    var cx: Double, cy: Double, fh: Double, aspect: Double

    static func whole(_ c: OrbitCamera, tanFov: Double, width w: Int, height h: Int) -> PhotoPlacement {
        PhotoPlacement(camera: c, tanFov: tanFov, cx: Double(w) / 2, cy: Double(h) / 2, fh: Double(h), aspect: Double(w) / Double(max(h, 1)))
    }
}

/// The environment's pixels as envTex holds them (rgba16float bit patterns).
struct PhotoStudio: Sendable {
    var texels: [UInt16]
    var width: Int, height: Int
}

/// The photo form's two uniform blocks (rtPhotoUniforms): PhotoT (272 B) for the tracer and PhotoP (32912 B) for both
/// passes. A block is rebuilt only when what it reads changes and never written again, so frames in flight keep theirs.
final class PhotoBlocks {
    static let roomW = 48, roomH = 32, fillW = 64, fillH = 32
    static let lightBytes = 272, placeBytes = 144 + 2048 * 16

    private var small: (url: String, neutral: Bool, grid: [Float])?
    private var studio: (key: String, mean: Double, sum: SIMD3<Double>)?
    private var room: (key: [Float], url: String, studio: String, out: [Float])?
    private var last: (place: [Float], buffer: MTLBuffer)?
    private var lastLight: (words: [Float], buffer: MTLBuffer)?

    /// Everything but the placement a block is built from.
    struct Inputs {
        var record: PhotoRecord
        var image: PhotoImage
        var trueColor: Bool
        var studio: PhotoStudio
        /// Names the studio's pixels: a new dome or a baked strobe is a new key.
        var studioKey: String
        var envRot: Double, envIntensity: Double, envHeight: Double
        /// The uniform words of the thin lens: radius and focus distance.
        var lensRadius: Double, focusDistance: Double
        var groundY: Double
        /// lightMix: color times intensity per light, four floats each.
        var mix: [Float]
        /// The share of paths that leave a Filigrana cage out.
        var cageOut: Double
    }

    func light(_ i: Inputs, device: MTLDevice) -> MTLBuffer? {
        var f = [Float](repeating: 0, count: Self.lightBytes / 4)
        f[0] = Document.mutated("photoNoReflection") ? 0 : Float(i.record.refl)
        f[1] = Float(i.cageOut)
        for k in 0 ..< min(64, i.mix.count) { f[4 + k] = i.mix[k] }
        if Document.mutated("photoGrayShadow") {
            for k in stride(from: 4, to: 68, by: 4) {
                let g = 0.2126 * f[k] + 0.7152 * f[k + 1] + 0.0722 * f[k + 2]
                f[k] = g; f[k + 1] = g; f[k + 2] = g
            }
        }
        if let l = lastLight, l.words == f { return l.buffer }
        guard let b = f.withUnsafeBytes({ device.makeBuffer(bytes: $0.baseAddress!, length: $0.count, options: .storageModeShared) }) else { return nil }
        lastLight = (f, b)
        return b
    }

    func place(_ i: Inputs, _ at: PhotoPlacement, device: MTLDevice) -> MTLBuffer? {
        let f = words(i, at)
        if let l = last, l.place == f { return l.buffer }
        guard let b = f.withUnsafeBytes({ device.makeBuffer(bytes: $0.baseAddress!, length: $0.count, options: .storageModeShared) }) else { return nil }
        last = (f, b)
        return b
    }

    private func words(_ i: Inputs, _ at: PhotoPlacement) -> [Float] {
        let p = i.record
        let pa = p.w / p.h, H = p.s * max(1, at.aspect / pa), W = H * pa, c = cos(p.r * .pi / 180), sn = sin(p.r * .pi / 180)
        var f = [Float](repeating: 0, count: Self.placeBytes / 4)
        f[0] = Float(at.cx); f[1] = Float(at.cy); f[2] = Float(1 / at.fh)
        // a point at infinity through the lens focused at the focus distance
        f[3] = i.lensRadius > 0 && i.focusDistance > 0 ? Float(p.far * i.lensRadius / i.focusDistance / at.tanFov * at.fh / 2) : 0
        f[4] = Float(c / W); f[5] = Float(sn / W); f[6] = Float(-sn / H); f[7] = Float(c / H)
        f[8] = Float(0.5 - (c / W * p.x + sn / W * p.y)); f[9] = Float(0.5 - (-sn / H * p.x + c / H * p.y))
        f[10] = Float(max(0, log2(p.h / (H * at.fh))))
        f[11] = Float(log2(max(p.w, p.h)) * (p.matched(camera: at.camera, groundY: i.groundY) ? -1 : 1))
        let room = light(of: i, at, uvx: SIMD2(f[4], f[5]), uvy: SIMD2(f[6], f[7]), org: SIMD2(f[8], f[9]))
        f.replaceSubrange(12 ..< 12 + room.count, with: room)
        return f
    }

    /// Scene light the display transform shows as this color (0-1): the kernel's phScene, at most `cap`.
    static func sceneLight(_ r: Double, _ g: Double, _ b: Double, cap: Double, neutral: Bool) -> SIMD3<Double> {
        if neutral {
            var c = SIMD3(r, g, b)
            for k in 0 ..< 3 { c[k] = c[k] <= 0.04045 ? c[k] / 12.92 : pow((c[k] + 0.055) / 1.055, 2.4) }
            let p = c.max()
            if p > 0.76 {
                let lo = c.min(), peak = max(p, min(0.0576 / max(1 - p, 1e-3) + 0.52, p + lo / (0.15 * max(p - lo, 1e-4)))), k = 0.15 * (peak - p) + 1
                for j in 0 ..< 3 { c[j] = max(0, (c[j] - p) * k + p) * peak / p }
            }
            let m = c.min(), add = m < 0.04 ? 0.4 * m.squareRoot() - m : 0.04
            for j in 0 ..< 3 { c[j] = min(cap, c[j] + add) }
            return c
        }
        let t = agxInverse
        func v(_ y: Double) -> Double {
            let q = max(0, min(1, y)) * 1024, i = min(1023, Int(q))
            return t[i] + (t[i + 1] - t[i]) * (q - Double(i))
        }
        let x = v(0.842479 * r + 0.078434 * g + 0.079224 * b), y = v(0.042328 * r + 0.878469 * g + 0.079166 * b), z = v(0.042376 * r + 0.078434 * g + 0.879143 * b)
        return SIMD3(min(cap, max(0, 1.196879 * x - 0.098021 * y - 0.09903 * z)),
                     min(cap, max(0, -0.052897 * x + 1.151903 * y - 0.098961 * z)),
                     min(cap, max(0, -0.052972 * x - 0.098043 * y + 1.151074 * z)))
    }

    /// AgX's contrast curve inverted: scene light by display value, 1025 entries.
    private static let agxInverse: [Double] = {
        var out = [Double](repeating: 0, count: 1025)
        var x = 0.0
        for i in 0 ... 1024 {
            func f(_ x: Double) -> Double {
                let a = x * x, c = a * a
                let high = 15.5 * c * a - 40.14 * c * x + 31.96 * c
                return high - 6.868 * a * x + 0.4298 * a + 0.1191 * x - 0.00232
            }
            while x < 1 && f(x) < Double(i) / 1024 { x += 1.0 / 4096 }
            out[i] = pow(2, x * 16.499999 - 12.47393)
        }
        return out
    }()

    /// The photo as a grid of scene light, roomW x roomH cells.
    private func grid(_ image: PhotoImage, neutral: Bool) -> [Float] {
        if let s = small, s.url == image.url, s.neutral == neutral { return s.grid }
        var out = [Float](repeating: 0, count: Self.roomW * Self.roomH * 3)
        let px = image.small
        for y in 0 ..< 64 {
            for x in 0 ..< 96 {
                let i = (y * 96 + x) * 4, o = ((y >> 1) * Self.roomW + (x >> 1)) * 3
                let c = Self.sceneLight(Double(px[i]) / 255, Double(px[i + 1]) / 255, Double(px[i + 2]) / 255, cap: 8, neutral: neutral)
                for k in 0 ..< 3 { out[o + k] = Float(Double(out[o + k]) + c[k] / 4) }
            }
        }
        small = (image.url, neutral, out)
        return out
    }

    private static func half(_ h: UInt16) -> Double {
        let sign = UInt32(h & 0x8000) << 16, e = UInt32(h >> 10) & 0x1f, m = UInt32(h & 0x3ff)
        if e == 0 { return (sign != 0 ? -1 : 1) * Double(m) / 16_777_216 }
        return Double(Float(bitPattern: sign | ((e == 31 ? 255 : e + 112) << 23) | (m << 13)))
    }

    /// The studio's average brightness and the light of what stands out from it, gathered over the open floor.
    private func lamps(_ i: Inputs) -> (mean: Double, sum: SIMD3<Double>) {
        let key = "\(i.studioKey)|\(i.envHeight)"
        if let s = studio, s.key == key { return (s.mean, s.sum) }
        let W = i.studio.width, H = i.studio.height, sx = max(1, W >> 9), sy = max(1, H >> 8)
        guard W > 0, H > 0, i.studio.texels.count >= W * H * 4 else { return (0, .zero) }
        return i.studio.texels.withUnsafeBufferPointer { D in
            func rgb(_ o: Int) -> SIMD3<Double> { SIMD3(Self.half(D[o]), Self.half(D[o + 1]), Self.half(D[o + 2])) }
            func lum(_ c: SIMD3<Double>) -> Double { 0.2126 * c.x + 0.7152 * c.y + 0.0722 * c.z }
            var a = 0.0, w = 0.0
            var y = 0
            while y < H {
                let s = sin(.pi * (Double(y) + 0.5) / Double(H))
                var x = 0
                while x < W { a += lum(rgb((y * W + x) * 4)) * s; w += s; x += sx }
                y += sy
            }
            let mean = a / w, hgt = i.envHeight
            var sum = SIMD3<Double>.zero
            for y in 0 ..< 256 {
                let th = .pi / 2 * (Double(y) + 0.5) / 256, s = sin(th), c = cos(th)
                for x in 0 ..< 512 {
                    let ph = 2 * .pi * Double(x) / 512
                    let dx = s * cos(ph), dy = c + hgt, dz = s * sin(ph), l = (dx * dx + dy * dy + dz * dz).squareRoot()
                    let row = min(H - 1, Int(acos(dy / l) / .pi * Double(H))), col = min(W - 1, Int((atan2(dz, dx) / (2 * .pi) + 0.5) * Double(W)))
                    let v = rgb((row * W + col) * 4)
                    var m = max(0, min(1, (lum(v) - 0.5 * mean) / max(mean, 1e-9)))
                    m = m * m * (3 - 2 * m) * c * s * (.pi / 512) * (.pi / 256)
                    sum += v * m
                }
            }
            studio = (key, mean, sum)
            return (mean, sum)
        }
    }

    /// The light of the room, for one frame: [0..3] the light on an open floor (the room's and the studio's lights, no
    /// rig) and the studio's average brightness; [4..23] the photo's edges and how much of it lies over the horizon,
    /// whether it shows floor, True color; [24..] the fill, the directions of the world as fillW x fillH. The photo is
    /// laid round the horizon, turned about at each end so that its edges meet, and blurred until only its tones can be
    /// read; over and under it the nearest tones go on.
    private func light(of i: Inputs, _ at: PhotoPlacement, uvx: SIMD2<Float>, uvy: SIMD2<Float>, org: SIMD2<Float>) -> [Float] {
        let neutral = i.trueColor && !Document.mutated("photoInverseAgx")
        let small = grid(i.image, neutral: neutral)
        let b = at.camera.basis, st = at.camera.shiftTan, t = 2 * at.tanFov
        let key: [Float] = [b.right.x, b.right.y, b.right.z, b.up.x, b.up.y, b.up.z, b.forward.x, b.forward.y, b.forward.z, st.x, st.y, t,
                            Double(uvx.x), Double(uvx.y), Double(uvy.x), Double(uvy.y), Double(org.x), Double(org.y),
                            i.envRot, i.envIntensity, i.envHeight, neutral ? 1 : 0].map { Float(($0 * 1e5).rounded()) }
        if let r = room, r.key == key, r.url == i.image.url, r.studio == i.studioKey { return r.out }
        let FW = Self.fillW, FH = Self.fillH, n = Self.roomW * Self.roomH
        let ux0 = Double(uvx.x), ux1 = Double(uvx.y), uy0 = Double(uvy.x), uy1 = Double(uvy.y), o0 = Double(org.x), o1 = Double(org.y)
        let det = ux0 * uy1 - ux1 * uy0
        func wrap(_ a: Double) -> Double { a - 2 * .pi * (a / (2 * .pi)).rounded() }
        func look(_ pu: Double, _ pv: Double) -> SIMD3<Double> {
            let u = pu - o0, v = pv - o1
            let a = (u * uy1 - ux1 * v) / det * t + st.x, c = -(ux0 * v - uy0 * u) / det * t + st.y
            return simd_normalize(b.forward + b.right * a + b.up * c)
        }
        func az(_ d: SIMD3<Double>) -> Double { atan2(d.z, d.x) }
        let L = look(0, 0.5), M = look(0.5, 0.5), R = look(1, 0.5), mid = az(M), half = max(0.1, abs(wrap(az(L) - mid)), abs(wrap(az(R) - mid)))
        var grid = [Double](repeating: 0, count: FW * FH * 4), blur = [Double](repeating: 0, count: FW * FH * 4)
        var out = [Float](repeating: 0, count: 24 + FW * FH * 4)
        var sky = SIMD3<Double>.zero
        var dirs = [SIMD3<Double>](repeating: .zero, count: n)
        for j in 0 ..< n {
            let d = look((Double(j % Self.roomW) + 0.5) / Double(Self.roomW), (Double(j / Self.roomW) + 0.5) / Double(Self.roomH))
            let a = wrap(az(d) - mid), row = min(FH - 1, Int(acos(d.y) / .pi * Double(FH)))
            dirs[j] = d
            for k in -3 ... 3 {
                let turn = (k & 1 != 0 ? -a : a) + 2 * half * Double(k)
                if abs(turn) > .pi / 2 || (k != 0 && abs(a) > half) { continue }
                for on in [turn, .pi - turn] {
                    let col = (Int(((on + mid + .pi) / (2 * .pi) * Double(FW)).rounded(.down)) % FW + FW) % FW
                    let o = (row * FW + col) * 4
                    for c in 0 ..< 3 { grid[o + c] += Double(min(1, small[j * 3 + c])) }
                    grid[o + 3] += 1
                }
            }
        }
        func near(_ d: Double, _ s: Double) -> Double {
            exp(-d * d / (2 * s * s)) + 1e-3 * exp(-d * d / (32 * s * s)) + 1e-6 * exp(-abs(d))
        }
        for y in 0 ..< FH {
            for r in 0 ..< FH {
                let k = near(Double(y - r), 0.9)
                for x in 0 ..< FW * 4 { blur[y * FW * 4 + x] += k * grid[r * FW * 4 + x] }
            }
        }
        for y in 0 ..< FH {
            let th = .pi * (Double(y) + 0.5) / Double(FH), sn = sin(th), cs = cos(th)
            let ks = (0 ..< FW).map { d in near(Double(d > FW / 2 ? d - FW : d), 1.4 / max(sn, 0.08)) }
            for x in 0 ..< FW {
                var sum = SIMD4<Double>.zero
                for j in 0 ..< FW {
                    let k = ks[(x - j + FW) % FW], o = (y * FW + j) * 4
                    sum += SIMD4(blur[o], blur[o + 1], blur[o + 2], blur[o + 3]) * k
                }
                let o = 24 + (y * FW + x) * 4
                out[o] = Float(sum.x / sum.w); out[o + 1] = Float(sum.y / sum.w); out[o + 2] = Float(sum.z / sum.w)
                if cs > 0 { for c in 0 ..< 3 { sky[c] += Double(out[o + c]) * cs * sn * (.pi / Double(FH)) * (2 * .pi / Double(FW)) } }
            }
        }
        // each edge of the photo: the plane through the eye, its level part of length 1, (x, z, y) and which folds it takes
        // part in (1 the floor's, 2 the horizon's). The lower edge first, then the upper, then the sides
        let corners = [look(0, 0), look(1, 0), look(1, 1), look(0, 1)]
        struct Edge { var x: Double, z: Double, y: Double, up: Double, el: Double }
        var edges: [Edge] = []
        for (j, a) in corners.enumerated() {
            let c = corners[(j + 1) % 4]
            var N = simd_cross(a, c)
            if simd_dot(N, M) < 0 { N = -N }
            let l = max(1e-6, (N.x * N.x + N.z * N.z).squareRoot()), s = a + c
            edges.append(Edge(x: N.x / l, z: N.z / l, y: N.y / l, up: N.y / simd_length(N),
                              el: asin(max(-1, min(1, s.y / simd_length(s))))))
        }
        edges.sort { $0.up > $1.up }
        let lo = edges[0], s1 = edges[1], s2 = edges[2], hi = edges[3], floor = lo.el < -0.02
        for (j, (p, w)) in [(lo, floor ? 3.0 : 0), (hi, hi.el < 0 ? 1.0 : 0), (s1, 3.0), (s2, 3.0)].enumerated() {
            out[4 + j * 4] = Float(p.x); out[5 + j * 4] = Float(p.z); out[6 + j * 4] = Float(p.y); out[7 + j * 4] = Float(w)
        }
        out[20] = Float(max(0, min(1, hi.el / max(0.05, hi.el - lo.el))))
        out[21] = floor ? 1 : 0
        out[22] = neutral ? 1 : 0
        // inside its view the photo stands in place of its fill
        for j in 0 ..< n {
            let d = dirs[j]
            if !(d.y > 0) { continue }
            let f = simd_dot(d, b.forward), om = t * t / abs(det) / Double(n) * f * f * f * d.y
            let row = min(FH - 1, Int(acos(d.y) / .pi * Double(FH))), col = min(FW - 1, Int((atan2(d.z, d.x) / (2 * .pi) + 0.5) * Double(FW)))
            let o = 24 + (row * FW + col) * 4
            for c in 0 ..< 3 { sky[c] += Double(small[j * 3 + c] - out[o + c]) * om }
        }
        sky *= max(0.01, min(1, i.envIntensity))
        let lamps = lamps(i)
        sky += lamps.sum * i.envIntensity
        out[0] = Float(sky.x); out[1] = Float(sky.y); out[2] = Float(sky.z)
        out[3] = Float(max(1e-6, lamps.mean * i.envIntensity))
        room = (key, i.image.url, i.studioKey, out)
        return out
    }
}
