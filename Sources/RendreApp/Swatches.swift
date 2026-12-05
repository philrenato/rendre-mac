import AppKit
import ImageIO
import Metal
import UniformTypeIdentifiers
import RendreDoc
import RendreScene
import RendreShared

/// The drawer's swatches: each library material rendered by trace_lean on SwatchStage's sphere, one
/// shared GPU scene whose only per-material change is the sphere's partMats word (every library row is
/// already in its mats buffer). A PNG per material lands in the cache, named by SwatchStage.key, so a
/// later launch reads it instead of rendering. The app ships the whole library pre-rendered the same way
/// (`Rendre --bake-swatches`, Contents/Resources/swatches): a cell reads its PNG from disk the moment it is
/// configured, and only a key the bundle lacks (a changed kernel or material) is traced here.
///
/// Memory: decoded swatches are held for at most `held` materials, least recently shown dropped first; a
/// dropped one reloads from its file. The drawer's cells keep their own reference while on screen.
///
/// Scheduling: a swatch is traced in command buffers of `chunk` samples, one at a time on the viewports' queue, submitted only while no window's
/// camera is moving and no viewport frame is in flight; viewports in turn skip a frame while a swatch
/// is in flight. Requests from the drawer's visible cells jump the queue.
@MainActor
final class Swatches {
    static let shared = Swatches()
    static let ready = Notification.Name("RendreSwatchReady")
    /// The editor's preview sphere landed (previewImage).
    static let previewReady = Notification.Name("RendreSwatchPreview")

    let catalog: MaterialCatalog?
    let cacheDirectory: URL
    /// The pre-rendered library inside the app bundle; nil outside a bundle, in a bake, or with RENDRE_SWATCH_NO_BUNDLE.
    let bundleDirectory: URL?
    private var keys: [String] = []
    /// The library rows and the kernels' digest the keys are made from (setDispersionAdvanced re-keys from them).
    private var rows: [Material] = []
    private var kernelDigest = ""
    /// Preferences › Advanced dispersion as the stage traces it (u[44]); the rows that split light are keyed by it.
    private(set) var dispersionAdvanced = Prefs.dispersionAdvanced
    /// The mode the swatch in progress started in: one finished after a change is traced again, not filed.
    private var currentMode = false
    private var images: [Int: NSImage] = [:]
    /// Materials in `images`, least recently used first.
    private var recent: [Int] = []
    static let held = 160
    private var queue: [Int] = []
    private var queued = Set<Int>()
    private(set) var inFlight = false
    /// The swatch being traced and the samples it has so far.
    private var current: Int?
    private var currentSpp = 0
    /// Samples per command buffer: about 7 ms of GPU on an M1 Max, so a viewport waits at most that long.
    static let chunk = 12
    private var stage: (scene: GPUScene, renderer: LiveRenderer, camera: OrbitCamera)?
    private var stageState = 0   // 0 not started, 1 building, 2 ready, 3 failed
    var stageFailed: Bool { stageState == 3 }
    private var timer: Timer?
    /// GPU milliseconds per swatch (all its command buffers), most recent last.
    private(set) var gpuMs: [Double] = []
    /// The editor's record waiting to be rendered on the stage; only the latest is kept.
    private var previewWanted: (record: MatRecord, mm: Double, pictures: [TextureEntry], owner: ObjectIdentifier?)?
    /// The window the preview rendering now (or last) was asked by: each window shows only its own.
    private(set) var previewOwner: ObjectIdentifier?
    /// The pictures in the stage's matTex, by id, in layer order.
    private var stagePictures: [String] = []
    private(set) var previewImage: NSImage?
    private(set) var previewCount = 0
    /// `current` while the stage renders the editor's preview.
    private static let previewJob = -1

