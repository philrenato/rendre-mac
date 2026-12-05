import Foundation
import Metal

/// A web `trace` dispatch captured from the web edition: every binding's bytes as bound,
/// the uniform block of each frame, and the web's own accumulation after some frame counts.
public struct TraceCapture {
    public struct Level { public var layer: Int, mip: Int, width: Int, height: Int, depth: Int, file: String }
    public struct Texture {
        public var binding: Int, name: String, format: String, dimension: String
        public var width: Int, height: Int, depthOrArrayLayers: Int, mipLevelCount: Int
        public var levels: [Level]
    }
    public struct Sampler { public var binding: Int, name: String, u: String, v: String, mipmap: String }

    public let dir: URL
    public let width: Int, height: Int, frames: Int, numLights: Int
    public let snapshots: [Int]
    public let dispatch: (Int, Int)
    public let targetSizes: [String: Int]
    /// WGSL binding name → bytes (buffers; `u` holds frames × 768 B).
    public var buffers: [String: Data]
    public let bufferBinding: [String: Int]
    public let textures: [Texture]
    public let samplers: [Sampler]
    public var textureBytes: [String: Data]

    public init(dir: URL) throws {
        self.dir = dir
        let m = try JSONSerialization.jsonObject(with: Data(contentsOf: dir.appendingPathComponent("meta.json"))) as! [String: Any]
        func int(_ x: Any?) -> Int { (x as? NSNumber)?.intValue ?? 0 }
        width = int(m["width"]); height = int(m["height"]); frames = int(m["frames"]); numLights = int(m["numLights"])
        snapshots = (m["snapshots"] as? [NSNumber] ?? []).map { $0.intValue }
        let d = m["dispatch"] as! [NSNumber]
        dispatch = (d[0].intValue, d[1].intValue)
        targetSizes = (m["targetSizes"] as! [String: NSNumber]).mapValues { $0.intValue }
        var bufs: [String: Data] = [:], bb: [String: Int] = [:]
        for b in m["buffers"] as! [[String: Any]] {
            let name = b["name"] as! String
            bufs[name] = try Data(contentsOf: dir.appendingPathComponent(b["file"] as! String))
            bb[name] = int(b["binding"])
        }
        // a capture from before labels bound the single decal's 16 floats at b13: the same projection as one label
        // record (the migration Label.fromDecal makes), so it replays through the label kernel
        if let d = bufs["decal"], d.count == 64 { bufs["decal"] = Self.labelsFromDecal(floats(d)) }
        // b24 regionBox: the web traces a region by offsetting columns; the native kernels have no such binding. A
        // capture binds the whole frame [0, max, max, 0], which traces as no binding does; any other box is refused.
        if let r = bufs["regionBox"] {
            let w = r.withUnsafeBytes { Array($0.bindMemory(to: UInt32.self)) }
            guard w == [0, .max, .max, 0] else { throw NSError(domain: "TraceCapture", code: 24, userInfo: [NSLocalizedDescriptionKey: "regionBox \(w) is not the whole frame"]) }
            bufs["regionBox"] = nil; bb["regionBox"] = nil
        }
        buffers = bufs; bufferBinding = bb
        var tex: [Texture] = [], tb: [String: Data] = [:]
        for t in m["textures"] as! [[String: Any]] {
            var lv: [Level] = []
            for l in t["levels"] as! [[String: Any]] {
                let f = l["file"] as! String
                tb[f] = try Data(contentsOf: dir.appendingPathComponent(f))
                lv.append(Level(layer: int(l["layer"]), mip: int(l["mip"]), width: int(l["width"]), height: int(l["height"]), depth: int(l["depth"]), file: f))
            }
            tex.append(Texture(binding: int(t["binding"]), name: t["name"] as! String, format: t["format"] as! String,
                               dimension: t["dimension"] as! String, width: int(t["width"]), height: int(t["height"]),
                               depthOrArrayLayers: int(t["depthOrArrayLayers"]), mipLevelCount: int(t["mipLevelCount"]), levels: lv))
        }
        textures = tex; textureBytes = tb
        samplers = (m["samplers"] as! [String: [String: Any]]).map { k, s in
            Sampler(binding: Int(k)!, name: s["name"] as! String, u: s["u"] as! String, v: s["v"] as! String, mipmap: s["mipmap"] as! String)
        }
    }

