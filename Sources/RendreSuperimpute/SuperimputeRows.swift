import Foundation

// Superimpute's seams in a still: one still traced by several machines, split by sample index.
//
// A sample's random numbers are a function of its pixel and its index alone (u.frame = index + 77777, u.spp = index), and the
// accumulation is a running sum. So a machine can trace any set of a band's sample indices into zeroed buffers, and the sums of every
// machine's rows added together are the sums one machine would have made, up to the order of float additions. A pixel's index is
// band-local here (a band is traced as an off-axis frame of its own), so every machine must use the same band layout.
//
// - StillSampleSource: which indices this machine traces in a band, a chunk at a time. StillRanges is a fixed list; a pool shared over
//   the network is another implementation.
// - StillLayout: the band layout every machine uses, so their rows line up.
// - A worker hands each band's raw rows to a StillRawSink and skips guides, denoise, present and writing.
// - The coordinator (the machine that traces sample 0, which writes the part ids) adds the rows a StillExternalRows gives it before the
//   band's guides, then denoises and presents with the union sample count.
//
// The raw rows travel in the file format of RawRowsWriter and RawRowsReader, shared with Rendre for Windows (rendre-still split.rs).

public protocol StillSampleSource: AnyObject {
    /// The next chunk of band `band`'s indices to trace, or nil when this machine has no more in that band.
    func next(band: Int) -> Range<Int>?
    /// The still was stopped: a source waiting on other computers stops waiting.
    func cancel()
}

public extension StillSampleSource {
    func cancel() {}
}

/// The same fixed list of index ranges in every band.
public final class StillRanges: StillSampleSource {
    public let ranges: [Range<Int>]
    private var band = -1, at = 0

    public init(_ ranges: [Range<Int>]) throws {
        let r = ranges.filter { !$0.isEmpty }
        for i in r.indices.dropFirst() where r[i].lowerBound < r[i - 1].upperBound {
            throw SuperimputeError("sample ranges \(r[i - 1].lowerBound)-\(r[i - 1].upperBound - 1) and \(r[i].lowerBound)-\(r[i].upperBound - 1) overlap or are out of order")
        }
        self.ranges = r
    }

    /// `a-b,c-d,e`: inclusive ranges and single indices.
    public convenience init(parsing s: String) throws {
        var v: [Range<Int>] = []
        for part in s.split(separator: ",").map({ $0.trimmingCharacters(in: .whitespaces) }) where !part.isEmpty {
            let ends = part.split(separator: "-", omittingEmptySubsequences: false).map { Int($0.trimmingCharacters(in: .whitespaces)) }
            guard (1 ... 2).contains(ends.count), let a = ends.first ?? nil, let b = ends.last ?? nil, a >= 0, b >= a else {
                throw SuperimputeError("sample range \(part) is not a, a-b with a ≤ b")
            }
            v.append(a ..< b + 1)
        }
        guard !v.isEmpty else { throw SuperimputeError("no sample ranges given") }
        try self.init(v)
    }

    public var count: Int { ranges.reduce(0) { $0 + $1.count } }
    public var text: String { ranges.map { "\($0.lowerBound)-\($0.upperBound - 1)" }.joined(separator: ",") }

    public func next(band b: Int) -> Range<Int>? {
        if b != band { band = b; at = 0 }
        guard at < ranges.count else { return nil }
        at += 1
        return ranges[at - 1]
    }
}

/// The band layout every machine of one still uses: full bands of `rows`, `apron` rows past each interior edge.
public struct StillLayout: Equatable, Sendable {
    public var rows: Int
    public var apron: Int
    public init(rows: Int, apron: Int) { self.rows = rows; self.apron = apron }
}