    private init() {
        let lib = try? SharedData.materials(in: AppPaths.shared)
        catalog = lib.map { MaterialCatalog(library: $0, aliases: try? SharedData.aliases(in: AppPaths.shared), kinds: try? SharedData.kinds(in: AppPaths.shared)) }
        if let d = AppPaths.env("RENDRE_SWATCH_CACHE") {
            cacheDirectory = URL(fileURLWithPath: d, isDirectory: true)
        } else {
            cacheDirectory = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
                .appendingPathComponent("design.renato.rendre/swatches", isDirectory: true)
        }
        try? FileManager.default.createDirectory(at: cacheDirectory, withIntermediateDirectories: true)
        if let b = AppPaths.bundled?.appendingPathComponent("swatches", isDirectory: true), AppPaths.env("RENDRE_SWATCH_NO_BUNDLE") == nil,
           !Document.mutated("swatchNoBundle"), FileManager.default.fileExists(atPath: b.path) {
            bundleDirectory = b
        } else { bundleDirectory = nil }
        if let lib {
            let k = [AppPaths.traceLeanKernel, AppPaths.presentKernel].compactMap { try? Data(contentsOf: $0) }
            let digest = SwatchStage.digest(k)
            rows = lib.materials; kernelDigest = digest
            if AppPaths.env("RENDRE_SWATCH_DISPERSION") == "basic" { dispersionAdvanced = false }   // the bake's first pass
            let adv = dispersionAdvanced
            keys = lib.materials.map { SwatchStage.key(material: $0, kernelDigest: digest, dispersionAdvanced: adv) }
            queue = Array(lib.materials.indices)
            queued = Set(queue)
        }
        timer = Timer.scheduledTimer(withTimeInterval: 1.0 / 30, repeats: true) { _ in
            MainActor.assumeIsolated { Swatches.shared.pump() }
        }
    }

    var heldImages: Int { images.count }
    /// Deletes cache PNGs no library material names under the current kernels; returns how many.
    func pruneCache() -> Int {
        // both modes' files of the rows that split light stay: the bake keeps both
        var want = Set(keys.map { $0 + ".png" })
        for m in rows where SwatchStage.splitsLight(m) {
            for adv in [false, true] { want.insert(SwatchStage.key(material: m, kernelDigest: kernelDigest, dispersionAdvanced: adv) + ".png") }
        }
        let fm = FileManager.default
        let stale = ((try? fm.contentsOfDirectory(atPath: cacheDirectory.path)) ?? []).filter { $0.hasSuffix(".png") && !want.contains($0) }
        for f in stale { try? fm.removeItem(at: cacheDirectory.appendingPathComponent(f)) }
        return stale.count
    }

    /// Where material i's swatch is written when traced here.
    func cacheFile(_ i: Int) -> URL? { i < keys.count ? cacheDirectory.appendingPathComponent(keys[i] + ".png") : nil }
    /// The swatch's file: the bundle's when it holds the key, else the cache's (which may not exist yet).
    func file(_ i: Int) -> URL? {
        guard i < keys.count else { return nil }
        if let b = bundleDirectory?.appendingPathComponent(keys[i] + ".png"), FileManager.default.fileExists(atPath: b.path) { return b }
        return cacheFile(i)
    }
    /// Preferences › Advanced dispersion changed: the stage traces in the new mode, and the rows that split light take
    /// their keys for it, showing the file already made for that mode (the bundle holds both) or tracing it. Every
    /// other row looks the same in both modes and is left alone. A key that did not name the mode let a diamond keep
    /// the picture of whichever mode first traced it.
    func setDispersionAdvanced(_ on: Bool) {
        guard on != dispersionAdvanced else { return }
        dispersionAdvanced = on
        stage?.renderer.setLookWord(44, on ? 1 : 0)
        for (i, m) in rows.enumerated() where i < keys.count && SwatchStage.splitsLight(m) {
            // a gate's red (swatchModeUnkeyed): the old key, which never named the mode
            keys[i] = SwatchStage.key(material: m, kernelDigest: kernelDigest, dispersionAdvanced: on && !Document.mutated("swatchModeUnkeyed"))
            images[i] = nil
            recent.removeAll { $0 == i }
            if !queued.contains(i) && current != i { queue.append(i); queued.insert(i) }
            NotificationCenter.default.post(name: Self.ready, object: nil, userInfo: ["index": i])
        }
        pump()
    }

    /// Materials still to trace, the one in progress included.
    var pending: Int { queue.count + (current != nil && current != Self.previewJob ? 1 : 0) }

    /// The swatch when it exists in memory or on disk; otherwise nil, and the material moves to the front of the queue.
    func image(_ i: Int) -> NSImage? {
        if let im = images[i] { touch(i); return im }
        if let f = file(i), let im = Self.load(f) {
            hold(i, im)
            if queued.remove(i) != nil { queue.removeAll { $0 == i } }
            return im
        }
        prioritize(i)
        return nil
    }

    /// Decoded now, at the drawn size, so the cell never waits on a lazy decode.
    private static func load(_ f: URL) -> NSImage? {
        guard let src = CGImageSourceCreateWithURL(f as CFURL, nil), let cg = CGImageSourceCreateImageAtIndex(src, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary) else { return nil }
        return NSImage(cgImage: cg, size: NSSize(width: cg.width / 2, height: cg.height / 2))
    }

