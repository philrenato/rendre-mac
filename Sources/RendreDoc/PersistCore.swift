// persistcore (rendre.html's createPersistCore, Pgon/persistcore) on files: a snapshot written to the inactive one of two
// slots, verified by re-reading it against its checksum and only then made active through an atomically replaced
// pointer, and between snapshots an append-only, checksummed journal of records. The journal is the safety net; a
// snapshot is compaction. Recovery takes the newest snapshot that verifies (else the generation before it), then the
// journal records after that snapshot's baseline, stopping at the first record that is torn or fails its checksum.
//
// Layout in `dir`: slotA.bin, slotB.bin (payloads), ptr.json (the pointer), journal.bin (records: "RJ", seq u64,
// length u32, fnv1a32 u32, the bytes; little-endian). Appends run on their own serial queue and never wait on a
// snapshot; a snapshot touches the journal only to read its last seq and, after the swap, to compact it.
//
// Sequence numbers only grow: on open the next one follows the highest of the journal and both pointer baselines (a
// compacted, empty journal still sits under its snapshot's baseline). A torn or failing tail is cut off at open (its
// bytes kept as journal.bad) so later appends stay reachable. A snapshot's baseline is the seq when it was requested,
// so records appended while it waits replay after it; compaction reads and replaces under one lock.
import Foundation

public final class PersistCore: @unchecked Sendable {
    /// Deliberate breakages for a gate's red runs.
    public struct Faults: OptionSet, Sendable {
        public let rawValue: Int
        public init(rawValue: Int) { self.rawValue = rawValue }
        /// Recovery replays the whole journal, ignoring the snapshot's baseline.
        public static let ignoreBaseline = Faults(rawValue: 1)
        /// Recovery reads only the active slot (no fallback generation).
        public static let noFallback = Faults(rawValue: 2)
        /// The journal reader keeps going past a record that fails its checksum.
        public static let noChecksumStop = Faults(rawValue: 4)
        /// Open takes the next seq from the journal alone (a compacted journal restarts at 1).
        public static let seqFromJournal = Faults(rawValue: 8)
        /// Open leaves a torn tail on disk.
        public static let keepTornTail = Faults(rawValue: 16)
        /// A snapshot reads its baseline when it runs; compaction releases the lock between read and replace.
        public static let lateBaseline = Faults(rawValue: 32)
    }

    /// Called at "compact.read" (records read, before the replace) and "snapshot.run" (a snapshot starting): a gate
    /// interleaves an append there.
    public var testHook: ((String) -> Void)?

    public struct Pointer: Codable, Equatable {
        public var active: String
        public var gen: Int
        public var journalSeqAtSnapshot: UInt64?
        public var checksum: UInt32
        public var prevActive: String?
        public var prevChecksum: UInt32?
        public var prevJournalSeqAtSnapshot: UInt64?
    }

    public struct Recovery {
        public var snapshot: Data?
        public var journal: [Data]
        public var recoveredFromFallbackSlot: Bool
        public var generation: Int
    }

    public let dir: URL
    let faults: Faults
    let journalCap: Int, journalByteCap: Int
    private let journalQ = DispatchQueue(label: "rendre.persist.journal")
    private let snapQ = DispatchQueue(label: "rendre.persist.snapshot")
    /// Guards journal.bin between an append and a compaction (held for one file operation, never for a snapshot).
    private let fileLock = NSLock()
    private var lastSeq: UInt64 = 0
    private var count = 0, bytes = 0
    /// One snapshot at a time (snapQ's, or a direct writeSnapshot).
    private let snapLock = NSLock()

    public init(dir: URL, faults: Faults = [], journalCap: Int = 500, journalByteCap: Int = 4_000_000) throws {
        self.dir = dir; self.faults = faults; self.journalCap = journalCap; self.journalByteCap = journalByteCap
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let (recs, good) = scanJournal(after: nil, stopAtBad: !faults.contains(.noChecksumStop))
        if !faults.contains(.keepTornTail), let size = (try? FileManager.default.attributesOfItem(atPath: journalURL.path))?[.size] as? Int, size > good,
           let all = try? Data(contentsOf: journalURL) {
            try? all.suffix(from: good).write(to: dir.appendingPathComponent("journal.bad"))
            if let h = try? FileHandle(forWritingTo: journalURL) { try? h.truncate(atOffset: UInt64(good)); try? h.synchronize(); try? h.close() }
        }
        lastSeq = recs.last?.seq ?? 0
        if !faults.contains(.seqFromJournal), let p = pointer() {
            lastSeq = max(lastSeq, p.journalSeqAtSnapshot ?? 0, p.prevJournalSeqAtSnapshot ?? 0)
        }
        count = recs.count; bytes = recs.reduce(0) { $0 + $1.data.count }
    }

