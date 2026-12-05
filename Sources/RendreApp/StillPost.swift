import AppKit
import ImageIO
import RendreShared
import UniformTypeIdentifiers

/// What a finished still becomes after its trace (rtOfflineRender's readback steps), from its PNG and its part ids
/// (0 sky, else part + 1):
///  - the shadow catcher [10]: sky → transparent (a cutout) or left as rendered; the model opaque; the floor a grounding
///    shadow, its alpha (cutout) or darkening (in place) = (1 − floor luma / the brightest floor luma) × strength,
///    clamped to 0.9. Accurate [12] divides by the floor traced alone instead: below 1 is shadow, above 1 the model's
///    reflection, which a cutout keeps at its traced color;
///  - per-part mattes [7]: the beauty's color with alpha 1 only where that part is the primary hit.
enum StillPost {
    /// A PNG's pixels as straight RGBA in 0…max (255 or 65535).
    struct Pixels {
        var w: Int, h: Int, max: Int
        var px: [UInt16]
    }

    static func read(_ u: URL) throws -> Pixels {
        guard let src = CGImageSourceCreateWithURL(u as CFURL, nil), let img = CGImageSourceCreateImageAtIndex(src, 0, nil) else {
            throw StillJob.Failure(description: "the still could not be read back")
        }
        let W = img.width, H = img.height, deep = img.bitsPerComponent > 8
        var px = [UInt16](repeating: 0, count: W * H * 4)
        let cs = img.colorSpace ?? CGColorSpace(name: CGColorSpace.sRGB)!
        if deep {
            guard let ctx = CGContext(data: &px, width: W, height: H, bitsPerComponent: 16, bytesPerRow: W * 8, space: cs,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder16Little.rawValue) else { throw StillJob.Failure(description: "no context") }
            ctx.draw(img, in: CGRect(x: 0, y: 0, width: W, height: H))
        } else {
            var b = [UInt8](repeating: 0, count: W * H * 4)
            guard let ctx = CGContext(data: &b, width: W, height: H, bitsPerComponent: 8, bytesPerRow: W * 4, space: cs,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { throw StillJob.Failure(description: "no context") }
            ctx.draw(img, in: CGRect(x: 0, y: 0, width: W, height: H))
            for i in 0 ..< b.count { px[i] = UInt16(b[i]) }
        }
        // the still is opaque where these steps read it (alpha 1), so premultiplied is straight here; a cutout's sky is
        // rewritten below anyway
        return Pixels(w: W, h: H, max: deep ? 65535 : 255, px: px)
    }

    /// Straight-alpha RGBA written at the still's depth (PNG unless `type` says otherwise), beside then swapped in.
    static func write(_ p: Pixels, to u: URL, space: CGColorSpace = CGColorSpace(name: CGColorSpace.sRGB)!, type: UTType = .png,
                      properties: [CFString: Any] = [:]) throws {
        let deep = p.max > 255
        let data: Data = deep ? p.px.withUnsafeBytes { Data($0) } : Data(p.px.map { UInt8($0) })
        guard let prov = CGDataProvider(data: data as CFData),
              let img = CGImage(width: p.w, height: p.h, bitsPerComponent: deep ? 16 : 8, bitsPerPixel: deep ? 64 : 32, bytesPerRow: p.w * (deep ? 8 : 4),
                                space: space, bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.last.rawValue | (deep ? CGBitmapInfo.byteOrder16Little.rawValue : 0)),
                                provider: prov, decode: nil, shouldInterpolate: false, intent: .defaultIntent) else { throw StillJob.Failure(description: "no image") }
        let tmp = u.deletingLastPathComponent().appendingPathComponent(".\(u.lastPathComponent).\(getpid()).part")
        guard let d = CGImageDestinationCreateWithURL(tmp as CFURL, type.identifier as CFString, 1, nil) else { throw StillJob.Failure(description: "can't write \(u.lastPathComponent)") }
        CGImageDestinationAddImage(d, img, properties.isEmpty ? nil : properties as CFDictionary)
        guard CGImageDestinationFinalize(d) else { try? FileManager.default.removeItem(at: tmp); throw StillJob.Failure(description: "can't write \(u.lastPathComponent)") }
        if FileManager.default.fileExists(atPath: u.path) { _ = try FileManager.default.replaceItemAt(u, withItemAt: tmp) } else { try FileManager.default.moveItem(at: tmp, to: u) }
    }

