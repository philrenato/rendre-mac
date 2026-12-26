import Foundation

/// Files that are never written over another.
enum KeepFile {
    /// Where a finished picture goes when its own folder won't take it.
    nonisolated(unsafe) static var spare = FileManager.default.urls(for: .picturesDirectory, in: .userDomainMask).first
        ?? FileManager.default.homeDirectoryForCurrentUser

    /// The finished PNG at `tmp`, moved to `dest`'s name as a .png in its folder, or in Pictures, under the first free name; where
    /// neither takes it, it stays where it is. Returns the file it is in.
    static func png(_ tmp: URL, for dest: URL) -> URL {
        let stem = dest.deletingPathExtension().lastPathComponent
        for dir in [dest.deletingLastPathComponent(), spare] {
            let part = dir.appendingPathComponent(".\(stem).\(UUID().uuidString.prefix(8)).part")
            guard (try? FileManager.default.copyItem(at: tmp, to: part)) != nil else { try? FileManager.default.removeItem(at: part); continue }
            for n in 1 ... 999 {
                let to = dir.appendingPathComponent(n == 1 ? "\(stem).png" : "\(stem)-\(n).png")
                do { try claim(to) } catch { if (error as? POSIXError)?.code == .EEXIST { continue }; break }
                if rename(part.path, to.path) == 0 { try? FileManager.default.removeItem(at: tmp); return to }
                unlinkIfEmpty(to)
                break
            }
            try? FileManager.default.removeItem(at: part)
        }
        return tmp
    }

    /// Makes `u` as an empty file, only where nothing has that name yet (POSIXError EEXIST where something does).
    static func claim(_ u: URL) throws {
        let f = open(u.path, O_CREAT | O_EXCL | O_WRONLY, 0o666)
        guard f >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        close(f)
    }

    /// A claimed name given back: the file goes only while it is still empty.
    static func unlinkIfEmpty(_ u: URL) {
        var s = stat()
        if stat(u.path, &s) == 0, s.st_size == 0 { unlink(u.path) }
    }

    /// Whether `u` lies in a Trash, this Mac's or another disk's.
    static func inTrash(_ u: URL) -> Bool {
        if Document.mutated("versionInTrash") { return false }
        var r = FileManager.URLRelationship.other
        if (try? FileManager.default.getRelationship(&r, of: .trashDirectory, in: [], toItemAt: u)) != nil, r == .contains { return true }
        return u.standardizedFileURL.pathComponents.contains { $0 == ".Trash" || $0 == ".Trashes" }
    }
}
