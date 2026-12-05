import AppKit
import CryptoKit
import ImageIO
import UniformTypeIdentifiers
import RendreScene
import RendreShared

/// The environment library the drawer lists (shared/environments.json, the web's RENDRE_ENV_INDEX order),
/// its thumbnails, and packed domes ready to upload.
///
/// Thumbnails as the web draws them: env/thumbs/<slug>.jpg where the library ships one; 'blank' a flat
/// #0a0a0c; any other (the embedded studio, a studio whose jpg is absent) rtPaintEnvThumb's 160×54
/// v/(1+v), 1/2.2 tone map of the dome, cached as a PNG keyed by the dome's source.
///
/// Packing a 2048×1024 dome (read, half floats, importance tables) runs on a utility queue; the most
/// recent `cacheLimit` packs stay in memory so switching back, and undo, upload without repacking.
@MainActor
final class EnvLibrary {
    static let shared = EnvLibrary()
    static let thumbReady = Notification.Name("RendreEnvThumbReady")

    let entries: [RendreShared.Environment]
    let recipes: [String: StudioRaster.Recipe]
    let thumbCache: URL
    private var thumbs: [String: NSImage] = [:]
    private var painting = Set<String>()
    private var packs: [String: EnvPack.Packed] = [:]
    private var packOrder: [String] = []
    private var waiting: [String: [(Result<EnvPack.Packed, Error>) -> Void]] = [:]
    static let cacheLimit = 4
    /// The recipes, readable off the main actor (scene loading runs on a background queue).
    nonisolated static let recipesForLoading: [String: StudioRaster.Recipe] =
        (try? SharedData.environments(in: AppPaths.shared)).map(StudioRaster.recipes) ?? [:]
    /// Milliseconds per pack (read + half floats + tables), most recent last.
    private(set) var packMs: [Double] = []

    private init() {
        let lib = try? SharedData.environments(in: AppPaths.shared)
        entries = lib?.environments ?? []
        recipes = Self.recipesForLoading
        if let d = AppPaths.env("RENDRE_SWATCH_CACHE") {
            thumbCache = URL(fileURLWithPath: d, isDirectory: true).appendingPathComponent("envthumbs", isDirectory: true)
        } else {
            thumbCache = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
                .appendingPathComponent("design.renato.rendre/envthumbs", isDirectory: true)
        }
        try? FileManager.default.createDirectory(at: thumbCache, withIntermediateDirectories: true)
    }

    func entry(_ slug: String) -> RendreShared.Environment? { entries.first { $0.slug == slug } }

    /// Pictures a person made the environment (rt.droppedEnv), by slug "dropped:<digest>"; a scene saves "studio" in
    /// their place, as the web does.
    private(set) var dropped: [String: EnvImage] = [:]
    func remember(dropped img: EnvImage, slug: String) { dropped[slug] = img }
    static func isDropped(_ slug: String) -> Bool { slug.hasPrefix("dropped:") }

    /// An entry by slug, else by name (case-insensitive).
    func find(_ s: String) -> RendreShared.Environment? {
        entry(s) ?? entries.first { $0.name.lowercased() == s.lowercased() }
    }

    // MARK: thumbnails

    nonisolated static let thumbSize = (w: 160, h: 54)

    /// The thumbnail when it is ready; otherwise nil, and painting starts.
    func thumbnail(_ slug: String) -> NSImage? {
        if let t = thumbs[slug] { return t }
        if slug == "blank" {
            let im = NSImage(size: NSSize(width: Self.thumbSize.w, height: Self.thumbSize.h))
            im.lockFocus(); NSColor(srgbRed: 10 / 255, green: 10 / 255, blue: 12 / 255, alpha: 1).setFill()
            NSRect(x: 0, y: 0, width: Self.thumbSize.w, height: Self.thumbSize.h).fill(); im.unlockFocus()
            thumbs[slug] = im; return im
        }
        if slug != "studio", let im = NSImage(contentsOf: AppPaths.environments.appendingPathComponent("thumbs/\(slug).jpg")) {
            thumbs[slug] = im; return im
        }
        let file = paintedFile(slug)
        if let im = NSImage(contentsOf: file) { thumbs[slug] = im; return im }
        paint(slug, to: file)
        return nil
    }