    /// The still (straight alpha) over a picture scaled to cover the frame and centered: the backplate composite.
    static func over(_ p: Pixels, backplate u: URL) throws -> Pixels {
        guard let src = CGImageSourceCreateWithURL(u as CFURL, nil), let bg = CGImageSourceCreateImageAtIndex(src, 0, nil) else {
            throw StillJob.Failure(description: "the background image \(u.lastPathComponent) could not be read")
        }
        var b = [UInt8](repeating: 0, count: p.w * p.h * 4)
        guard let ctx = CGContext(data: &b, width: p.w, height: p.h, bitsPerComponent: 8, bytesPerRow: p.w * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { throw StillJob.Failure(description: "no context") }
        let k = max(Double(p.w) / Double(bg.width), Double(p.h) / Double(bg.height))
        let dw = Double(bg.width) * k, dh = Double(bg.height) * k
        ctx.interpolationQuality = .high
        ctx.draw(bg, in: CGRect(x: (Double(p.w) - dw) / 2, y: (Double(p.h) - dh) / 2, width: dw, height: dh))
        var out = p
        let m = Double(p.max)
        // rows: the context's row 0 is the image's top, as Pixels' is
        for i in 0 ..< p.w * p.h {
            let a = Double(p.px[i * 4 + 3]) / m
            for c in 0 ..< 3 {
                let fg = Double(p.px[i * 4 + c]) / m, back = Double(b[i * 4 + c]) / 255
                out.px[i * 4 + c] = UInt16((fg * a + back * (1 - a)) * m + 0.5)
            }
            out.px[i * 4 + 3] = UInt16(p.max)
        }
        return out
    }

    static func ids(_ u: URL, count n: Int) throws -> [UInt32] {
        let d = try Data(contentsOf: u)
        guard d.count >= n * 4 else { throw StillJob.Failure(description: "the part ids are short") }
        return d.withUnsafeBytes { Array($0.bindMemory(to: UInt32.self).prefix(n)) }
    }

    /// [10]/[12] in place on the beauty. `alone` is the floor traced with every other part hidden (Accurate).
    static func shadowCatcher(_ p: inout Pixels, ids: [UInt32], floorId: UInt32, alone: Pixels?, strength S: Double, cutout: Bool) {
        let M = Double(p.max), n = p.w * p.h
        func luma(_ q: [UInt16], _ i: Int) -> Double { (0.2126 * Double(q[i]) + 0.7152 * Double(q[i + 1]) + 0.0722 * Double(q[i + 2])) / M }
        var maxL = 0.0001
        if alone == nil, floorId > 0 { for k in 0 ..< n where ids[k] == floorId { maxL = max(maxL, luma(p.px, k * 4)) } }
        for k in 0 ..< n {
            let i = k * 4, id = ids[k]
            if id == 0 {
                if cutout { p.px[i] = 0; p.px[i + 1] = 0; p.px[i + 2] = 0; p.px[i + 3] = 0 }
            } else if id == floorId {
                var a = 0.0, refA = 0.0
                if let b = alone {
                    let ratio = luma(p.px, i) / max(luma(b.px, i), 1e-4)
                    if ratio < 1 { a = max(0, min(0.9, (1 - ratio) * S)) } else { refA = max(0, min(0.9, (ratio - 1) * S)) }
                } else { a = max(0, min(0.9, (1 - luma(p.px, i) / maxL) * S)) }
                if cutout {
                    if refA > 0 { p.px[i + 3] = UInt16((refA * M).rounded()) }
                    else { p.px[i] = 0; p.px[i + 1] = 0; p.px[i + 2] = 0; p.px[i + 3] = UInt16((a * M).rounded()) }
                } else {
                    for c in 0 ..< 3 { p.px[i + c] = UInt16((Double(p.px[i + c]) * (1 - a)).rounded()) }
                    p.px[i + 3] = UInt16(M)
                }
            } else { p.px[i + 3] = UInt16(M) }
        }
    }

    /// [7]: the beauty with alpha only where `part` (id part + 1) is the primary hit.
    static func matte(_ beauty: Pixels, ids: [UInt32], part: Int) -> Pixels {
        var p = beauty
        let want = UInt32(part + 1), M = UInt16(p.max)
        for k in 0 ..< p.w * p.h { p.px[k * 4 + 3] = ids[k] == want ? M : 0 }
        return p
    }

    /// rtExportMattes' file name: matte_NN_<name>.png, the name kept to letters, digits, _ . - (40).
    static func matteName(_ k: Int, _ name: String) -> String {
        let safe = String(name.map { $0.isLetter || $0.isNumber || "_.-".contains($0) ? $0 : "_" }).prefix(40)
        return "matte_" + String(format: "%02d", k + 1) + "_" + (safe.isEmpty ? "part" : safe) + ".png"
    }
}

extension Document {
    /// The still's post steps (off the main thread): the shadow catcher over the PNG, then the mattes folder beside it
    /// (<name>-mattes/ with beauty.png and one matte per visible part). The PNG keeps its text (recipe, AfterImage).
    nonisolated static func stillExtras(_ st: StillSettings, url: URL, ids idsURL: URL, floorId: UInt32, floorURL: URL?,
                                        parts: [(Int, String)], keepIds: Bool) throws {
        defer {
            if !keepIds { try? FileManager.default.removeItem(at: idsURL) }
            if let f = floorURL {
                if Document.mutated("keepFloorPass") { try? FileManager.default.copyItem(at: f, to: url.appendingPathExtension("floor.png")) }
                try? FileManager.default.removeItem(at: f)
            }
        }
        let text = PNGText.entries((try? Data(contentsOf: url)) ?? Data())
        var beauty = try StillPost.read(url)
        let ids = try StillPost.ids(idsURL, count: beauty.w * beauty.h)
        if st.shadowCatcher {
            let alone = try floorURL.map { try StillPost.read($0) }
            StillPost.shadowCatcher(&beauty, ids: ids, floorId: floorId, alone: alone, strength: st.catcherStrength,
                                    cutout: st.transparent && st.format.hasAlpha)
            try StillPost.write(beauty, to: url, type: st.format.type, properties: st.fileProperties)
            if !text.isEmpty { try PNGText.add(file: url, text) }
        } else if st.transparent == false {
            for k in 0 ..< beauty.w * beauty.h { beauty.px[k * 4 + 3] = UInt16(beauty.max) }
        }
        if let bp = st.backplate {
            try StillPost.write(try StillPost.over(beauty, backplate: bp), to: url, type: st.format.type, properties: st.fileProperties)
            if !text.isEmpty { try PNGText.add(file: url, text) }
        }
        guard st.mattes else { return }
        try writeMattes(beauty: beauty, ids: ids, parts: parts, beside: url)
    }

