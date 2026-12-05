// Video on a label. The label keeps its `img` (a still frame of the video, saved as an ordinary label picture); its
// `video` record maps the scene clock to a frame of the clip held in the scene's `labelVideos`. Where the clip cannot be
// read the still is what shows.
import Foundation
import AVFoundation
import CoreGraphics
import CoreMedia
import RendreDoc
import CryptoKit

/// How the scene clock reads a clip. Following: the clip's first frame shows at `offset` seconds and it runs at `rate` clip
/// seconds per scene second, then loops or holds its last frame. Keyed: the clip second is read off `keys` (scene second,
/// clip second; straight lines between them, held before the first and after the last), or is `time` when there are none.
/// `still` is the clip second the label's saved still was taken at.
public struct LabelVideo: Equatable, Sendable {
    public enum Mode: String, Sendable { case follow, keyed }
    public struct Key: Equatable, Sendable { public var t: Double; public var v: Double; public init(t: Double, v: Double) { self.t = t; self.v = v } }
    public var src: String
    public var offset = 0.0
    public var rate = 1.0
    public var loop = true
    public var still = 0.0
    public var mode = Mode.follow
    public var time = 0.0
    public var keys: [Key] = []

    public init(src: String) { self.src = src }

    init?(json j: JSON?) {
        guard let o = j?.object, let s = o["src"]?.string, !s.isEmpty else { return nil }
        self.init(src: s)
        offset = o["offset"]?.double.flatMap { $0.isFinite ? max(-86_400, min(86_400, $0)) : nil } ?? 0
        rate = o["rate"]?.double.flatMap { $0.isFinite && $0 != 0 ? max(-100, min(100, $0)) : nil } ?? 1
        loop = o["loop"]?.bool ?? true
        still = o["still"]?.double.flatMap { $0.isFinite && $0 >= 0 ? $0 : nil } ?? 0
        mode = o["mode"]?.string.flatMap(Mode.init(rawValue:)) ?? .follow
        time = o["time"]?.double.flatMap { $0.isFinite && $0 >= 0 ? $0 : nil } ?? 0
        keys = (o["keys"]?.array ?? []).compactMap { k -> Key? in
            guard let d = k.doubles, d.count >= 2, d[0].isFinite, d[1].isFinite, d[1] >= 0 else { return nil }
            return Key(t: d[0], v: d[1])
        }.sorted { $0.t < $1.t }
    }

    var json: JSON {
        var o = JSONObject()
        o["src"] = .string(src); o["offset"] = .num(offset); o["rate"] = .num(rate); o["loop"] = .bool(loop); o["still"] = .num(still)
        if mode != .follow { o["mode"] = .string(mode.rawValue) }
        if time != 0 { o["time"] = .num(time) }
        if !keys.isEmpty { o["keys"] = .array(keys.map { .array([.num($0.t), .num($0.v)]) }) }
        return .object(o)
    }

    /// The clip second the scene's time `t` shows, before looping or holding.
    public func clipSeconds(at t: Double, ignoreKeys: Bool = false) -> Double {
        guard mode == .keyed else { return (t - offset) * rate }
        if keys.isEmpty || ignoreKeys { return time }
        if t <= keys[0].t { return keys[0].v }
        for i in 1 ..< keys.count where t < keys[i].t {
            let a = keys[i - 1], b = keys[i]
            return b.t > a.t ? a.v + (b.v - a.v) * (t - a.t) / (b.t - a.t) : b.v
        }
        return keys[keys.count - 1].v
    }
    /// A key at scene second `t` (replacing one within 20 ms) reading clip second `v`.
    public mutating func upsertKey(at t: Double, to v: Double) {
        keys.removeAll { abs($0.t - t) < 0.02 }
        keys.append(Key(t: t, v: v)); keys.sort { $0.t < $1.t }
    }
    /// Keyed time holds at the ends; following loops when asked.
    public var wraps: Bool { mode == .follow && loop }
}