    /// Where a painted thumbnail is cached: keyed by slug, the dome's source bytes (or recipe) and the paint size.
    private func paintedFile(_ slug: String) -> URL {
        var h = SHA256()
        h.update(data: Data("envthumb-v1 \(slug) \(Self.thumbSize.w)x\(Self.thumbSize.h)".utf8))
        let src = AppPaths.environments.appendingPathComponent(slug + ".hdr")
        if slug == "studio" { h.update(data: Data(DefaultStudioHDR.base64.utf8)) }
        else if let a = try? FileManager.default.attributesOfItem(atPath: src.path) {
            h.update(data: Data("\(a[.size] ?? 0) \((a[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0)".utf8))
        } else if let r = entry(slug)?.recipe { h.update(data: (try? JSONEncoder().encode(r.json)) ?? Data()) }
        let key = h.finalize().map { String(format: "%02x", $0) }.joined()
        return thumbCache.appendingPathComponent(key + ".png")
    }

    private func paint(_ slug: String, to file: URL) {
        guard !painting.contains(slug) else { return }
        painting.insert(slug)
        let dir = AppPaths.environments, rec = recipes
        DispatchQueue.global(qos: .utility).async {
            let png = (try? EnvPack.image(slug: slug, envDirectory: dir, recipes: rec)).flatMap { EnvLibrary.paintThumb($0) }
            if let png { try? png.write(to: file, options: .atomic) }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    let lib = EnvLibrary.shared
                    lib.painting.remove(slug)
                    if let png, let im = NSImage(data: png) { lib.thumbs[slug] = im }
                    NotificationCenter.default.post(name: EnvLibrary.thumbReady, object: nil, userInfo: ["slug": slug])
                }
            }
        }
    }

    /// rtPaintEnvThumb: nearest-sample the dome to 160×54, each channel round(255·(v/(1+v))^(1/2.2)).
    nonisolated static func paintThumb(_ img: EnvImage) -> Data? {
        let W = thumbSize.w, H = thumbSize.h
        var px = [UInt8](repeating: 255, count: W * H * 4)
        for y in 0 ..< H {
            for x in 0 ..< W {
                let sx = x * img.width / W, sy = y * img.height / H, si = (sy * img.width + sx) * 3, di = (y * W + x) * 4
                for k in 0 ..< 3 {
                    let v = Double(img.rgb[si + k])
                    px[di + k] = UInt8(max(0, min(255, (255 * pow(v / (1 + v), 1 / 2.2)).rounded())))
                }
            }
        }
        guard let prov = CGDataProvider(data: Data(px) as CFData),
              let cg = CGImage(width: W, height: H, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: W * 4,
                               space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                               provider: prov, decode: nil, shouldInterpolate: true, intent: .defaultIntent) else { return nil }
        let out = NSMutableData()
        guard let dst = CGImageDestinationCreateWithData(out, UTType.png.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(dst, cg, nil)
        return CGImageDestinationFinalize(dst) ? out as Data : nil
    }

    // MARK: packed domes

    /// Calls back on the main actor with the packed dome for this state's image key.
    func packed(_ state: EnvironmentState, _ done: @escaping (Result<EnvPack.Packed, Error>) -> Void) {
        let key = state.imageKey
        if let p = packs[key] {
            packOrder.removeAll { $0 == key }; packOrder.append(key)
            done(.success(p)); return
        }
        if waiting[key] != nil { waiting[key]!.append(done); return }
        waiting[key] = [done]
        let dir = AppPaths.environments, rec = recipes
        let slug = state.slug, recipe = state.hdriRecipe.map(Unchecked.init), own = dropped[slug].map(Unchecked.init)
        DispatchQueue.global(qos: .userInitiated).async {
            let t0 = CACurrentMediaTime()
            let r = Result { () throws -> EnvPack.Packed in
                if let img = own?.value {
                    let b = EnvPack.bake(img, hdriRecipe: recipe?.value, slug: slug, recipes: rec)
                    return EnvPack.Packed(width: b.width, height: b.height, texels: EnvPack.halfTexels(b), aux: EnvPack.aux(b))
                }
                return try EnvPack.packed(slug: slug, hdriRecipe: recipe?.value, envDirectory: dir, recipes: rec)
            }
            let ms = (CACurrentMediaTime() - t0) * 1000
            let box = Unchecked(r)
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    let lib = EnvLibrary.shared
                    if case .success(let p) = box.value {
                        lib.packMs.append(ms)
                        lib.packs[key] = p; lib.packOrder.append(key)
                        while lib.packOrder.count > Self.cacheLimit { lib.packs[lib.packOrder.removeFirst()] = nil }
                    }
                    let cbs = lib.waiting.removeValue(forKey: key) ?? []
                    for cb in cbs { cb(box.value) }
                }
            }
        }
    }

    /// Seeds the cache with a dome a document already packed at load, so undoing back to it needs no repack.
    func remember(_ state: EnvironmentState, _ p: EnvPack.Packed) {
        let key = state.imageKey
        guard packs[key] == nil else { return }
        packs[key] = p; packOrder.append(key)
        while packOrder.count > Self.cacheLimit { packs[packOrder.removeFirst()] = nil }
    }
}