    /// <name>-mattes/ (or "<name>-mattes 2", 3… beside a folder already there, which is never touched), written whole
    /// in a hidden folder first and named only once every file is in.
    nonisolated static func writeMattes(beauty: StillPost.Pixels, ids: [UInt32], parts: [(Int, String)], beside url: URL) throws {
        let fm = FileManager.default, dir = url.deletingLastPathComponent(), stem = url.deletingPathExtension().lastPathComponent + "-mattes"
        if Document.mutated("mattesReplaceFolder") { try? fm.removeItem(at: dir.appendingPathComponent(stem)) }
        let staging = dir.appendingPathComponent("." + stem + "-" + UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: staging, withIntermediateDirectories: true)
        do {
            try fm.copyItem(at: url, to: staging.appendingPathComponent("beauty.png"))
            for (k, (pi, name)) in parts.enumerated() {
                try StillPost.write(StillPost.matte(beauty, ids: ids, part: pi), to: staging.appendingPathComponent(StillPost.matteName(k, name)))
            }
            var n = 1, folder = dir.appendingPathComponent(stem, isDirectory: true)
            while fm.fileExists(atPath: folder.path) { n += 1; folder = dir.appendingPathComponent(stem + " \(n)", isDirectory: true) }
            try fm.moveItem(at: staging, to: folder)
        } catch {
            try? fm.removeItem(at: staging)
            throw error
        }
    }
}