    public static func fnv1a32(_ d: Data, seed: UInt32 = 0x811c_9dc5) -> UInt32 {
        var h = seed
        d.withUnsafeBytes { for b in $0 { h ^= UInt32(b); h = h &* 0x0100_0193 } }
        return h
    }

    var journalURL: URL { dir.appendingPathComponent("journal.bin") }
    var pointerURL: URL { dir.appendingPathComponent("ptr.json") }
    public func slotURL(_ s: String) -> URL { dir.appendingPathComponent("slot\(s).bin") }

    public func pointer() -> Pointer? {
        guard let d = try? Data(contentsOf: pointerURL) else { return nil }
        return try? JSONDecoder().decode(Pointer.self, from: d)
    }

    // MARK: journal

    struct Record { var seq: UInt64; var data: Data; var checksum: UInt32 }

    static func encode(seq: UInt64, _ data: Data) -> Data {
        var out = Data([0x52, 0x4a])
        withUnsafeBytes(of: seq.littleEndian) { out.append(contentsOf: $0) }
        withUnsafeBytes(of: UInt32(data.count).littleEndian) { out.append(contentsOf: $0) }
        withUnsafeBytes(of: fnv1a32(data).littleEndian) { out.append(contentsOf: $0) }
        out.append(data)
        return out
    }

    /// The journal's records in order (after `seq` when given), stopping at a torn record or, unless faulted, at the
    /// first one whose bytes fail their checksum.
    func readJournal(after seq: UInt64?, stopAtBad: Bool) -> [Record] {
        fileLock.lock(); defer { fileLock.unlock() }
        return scanJournal(after: seq, stopAtBad: stopAtBad).records
    }

