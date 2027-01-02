import CoreGraphics
import Foundation
import Metal
import RendreDenoise
import RendreGPU
import RendreShared

/// Motion blur by moments. The shutter is `blur` of one frame's time, centered on the frame's own time; a frame is M
/// moments inside it, each traced with everything posed at its own time, the frame's samples shared out among them.
/// The moments are averaged in linear light before the denoiser, the display transform and the dither.
enum MotionBlur {
    static let leastSamples = 8, mostMoments = 32

    /// M for a frame of `samples`: as many as give each at least 8 samples, 32 at most.
    static func count(samples: Int) -> Int { max(1, min(mostMoments, samples / leastSamples)) }

    /// The clip progress of moment `j` of `m` in frame `frame`, whose own progress is frame / denom. Past either end it
    /// holds, or wraps when the animation loops.
    static func progress(frame: Int, moment j: Int, of m: Int, blur: Double, denom: Int, loop: Bool) -> Double {
        let open = Document.mutated("blurHalfShutter") ? blur / 2 : blur
        let p = (Double(frame) + open * ((Double(j) + 0.5) / Double(m) - 0.5)) / Double(max(1, denom))
        if loop && !Document.mutated("blurNoWrap") { return p - p.rounded(.down) }
        return Document.mutated("blurNoHold") ? p : min(1, max(0, p))
    }

    /// sRGB's own curve, both ways: a picture laid over another is mixed in light, not in code values.
    static func linear(_ v: Float) -> Float { v <= 0.04045 ? v / 12.92 : powf((v + 0.055) / 1.055, 2.4) }
    static func encoded(_ v: Float) -> Float { v <= 0.0031308 ? v * 12.92 : 1.055 * powf(v, 1 / 2.4) - 0.055 }
}

extension StillJob {
    /// Whether another moment's job would trace and present exactly what this one does: nothing moved in the shutter.
    func sameMoment(as o: StillJob, width W: Int, height H: Int) -> Bool {
        if momentWords(0, sample: 0, top: 0, h: H, width: W, height: H) != o.momentWords(0, sample: 0, top: 0, h: H, width: W, height: H) { return false }
        if accel !== o.accel || sphAccel !== o.sphAccel || subAccels.count != o.subAccels.count || filterBits != o.filterBits { return false }
        if mixFloats != o.mixFloats { return false }
        if bufs.count != o.bufs.count || tex.count != o.tex.count { return false }
        for (k, b) in bufs {
            guard let c = o.bufs[k] else { return false }
            if b !== c && (b.length != c.length || memcmp(b.contents(), c.contents(), b.length) != 0) { return false }
        }
        for (k, t) in tex where o.tex[k] !== t { return false }
        return true
    }

    /// The words of one sample of this job's moment over frame rows [top, top + h). `spp` places it in the sample
    /// sequence (0 overwrites and writes the ids), `sample` seeds it.
    func momentWords(_ spp: Int, sample s: Int, top: Int, h: Int, width W: Int, height H: Int) -> [UInt32] {
        var w = renderer.uniform(camera: camera, width: W, height: h, tanFov: tanFov * Double(h) / Double(H),
                                 forwardShift: tanFov * (1 - Double(2 * top + h) / Double(H)),
                                 frame: UInt32(s + 77777 + Self.seedOffset), spp: Float(spp), selected: -1, over: words, photo: false)
        w[34] = lensWords.0; w[35] = lensWords.1   // this moment's depth of field, not the live stage's
        w[36] = Float(0).bitPattern
        catcherWords(&w)
        return w
    }

