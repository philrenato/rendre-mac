import AppKit
import CryptoKit
import RendreDoc

/// The batch kept in its scene file (r00000-460, web = Mac = Windows): every status change is spliced into the .rendre
/// on disk, so a crash loses at most the item in flight and reopening the file finishes what is left.
///
/// The splice replaces only the render half's `batch` in the file as last saved: read it (gunzipped when it starts
/// 1f 8b), set `batch`, write `<file>.batch-tmp` beside it (gzipped again when it was), fsync, rename it over the file.
/// The scene in memory is never written, so unsaved edits stay unsaved. A stale `.batch-tmp` is overwritten next time.
enum BatchFile {
    struct Unreadable: Error, CustomStringConvertible {
        let reason: String
        var description: String { reason }
    }

    /// One splice at a time, in the order asked.
    static let queue = DispatchQueue(label: "rendre.batch-splice", qos: .userInitiated)

    /// The temp file a splice writes before its rename.
    static func tempURL(_ file: URL) -> URL { file.deletingLastPathComponent().appendingPathComponent(file.lastPathComponent + ".batch-tmp") }

    /// The batch as the file on disk holds it (nil when none, or when the file is not a scene this reads).
    static func read(_ file: URL) -> JSON? {
        guard let d = try? Data(contentsOf: file, options: .alwaysMapped),
              let j = try? JSONCodec.parse(RendreGzip.isGzip(d) ? RendreGzip.decompress(d) : d), let root = j.object else { return nil }
        if let r = root["rendre"]?.object { return r["batch"] }
        return root["parts"] != nil ? root["batch"] : nil
    }

    /// Splices `batch` (nil removes it) into `file`; returns the file's new modification date. `presenter` (the
    /// document) is left out of the file coordination, so it is not told about its own write. `crashHalfway` writes half
    /// the temp file and stops the process there (the gate's `splice` point).
    static func splice(_ batch: JSON?, into file: URL, presenter: NSFilePresenter?, crashHalfway: Bool = false) throws -> Date? {
        var failure: Error?
        var date: Date?
        let fc = NSFileCoordinator(filePresenter: presenter)
        var ce: NSError?
        fc.coordinate(writingItemAt: file, options: .forReplacing, error: &ce) { url in
            do { date = try spliceNow(batch, into: url, crashHalfway: crashHalfway) } catch { failure = error }
        }
        if let ce { throw ce }
        if let failure { throw failure }
        return date
    }

    private static func spliceNow(_ batch: JSON?, into file: URL, crashHalfway: Bool) throws -> Date? {
        // a scene opened through a symbolic link is written where the link points (the rename would replace the link)
        let file = file.resolvingSymlinksInPath()
        guard let raw = try? Data(contentsOf: file) else { throw Unreadable(reason: "the file is gone") }
        let gz = RendreGzip.isGzip(raw)
        guard let text = try? (gz ? RendreGzip.decompress(raw) : raw), case .object(var root)? = try? JSONCodec.parse(text) else {
            throw Unreadable(reason: "the file on disk is not a scene Rendre can read")
        }
        if var r = root["rendre"]?.object {
            r["batch"] = batch
            root["rendre"] = .object(r)
        } else if root["parts"] != nil {
            root["batch"] = batch
        } else { throw Unreadable(reason: "the file on disk is not a scene Rendre can read") }
        let json = JSONCodec.serialize(.object(root))
        let bytes = gz ? RendreGzip.compress(json) : json
        let tmp = tempURL(file)
        let fd = open(tmp.path, O_WRONLY | O_CREAT | O_TRUNC, 0o644)
        guard fd >= 0 else { throw Unreadable(reason: "could not write \(tmp.lastPathComponent): \(String(cString: strerror(errno)))") }
        let n = crashHalfway ? bytes.count / 2 : bytes.count
        let wrote = bytes.prefix(n).withUnsafeBytes { p -> Int in
            var off = 0
            while off < p.count {
                let w = write(fd, p.baseAddress! + off, p.count - off)
                if w <= 0 { return -1 }
                off += w
            }
            return off
        }
        if crashHalfway { fsync(fd); BatchTest.crash("splice") }
        guard wrote == n, fsync(fd) == 0 else { close(fd); throw Unreadable(reason: "could not write \(tmp.lastPathComponent)") }
        close(fd)
        guard rename(tmp.path, file.path) == 0 else { throw Unreadable(reason: "could not replace the file: \(String(cString: strerror(errno)))") }
        // the folder entry too, so the rename survives a power loss
        let dfd = open(file.deletingLastPathComponent().path, O_RDONLY)
        if dfd >= 0 { fsync(dfd); close(dfd) }
        return (try? FileManager.default.attributesOfItem(atPath: file.path))?[.modificationDate] as? Date
    }