    /// readJournal without the lock, with the byte offset where the last good record ends.
    private func scanJournal(after seq: UInt64?, stopAtBad: Bool) -> (records: [Record], good: Int) {
        guard let d = try? Data(contentsOf: journalURL) else { return ([], 0) }
        var out: [Record] = []
        var i = d.startIndex
        while i + 18 <= d.endIndex {
            guard d[i] == 0x52, d[i + 1] == 0x4a else { break }
            let s = d[(i + 2) ..< (i + 10)].withUnsafeBytes { $0.loadUnaligned(as: UInt64.self) }.littleEndian
            let n = Int(d[(i + 10) ..< (i + 14)].withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }.littleEndian)
            let sum = d[(i + 14) ..< (i + 18)].withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }.littleEndian
            guard i + 18 + n <= d.endIndex else { break }
            let body = Data(d[(i + 18) ..< (i + 18 + n)])
            if stopAtBad && Self.fnv1a32(body) != sum { break }
            if seq.map({ s > $0 }) ?? true { out.append(Record(seq: s, data: body, checksum: sum)) }
            i += 18 + n
        }
        return (out, i - d.startIndex)
    }

    /// Appends one record on the journal's queue; `done` reports whether it reached the disk.
    public func append(_ data: Data, done: (@Sendable (Bool) -> Void)? = nil) {
        journalQ.async { let ok = self.appendNow(data); done?(ok) }
    }

    /// Appends one record now (on the caller's thread); the snapshot queue is never waited on.
    @discardableResult
    public func appendNow(_ data: Data) -> Bool {
        fileLock.lock()
        let seq = lastSeq + 1
        let rec = Self.encode(seq: seq, data)
        var ok = false
        if !FileManager.default.fileExists(atPath: journalURL.path) { FileManager.default.createFile(atPath: journalURL.path, contents: nil) }
        if let h = try? FileHandle(forWritingTo: journalURL) {
            do { try h.seekToEnd(); try h.write(contentsOf: rec); try h.synchronize(); ok = true } catch { ok = false }
            try? h.close()
        }
        if ok { lastSeq = seq; count += 1; bytes += data.count }
        let over = count >= journalCap || bytes >= journalByteCap
        fileLock.unlock()
        // every record is a whole state, so the one just written is the snapshot through its own seq
        if ok && over { snapshotAsync(data, through: seq) }
        return ok
    }

    /// Waits for every append queued so far.
    public func flush() { journalQ.sync {} }

    /// Keeps only the records after `seq` (written to a new file, then swapped in).
    func compact(through seq: UInt64?) {
        guard let seq else { return }
        let split = faults.contains(.lateBaseline)
        var keep: [Record]
        if split { keep = readJournal(after: seq, stopAtBad: true); testHook?("compact.read"); fileLock.lock() }
        else { fileLock.lock(); keep = scanJournal(after: seq, stopAtBad: true).records; testHook?("compact.read") }
        defer { fileLock.unlock() }
        var d = Data()
        for r in keep { d.append(Self.encode(seq: r.seq, r.data)) }
        let tmp = dir.appendingPathComponent("journal.tmp")
        do {
            try d.write(to: tmp, options: .atomic)
            _ = try FileManager.default.replaceItemAt(journalURL, withItemAt: tmp)
            count = keep.count; bytes = keep.reduce(0) { $0 + $1.data.count }
        } catch { try? FileManager.default.removeItem(at: tmp) }
    }

    // MARK: snapshot

    /// A snapshot of `payload`, the state as of seq `through` (default: the last append now, so records appended
    /// while it waits replay after it).
    public func snapshotAsync(_ payload: Data, through: UInt64? = nil, done: (@Sendable (Bool) -> Void)? = nil) {
        let at = through ?? (faults.contains(.lateBaseline) ? nil : currentSeq())
        snapQ.async { let ok = self.writeSnapshot(payload, through: at); done?(ok) }
    }

    public func currentSeq() -> UInt64 { fileLock.lock(); defer { fileLock.unlock() }; return lastSeq }

    /// writeSnapshotNow: the inactive slot written and re-read against its checksum, the pointer swapped, the journal
    /// compacted only through the outgoing generation's baseline (so the fallback generation keeps its records).
    @discardableResult
    public func writeSnapshot(_ payload: Data, through: UInt64? = nil, tearAfter tear: Int? = nil) -> Bool {
        guard snapLock.try() else { return false }
        defer { snapLock.unlock() }
        let at = through ?? currentSeq()
        testHook?("snapshot.run")
        let ptr = pointer()
        let target = ptr?.active == "A" ? "B" : "A"
        let seq = faults.contains(.lateBaseline) && through == nil ? currentSeq() : at
        let baseline = seq > 0 ? seq : nil
        let sum = Self.fnv1a32(payload)
        do {
            if let tear { try payload.prefix(tear).write(to: slotURL(target)); return false }
            try payload.write(to: slotURL(target))
            if let h = try? FileHandle(forWritingTo: slotURL(target)) { try? h.synchronize(); try? h.close() }
            guard let back = try? Data(contentsOf: slotURL(target)), Self.fnv1a32(back) == sum, back.count == payload.count else { return false }
            let next = Pointer(active: target, gen: (ptr?.gen ?? 0) + 1, journalSeqAtSnapshot: baseline, checksum: sum,
                               prevActive: ptr?.active, prevChecksum: ptr?.checksum, prevJournalSeqAtSnapshot: ptr?.journalSeqAtSnapshot)
            try JSONEncoder().encode(next).write(to: pointerURL, options: .atomic)
            compact(through: ptr != nil ? ptr!.journalSeqAtSnapshot : baseline)
            return true
        } catch { return false }
    }

    // MARK: recovery

    public func recover() -> Recovery {
        let stop = !faults.contains(.noChecksumStop)
        guard let ptr = pointer() else {
            return Recovery(snapshot: nil, journal: readJournal(after: nil, stopAtBad: stop).map(\.data), recoveredFromFallbackSlot: false, generation: 0)
        }
        var cands: [(slot: String, sum: UInt32, seq: UInt64?, gen: Int)] = [(ptr.active, ptr.checksum, ptr.journalSeqAtSnapshot, ptr.gen)]
        if let pa = ptr.prevActive, let ps = ptr.prevChecksum, !faults.contains(.noFallback) { cands.append((pa, ps, ptr.prevJournalSeqAtSnapshot, ptr.gen - 1)) }
        for (k, c) in cands.enumerated() {
            guard let p = try? Data(contentsOf: slotURL(c.slot)), Self.fnv1a32(p) == c.sum else { continue }
            let after = faults.contains(.ignoreBaseline) ? nil : c.seq
            return Recovery(snapshot: p, journal: readJournal(after: after, stopAtBad: stop).map(\.data), recoveredFromFallbackSlot: k > 0, generation: c.gen)
        }
        // no generation verifies: every record is a whole state, so the journal alone still carries the latest one
        return Recovery(snapshot: nil, journal: readJournal(after: nil, stopAtBad: stop).map(\.data), recoveredFromFallbackSlot: true, generation: 0)
    }

    /// Everything on disk for this store, gone (the window was closed on purpose).
    public func destroy() {
        flush()
        snapQ.sync {}
        try? FileManager.default.removeItem(at: dir)
    }
}