/// A clip's frames, decoded one at a time by index with no tolerance: the same index is the same pixels every time.
public final class VideoClip: @unchecked Sendable {
    public let frameCount: Int
    public let frameDuration: CMTime
    public let width: Int, height: Int
    private let asset: AVURLAsset
    private let gen: AVAssetImageGenerator
    private let tempFile: URL?
    private let lock = NSLock()
    private var cache: [Int: LabelImages.Picture] = [:], order: [Int] = [], failed = Set<Int>()
    public static let maxSide = 1080
    private static let keep = 12

    /// nil when the file has no video track.
    public init?(file: URL, deleteOnDeinit: Bool = false) {
        let a = AVURLAsset(url: file)
        let box = Box()
        let sem = DispatchSemaphore(value: 0)
        Task.detached { box.v = await Self.measure(a); sem.signal() }
        sem.wait()
        guard let m = box.v, m.0.width >= 1, m.0.height >= 1 else { return nil }
        var fd = m.1
        if !fd.isValid || fd.seconds <= 0 { fd = m.2 > 0 ? CMTime(seconds: 1.0 / Double(m.2), preferredTimescale: 6000) : CMTime(value: 1, timescale: 30) }
        let dur = m.3.seconds
        guard dur.isFinite, dur > 0 else { return nil }
        asset = a; frameDuration = fd
        frameCount = max(1, Int((dur / fd.seconds).rounded()))
        let k = min(1.0, Double(Self.maxSide) / max(m.0.width, m.0.height))
        width = max(1, Int((m.0.width * k).rounded())); height = max(1, Int((m.0.height * k).rounded()))
        gen = AVAssetImageGenerator(asset: a)
        gen.requestedTimeToleranceBefore = .zero; gen.requestedTimeToleranceAfter = .zero
        gen.appliesPreferredTrackTransform = true
        gen.maximumSize = CGSize(width: Self.maxSide, height: Self.maxSide)
        tempFile = deleteOnDeinit ? file : nil
    }

    deinit { if let t = tempFile { try? FileManager.default.removeItem(at: t) } }

    private final class Box: @unchecked Sendable { var v: (CGSize, CMTime, Float, CMTime)? }

    private static func measure(_ a: AVURLAsset) async -> (CGSize, CMTime, Float, CMTime)? {
        guard let t = try? await a.loadTracks(withMediaType: .video).first,
              let size = try? await t.load(.naturalSize), let tx = try? await t.load(.preferredTransform),
              let fd = try? await t.load(.minFrameDuration), let nominal = try? await t.load(.nominalFrameRate),
              let dur = try? await a.load(.duration) else { return nil }
        let sz = size.applying(tx)
        return (CGSize(width: abs(sz.width), height: abs(sz.height)), fd, nominal, dur)
    }

    public var duration: Double { frameDuration.seconds * Double(frameCount) }

    /// The frame index a clip second shows: looped through the clip or held at its first and last frame.
    public func index(clipTime s: Double, loop: Bool) -> Int {
        let d = duration, fd = frameDuration.seconds
        var t = s
        if loop { t = t - (t / d).rounded(.down) * d } else { t = min(max(t, 0), d - fd * 0.5) }
        return min(frameCount - 1, max(0, Int((t / fd + 1e-6).rounded(.down))))
    }

    /// How many frames failed to decode (each is asked of the decoder once).
    public var failedCount: Int { lock.lock(); defer { lock.unlock() }; return failed.count }
    /// Decoder requests made so far.
    public var decodeAttempts: Int { lock.lock(); defer { lock.unlock() }; return attempts }
    private var attempts = 0