    // MARK: outputs

    /// A finished render's record: a file's size and SHA-256; a folder's total size and the SHA-256 of its files'
    /// "<name>\t<sha256>\n" lines sorted by name.
    static func outRecord(_ url: URL) -> BatchOut? {
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) else { return nil }
        if !isDir.boolValue {
            guard let h = sha256(url) else { return nil }
            return BatchOut(name: url.lastPathComponent, bytes: h.bytes, sha256: h.hex, os: "mac")
        }
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: url.path) else { return nil }
        var lines = "", total = 0
        for n in names.sorted() where !n.hasPrefix(".") {
            guard let h = sha256(url.appendingPathComponent(n)) else { continue }
            lines += "\(n)\t\(h.hex)\n"; total += h.bytes
        }
        return BatchOut(name: url.lastPathComponent, bytes: total, sha256: hex(SHA256.hash(data: Data(lines.utf8))), os: "mac")
    }

    static func sha256(_ url: URL) -> (bytes: Int, hex: String)? {
        guard let fh = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? fh.close() }
        var h = SHA256(), n = 0
        while let d = try? fh.read(upToCount: 1 << 20), !d.isEmpty { h.update(data: d); n += d.count }
        return (n, hex(h.finalize()))
    }

    private static func hex<D: Sequence>(_ d: D) -> String where D.Element == UInt8 { d.map { String(format: "%02x", $0) }.joined() }

    /// The output folder relative to the scene's folder, '/' separators ('..' allowed); nil on another volume.
    static func relative(_ folder: URL, from sceneDir: URL) -> String? {
        let a = folder.standardizedFileURL.resolvingSymlinksInPath().pathComponents
        let b = sceneDir.standardizedFileURL.resolvingSymlinksInPath().pathComponents
        func volume(_ u: URL) -> URL? { (try? u.resourceValues(forKeys: [.volumeURLKey]))?.volume }
        if let va = volume(folder), let vb = volume(sceneDir), va != vb { return nil }
        var i = 0
        while i < a.count, i < b.count, a[i] == b[i] { i += 1 }
        let parts = Array(repeating: "..", count: b.count - i) + a[i...]
        return parts.isEmpty ? "." : parts.joined(separator: "/")
    }

    /// The temp and partial files a still being written leaves beside `name` (`.<name>.<pid>.part`).
    static func partials(of name: String, in folder: URL) -> [URL] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        return names.filter { $0.hasPrefix("." + name + ".") && $0.hasSuffix(".part") }.map { folder.appendingPathComponent($0) }
    }

    nonisolated(unsafe) static let iso: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()
    static func date(_ s: String?) -> Date? {
        guard let s else { return nil }
        return iso.date(from: s) ?? ISO8601DateFormatter().date(from: s)
    }
}

/// The gates' hooks (a dev build's script runs only): RENDRE_TEST_BATCH_CRASH=<start|midwrite|written|splice>:<n> stops
/// the process dead at that point of the n-th item rendered (no cleanup), RENDRE_TEST_BATCH_GPUFAIL=<n> fails the n-th
/// render as a GPU error does, RENDRE_TEST_BATCH_LOG names a file each render start and each trashed file is appended to.
enum BatchTest {
    static let crashAt: (point: String, n: Int)? = {
        guard TestScript.path != nil, let v = AppPaths.env("RENDRE_TEST_BATCH_CRASH") else { return nil }
        let p = v.split(separator: ":")
        guard p.count == 2, let n = Int(p[1]), ["start", "midwrite", "written", "splice"].contains(String(p[0])) else { return nil }
        return (String(p[0]), n)
    }()
    static let gpuFailAt: Int? = TestScript.path != nil ? AppPaths.env("RENDRE_TEST_BATCH_GPUFAIL").flatMap(Int.init) : nil
    static func armed(_ point: String, _ n: Int) -> Bool { crashAt.map { $0.point == point && $0.n == n } ?? false }

    /// Stops the process where it stands: no cleanup, no save, no quit (_exit, not abort, so no crash report window
    /// opens on the screen).
    static func crash(_ point: String) -> Never {
        log("crash", point, "")
        _exit(134)
    }

    static func log(_ event: String, _ uid: String, _ name: String) {
        guard TestScript.path != nil, let p = AppPaths.env("RENDRE_TEST_BATCH_LOG") else { return }
        let line = Data("\(event)\t\(uid)\t\(name)\n".utf8)
        if let fh = FileHandle(forWritingAtPath: p) { fh.seekToEndOfFile(); fh.write(line); try? fh.synchronize(); try? fh.close() }
        else { FileManager.default.createFile(atPath: p, contents: line) }
    }
}
