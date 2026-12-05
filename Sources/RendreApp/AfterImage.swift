import Foundation
import RendreScene
import RendreShared

/// What a still with AfterImage on embeds (rtBuildAfterimagePayload), gathered a band at a time so the frame is never
/// held whole: the base pass and the mask quantized as each band finishes; each light's layer (and the environment
/// layer), denoised on the GPU, kept as half floats in a row file until the frame is done, because its quantization
/// ceiling is its own peak over the whole frame (_rtAiAutoCeil). Memory held: one band's buffers on the GPU, then one
/// layer's 8-bit image while it is encoded.
final class AfterImageRecorder {
    let W: Int, H: Int, n: Int
    private(set) var env: Bool
    private let base: RowFile, mask: RowFile
    private let layers: [RowFile]
    private var envFile: RowFile?
    private var peaks: [[Float]]
    private var envPeak: [Float] = [0, 0, 0]
    private var rowsDone = 0

    init(width: Int, height: Int, lights: Int, env: Bool) throws {
        W = width; H = height; n = lights; self.env = env
        base = try RowFile(bytesPerRow: width * 4); mask = try RowFile(bytesPerRow: width * 4)
        layers = try (0 ..< lights).map { _ in try RowFile(bytesPerRow: width * 8) }
        envFile = env ? try RowFile(bytesPerRow: width * 8) : nil
        peaks = Array(repeating: [0, 0, 0], count: lights)
    }

    /// A still stopped and saved before its environment pass: the payload carries no environment layer.
    func dropEnvironment() { env = false; envFile = nil }

    /// The base pass (accum / spp, not denoised: no slider scales it) and the mask (0 background, 128 white-backdrop
    /// floor, 255 object) for `rows` rows starting at `accum`/`ids`.
    func addBase(accum: UnsafePointer<Float>, ids: UnsafePointer<UInt32>, rows: Int, inv: Float, floorId: UInt32, white: Bool) throws {
        var b = [UInt8](repeating: 255, count: W * rows * 4), m = [UInt8](repeating: 255, count: W * rows * 4)
        let first = rowsDone * W
        for p in 0 ..< W * rows {
            for c in 0 ..< 3 { b[p * 4 + c] = AfterImage.q(accum[p * 4 + c] * inv, AfterImage.baseCeil, AfterImage.dither(first + p, c, 0x100)) }
            let id = ids[p]
            let v: UInt8 = id == 0 ? 0 : (white && id == floorId ? 128 : 255)
            m[p * 4] = v; m[p * 4 + 1] = v; m[p * 4 + 2] = v
        }
        try b.withUnsafeBytes { try base.append($0) }
        try m.withUnsafeBytes { try mask.append($0) }
        rowsDone += rows
    }

    /// One light's (or, i = -1, the environment's) denoised rows: float4 per pixel, rgb used.
    func addLayer(_ i: Int, _ v: UnsafePointer<Float>, rows: Int) throws {
        var h = [UInt16](repeating: Half.bits(1), count: W * rows * 4)
        var pk: [Float] = i < 0 ? envPeak : peaks[i]
        for p in 0 ..< W * rows {
            for c in 0 ..< 3 { let x = v[p * 4 + c]; h[p * 4 + c] = Half.bits(x); if x > pk[c] { pk[c] = x } }
        }
        if i < 0 { envPeak = pk; try h.withUnsafeBytes { try envFile!.append($0) } }
        else { peaks[i] = pk; try h.withUnsafeBytes { try layers[i].append($0) } }
    }

    /// One shared ceiling across a layer's channels (a ceiling per channel would shift its tint).
    func ceil(_ pk: [Float], fallback: Float) -> Float { pk.map { AfterImage.autoCeil(peak: $0, fallback: fallback) }.max() ?? fallback }

    private func encode(_ f: RowFile, ceil: Float, salt: UInt32) throws -> Data {
        let src = try f.mapped()
        var q = [UInt8](repeating: 255, count: W * H * 4)
        src.withUnsafeBytes { (p: UnsafeRawBufferPointer) in
            let h = p.bindMemory(to: UInt16.self)
            for i in 0 ..< W * H { for c in 0 ..< 3 { q[i * 4 + c] = AfterImage.q(Half.float(h[i * 4 + c]), ceil, AfterImage.dither(i, c, salt)) } }
        }
        return try q.withUnsafeBytes { try RawPNG.encode(rgba: $0, width: W, height: H) }
    }

    /// The payload's images and meta. `lights` are the records the meta keeps (color, intensity, on, placement);
    /// `look` carries spp, exposure, bloom, ca, bg, whiteFloor and the image style (when not the defaults).
    func finish(lights: [SceneLight], spp: Int, exposure: Double, bloom: [String: Double], ca: [String: Double], bg: [Double],
                whiteFloor: Bool, style: ImageStyle = ImageStyle(), progress: (Double) -> Void) throws -> AfterImage.Payload {
        guard rowsDone == H else { throw StillJob.Failure(description: "AfterImage covered \(rowsDone) of \(H) rows") }
        let total = Double(n + 2 + (env ? 1 : 0))
        let baseImg = try base.mapped().withUnsafeBytes { try RawPNG.encode(rgba: $0, width: W, height: H) }
        progress(1 / total)
        let maskImg = try mask.mapped().withUnsafeBytes { try RawPNG.encode(rgba: $0, width: W, height: H) }
        progress(2 / total)
        var imgs: [Data] = [], ceils: [Float] = []
        for i in 0 ..< n {
            let c = ceil(peaks[i], fallback: AfterImage.lightCeil)
            ceils.append(c)
            imgs.append(try encode(layers[i], ceil: c, salt: UInt32(i + 1)))
            progress(Double(3 + i) / total)
        }
        var envImg: Data?, envC: Float?
        if let e = envFile { let c = ceil(envPeak, fallback: AfterImage.envCeil); envC = c; envImg = try encode(e, ceil: c, salt: 0x200) }
        var meta: [String: Any] = [
            "v": 2, "w": W, "h": H, "n": n, "spp": spp, "baseC": Double(AfterImage.baseCeil), "lightC": Double(AfterImage.lightCeil),
            "envQCeil": envC.map { Double($0) as Any } ?? NSNull(),
            "lights": lights.prefix(n).enumerated().map { i, l -> [String: Any] in
                ["color": l.color, "intensity": l.intensity, "on": l.on, "az": l.az, "el": l.el, "dist": l.dist, "radius": l.radius, "qCeil": Double(ceils[i])]
            },
            "exposure": exposure, "bloom": bloom, "ca": ca, "bg": bg, "whiteFloor": whiteFloor,
        ]
        if !style.isNeutral { meta["style"] = style.dictionary }
        if env { meta["envC"] = Double(AfterImage.envCeil); meta["env"] = ["on": true, "intensity": 1.0] as [String: Any] }
        return AfterImage.Payload(meta: meta, base: baseImg, lights: imgs, env: envImg, mask: maskImg)
    }
}