    private func touch(_ i: Int) {
        if let k = recent.lastIndex(of: i) { recent.remove(at: k) }
        recent.append(i)
    }
    private func hold(_ i: Int, _ im: NSImage) {
        images[i] = im
        touch(i)
        guard !Document.mutated("swatchHoldAll") else { return }
        while recent.count > Self.held { images[recent.removeFirst()] = nil }
    }

    /// Requests made between two dequeues keep their order at the queue's front, so a drawer's visible cells
    /// (requested top to bottom) render in reading order; a newer burst goes ahead of an older one.
    func prioritize(_ i: Int) {
        guard i < keys.count, !queue.prefix(burst).contains(i) else { return }
        queue.removeAll { $0 == i }
        queue.insert(i, at: min(burst, queue.count))
        burst = min(burst + 1, queue.count)
        queued.insert(i)
    }
    /// Length of the current burst at the queue's front; pump() resets it when it takes a swatch.
    private var burst = 0

    /// Renders an edited record on the stage, in the swatches' turns (after any viewport frame), into
    /// previewImage; a request made while one renders replaces the one waiting. `pictures` are the record's image
    /// and maps, bound as the stage's layers.
    func preview(_ m: MatRecord, mmPerUnit: Double, pictures: [TextureEntry], owner: ObjectIdentifier? = nil) {
        previewWanted = (m, mmPerUnit, pictures, owner)
        pump()
    }

    private func buildStage() {
        stageState = 1
        DispatchQueue.global(qos: .utility).async {
            do {
                var prep = try PreparedScene.prepare(document: try SwatchStage.document())
                let k = try Kernels.shared()
                let gs = try GPUScene(k, scene: &prep)
                let lr = LiveRenderer(k, scene: gs, prepared: prep)
                _ = lr.ensureTargets(width: SwatchStage.pixels, height: SwatchStage.pixels)
                let cam = OrbitCamera(position: SwatchStage.cameraPosition, target: SwatchStage.center,
                                      fovDegrees: SwatchStage.fovDegrees, groundY: prep.groundY)
                let box = Unchecked((gs, lr, cam))
                DispatchQueue.main.async { MainActor.assumeIsolated {
                    let sw = Swatches.shared
                    box.value.1.setLookWord(44, sw.dispersionAdvanced ? 1 : 0)   // the swatches' own mode, not the scene preparer's
                    sw.stage = box.value; sw.stageState = 2
                } }
            } catch {
                let msg = "\(error)"
                DispatchQueue.main.async { MainActor.assumeIsolated { NSLog("Rendre: swatch stage failed: %@", msg); Swatches.shared.stageState = 3 } }
            }
        }
    }

    /// Submits the next swatch when the GPU is the swatches' turn.
    func pump() {
        guard !inFlight, !queue.isEmpty || previewWanted != nil || current != nil else { return }
        if stageState == 0 { buildStage(); return }
        guard stageState == 2, let st = stage, !Viewport.held, !Viewport.anyBusy, !(owedViewport && Viewport.anyWantsFrame && CACurrentMediaTime() - owedSince < 0.1) else { return }
        if current == nil, let p = previewWanted {
            previewWanted = nil
            previewOwner = p.owner
            let want = p.pictures.map(\.id)
            if !want.isEmpty, !want.allSatisfy(stagePictures.contains), !Document.mutated("previewNoPicture") {
                do { try st.scene.replaceMatTex(p.pictures, device: st.renderer.k.ctx.device); stagePictures = want } catch {
                    NSLog("Rendre: preview picture upload failed: %@", "\(error)")
                }
            }
            let bound = stagePictures
            var f = [Float](repeating: 0, count: MaterialPack.stride)
            let lib = p.pictures
            MaterialPack.pack(&f, 0, p.record, mmPerUnit: p.mm, texLayer: { bound.firstIndex(of: $0) }, texAspect: { id in lib.first { $0.id == id }?.aspect })
            if Document.mutated("mapsIgnored") { f[51] = (f[51] >= 524288 ? 524288 : 0) + f[51].truncatingRemainder(dividingBy: 4) }
            let row = st.scene.baseMaterialRows
            st.scene.writeMaterialRow(row, f)
            current = Self.previewJob; currentSpp = 0; pendingMs = 0
            st.scene.setPartWord(0, UInt32(row))
        }
        if current == nil {
            guard !queue.isEmpty else { return }
            burst = 0
            var i = queue.removeFirst()
            queued.remove(i)
            while images[i] != nil || (file(i).map { FileManager.default.fileExists(atPath: $0.path) } ?? true) {
                guard !queue.isEmpty else { return }
                i = queue.removeFirst(); queued.remove(i)
            }
            current = i; currentSpp = 0; pendingMs = 0; currentMode = dispersionAdvanced
            st.scene.setPartWord(0, UInt32(i))
        }
        let r = st.renderer
        guard let i = current, let cb = r.k.ctx.queue.makeCommandBuffer() else { return }
        let end = min(SwatchStage.samples, currentSpp + Self.chunk)
        var u: [UInt32] = []
        for s in currentSpp ..< end {
            u = r.uniform(camera: st.camera, frame: UInt32(s), spp: Float(s))
            r.encodeTrace(cb, u)
        }
        let done = end == SwatchStage.samples
        if done { r.encodePresent(cb, u) }
        currentSpp = end
        inFlight = true
        cb.addCompletedHandler { cb in
            let ms = (cb.gpuEndTime - cb.gpuStartTime) * 1000
            DispatchQueue.main.async { MainActor.assumeIsolated { Swatches.shared.chunkDone(i, ms: ms, last: done) } }
        }
        cb.commit()
    }
    private var pendingMs = 0.0
    /// Set when a chunk completes; a viewport frame clears it. Turns alternate while a viewport is accumulating.
    /// A viewport that does not draw within 100 ms (an occluded window) forfeits its turn.
    var owedViewport = false
    private var owedSince: CFTimeInterval = 0