    /// A frame whose moments differ. `self` is the frame's own time: its image style, background and exposure present
    /// the average. Each band: every moment traced into a scratch layer, its lights folded in at its own mix, and the
    /// pixels added to what their primary hit is there (a surface, the flat white floor, or nothing), since the
    /// present pass paints the background and the flat floor by that hit. Each of those averages is denoised and
    /// presented on its own, and the three are laid over one another in linear light by their share of the shutter.
    func runMoments(progress: @escaping @Sendable (StillProgress) -> Void) throws -> StillResult {
        let t0 = Date()
        var res = StillResult(url: url)
        res.startFootprint = processFootprintBytes()
        let (W, H) = settings.size
        let spp = max(1, settings.samples), M = moments.count, fmt = settings.format
        res.width = W; res.height = H; res.requested = spp
        guard fmt.isDisplay, W >= 2, H >= 2, max(W, H) <= StillSettings.maxLongEdge, M >= 2, spp >= M else { throw Failure(description: "motion blur can't render this frame") }
        let sp = try k.still()
        let dev = k.ctx.device, q = Self.queue
        let dn = settings.denoise ? try Self.denoiser() : nil
        var overlap = 0, alignment = 1
        if let dn { let t = try dn.tiling(); overlap = t.overlap; alignment = t.alignment }
        let u0 = momentWords(0, sample: 0, top: 0, h: H, width: W, height: H)
        func uf(_ w: [UInt32], _ i: Int) -> Float { Float(bitPattern: w[i]) }
        let white = uf(u0, 176) > 0.5, floorId = u0[32] &+ 1, exposure = uf(u0, 29)
        let cut = settings.transparent && fmt.hasAlpha

        // bands: the apron is traced again by the band beside it
        let own = ownLayout(u0, overlap: overlap, alignment: alignment)
        let budget = debug.bandPixels ?? Self.maxBandPixels / 2
        var apron = own.apron, bandRows = H
        if W * H > budget {
            let align = max(1, alignment)
            apron = max(apron, (max(overlap, 2) + align - 1) / align * align)
            bandRows = max(align, (budget / W - 2 * apron) / align * align)
        } else { apron = 0 }
        let bands = (H + bandRows - 1) / bandRows
        res.bands = bands; res.bandRows = bandRows; res.apron = apron
        let maxBH = min(H, bandRows + 2 * apron), px = W * maxBH

        func shared(_ n: Int, _ label: String) throws -> MTLBuffer {
            guard let b = dev.makeBuffer(length: max(16, n), options: .storageModeShared) else { throw GPUError.allocation("\(label) \(n) B") }
            return b
        }
        let maxL = moments.map(\.nL).max() ?? 0
        let accum = try shared(px * 16, "accum"), ids = try shared(px * 4, "idBuf")
        let lightsBuf = maxL > 0 ? try shared(maxL * px * 16, "accumLights") : nil
        let mixed = maxL > 0 ? try shared(px * 16, "mixed") : nil
        let alb = dn != nil ? try shared(px * 16, "aovAlb") : nil, nrm = dn != nil ? try shared(px * 16, "aovNrm") : nil
        // what the denoiser and the present pass read, one class at a time
        let color = try shared(px * 16, "color"), clsIds = try shared(px * 4, "classIds")
        let clsAlb = dn != nil ? try shared(px * 16, "classAlb") : nil, clsNrm = dn != nil ? try shared(px * 16, "classNrm") : nil
        let out = dn != nil ? try shared(px * 16, "denoised") : nil
        let mixBuf = try shared(max(maxL, 1) * 16, "lightMix")
        let td = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: StillPipelines.format, width: W, height: maxBH, mipmapped: false)
        td.usage = [.renderTarget]; td.storageMode = GPUStorage.textureMode(dev)
        guard let target = dev.makeTexture(descriptor: td) else { throw GPUError.allocation("present target \(W)×\(maxBH)") }
        let file = try RowFile(bytesPerRow: W * fmt.bits / 2)

        // 0 nothing, 1 a surface, 2 the flat white floor
        let classes = 3
        var sum = (0 ..< classes).map { _ in [SIMD3<Float>](repeating: .zero, count: px) }
        var count = (0 ..< classes).map { _ in [Float](repeating: 0, count: px) }
        var gAlb = dn != nil ? (0 ..< classes).map { _ in [SIMD4<Float>](repeating: .zero, count: px) } : []
        var gNrm = gAlb
        var classId = [UInt32](repeating: 0, count: px)