    /// Frame `i` as straight-alpha rgba8; nil when it cannot be decoded (a frame that failed once is not asked for again).
    /// `mutate` names a red: videoRetriesFailed asks the decoder again.
    public func picture(_ i: Int, mutate: Set<String> = []) -> LabelImages.Picture? {
        let i = min(frameCount - 1, max(0, i))
        lock.lock()
        if let p = cache[i] { lock.unlock(); return p }
        if failed.contains(i) && !mutate.contains("videoRetriesFailed") { lock.unlock(); return nil }
        attempts += 1
        lock.unlock()
        let at = CMTimeMultiply(frameDuration, multiplier: Int32(i))
        guard let cg = try? gen.copyCGImage(at: at, actualTime: nil), let p = Self.pixels(cg) else {
            lock.lock(); failed.insert(i); lock.unlock()
            return nil
        }
        lock.lock()
        cache[i] = p; order.append(i)
        if order.count > Self.keep { cache[order.removeFirst()] = nil }
        lock.unlock()
        return p
    }

    static func pixels(_ cg: CGImage) -> LabelImages.Picture? {
        let w = cg.width, h = cg.height
        guard w > 0, h > 0, let cs = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        var px = [UInt8](repeating: 0, count: w * h * 4)
        let ok = px.withUnsafeMutableBytes { raw -> Bool in
            guard let ctx = CGContext(data: raw.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4, space: cs,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue) else { return false }
            ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        guard ok else { return nil }
        for k in 0 ..< w * h {
            let a = Int(px[k * 4 + 3])
            if a > 0 && a < 255 { for c in 0 ..< 3 { px[k * 4 + c] = UInt8(min(255, (Int(px[k * 4 + c]) * 255 + a / 2) / a)) } }
        }
        return LabelImages.Picture(data: "", px: px, w: w, h: h)
    }
}

/// The scene's `labelVideos`: each clip's file, embedded as a data URL or named by a path, by hash.
public final class LabelVideos: @unchecked Sendable {
    public struct Source: Equatable, Sendable {
        public var name: String
        public var data: String?
        public var path: String?
        /// The path as the file wrote it (a relative one stays relative here); `path` holds the resolved absolute location.
        public var original: String?
        /// Named moments (clip seconds) from `<clip>_chapters.json` beside the file when it was added.
        public var chapters: [Chapter] = []
    }
    public struct Chapter: Equatable, Sendable { public var t: Double; public var name: String }
    /// Past this a clip is referenced by its path, not embedded in the scene file.
    public static let embedLimit = 64 << 20

    private let lock = NSLock()
    private var sources: [String: Source] = [:]
    private var clips: [String: VideoClip?] = [:]
    private var rounded: [String: LabelImages.Picture] = [:]
    private var drift = 0
    /// Where a relative path is read from: the folder of the scene's file.
    public var base: URL? {
        get { lock.lock(); defer { lock.unlock() }; return _base }
        set {
            lock.lock()
            resolveRelative(against: _base ?? newValue)
            _base = newValue; clips = clips.filter { $0.value.flatMap { $0 } != nil }
            lock.unlock()
        }
    }
    /// A relative path belongs to the folder the file was read from: it is kept as an absolute location in memory and made
    /// relative again, to the folder of the file being written, at write time. Called with the lock held.
    private func resolveRelative(against dir: URL?) {
        guard let dir else { return }
        for (k, s) in sources { if let p = s.path, !p.hasPrefix("/") { var n = s; n.path = dir.appendingPathComponent(p).standardizedFileURL.path; sources[k] = n } }
    }
    private var _base: URL?

    public init() {}

    /// Whether the clip can be read.
    public func has(_ h: String) -> Bool { clipFor(h) != nil }
    public var isEmpty: Bool { lock.lock(); defer { lock.unlock() }; return sources.isEmpty }
    public func source(_ h: String) -> Source? { lock.lock(); defer { lock.unlock() }; return sources[h] }