    /// The 16 decal floats (enabled, projKind, part+1, opacity, origin+sizeU, axisU+sizeV, axisV+pad) as the labels
    /// uniform: the count, then r0 (projection, part+1, opacity, printed), r1…r3 (the wrap a full turn for cylindrical),
    /// r4 the whole picture, r5 no rotation and no reach limit.
    public static func labelsFromDecal(_ p: [Float]) -> Data {
        var f = [Float](repeating: 0, count: 4 + 32 * 24)
        if p.count == 16 && p[0] > 0.5 {
            f[0] = 1
            let cyl: Float = p[1] > 0.5 ? 1 : 0
            let r: [Float] = [cyl, p[2], p[3], 0] + Array(p[4 ..< 15]) + [cyl > 0 ? Float(6.28318530718) : 0, 0, 0, 1, 1, 1, 0, 0, 0]
            for (i, x) in r.enumerated() { f[4 + i] = x }
        }
        return f.withUnsafeBytes { Data($0) }
    }

    public func webAccum(_ frames: Int) throws -> [Float] {
        try floats(Data(contentsOf: dir.appendingPathComponent("web_accum_\(frames).bin")))
    }
    /// The web's per-light accumulation after `frames`: numLights layers of w·h vec4 (empty without lights).
    public func webAccumLights(_ frames: Int) throws -> [Float] {
        guard numLights > 0 else { return [] }
        return try floats(Data(contentsOf: dir.appendingPathComponent("web_accumLights_\(frames).bin")))
    }
    public func webIdBuf() throws -> [UInt32] {
        let d = try Data(contentsOf: dir.appendingPathComponent("web_idBuf.bin"))
        return d.withUnsafeBytes { Array($0.bindMemory(to: UInt32.self)) }
    }
    /// Uniform block of frame k (768 B).
    /// A capture from before u.stage holds 752 B a frame: it gets the stage the web then had (cove minimum 40).
    public func uniform(_ k: Int) -> Data {
        let all = buffers["u"]!, stride = all.count / max(frames, 1)
        var u = all.subdata(in: k * stride ..< (k + 1) * stride)
        if stride == 752 { var tail = [Float](repeating: 0, count: 4); tail[0] = 40; tail.withUnsafeBytes { u.append(contentsOf: $0) } }
        // lights 8-15 and their lightK: zero in every capture from before the rig held 16
        if u.count < 1312 { u.append(Data(count: 1312 - u.count)) }
        return u
    }
}

func floats(_ d: Data) -> [Float] { d.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) } }

/// The kernel's resource slots, read from the translated MSL rather than assumed: the `trace`
/// entry point's parameters (`name [[buffer|texture|sampler(n)]]`) and the `_mslBufferSizes`
/// field → buffer-name map from the wgsl2msl header.
public struct TraceSlots {
    public var buffer: [String: Int] = [:], texture: [String: Int] = [:], sampler: [String: Int] = [:]
    public var sizeFields: [(field: Int, name: String)] = []   // in struct order
    public var sizesSlot = -1