/// One buffer's rows r0..<p1 of a band: `layers` layers of `(p1 - r0) × width × bpp` bytes each, layer after layer.
public struct RawLayer {
    public enum Kind: UInt8, Sendable { case accum = 0, ids = 1, lights = 2, env = 3 }
    public var kind: Kind
    public var layers: Int
    public var bpp: Int
    public var data: Data
    public init(kind: Kind, layers: Int, bpp: Int, data: Data) { self.kind = kind; self.layers = layers; self.bpp = bpp; self.data = data }
}

/// One band's raw rows from one machine: frame rows r0..<p1 (the band's traced rows; the rows it shares with the band before were
/// carried, not traced), and how many sample indices that machine traced into them.
public struct RawBand {
    public var band: Int
    public var r0: Int, p1: Int
    public var samples: Int
    public var layers: [RawLayer]
    public init(band: Int, r0: Int, p1: Int, samples: Int, layers: [RawLayer]) { self.band = band; self.r0 = r0; self.p1 = p1; self.samples = samples; self.layers = layers }
    public func layer(_ k: RawLayer.Kind) -> RawLayer? { layers.first { $0.kind == k } }
}

public protocol StillRawSink: AnyObject {
    /// The still, once its layout is known, before the first band.
    func begin(_ h: RawRowsHeader) throws
    func band(_ b: RawBand) throws
}

public protocol StillExternalRows: AnyObject {
    /// The coordinator's still, before it traces: a worker that laid it out otherwise is refused here.
    func begin(_ h: RawRowsHeader) throws
    /// Every other machine's rows for band `band`, asked for once the band's own samples are traced.
    func take(band: Int) throws -> [RawBand]
}

/// A still's split, set on a StillJob before it runs. Without one a still is ordinary: every index here, its own layout.
public final class StillSplit: @unchecked Sendable {
    public var layout: StillLayout?
    public var samples: StillSampleSource?
    /// Worker mode: raw rows out, nothing written to the still's file.
    public var sink: StillRawSink?
    /// Coordinator mode: other machines' rows in.
    public var external: StillExternalRows?
    public var isWorker: Bool { sink != nil }
    public init(layout: StillLayout? = nil, samples: StillSampleSource? = nil, sink: StillRawSink? = nil, external: StillExternalRows? = nil) {
        self.layout = layout; self.samples = samples; self.sink = sink; self.external = external
    }
}

/// What a raw-rows file says about the still it belongs to.
public struct RawRowsHeader: Equatable {
    public var width = 0, height = 0
    /// The union sample count.
    public var samples = 0
    public var rows = 0, apron = 0, bands = 0
    public var lights = 0
    /// 2 with a Filigrana opacity split, else 1.
    public var blocks = 1
    /// The indices this file's machine traced, in every band.
    public var ranges: [Range<Int>] = []
    public init(width: Int = 0, height: Int = 0, samples: Int = 0, rows: Int = 0, apron: Int = 0, bands: Int = 0, lights: Int = 0, blocks: Int = 1, ranges: [Range<Int>] = []) {
        self.width = width; self.height = height; self.samples = samples; self.rows = rows; self.apron = apron; self.bands = bands; self.lights = lights; self.blocks = blocks; self.ranges = ranges
    }
}

/// The file: "RSIRAW01", then little-endian u32 width, height, samples, rows, apron, bands, lights, blocks, a range count and each
/// range's start and end. Then one record per band: "BAND", u32 band, r0, p1, samples, layer count; per layer a u8 kind, three zero
/// bytes, u32 layers, u32 bytes per pixel, u64 data length, the data.
public enum RawRows {
    public static let magic = Array("RSIRAW01".utf8), bandMagic = Array("BAND".utf8)
}

public final class RawRowsWriter: StillRawSink {
    private let fh: FileHandle
    public private(set) var bytes = 0

    public init(url: URL) throws {
        guard FileManager.default.createFile(atPath: url.path, contents: nil) else { throw SuperimputeError("can't write \(url.path)") }
        fh = try FileHandle(forWritingTo: url)
    }

