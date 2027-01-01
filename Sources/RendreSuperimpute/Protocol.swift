import CryptoKit
import CZstd
import Foundation

// Superimpute's wire protocol, version 1 (the worker's side is Rendre for Windows' rendre-cli superimpute-worker, worker.rs).
//
// Frames, both ways: a little-endian u32 length of what follows, then a kind byte. "J": a JSON object. "B": a little-endian u32
// JSON length, the JSON header, then binary data. Every JSON message has a "t" naming it; worker.rs lists them.

public enum Superimpute {
    public static let proto = 1
    /// The largest frame either side accepts.
    public static let maxFrame = 1 << 31
    /// The coordinator's frame base, the same as a still's (u.frame = index + 77777).
    public static let frameBase = 77777
    /// Without a frame from a worker for this long, it has stalled.
    public static let stallSeconds = 20.0
    /// What a worker says it can do (its hello's caps), in the words a row uses when it cannot.
    public static let capWords = ["shift": "do lens shift", "moved": "move parts", "geom": "take refined surfaces", "denoise": "denoise a frame"]

    public static func sha256(_ d: Data) -> String { SHA256.hash(data: d).map { String(format: "%02x", $0) }.joined() }
}

/// A frame read off a stream.
public enum Frame {
    case json([String: Any])
    case binary([String: Any], Data)

    public var message: [String: Any] {
        switch self { case .json(let m): m; case .binary(let m, _): m }
    }
    public var type: String { message["t"] as? String ?? "" }

    public static func encode(json m: [String: Any]) throws -> Data {
        let body = try JSONSerialization.data(withJSONObject: m)
        var d = Data(); d.u32le(body.count + 1); d.append(UInt8(ascii: "J")); d.append(body)
        return d
    }
    /// A binary frame's head; the caller writes `payload` right after it.
    public static func encode(binary m: [String: Any], payloadBytes n: Int) throws -> Data {
        let h = try JSONSerialization.data(withJSONObject: m)
        let total = 1 + 4 + h.count + n
        guard total <= Superimpute.maxFrame else { throw SuperimputeError("a frame of \(total) bytes is past the protocol's limit") }
        var d = Data(); d.u32le(total); d.append(UInt8(ascii: "B")); d.u32le(h.count); d.append(h)
        return d
    }