    /// SHA-256 over the whole file, fed in 8 MB pieces: 's' and 64 hex digits. (Files written before it key their clips 'v' and eight
    /// hex digits; a key is only a name in `labelVideos`, so those still read.)
    public static func hash(_ d: Data) -> String {
        var h = SHA256()
        var o = 0
        while o < d.count {
            let n = min(8 << 20, d.count - o)
            h.update(data: d[(d.startIndex + o) ..< (d.startIndex + o + n)])
            o += n
        }
        return "s" + h.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// A clip from a file: embedded when it is small enough, else by its path. nil when it is not a video.
    @discardableResult
    public func add(file u: URL, embed: Bool = true) -> String? {
        guard let d = try? Data(contentsOf: u, options: .mappedIfSafe), VideoClip(file: u) != nil else { return nil }
        let h = Self.hash(d)
        let ext = u.pathExtension.lowercased()
        let mime = ext == "mov" || ext == "qt" ? "video/quicktime" : "video/mp4"
        var s = Source(name: u.lastPathComponent)
        s.chapters = Self.sidecarChapters(u)
        if embed && d.count <= Self.embedLimit { s.data = "data:\(mime);base64," + d.base64EncodedString() } else { s.path = u.standardizedFileURL.path }
        lock.lock(); sources[h] = s; clips[h] = nil; lock.unlock()
        return h
    }

    /// `<basename>_chapters.json` beside the clip: {fps, size, chapters: [{t, name}]}.
    static func sidecarChapters(_ u: URL) -> [Chapter] {
        let f = u.deletingPathExtension().deletingLastPathComponent().appendingPathComponent(u.deletingPathExtension().lastPathComponent + "_chapters.json")
        guard let d = try? Data(contentsOf: f), let j = try? JSONCodec.parse(d) else { return [] }
        return (j.object?["chapters"]?.array ?? []).compactMap { c in
            guard let o = c.object, let t = o["t"]?.double, t.isFinite, t >= 0 else { return nil }
            return Chapter(t: t, name: o["name"]?.string ?? "")
        }
    }
    public func chapters(_ h: String) -> [Chapter] { lock.lock(); defer { lock.unlock() }; return sources[h]?.chapters ?? [] }

    /// The scene's `labelVideos`.
    public func restore(_ j: JSON?) {
        lock.lock(); defer { lock.unlock() }
        for (k, v) in j?.object?.entries ?? [] {
            guard let o = v.object else { continue }
            var s = Source(name: o["name"]?.string ?? "video", data: o["data"]?.string, path: o["path"]?.string)
            s.chapters = (o["chapters"]?.array ?? []).compactMap { c in
                guard let q = c.object, let t = q["t"]?.double, t.isFinite, t >= 0 else { return nil }
                return Chapter(t: t, name: q["name"]?.string ?? "")
            }
            s.original = s.path
            if s.data != nil || s.path != nil { sources[k] = s; clips[k] = nil }
        }
        resolveRelative(against: _base)
    }

    /// `labelVideos` for these labels' clips, once each. A path is written relative to `relativeTo`'s folder when it is under it.
    public func json(for labels: [Label], relativeTo dir: URL? = nil, keepSavedPath: Bool = false) -> JSON? {
        var o = JSONObject()
        lock.lock(); defer { lock.unlock() }
        for L in labels {
            guard let v = L.video, o[v.src] == nil, let s = sources[v.src] else { continue }
            var e = JSONObject()
            e["name"] = .string(s.name)
            if !s.chapters.isEmpty { e["chapters"] = .array(s.chapters.map { var c = JSONObject(); c["t"] = .num($0.t); c["name"] = .string($0.name); return .object(c) }) }
            if let d = s.data { e["data"] = .string(d) }
            else if let p = s.path {
                var out = p
                if keepSavedPath, let o = s.original { out = o }
                else if let dir {
                    let d = dir.standardizedFileURL.path
                    if p.hasPrefix(d + "/") { out = String(p.dropFirst(d.count + 1)) }
                }
                e["path"] = .string(out)
            }
            o[v.src] = .object(e)
        }
        return o.count > 0 ? .object(o) : nil
    }

    private func clipFor(_ h: String) -> VideoClip? {
        lock.lock()
        if let c = clips[h] { lock.unlock(); return c }
        guard let s = sources[h] else { lock.unlock(); return nil }
        let base = _base
        lock.unlock()
        var clip: VideoClip?
        if let d = s.data, let comma = d.firstIndex(of: ","), let bytes = Data(base64Encoded: String(d[d.index(after: comma)...])) {
            let ext = d.hasPrefix("data:video/quicktime") ? "mov" : "mp4"
            let f = FileManager.default.temporaryDirectory.appendingPathComponent("rendre-video-\(h)-\(UUID().uuidString.prefix(6)).\(ext)")
            if (try? bytes.write(to: f)) != nil { clip = VideoClip(file: f, deleteOnDeinit: true) }
        } else if let p = s.path {
            for u in [p.hasPrefix("/") ? URL(fileURLWithPath: p) : base?.appendingPathComponent(p),
                      base?.appendingPathComponent(URL(fileURLWithPath: p).lastPathComponent)] {
                if let u, FileManager.default.isReadableFile(atPath: u.path) { clip = VideoClip(file: u); if clip != nil { break } }
            }
        }
        lock.lock(); clips[h] = .some(clip); lock.unlock()
        return clip
    }

    /// The frame index a label shows at scene time `t`, nil when its clip cannot be read.
    public func frameIndex(_ v: LabelVideo, at t: Double) -> Int? {
        clipFor(v.src).map { $0.index(clipTime: v.clipSeconds(at: t), loop: v.wraps) }
    }

    public func clip(_ h: String) -> VideoClip? { clipFor(h) }

    /// The picture a label shows at scene time `t` when it is not its saved one: its video's frame, cropped round when
    /// asked. The key names those exact pixels. nil: the saved picture as it is.
    static func derive(_ L: Label, images: LabelImages, videos: LabelVideos?, time t: Double, mutate: Set<String>) -> (key: String, pic: LabelImages.Picture)? {
        var key = L.img
        var pic: LabelImages.Picture?
        if let v = L.video, let vs = videos, let clip = vs.clipFor(v.src) {
            var i = clip.index(clipTime: v.clipSeconds(at: t, ignoreKeys: mutate.contains("videoKeysIgnored")), loop: v.wraps)
            if mutate.contains("videoFrameOffByOne") { i = min(clip.frameCount - 1, i + 1) }
            if mutate.contains("videoFrameDrifts") { vs.lock.lock(); vs.drift += 1; i = (i + vs.drift) % clip.frameCount; vs.lock.unlock() }
            if let p = clip.picture(i) { pic = p; key = "\(v.src)#\(i)" }
        }
        if L.round && !mutate.contains("labelRoundIgnored") {
            guard let base = pic ?? images[L.img] else { return nil }
            key += "|round"
            if let vs = videos { vs.lock.lock(); let c = vs.rounded[key]; vs.lock.unlock(); if let c { return (key, c) } }
            let r = base.cropped()
            if let vs = videos { vs.lock.lock(); if vs.rounded.count > 16 { vs.rounded = [:] }; vs.rounded[key] = r; vs.lock.unlock() }
            return (key, r)
        }
        return pic.map { (key, $0) }
    }
}

extension LabelImages.Picture {
    /// The circle inscribed in the picture (its shorter side across, centered), a pixel's width of it soft; outside it
    /// the picture is clear.
    func cropped() -> LabelImages.Picture {
        var out = self
        let cx = Double(w) / 2, cy = Double(h) / 2, r = Double(min(w, h)) / 2
        for y in 0 ..< h {
            for x in 0 ..< w {
                let d = ((Double(x) + 0.5 - cx) * (Double(x) + 0.5 - cx) + (Double(y) + 0.5 - cy) * (Double(y) + 0.5 - cy)).squareRoot()
                let cover = max(0, min(1, r - d + 0.5))
                if cover < 1 { let k = (y * w + x) * 4 + 3; out.px[k] = UInt8((Double(out.px[k]) * cover).rounded()) }
            }
        }
        return out
    }
}
