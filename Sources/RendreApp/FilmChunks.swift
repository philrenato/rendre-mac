import AVFoundation
import Foundation
import RendreShared

/// A movie written in pieces, so a crash, sleep or Stop leaves what is finished on disk. It is a MovieSink like the
/// ones it wraps: each piece is a whole movie of its own (made by `make`, closed after `chunkFrames` frames or a
/// minute of rendering), `seg_<first frame>_<frames>` in the work folder, renamed there only once finished. Pieces are
/// joined without re-encoding (the samples are copied and timed at k / fps). While more than one piece exists a
/// playable `unfinished` movie stands beside the output. A transparent PNG sequence keeps its frames instead.
final class FilmChunks: MovieSink, @unchecked Sendable {
    struct Piece { let url: URL; let start: Int; let frames: Int }

    let work: URL
    let ext: String
    let fileType: AVFileType
    let fps: Int
    let asFrames: Bool
    let chunkFrames: Int
    var unfinished: URL?
    let make: (URL) throws -> MovieSink

    private(set) var count = 0
    /// Frames the pieces already held when this run began.
    private(set) var resumed = 0
    /// What kept a scan from counting everything that is there: a folder or a finished piece that can't be read now.
    private(set) var unreadable: String?
    /// No piece of any kind is in the folder, and the folder was read.
    private(set) var empty = false
    private var pieces: [Piece] = []
    private var current: MovieSink?
    private var currentStart = 0
    private var currentSince = Date()
    private var nextPublish = Date.distantPast

    init(work: URL, ext: String, fps: Int, frames asFrames: Bool, chunkFrames: Int, unfinished: URL?, make: @escaping (URL) throws -> MovieSink) throws {
        self.work = work; self.ext = ext; self.fps = fps; self.asFrames = asFrames; self.chunkFrames = max(1, chunkFrames)
        self.unfinished = unfinished; self.make = make
        fileType = ext == "mov" ? .mov : .mp4
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
    }

    private var tmp: URL { work.appendingPathComponent("current.tmp." + ext) }
    static func frameName(_ i: Int) -> String { String(format: "frame_%04d.png", i) }

    // MARK: what is already there

    /// Gates: pieces forced to the disk, and whether a scan ever ran on the main thread.
    nonisolated(unsafe) static var synced = 0
    nonisolated(unsafe) static var scannedOnMain = false
    nonisolated(unsafe) static var scanSeconds = 0.0

    /// On the platter before it takes its name, so a power cut does not leave a named, empty piece.
    static func sync(_ u: URL) {
        if Document.mutated("filmNoSync") { return }
        let fd = open(u.path, O_RDONLY)
        guard fd >= 0 else { return }
        if fcntl(fd, F_FULLFSYNC) != 0 { fsync(fd) }
        close(fd)
        synced += 1
    }

    /// Counts the finished pieces from frame 0 on, with no gap. It only reads: a disk that is slow, asleep or away
    /// must not cost the pieces. One whose bytes all read and is still not what its name says is damaged (power lost
    /// just after the rename): counting ends before it, and a run that goes on renders it again.
    func scan(limit: Int) {
        if Thread.isMainThread { Self.scannedOnMain = true }
        let began = Date()
        defer { Self.scanSeconds = Date().timeIntervalSince(began) }
        pieces = []; var n = 0
        unreadable = nil; empty = false
        defer { count = n; resumed = n }
        let all: [String]
        do { all = try FileManager.default.contentsOfDirectory(atPath: work.path) }
        catch { unreadable = "the film’s pieces can’t be read"; return }
        empty = !all.contains { $0.hasPrefix("seg_") || $0.hasPrefix("frame_") }
        if asFrames {
            let there = Set(all)
            while n < limit, there.contains(Self.frameName(n)) {
                let u = work.appendingPathComponent(Self.frameName(n))
                guard Self.wholePNG(u) else {
                    if !Self.damaged(u) { unreadable = "a finished frame can’t be read" }
                    return
                }
                n += 1
            }
            return
        }
        for name in all.filter({ $0.hasPrefix("seg_") && $0.hasSuffix("." + ext) }).sorted() {
            let p = name.dropLast(ext.count + 1).split(separator: "_")
            guard p.count == 3, let start = Int(p[1]), let frames = Int(p[2]), start == n, frames > 0, start + frames <= limit else { continue }
            let u = work.appendingPathComponent(name)
            guard (try? Self.sampleCount(u)) == frames else {
                if Document.mutated("filmScanDeletes") { try? FileManager.default.removeItem(at: u) }
                // asked again after every byte has read: a movie refused once by a busy system is not damaged
                guard Self.damaged(u) else { unreadable = "a finished part can’t be read"; return }
                guard (try? Self.sampleCount(u)) == frames else { return }
                pieces.append(Piece(url: u, start: start, frames: frames)); n += frames
                continue
            }
            pieces.append(Piece(url: u, start: start, frames: frames)); n += frames
        }
    }