    /// The next frame from `read` (which returns exactly n bytes or nil at the end), or nil at the end of the stream.
    public static func read(_ read: (Int) throws -> Data?) throws -> Frame? {
        guard let n4 = try read(4) else { return nil }
        let n = Int(n4.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }.littleEndian)
        guard n > 0, n <= Superimpute.maxFrame else { throw SuperimputeError("a frame of \(n) bytes") }
        guard let body = try read(n) else { throw SuperimputeError("a frame ended early") }
        let kind = body[body.startIndex]
        let rest = body.dropFirst()
        switch kind {
        case UInt8(ascii: "J"):
            guard let m = try JSONSerialization.jsonObject(with: rest) as? [String: Any] else { throw SuperimputeError("a message that is not an object") }
            return .json(m)
        case UInt8(ascii: "B"):
            guard rest.count >= 4 else { throw SuperimputeError("a binary frame without its header") }
            let hn = Int(rest.prefix(4).withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }.littleEndian)
            guard 4 + hn <= rest.count, let m = try JSONSerialization.jsonObject(with: rest.dropFirst(4).prefix(hn)) as? [String: Any] else {
                throw SuperimputeError("a binary frame's header")
            }
            return .binary(m, Data(rest.dropFirst(4 + hn)))
        default:
            throw SuperimputeError("a frame of kind \(kind)")
        }
    }

    /// zstd frames back to exactly `expect` bytes, or an error.
    public static func unzstd(_ z: Data, expect: Int) throws -> Data {
        var out = Data(count: expect)
        let n = out.withUnsafeMutableBytes { o in z.withUnsafeBytes { i in ZSTD_decompress(o.baseAddress, expect, i.baseAddress, z.count) } }
        if ZSTD_isError(n) != 0 { throw SuperimputeError("zstd: \(String(cString: ZSTD_getErrorName(n)))") }
        guard n == expect else { throw SuperimputeError("zstd rows hold \(n) bytes, their layers say \(expect)") }
        return out
    }

    /// The bytes each declared layer must hold for rows r0..<p1 of `width`, every field bounded and the products checked for
    /// overflow (a worker's numbers are data: a huge one is refused, never trapped on or allocated).
    static func shape(_ m: [String: Any], width: Int) throws -> (band: Int, r0: Int, p1: Int, samples: Int, layers: [(kind: RawLayer.Kind, n: Int, bpp: Int, bytes: Int)], total: Int) {
        guard let b = m["band"] as? Int, let r0 = m["r0"] as? Int, let p1 = m["p1"] as? Int, let s = m["samples"] as? Int,
              b >= 0, r0 >= 0, p1 >= r0, p1 - r0 <= 1 << 14, s >= 0, width > 0, width <= 1 << 16,
              let ls = m["layers"] as? [[String: Any]], ls.count <= 64 else { throw SuperimputeError("a rows frame without its shape") }
        var out: [(kind: RawLayer.Kind, n: Int, bpp: Int, bytes: Int)] = [], total = 0
        for l in ls {
            guard let k = (l["kind"] as? Int).flatMap({ (0 ... 255).contains($0) ? RawLayer.Kind(rawValue: UInt8($0)) : nil }),
                  let n = l["layers"] as? Int, (1 ... 256).contains(n), let bpp = l["bpp"] as? Int, (1 ... 64).contains(bpp),
                  let bytes = l["bytes"] as? Int else { throw SuperimputeError("band \(b)'s rows don't match their shape") }
            // bounded above, so n * bpp * width * rows fits in Int; still checked
            let (w1, o1) = n.multipliedReportingOverflow(by: bpp), (w2, o2) = w1.multipliedReportingOverflow(by: width)
            let (want, o3) = w2.multipliedReportingOverflow(by: p1 - r0), (sum, o4) = total.addingReportingOverflow(bytes)
            guard !o1, !o2, !o3, !o4, bytes == want else { throw SuperimputeError("band \(b)'s rows don't match their shape") }
            out.append((k, n, bpp, bytes)); total = sum
        }
        guard total <= Superimpute.maxFrame else { throw SuperimputeError("a rows frame of \(total) bytes") }
        return (b, r0, p1, s, out, total)
    }

    /// A rows frame's band, its layers split out, checked against their declared shape (a zstd payload decoded first, to exactly
    /// the shape's size).
    public static func rows(_ m: [String: Any], _ data: Data, width: Int) throws -> RawBand {
        let sh = try shape(m, width: width)
        var data = data
        if m["zstd"] != nil {
            guard let zn = m["zstd"] as? Int, zn == data.count else { throw SuperimputeError("a zstd rows frame without its length") }
            data = try unzstd(data, expect: sh.total)
        }
        guard data.count == sh.total else { throw SuperimputeError("band \(sh.band)'s rows carry \(data.count) bytes, their layers \(sh.total)") }
        var at = data.startIndex, layers: [RawLayer] = []
        for l in sh.layers {
            layers.append(RawLayer(kind: l.kind, layers: l.n, bpp: l.bpp, data: data.subdata(in: at ..< at + l.bytes)))
            at += l.bytes
        }
        return RawBand(band: sh.band, r0: sh.r0, p1: sh.p1, samples: sh.samples, layers: layers)
    }
}

/// Each band's sample indices [0, S), handed out a chunk at a time. Index 0 is kept for the local machine (the coordinator traces it
/// first: it writes the part ids). A machine that goes away gives its chunks back.
public final class SamplePool: @unchecked Sendable {
    public let samples: Int, bands: Int
    private var free: [[Range<Int>]]
    private var zeroTaken: [Bool]
    /// Chunks handed out and not yet returned in rows, by machine.
    private var leased: [String: [(band: Int, range: Range<Int>)]] = [:]
    private let cond = NSCondition()