    public init(msl: String, entry: String = "trace") throws {
        guard let a = msl.range(of: "kernel void \(entry)("), let b = msl.range(of: ") {", range: a.upperBound ..< msl.endIndex) else {
            throw GPUError.missingFunction(entry)
        }
        let sig = String(msl[a.upperBound ..< b.lowerBound])
        let re = try NSRegularExpression(pattern: #"([A-Za-z_]\w*)\s*\[\[(buffer|texture|sampler)\((\d+)\)\]\]"#)
        for mm in re.matches(in: sig, range: NSRange(sig.startIndex..., in: sig)) {
            let name = String(sig[Range(mm.range(at: 1), in: sig)!]), kind = String(sig[Range(mm.range(at: 2), in: sig)!])
            let n = Int(sig[Range(mm.range(at: 3), in: sig)!])!
            switch kind {
            case "buffer": if name == "_buffer_sizes" { sizesSlot = n } else { buffer[name] = n }
            case "texture": texture[name] = n
            default: sampler[name] = n
            }
        }
        let hdr = try NSRegularExpression(pattern: #"_mslBufferSizes\.size(\d+) = byte size of (\w+)"#)
        var names: [Int: String] = [:]
        for mm in hdr.matches(in: msl, range: NSRange(msl.startIndex..., in: msl)) {
            names[Int(msl[Range(mm.range(at: 1), in: msl)!])!] = String(msl[Range(mm.range(at: 2), in: msl)!])
        }
        guard let s = msl.range(of: "struct _mslBufferSizes {"), let e = msl.range(of: "};", range: s.upperBound ..< msl.endIndex) else {
            throw GPUError.compile("no _mslBufferSizes struct")
        }
        let body = String(msl[s.upperBound ..< e.lowerBound])
        let fre = try NSRegularExpression(pattern: #"uint size(\d+);"#)
        for mm in fre.matches(in: body, range: NSRange(body.startIndex..., in: body)) {
            let f = Int(body[Range(mm.range(at: 1), in: body)!])!
            sizeFields.append((f, names[f] ?? ""))
        }
    }
}

public struct ReplayResult {
    public var width: Int, height: Int
    /// frame count → accum (w·h·4 f32: Σrgb, Σ1).
    public var accum: [Int: [Float]] = [:]
    /// frame count → accumLights (numLights layers of w·h·4 f32), read only when the capture has lights.
    public var accumLights: [Int: [Float]] = [:]
    public var idBuf: [UInt32] = []
    public var gpuSeconds: Double = 0
}

public var traceKernelURL: URL { KernelPaths.root.appendingPathComponent("msl/trace.metal") }

/// Runs the naga-translated `trace` over a capture: same buffers, textures and samplers, same
/// uniforms per frame, same ceil(w/8)×ceil(h/8) grid of 8×8 groups, one dispatch per frame.
/// Reads accum back after every frame count in `snapshots` (≤ frames).
/// `.relaxed` is the math mode whose output matches Chrome 154 / Dawn on this Mac: against the web's
/// own accum on the torch capture, relaxed leaves 13 of 64,000 pixels off by ≤ 3e-8 after one
/// frame, where `.safe` leaves 2,037 off by up to 3.9e-3 and `.fast` 570 off by up to 2.1e-2.
public func replayTrace(_ cap: TraceCapture, frames: Int, snapshots: [Int], ctx: GPUContext,
                        mathMode: KernelMath = .relaxed) throws -> ReplayResult {
    let dev = ctx.device
    let msl = try String(contentsOf: traceKernelURL, encoding: .utf8)
    let slots = try TraceSlots(msl: msl)
    let opts = MTLCompileOptions()
    opts.languageVersion = .version3_1
    mathMode.apply(to: opts)
    let lib: MTLLibrary
    do { lib = try dev.makeLibrary(source: msl, options: opts) } catch { throw GPUError.compile("trace: \(error)") }
    let pipe = try ctx.makePipeline(lib, function: "trace")

    // buffers: captured bytes, or zeroed targets of the size the web bound
    var mtlBuf: [String: MTLBuffer] = [:], boundSize: [String: Int] = [:]
    for (name, data) in cap.buffers where name != "u" {
        guard let b = data.withUnsafeBytes({ dev.makeBuffer(bytes: $0.baseAddress!, length: max(data.count, 16), options: .storageModeShared) }) else {
            throw GPUError.allocation(name)
        }
        mtlBuf[name] = b; boundSize[name] = data.count
    }
    for (name, size) in cap.targetSizes {
        guard let b = dev.makeBuffer(length: size, options: .storageModeShared) else { throw GPUError.allocation(name) }
        memset(b.contents(), 0, size)
        mtlBuf[name] = b; boundSize[name] = size
    }
    for name in slots.buffer.keys where name != "u" && mtlBuf[name] == nil {
        throw GPUError.allocation("capture has no buffer for kernel parameter \(name)")
    }

    var mtlTex: [String: MTLTexture] = [:]
    for t in cap.textures {
        let d = MTLTextureDescriptor()
        switch t.format {
        case "rgba16float": d.pixelFormat = .rgba16Float
        case "rgba8unorm": d.pixelFormat = .rgba8Unorm
        case "rgba8unorm-srgb": d.pixelFormat = .rgba8Unorm_srgb
        case "r32float": d.pixelFormat = .r32Float
        default: throw GPUError.allocation("texture format \(t.format)")
        }
        let bpp = t.format == "rgba16float" ? 8 : 4
        d.width = t.width; d.height = t.height; d.mipmapLevelCount = t.mipLevelCount
        d.storageMode = .shared; d.usage = .shaderRead
        if t.dimension == "3d" { d.textureType = .type3D; d.depth = t.depthOrArrayLayers }
        else if slots.texture[t.name] != nil, msl.contains("texture2d_array<float, metal::access::sample> \(t.name)") {
            d.textureType = .type2DArray; d.arrayLength = t.depthOrArrayLayers
        } else { d.textureType = .type2D }
        guard let tex = dev.makeTexture(descriptor: d) else { throw GPUError.allocation(t.name) }
        for l in t.levels {
            let bytes = cap.textureBytes[l.file]!
            bytes.withUnsafeBytes {
                tex.replace(region: MTLRegionMake3D(0, 0, 0, l.width, l.height, l.depth), mipmapLevel: l.mip, slice: l.layer,
                            withBytes: $0.baseAddress!, bytesPerRow: l.width * bpp, bytesPerImage: l.width * l.height * bpp)
            }
        }
        mtlTex[t.name] = tex
    }
    var mtlSamp: [String: MTLSamplerState] = [:]
    func addr(_ s: String) -> MTLSamplerAddressMode { s == "repeat" ? .repeat : s == "mirror-repeat" ? .mirrorRepeat : .clampToEdge }
    for s in cap.samplers {
        let d = MTLSamplerDescriptor()
        d.minFilter = .linear; d.magFilter = .linear
        d.mipFilter = s.mipmap == "linear" ? .linear : .nearest
        d.sAddressMode = addr(s.u); d.tAddressMode = addr(s.v); d.rAddressMode = .clampToEdge
        d.lodMinClamp = 0; d.lodMaxClamp = 32
        guard let st = dev.makeSamplerState(descriptor: d) else { throw GPUError.allocation(s.name) }
        mtlSamp[s.name] = st
    }

    var sizes = slots.sizeFields.map { UInt32(boundSize[$0.name] ?? 0) }
    let W = cap.width, H = cap.height
    var out = ReplayResult(width: W, height: H)
    let accum = mtlBuf["accum"]!
    var k = 0
    for snap in snapshots.sorted() where snap <= frames {
        out.gpuSeconds += try ctx.run("trace \(k)..<\(snap)") { cb in
            guard let enc = cb.makeComputeCommandEncoder() else { throw GPUError.commandBuffer("encoder") }
            enc.setComputePipelineState(pipe)
            for (name, slot) in slots.buffer where name != "u" { enc.setBuffer(mtlBuf[name]!, offset: 0, index: slot) }
            for (name, slot) in slots.texture {
                guard let t = mtlTex[name] else { throw GPUError.allocation("capture has no texture \(name)") }
                enc.setTexture(t, index: slot)
            }
            for (name, slot) in slots.sampler {
                guard let s = mtlSamp[name] else { throw GPUError.allocation("capture has no sampler \(name)") }
                enc.setSamplerState(s, index: slot)
            }
            enc.setBytes(&sizes, length: sizes.count * 4, index: slots.sizesSlot)
            while k < snap {
                let u = cap.uniform(k)
                u.withUnsafeBytes { enc.setBytes($0.baseAddress!, length: 1312, index: slots.buffer["u"]!) }
                enc.dispatchThreadgroups(MTLSize(width: cap.dispatch.0, height: cap.dispatch.1, depth: 1),
                                         threadsPerThreadgroup: MTLSize(width: 8, height: 8, depth: 1))
                k += 1
            }
            enc.endEncoding()
        }
        let p = accum.contents().bindMemory(to: Float.self, capacity: W * H * 4)
        out.accum[snap] = Array(UnsafeBufferPointer(start: p, count: W * H * 4))
        if cap.numLights > 0, let al = mtlBuf["accumLights"] {
            let n = min(al.length / 4, W * H * 4 * cap.numLights)
            out.accumLights[snap] = Array(UnsafeBufferPointer(start: al.contents().bindMemory(to: Float.self, capacity: n), count: n))
        }
    }
    let ip = mtlBuf["idBuf"]!.contents().bindMemory(to: UInt32.self, capacity: W * H)
    out.idBuf = Array(UnsafeBufferPointer(start: ip, count: W * H))
    return out
}

/// Per-region comparison of two accumulations of the same frame count.
public struct ParityStats: CustomStringConvertible {
    public var frames = 0
    public var tiles = 0
    /// max over 16×16 tiles of |mean_native − mean_web| / mean_web, on the tile's rgb sum.
    public var maxTileRel = 0.0
    public var maxTileAt = (0, 0)
    public var maxTileWeb = 0.0
    /// pixels whose max channel |Δ| exceeds 1% / 10% of the web pixel's max channel (floor 1e-3).
    public var px1 = 0, px10 = 0
    public var bitEqual = 0
    public var nanWeb = 0, nanNative = 0
    public var maxAbs = 0.0
    public var pixels = 0
    public var idMismatch = 0

    public var description: String {
        String(format: "frames %d: tiles %d, max tile rel %.3e (tile %d,%d web %.4f), px >1%% %d, >10%% %d of %d, bit-equal %d, max |d| %.3e, NaN web %d native %d, idBuf mismatch %d",
               frames, tiles, maxTileRel, maxTileAt.0, maxTileAt.1, maxTileWeb, px1, px10, pixels, bitEqual, maxAbs, nanWeb, nanNative, idMismatch)
    }
}

public func compareAccum(web: [Float], native: [Float], width W: Int, height H: Int, frames: Int, tile: Int = 16) -> ParityStats {
    var s = ParityStats(); s.frames = frames; s.pixels = W * H
    let inv = 1 / Double(frames)
    for i in 0 ..< W * H {
        var wm = 0.0, d = 0.0, eq = true
        for c in 0 ..< 4 {
            let a = web[i * 4 + c], b = native[i * 4 + c]
            if a.bitPattern != b.bitPattern { eq = false }
            if c == 3 { continue }
            if a.isNaN || a.isInfinite { s.nanWeb += 1 }
            if b.isNaN || b.isInfinite { s.nanNative += 1 }
            wm = max(wm, Double(a) * inv)
            d = max(d, abs(Double(b) - Double(a)) * inv)
        }
        if eq { s.bitEqual += 1 }
        s.maxAbs = max(s.maxAbs, d.isNaN ? .infinity : d)
        let r = d / max(wm, 1e-3)
        if !(r <= 0.01) { s.px1 += 1 }
        if !(r <= 0.10) { s.px10 += 1 }
    }
    for ty in stride(from: 0, to: H, by: tile) {
        for tx in stride(from: 0, to: W, by: tile) {
            var sw = 0.0, sn = 0.0, n = 0
            for y in ty ..< min(ty + tile, H) {
                for x in tx ..< min(tx + tile, W) {
                    let i = (y * W + x) * 4
                    for c in 0 ..< 3 { sw += Double(web[i + c]); sn += Double(native[i + c]) }
                    n += 1
                }
            }
            sw /= Double(n * frames); sn /= Double(n * frames)
            let r = abs(sn - sw) / max(sw, 1e-4)
            s.tiles += 1
            if !(r <= s.maxTileRel) { s.maxTileRel = r.isNaN ? .infinity : r; s.maxTileAt = (tx / tile, ty / tile); s.maxTileWeb = sw }
        }
    }
    return s
}

/// Resolved linear RGBA (accum.rgb / frames × exposure, alpha 1) for PNG output.
public func resolveAccum(_ a: [Float], frames: Int, exposure: Float) -> [Float] {
    var o = [Float](repeating: 1, count: a.count)
    let k = exposure / Float(frames)
    for i in stride(from: 0, to: a.count, by: 4) { for c in 0 ..< 3 { o[i + c] = a[i + c] * k } }
    return o
}