    /// A run that goes on has begun: the half written piece and any outside the counted ones are our leftovers.
    func prune() {
        let fm = FileManager.default
        try? fm.removeItem(at: tmp)
        guard !asFrames, unreadable == nil else { return }
        let kept = Set(pieces.map { $0.url.lastPathComponent })
        for n in (try? fm.contentsOfDirectory(atPath: work.path)) ?? [] where n.hasPrefix("seg_") && n.hasSuffix("." + ext) && !kept.contains(n) {
            try? fm.removeItem(at: work.appendingPathComponent(n))
        }
    }

    /// Every byte of the file reads (a megabyte at a time), so what is wrong with it is not the disk.
    static func damaged(_ u: URL) -> Bool {
        if Document.mutated("filmDamagedBlocks") { return false }
        guard let h = try? FileHandle(forReadingFrom: u) else { return false }
        defer { try? h.close() }
        do { while try autoreleasepool(invoking: { !(try h.read(upToCount: 1 << 20) ?? Data()).isEmpty }) {} } catch { return false }
        return true
    }

    /// A PNG that ends with its IEND chunk.
    static func wholePNG(_ u: URL) -> Bool {
        guard let h = try? FileHandle(forReadingFrom: u) else { return false }
        defer { try? h.close() }
        guard let end = try? h.seekToEnd(), end > 20, (try? h.seek(toOffset: end - 8)) != nil else { return false }
        return (try? h.read(upToCount: 4)) == Data("IEND".utf8)
    }

    // MARK: sink

    /// `frame` is the frame's number in the whole film, whichever piece it lands in.
    func append(png url: URL, frame: Int) throws {
        if Document.mutated("filmDiskFull"), count == 20 { throw MovieError("no space left on the disk (gate)") }
        if asFrames { return try keepFrame(url, frame: frame) }
        if current == nil {
            try? FileManager.default.removeItem(at: tmp)
            let s = try make(tmp)
            current = s; currentStart = count; currentSince = Date()
        }
        try current!.append(png: url, frame: Document.mutated("filmChunkDither") ? count - currentStart : frame)
        count += 1
        if current!.count >= chunkFrames || Date().timeIntervalSince(currentSince) >= 60 {
            try closePiece()
            publish()
        }
    }

    private func keepFrame(_ url: URL, frame: Int) throws {
        let fm = FileManager.default, name = Self.frameName(count)
        let part = work.appendingPathComponent(name + ".tmp"), to = work.appendingPathComponent(name)
        try? fm.removeItem(at: part); try? fm.removeItem(at: to)
        // the frame comes in 16 bits; the folder holds 8, dithered by its number in the film
        if Document.mutated("filmFramesCopied") { try fm.copyItem(at: url, to: part) } else { try DeepPixels.writePNG8(Data(contentsOf: url), frame: Document.mutated("filmChunkDither") ? count - resumed : frame, to: part) }
        Self.sync(part)
        try fm.moveItem(at: part, to: to)
        count += 1
        if let v = unfinished {
            try? fm.createDirectory(at: v, withIntermediateDirectories: true)
            // the first frame of a resumed run brings the earlier ones back into it
            for i in (count == resumed + 1 ? 0 : count - 1) ..< count {
                let n = Self.frameName(i)
                try? fm.removeItem(at: v.appendingPathComponent(n))
                try? fm.copyItem(at: work.appendingPathComponent(n), to: v.appendingPathComponent(n))
            }
        }
    }

