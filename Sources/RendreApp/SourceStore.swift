import Foundation
import RendreImport

/// The file a scene came from, owned by Rendre for the document's life: Save and the crash
/// backup read geometry from the source, so a source moved, deleted or replaced after opening would break Save or
/// put other geometry under this window's look. At open the source is cloned (APFS clonefile: no time, no space until
/// either copy changes) into Autosave/blobs/src-<uuid>/<its name>, or a temporary folder when the autosave is off; a
/// .gltf brings the buffer and picture files it names beside it. Off one volume a clone is a copy, made only up to
/// copyLimit; past that, and for a .gltf naming files outside its folder, the original is read as before.
enum SourceStore {
    static let copyLimit = 512 << 20

    nonisolated static var root: URL {
        let dir = AppPaths.env("RENDRE_AUTOSAVE_DIR")
        if TestScript.path == nil || dir != nil {
            let base = dir.map { URL(fileURLWithPath: $0, isDirectory: true) }
                ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("Rendre/Autosave", isDirectory: true)
            return base.appendingPathComponent("blobs", isDirectory: true)
        }
        return FileManager.default.temporaryDirectory.appendingPathComponent("rendre-sources-\(getpid())", isDirectory: true)
    }

    /// The owned copy's folder for a URL that is one (else nil).
    nonisolated static func folder(of u: URL) -> URL? {
        let dir = u.deletingLastPathComponent()
        return dir.lastPathComponent.hasPrefix("src-") && dir.deletingLastPathComponent().standardizedFileURL == root.standardizedFileURL ? dir : nil
    }

    /// The owned copy of `url`, nil when it is left where it is (the boot object, Rendre's own files, a copy too big).
    nonisolated static func own(_ url: URL) -> URL? {
        let fm = FileManager.default
        // Rendre's own files (its scene swaps, its Autosave) are already its own; a model in another app's temporary
        // folder (a Mail attachment) is not
        guard !Document.mutated("sourceNotOwned"), url != AppPaths.defaultObject, folder(of: url) == nil, !url.path.contains("/rendre-scenes-"),
              !url.path.hasPrefix(root.deletingLastPathComponent().path), !url.path.hasPrefix(root.path) else { return nil }
        var files = [url.lastPathComponent]
        if url.pathExtension.lowercased() == "gltf" {
            guard let rel = gltfResources(url) else { return nil }
            files += rel.filter { $0 != files[0] }
        }
        if url.pathExtension.lowercased() == "obj" { files += Mesh.objResources(url).filter { $0 != files[0] } }
        let dir = root.appendingPathComponent("src-" + UUID().uuidString, isDirectory: true)
        let base = url.deletingLastPathComponent()
        do {
            for f in files {
                let src = base.appendingPathComponent(f), dst = dir.appendingPathComponent(f)
                if files.first != f, url.pathExtension.lowercased() == "obj", !fm.fileExists(atPath: src.path) { continue }   // an .mtl or picture the OBJ names but did not ship
                try fm.createDirectory(at: dst.deletingLastPathComponent(), withIntermediateDirectories: true)
                if clonefile(src.path, dst.path, 0) != 0 {
                    guard let n = (try? fm.attributesOfItem(atPath: src.path))?[.size] as? Int, n <= copyLimit else { throw CocoaError(.fileWriteOutOfSpace) }
                    try fm.copyItem(at: src, to: dst)
                }
            }
        } catch {
            try? fm.removeItem(at: dir)
            return nil
        }
        return dir.appendingPathComponent(url.lastPathComponent)
    }

    /// The relative paths of the files a .gltf names (buffers, images), each once; nil when one lies outside its folder.
    nonisolated static func gltfResources(_ url: URL) -> [String]? {
        guard let d = try? Data(contentsOf: url), let j = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else { return [] }
        let base = url.deletingLastPathComponent().standardizedFileURL.path + "/"
        var out: [String] = []
        for key in ["buffers", "images"] {
            for o in (j[key] as? [[String: Any]]) ?? [] {
                guard let uri = o["uri"] as? String, !uri.hasPrefix("data:") else { continue }
                let path = uri.removingPercentEncoding ?? uri
                guard let full = Mesh.sidecar(path, in: url.deletingLastPathComponent())?.path,   // the reader's own rule, links followed
                      full.hasPrefix(base), FileManager.default.fileExists(atPath: full) else { return nil }
                let rel = String(full.dropFirst(base.count))
                if !out.contains(rel) { out.append(rel) }
            }
        }
        return out
    }

    /// The owned copy dropped (its window closed). With the autosave on, a launch's blob sweep does it instead, since a
    /// store left by a crash still names it.
    nonisolated static func release(_ u: URL?) {
        guard let u, let dir = folder(of: u), dir.path.hasPrefix(FileManager.default.temporaryDirectory.path) else { return }
        try? FileManager.default.removeItem(at: dir)
    }
}