    public init(samples s: Int, bands n: Int) {
        samples = s; bands = n
        free = Array(repeating: s > 1 ? [1 ..< s] : [], count: n)
        zeroTaken = Array(repeating: false, count: n)
    }

    /// Up to `count` indices of `band` for `machine`, or nil when none are free. The local machine's first take of a band starts at 0.
    public func take(_ machine: String, band b: Int, count: Int, local: Bool) -> Range<Int>? {
        cond.lock(); defer { cond.unlock() }
        guard b >= 0, b < bands else { return nil }
        var r: Range<Int>?
        if local && !zeroTaken[b] {
            zeroTaken[b] = true
            var end = 1
            if let f = free[b].first, f.lowerBound == 1 {
                end = min(f.upperBound, 1 + max(0, count - 1))
                free[b][0] = end ..< f.upperBound
                if free[b][0].isEmpty { free[b].removeFirst() }
            }
            r = 0 ..< end
        } else if let f = free[b].first {
            let end = min(f.upperBound, f.lowerBound + max(1, count))
            r = f.lowerBound ..< end
            free[b][0] = end ..< f.upperBound
            if free[b][0].isEmpty { free[b].removeFirst() }
        }
        if let r { leased[machine, default: []].append((b, r)) }
        return r
    }

    /// No index of `band` is left to hand out.
    public func drained(band b: Int) -> Bool { cond.lock(); defer { cond.unlock() }; return free[b].isEmpty && zeroTaken[b] }
    public func freeCount(band b: Int) -> Int { cond.lock(); defer { cond.unlock() }; return free[b].reduce(0) { $0 + $1.count } + (zeroTaken[b] ? 0 : 1) }
    /// Indices `machine` holds in `band`.
    public func leasedCount(_ machine: String, band b: Int) -> Int {
        cond.lock(); defer { cond.unlock() }
        return (leased[machine] ?? []).filter { $0.band == b }.reduce(0) { $0 + $1.range.count }
    }
    /// Every index `machine` holds, in any band.
    public func leasedTotal(_ machine: String) -> Int {
        cond.lock(); defer { cond.unlock() }
        return (leased[machine] ?? []).reduce(0) { $0 + $1.range.count }
    }
    /// Indices of `band` held by machines other than `machine`.
    public func outstanding(band b: Int, except machine: String) -> Int {
        cond.lock(); defer { cond.unlock() }
        return leased.filter { $0.key != machine }.values.joined().filter { $0.band == b }.reduce(0) { $0 + $1.range.count }
    }
    /// `machine`'s chunks of `band` arrived (in its rows, or traced here): they are no longer leased.
    public func complete(_ machine: String, band b: Int) {
        cond.lock(); leased[machine]?.removeAll { $0.band == b }; cond.broadcast(); cond.unlock()
    }
    /// `machine` went away: every chunk it held and hadn't returned goes back. Returns how many indices came back.
    @discardableResult public func release(_ machine: String) -> Int {
        cond.lock(); defer { cond.broadcast(); cond.unlock() }
        let back = leased.removeValue(forKey: machine) ?? []
        for (b, r) in back {
            if r.lowerBound == 0 { zeroTaken[b] = false; if r.count > 1 { insert(b, 1 ..< r.upperBound) } } else { insert(b, r) }
        }
        return back.reduce(0) { $0 + $1.range.count }
    }
    private func insert(_ b: Int, _ r: Range<Int>) {
        var v = free[b] + [r]
        v.sort { $0.lowerBound < $1.lowerBound }
        var out: [Range<Int>] = []
        for x in v {
            if let l = out.last, l.upperBound >= x.lowerBound { out[out.count - 1] = l.lowerBound ..< max(l.upperBound, x.upperBound) } else { out.append(x) }
        }
        free[b] = out
    }
    /// Waits up to `seconds` for a change (a release or a completion).
    public func wait(_ seconds: Double) { cond.lock(); _ = cond.wait(until: Date().addingTimeInterval(seconds)); cond.unlock() }
    public func poke() { cond.lock(); cond.broadcast(); cond.unlock() }
}