    private func closePiece() throws {
        guard let s = current else { return }
        current = nil
        let n = s.count
        do { try s.finish() } catch { s.cancel(); try? FileManager.default.removeItem(at: tmp); throw error }
        let to = work.appendingPathComponent(String(format: "seg_%07d_%07d.", currentStart, n) + ext)
        try? FileManager.default.removeItem(at: to)
        Self.sync(tmp)
        try FileManager.default.moveItem(at: tmp, to: to)
        pieces.append(Piece(url: to, start: currentStart, frames: n))
    }

    /// The pieces so far as one movie beside the output. Joining a long film takes a while, so the next one waits
    /// twenty times as long, and one the disk has no room for is left out; the pieces are safe either way.
    private func publish() {
        guard let v = unfinished, !pieces.isEmpty, Date() >= nextPublish else { return }
        let bytes = pieces.reduce(0) { $0 + (((try? FileManager.default.attributesOfItem(atPath: $1.url.path))?[.size] as? Int) ?? 0) }
        if let free = (try? v.deletingLastPathComponent().resourceValues(forKeys: [.volumeAvailableCapacityKey]))?.volumeAvailableCapacity, free < bytes * 2 { return }
        let t = Date()
        let part = work.appendingPathComponent("unfinished.tmp." + ext)
        do { try join(to: part); try Document.swapIn(part, at: v) } catch { try? FileManager.default.removeItem(at: part) }
        nextPublish = Date().addingTimeInterval(20 * Date().timeIntervalSince(t))
    }

    /// The whole of what there is, written at `stage`.
    func writeOut(to stage: URL) throws {
        let fm = FileManager.default
        try? fm.removeItem(at: stage)
        if asFrames {
            try fm.createDirectory(at: stage, withIntermediateDirectories: true)
            for i in 0 ..< count { try fm.copyItem(at: work.appendingPathComponent(Self.frameName(i)), to: stage.appendingPathComponent(Self.frameName(i))) }
        } else {
            try join(to: stage)
        }
    }

    func finish() throws { try closePiece() }

    /// The run failed: the piece in progress is kept if its encoder can still finish it.
    func cancel() {
        if let c = current, c.count > 0, !Document.mutated("filmDropsPiece"), (try? closePiece()) != nil { nextPublish = .distantPast; publish(); return }
        current?.cancel(); current = nil
        try? FileManager.default.removeItem(at: tmp)
    }

    // MARK: join

    private final class Box<T>: @unchecked Sendable { var value: Result<T, Error>?; }
    private static func blocking<T>(_ op: @escaping @Sendable () async throws -> T) throws -> T {
        let done = DispatchSemaphore(value: 0), box = Box<T>()
        Task.detached { do { box.value = .success(try await op()) } catch { box.value = .failure(error) }; done.signal() }
        done.wait()
        return try box.value!.get()
    }

    private static func track(_ u: URL) throws -> (asset: AVURLAsset, track: AVAssetTrack, format: CMFormatDescription) {
        let asset = AVURLAsset(url: u)
        let t = try blocking { () async throws -> Unchecked<(AVAssetTrack, CMFormatDescription)> in
            guard let t = try await asset.loadTracks(withMediaType: .video).first, let f = try await t.load(.formatDescriptions).first else { throw MovieError("\(u.lastPathComponent) has no video") }
            return Unchecked((t, f))
        }
        return (asset, t.value.0, t.value.1)
    }