    private func chunkDone(_ i: Int, ms: Double, last: Bool) {
        inFlight = false
        owedViewport = true
        owedSince = CACurrentMediaTime()
        pendingMs += ms
        if last { current = nil; if i != Self.previewJob { gpuMs.append(pendingMs) }; finish(i) }
        pump()
    }

    private func finish(_ i: Int) {
        guard let r = stage?.renderer, let px = r.imageBytes() else { return }
        if i == Self.previewJob {
            guard let img = Self.cgImage(Self.masked(px), SwatchStage.pixels) else { return }
            previewImage = NSImage(cgImage: img, size: NSSize(width: SwatchStage.pixels / 2, height: SwatchStage.pixels / 2))
            previewCount += 1
            NotificationCenter.default.post(name: Self.previewReady, object: nil)
            return
        }
        if i < rows.count, SwatchStage.splitsLight(rows[i]), currentMode != dispersionAdvanced {
            if !queued.contains(i) { queue.insert(i, at: 0); queued.insert(i) }   // traced partly in the old mode
            return
        }
        guard let url = cacheFile(i) else { return }
        let rgba = Self.masked(px)
        let n = SwatchStage.pixels
        // Written whole or not at all: pump() skips any material whose file exists, so a torn PNG would never re-render.
        let png = NSMutableData()
        guard let img = Self.cgImage(rgba, n), let dst = CGImageDestinationCreateWithData(png, UTType.png.identifier as CFString, 1, nil) else { return }
        CGImageDestinationAddImage(dst, img, nil)
        guard CGImageDestinationFinalize(dst), (try? (png as Data).write(to: url, options: .atomic)) != nil else { return }
        hold(i, NSImage(cgImage: img, size: NSSize(width: n / 2, height: n / 2)))
        NotificationCenter.default.post(name: Self.ready, object: nil, userInfo: ["index": i])
    }

    /// The presented bgra bytes as premultiplied rgba with the sphere's silhouette as alpha.
    private static func masked(_ px: [UInt8]) -> [UInt8] {
        let n = SwatchStage.pixels
        let (cx, cy, rad) = SwatchStage.silhouette
        var rgba = [UInt8](repeating: 0, count: n * n * 4)
        for y in 0 ..< n {
            for x in 0 ..< n {
                let dx = Double(x) + 0.5 - cx, dy = Double(y) + 0.5 - cy
                let a = max(0, min(1, rad - (dx * dx + dy * dy).squareRoot() + 0.5))
                let k = (y * n + x) * 4
                rgba[k] = UInt8(Double(px[k + 2]) * a + 0.5); rgba[k + 1] = UInt8(Double(px[k + 1]) * a + 0.5)
                rgba[k + 2] = UInt8(Double(px[k]) * a + 0.5); rgba[k + 3] = UInt8(a * 255 + 0.5)
            }
        }
        return rgba
    }

    static func cgImage(_ rgba: [UInt8], _ n: Int) -> CGImage? {
        guard let prov = CGDataProvider(data: Data(rgba) as CFData) else { return nil }
        return CGImage(width: n, height: n, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: n * 4,
                       space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                       provider: prov, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
    }
}