        var slicer = TraceSlicer()
        var traced = 0.0, denoised = 0.0
        for b in 0 ..< bands {
            let y0 = b * bandRows, y1 = min(H, y0 + bandRows)
            let p0 = max(0, y0 - apron), p1 = min(H, y1 + apron), bh = p1 - p0, n = W * bh
            let core = (y0 - p0) ..< (y1 - p0)
            for c in 0 ..< classes {
                for i in 0 ..< n { sum[c][i] = .zero; count[c][i] = 0 }
                if dn != nil { for i in 0 ..< n { gAlb[c][i] = .zero; gNrm[c][i] = .zero } }
            }
            for i in 0 ..< n { classId[i] = 0 }

            var start = 0
            for (j, mo) in moments.enumerated() {
                if isCancelled { res.stopped = true; res.totalSeconds = Date().timeIntervalSince(t0); return res }
                let nj = spp / M + (j < spp % M ? 1 : 0)
                let tb = Date()
                let nL = mo.nL
                func words(_ spp: Int, _ s: Int) -> [UInt32] {
                    var w = mo.momentWords(spp, sample: s, top: p0, h: bh, width: W, height: H)
                    w[43] = Float(nL).bitPattern
                    return w
                }
                /// One buffer: `count` samples of rows [cursor, cursor + rows), from `first` on; `ids` alone: one short path.
                func buffer(_ first: Int, _ count: Int, cursor: Int, rows: Int, idsOnly: Bool) throws {
                    guard let cb = q.makeCommandBuffer() else { throw GPUError.allocation("command buffer") }
                    for i in 0 ..< count {
                        var w = idsOnly ? words(0, start) : words(first + i, first + i)
                        w[37] = Float(cursor).bitPattern
                        if idsOnly { w[15] = 1 }
                        mo.encodeTrace(cb, w, accum: accum, ids: ids, lights: nL > 0 ? lightsBuf : nil, width: W, rows: rows, place: nil)
                    }
                    cb.commit(); cb.waitUntilCompleted()
                    if let e = cb.error { throw GPUStop(error: e as NSError) }
                    let ms = max(0.01, (cb.gpuEndTime - cb.gpuStartTime) * 1000)
                    res.commandBuffers += 1; res.longestCommandBufferMs = max(res.longestCommandBufferMs, ms)
                    if !idsOnly { slicer.measured(ms: ms, rows: rows, samples: count) }
                }
                var tries = 0
                while true {
                    do {
                        // the moment's primary hits (sample 0 of the sequence), then its own samples onto zero
                        var cursor = 0
                        while cursor < bh {
                            let rows = min(bh - cursor, max(8, slicer.plan(rows: bh, cursor: cursor, samplesLeft: 1).rows))
                            try buffer(0, 1, cursor: cursor, rows: rows, idsOnly: true)
                            cursor += rows
                        }
                        memset(accum.contents(), 0, n * 16)
                        if let lightsBuf, nL > 0 { memset(lightsBuf.contents(), 0, nL * n * 16) }
                        var s = 0; cursor = 0
                        while s < nj {
                            if isCancelled { res.stopped = true; res.totalSeconds = Date().timeIntervalSince(t0); return res }
                            let (rows, k) = slicer.plan(rows: bh, cursor: cursor, samplesLeft: nj - s)
                            try buffer(start + s, k, cursor: cursor, rows: rows, idsOnly: false)
                            cursor += rows
                            if cursor >= bh { cursor = 0; s += k }
                        }
                        break
                    } catch is GPUStop where tries < 3 {
                        tries += 1; res.bandRetries += 1; slicer.shrink()
                    } catch let e as GPUStop { throw Failure(description: Self.stopped(e, band: b + 1, of: bands, retried: true)) }
                }
                // lights at this moment's mix, and the guides it saw
                var radiance = accum
                if let cb = q.makeCommandBuffer() {
                    if let lightsBuf, let mixed, nL > 0 {
                        mo.mixFloats.withUnsafeBytes { _ = memcpy(mixBuf.contents(), $0.baseAddress!, min($0.count, mixBuf.length)) }
                        mo.encodeMix(cb, sp, accum: accum, lights: lightsBuf, mix: mixBuf, out: mixed, width: W, height: bh, layers: nL)
                        radiance = mixed
                    }
                    if let alb, let nrm { mo.encodeAOV(cb, sp, words(start + nj - 1, start + nj - 1), alb: alb, nrm: nrm, rowOffset: 0, width: W, height: bh) }
                    cb.commit(); cb.waitUntilCompleted()
                    if let e = cb.error { throw Failure(description: "the guide pass failed: \(e.localizedDescription)") }
                }
                let r = radiance.contents().assumingMemoryBound(to: Float.self)
                let id = ids.contents().assumingMemoryBound(to: UInt32.self)
                let a = alb?.contents().assumingMemoryBound(to: SIMD4<Float>.self), nn = nrm?.contents().assumingMemoryBound(to: SIMD4<Float>.self)
                let e = exposure != 0 ? uf(words(0, 0), 29) / exposure : 1
                let weight = Float(nj)
                for i in 0 ..< n {
                    let h = id[i], c = h == 0 ? 0 : white && h == floorId ? 2 : 1
                    sum[c][i] += SIMD3(r[i * 4], r[i * 4 + 1], r[i * 4 + 2]) * e
                    count[c][i] += weight
                    if c == 1 { classId[i] = h }
                    if let a, let nn { gAlb[c][i] += a[i] * weight; gNrm[c][i] += nn[i] * weight }
                }
                traced += Date().timeIntervalSince(tb)
                start += nj
                let done = (Double(b) + Double(j + 1) / Double(M)) / Double(bands)
                progress(StillProgress(phase: .tracing, fraction: done * 0.95, samples: start, of: spp, band: b + 1, bands: bands, etaSeconds: nil))
            }

            let S = Float(spp)
            var shown = [Float](repeating: 0, count: W * core.count * 4)
            var alpha = [Float](repeating: 0, count: W * core.count)
            let flat = Document.mutated("blurAveragesDisplay")   // red: the layers mixed as code values
            for c in 0 ..< classes {
                // which pixels of the band's own rows hold this class, and whether any does at all
                var any = false
                for p in 0 ..< W * core.count where count[c][core.lowerBound * W + p] > 0 { any = true; break }
                guard any else { continue }
                let cf = color.contents().assumingMemoryBound(to: Float.self), ci = clsIds.contents().assumingMemoryBound(to: UInt32.self)
                for i in 0 ..< n {
                    let w = count[c][i]
                    var v: SIMD3<Float>
                    if w == S { v = sum[c][i] }   // the whole shutter: the sum itself
                    else if w > 0 { v = sum[c][i] * (S / w) }
                    else { v = sum[0][i] + sum[1][i] + sum[2][i] }   // not here: the whole average, for the filters that read neighbors
                    cf[i * 4] = v.x; cf[i * 4 + 1] = v.y; cf[i * 4 + 2] = v.z; cf[i * 4 + 3] = S
                    ci[i] = c == 0 ? 0 : c == 2 ? floorId : classId[i]
                }
                var src = color
                if let dn, let clsAlb, let clsNrm, let out, c != 0 {
                    let td = Date()
                    let a = clsAlb.contents().assumingMemoryBound(to: SIMD4<Float>.self), nn = clsNrm.contents().assumingMemoryBound(to: SIMD4<Float>.self)
                    for i in 0 ..< n {
                        let w = count[c][i]
                        var al: SIMD4<Float>, no: SIMD4<Float>
                        if w > 0 { al = gAlb[c][i] / w; no = gNrm[c][i] / w }
                        else { al = (gAlb[0][i] + gAlb[1][i] + gAlb[2][i]) / S; no = (gNrm[0][i] + gNrm[1][i] + gNrm[2][i]) / S }
                        a[i] = al; nn[i] = SIMD4(no.x * 2 - 1, no.y * 2 - 1, no.z * 2 - 1, no.w)
                    }
                    try dn.denoise(color: color, albedo: clsAlb, normal: clsNrm, output: out, width: W, height: bh, pixelStride: 16, inputScale: 1 / S, maxMemoryMB: Self.denoiseMemoryMB)
                    src = out
                    denoised += Date().timeIntervalSince(td)
                }
                var pu = momentWords(spp - 1, sample: spp - 1, top: p0, h: bh, width: W, height: H)
                pu[37] = Float(p0).bitPattern; pu[46] = Float(H).bitPattern; pu[43] = Float(0).bitPattern
                guard let cb = q.makeCommandBuffer() else { throw GPUError.allocation("present") }
                let rp = MTLRenderPassDescriptor()
                rp.colorAttachments[0].texture = target; rp.colorAttachments[0].loadAction = .dontCare; rp.colorAttachments[0].storeAction = .store
                guard let enc = cb.makeRenderCommandEncoder(descriptor: rp) else { throw GPUError.allocation("present encoder") }
                enc.setViewport(MTLViewport(originX: 0, originY: 0, width: Double(W), height: Double(bh), znear: 0, zfar: 1))
                enc.setRenderPipelineState(sp.presentFor(pu, alpha: cut))
                pu.withUnsafeBytes { enc.setFragmentBytes($0.baseAddress!, length: 1312, index: 0) }
                enc.setFragmentBuffer(src, offset: 0, index: 1); enc.setFragmentBuffer(clsIds, offset: 0, index: 2)
                let al = bufs["accumLights"]!
                enc.setFragmentBuffer(al, offset: 0, index: 3); enc.setFragmentBuffer(mixBuf, offset: 0, index: 4)
                var st = style.block(rowOff: p0, fullH: H)
                enc.setFragmentBytes(&st, length: 32, index: 5)
                var sizes: [UInt32] = [UInt32(clamping: n * 16), UInt32(clamping: n * 4), UInt32(clamping: al.length), UInt32(clamping: mixBuf.length)]
                enc.setFragmentBytes(&sizes, length: sizes.count * 4, index: 30)
                enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
                enc.endEncoding()
                cb.commit(); cb.waitUntilCompleted()
                if let e = cb.error { throw Failure(description: "the present pass failed: \(e.localizedDescription)") }
                var f = [Float](repeating: 0, count: W * core.count * 4)
                try f.withUnsafeMutableBytes { try GPUStorage.read(target, region: MTLRegionMake2D(0, core.lowerBound, W, core.count), into: $0.baseAddress!, bytesPerRow: W * 16) }
                for p in 0 ..< W * core.count {
                    let share = count[c][core.lowerBound * W + p] / S
                    if share == 0 { continue }
                    let o = p * 4
                    if share == 1 { for k in 0 ..< 3 { shown[o + k] = f[o + k] }; alpha[p] = cut ? f[o + 3] : 1; continue }
                    let a = share * (cut ? min(max(f[o + 3], 0), 1) : 1)
                    for k in 0 ..< 3 { let v = min(max(f[o + k], 0), 1); shown[o + k] += (flat ? v : MotionBlur.linear(v)) * a }
                    alpha[p] += a
                }
            }
            // pixels shared between layers are still sums in light
            for p in 0 ..< W * core.count {
                let i = core.lowerBound * W + p, o = p * 4
                if count[0][i] != S && count[1][i] != S && count[2][i] != S {
                    for k in 0 ..< 3 {
                        let v = alpha[p] > 0 ? min(shown[o + k] / alpha[p], 1) : 0
                        shown[o + k] = flat ? v : MotionBlur.encoded(v)
                    }
                }
                shown[o + 3] = cut ? alpha[p] : 1
            }

            if preview != nil && !settings.transparent, let img = Self.smallImage(shown, width: W, rows: core.count) { if bands == 1 { preview?(img) } }
            if fmt.bits == 8 {
                let o = Dither.rgba8(shown, width: W, y0: y0, opaque: !cut)
                try o.withUnsafeBytes { try file.append($0) }
            } else {
                var o = [UInt16](repeating: 0, count: shown.count)
                for i in stride(from: 0, to: shown.count, by: 4) {
                    for c in 0 ..< 3 { o[i + c] = UInt16(min(max(shown[i + c], 0), 1) * 65535 + 0.5).littleEndian }
                    o[i + 3] = (cut ? UInt16(min(max(shown[i + 3], 0), 1) * 65535 + 0.5) : 65535).littleEndian
                }
                try o.withUnsafeBytes { try file.append($0) }
            }
        }
        progress(StillProgress(phase: .saving, fraction: 0.99, samples: spp, of: spp, band: bands, bands: bands, etaSeconds: nil))
        let tw = Date()
        try file.writeImage(width: W, bitsPerComponent: fmt.bits, float: false, alpha: cut ? .last : .noneSkipLast,
                            space: CGColorSpace(name: CGColorSpace.sRGB)!, type: fmt.type, properties: settings.fileProperties, to: url)
        res.saved = true; res.samples = spp; res.ownSamples = spp
        res.traceSeconds = traced; res.denoiseSeconds = denoised; res.writeSeconds = Date().timeIntervalSince(tw)
        res.totalSeconds = Date().timeIntervalSince(t0)
        res.peakFootprint = processFootprintBytes(); res.lifetimeMaxFootprint = lifetimeMaxFootprint()
        return res
    }

    /// The band as the progress panel shows it, no wider than 860 × 620.
    static func smallImage(_ f: [Float], width W: Int, rows H: Int) -> CGImage? {
        let fit = min(860 / Double(W), 620 / Double(H), 1), w = max(1, Int(Double(W) * fit)), h = max(1, Int(Double(H) * fit))
        var px = [UInt8](repeating: 255, count: w * h * 4)
        for y in 0 ..< h {
            let sy = min(H - 1, y * H / h)
            for x in 0 ..< w { let i = (sy * W + min(W - 1, x * W / w)) * 4; for c in 0 ..< 3 { px[(y * w + x) * 4 + c] = UInt8(min(max(f[i + c], 0), 1) * 255 + 0.5) } }
        }
        guard let prov = CGDataProvider(data: Data(px) as CFData) else { return nil }
        return CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: w * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                       bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue), provider: prov, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
    }
}