    /// The compressed samples of one piece, in order.
    private static func samples(_ u: URL, _ take: (CMSampleBuffer) throws -> Void) throws {
        let (asset, t, _) = try track(u)
        let reader = try AVAssetReader(asset: asset)
        let out = AVAssetReaderTrackOutput(track: t, outputSettings: nil)
        out.alwaysCopiesSampleData = false
        reader.add(out)
        guard reader.startReading() else { throw reader.error ?? MovieError("\(u.lastPathComponent) unreadable") }
        while let b = out.copyNextSampleBuffer() {
            let n = CMSampleBufferGetNumSamples(b)
            if n == 1 { try take(b); continue }
            for i in 0 ..< n {
                var one: CMSampleBuffer?
                CMSampleBufferCopySampleBufferForRange(allocator: nil, sampleBuffer: b, sampleRange: CFRange(location: i, length: 1), sampleBufferOut: &one)
                if let one { try take(one) }
            }
        }
        if reader.status != .completed { throw reader.error ?? MovieError("\(u.lastPathComponent) unreadable") }
    }

    static func sampleCount(_ u: URL) throws -> Int {
        var n = 0
        try samples(u) { _ in n += 1 }
        return n
    }

    /// Lossless: one piece is copied as it is, more are remuxed with frame k at k / fps.
    private func join(to out: URL) throws {
        let fm = FileManager.default
        try? fm.removeItem(at: out)
        guard let first = pieces.first else { throw MovieError("no frames rendered") }
        if pieces.count == 1 { try fm.copyItem(at: first.url, to: out); return }
        let writer = try AVAssetWriter(outputURL: out, fileType: fileType)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: nil, sourceFormatHint: try Self.track(first.url).format)
        input.expectsMediaDataInRealTime = false
        writer.add(input)
        guard writer.startWriting() else { throw writer.error ?? MovieError("the video writer did not start") }
        writer.startSession(atSourceTime: .zero)
        var k = 0
        do {
            for p in pieces {
                try Self.samples(p.url) { b in
                    if Document.mutated("joinDropsFrame"), k == p.start + p.frames - 1 { k += 1; return }
                    var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: CMTimeScale(fps)), presentationTimeStamp: CMTime(value: CMTimeValue(k), timescale: CMTimeScale(fps)),
                                                    decodeTimeStamp: .invalid)
                    var timed: CMSampleBuffer?
                    CMSampleBufferCreateCopyWithNewTiming(allocator: nil, sampleBuffer: b, sampleTimingEntryCount: 1, sampleTimingArray: &timing, sampleBufferOut: &timed)
                    let t0 = Date()
                    while !input.isReadyForMoreMediaData {
                        if Date().timeIntervalSince(t0) > 30 || writer.status != .writing { throw writer.error ?? MovieError("the video stopped accepting frames") }
                        Thread.sleep(forTimeInterval: 0.002)
                    }
                    guard let timed, input.append(timed) else { throw writer.error ?? MovieError("frame \(k) was not accepted") }
                    k += 1
                }
            }
            input.markAsFinished()
            writer.endSession(atSourceTime: CMTime(value: CMTimeValue(k), timescale: CMTimeScale(fps)))
            let done = DispatchSemaphore(value: 0)
            writer.finishWriting { done.signal() }
            done.wait()
            if writer.status != .completed { throw writer.error ?? MovieError("the video did not finish") }
        } catch {
            writer.cancelWriting()
            try? fm.removeItem(at: out)
            throw error
        }
    }

    // MARK: clean up

    /// Removes the pieces and the work folder: only files of the names written here, then the folders if empty.
    static func removeWork(_ work: URL) {
        let fm = FileManager.default
        let scratch = work.appendingPathComponent("scratch", isDirectory: true)
        func ours(_ n: String) -> Bool {
            n.hasPrefix("seg_") || n.hasPrefix("frame_") || n.hasPrefix("current.tmp.") || n.hasPrefix("unfinished.tmp.") || n == "recipe.gz" || n == ".DS_Store"
        }
        for dir in [scratch, work] {
            for n in (try? fm.contentsOfDirectory(atPath: dir.path)) ?? [] where ours(n) { try? fm.removeItem(at: dir.appendingPathComponent(n)) }
            rmdir(dir.path)
        }
    }
}