    public func begin(_ h: RawRowsHeader) throws {
        var o = Data(RawRows.magic)
        for v in [h.width, h.height, h.samples, h.rows, h.apron, h.bands, h.lights, h.blocks, h.ranges.count] { o.u32le(v) }
        for r in h.ranges { o.u32le(r.lowerBound); o.u32le(r.upperBound) }
        try fh.write(contentsOf: o)
        bytes = o.count
    }
    deinit { try? fh.close() }

    public func band(_ b: RawBand) throws {
        var o = Data(RawRows.bandMagic)
        for v in [b.band, b.r0, b.p1, b.samples, b.layers.count] { o.u32le(v) }
        for l in b.layers {
            o.append(contentsOf: [l.kind.rawValue, 0, 0, 0]); o.u32le(l.layers); o.u32le(l.bpp)
            var n = UInt64(l.data.count).littleEndian
            o.append(Data(bytes: &n, count: 8))
        }
        // headers first, then the data in the same order: one write per layer
        var at = RawRows.bandMagic.count + 20
        try fh.write(contentsOf: o.prefix(at))
        for l in b.layers {
            try fh.write(contentsOf: o.subdata(in: at ..< at + 20)); at += 20
            try fh.write(contentsOf: l.data)
        }
        bytes += o.count + b.layers.reduce(0) { $0 + $1.data.count }
    }
}

public final class RawRowsReader {
    private let fh: FileHandle
    public let header: RawRowsHeader
    private var nextBand = 0

    public init(url: URL) throws {
        fh = try FileHandle(forReadingFrom: url)
        guard try Self.exactly(fh, 8).map(Array.init) == RawRows.magic else { throw SuperimputeError("\(url.lastPathComponent) is not a Superimpute raw-rows file") }
        var v: [Int] = []
        for _ in 0 ..< 9 { v.append(try Self.u32(fh)) }
        guard v[8] <= 1 << 20 else { throw SuperimputeError("raw rows: \(v[8]) sample ranges") }
        var ranges: [Range<Int>] = []
        for _ in 0 ..< v[8] { let a = try Self.u32(fh), b = try Self.u32(fh); guard b >= a else { throw SuperimputeError("raw rows: a range runs backwards") }; ranges.append(a ..< b) }
        header = RawRowsHeader(width: v[0], height: v[1], samples: v[2], rows: v[3], apron: v[4], bands: v[5], lights: v[6], blocks: v[7], ranges: ranges)
        guard header.width > 0, header.height > 0, header.rows > 0, header.blocks > 0 else { throw SuperimputeError("raw rows: an empty frame or layout") }
    }
    deinit { try? fh.close() }

    /// Exactly `n` bytes, or nil at the end: a read can return fewer than asked (seen past 2.7 GB into a file), so it reads until it has them.
    static func exactly(_ fh: FileHandle, _ n: Int) throws -> Data? {
        var d = Data(capacity: n)
        while d.count < n {
            guard let part = try fh.read(upToCount: n - d.count), !part.isEmpty else { return nil }
            d.append(part)
        }
        return d
    }

    static func u32(_ fh: FileHandle) throws -> Int {
        guard let d = try Self.exactly(fh, 4) else { throw SuperimputeError("raw rows end early") }
        return Int(d.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }.littleEndian)
    }

    /// The next band record, in band order, each layer's length checked against its shape before it is read.
    public func band() throws -> RawBand {
        guard try Self.exactly(fh, 4).map(Array.init) == RawRows.bandMagic else { throw SuperimputeError("raw rows: band \(nextBand) is missing or not a band record") }
        let b = try Self.u32(fh), r0 = try Self.u32(fh), p1 = try Self.u32(fh), s = try Self.u32(fh), n = try Self.u32(fh)
        guard b == nextBand, p1 >= r0, p1 <= header.height, n <= 64 else {
            throw SuperimputeError("raw rows: band record \(b) (rows \(r0)..<\(p1), \(n) layers) where band \(nextBand) was due")
        }
        var layers: [RawLayer] = []
        for _ in 0 ..< n {
            guard let k = try Self.exactly(fh, 4), let kind = RawLayer.Kind(rawValue: k[k.startIndex]) else { throw SuperimputeError("raw rows: a layer of an unknown kind") }
            let count = try Self.u32(fh), bpp = try Self.u32(fh)
            guard let l8 = try Self.exactly(fh, 8) else { throw SuperimputeError("raw rows end early") }
            let len = Int(clamping: l8.withUnsafeBytes { $0.loadUnaligned(as: UInt64.self) }.littleEndian)
            // every number bounded before the product, which then fits an Int
            guard count <= 64, bpp == 4 || bpp == 16, header.width <= 1 << 16, p1 - r0 <= 1 << 16 else { throw SuperimputeError("raw rows: band \(b)'s \(kind) has no shape a still has") }
            let want = count * bpp * header.width * (p1 - r0)
            guard len == want else {
                throw SuperimputeError("raw rows: band \(b)'s \(kind) holds \(len) bytes, its shape says \(want)")
            }
            guard let d = try Self.exactly(fh, len) else { throw SuperimputeError("raw rows end inside band \(b)") }
            layers.append(RawLayer(kind: kind, layers: count, bpp: bpp, data: d))
        }
        nextBand += 1
        return RawBand(band: b, r0: r0, p1: p1, samples: s, layers: layers)
    }
}

/// Bands from raw-rows files, one per worker, read in band order as the coordinator asks.
public final class RawRowsFiles: StillExternalRows {
    public let readers: [RawRowsReader]
    public init(_ urls: [URL]) throws { readers = try urls.map { try RawRowsReader(url: $0) } }
    public func begin(_ h: RawRowsHeader) throws {
        for r in readers {
            let w = r.header
            guard (w.width, w.height, w.samples, w.lights, w.blocks) == (h.width, h.height, h.samples, h.lights, h.blocks) else {
                throw SuperimputeError("a worker rendered \(w.width) × \(w.height) at \(w.samples) samples with \(w.lights) lights in \(w.blocks) block(s); this still is \(h.width) × \(h.height) at \(h.samples) with \(h.lights) in \(h.blocks)")
            }
            guard (w.rows, w.apron, w.bands) == (h.rows, h.apron, h.bands) else {
                throw SuperimputeError("a worker laid the still out in \(w.bands) band(s) of \(w.rows) rows, apron \(w.apron); this still is \(h.bands) of \(h.rows), apron \(h.apron): it did not use the dictated band layout")
            }
        }
    }
    public func take(band: Int) throws -> [RawBand] {
        try readers.map { r in
            let b = try r.band()
            guard b.band == band else { throw SuperimputeError("a worker sent band \(b.band) where \(band) was due") }
            return b
        }
    }
}

/// What went wrong, in a sentence.
public struct SuperimputeError: Error, CustomStringConvertible, Sendable {
    public let description: String
    public init(_ d: String) { description = d }
}

extension Data {
    mutating func u32le(_ v: Int) { var x = UInt32(truncatingIfNeeded: v).littleEndian; append(Data(bytes: &x, count: 4)) }
}

/// What a still would have taken on this machine alone, for the end line.
public enum SuperimputeEstimate {
    /// This machine's own measured rate (its samples over the seconds it spent tracing them, never the seconds it waited on
    /// another computer's rows) applied to every sample, plus the part of the still that is not tracing. Nil, so the line makes
    /// no claim, when the measure is too thin to stand on: this machine traced under 5% of the samples or for under 4 s.
    public static func aloneSeconds(totalSamples: Int, ownSamples: Int, ownTracingSeconds: Double, otherSeconds: Double) -> Double? {
        guard totalSamples > 0, ownSamples > 0, ownTracingSeconds >= 4, Double(ownSamples) >= 0.05 * Double(totalSamples) else { return nil }
        return ownTracingSeconds * Double(totalSamples) / Double(ownSamples) + max(0, otherSeconds)
    }
}
