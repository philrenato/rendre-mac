import AppKit
import ImageIO

/// The script's steps for files that must not be lost or written over.
///   versionFrom {} — File › Save as New Version on the front scene; records the window's `file`, what it `flash`ed and, where it asked,
///   the save panel's `panel` folder (the panel is canceled)
///   versionPair {a, b} — two scenes open in two windows, the command run in both within one event; records each window's `files`
///   trashFile {do: "recycle"|"clear"} — the front scene's file sent to the Trash as Finder does; records where it is and the window's
///   own address for it. clear removes that file, and a version written beside it
///   hdrWrite {path, w, h} — an HDR photo of a made-up picture this size; records seconds and the most memory held
extension TestScript {
    nonisolated(unsafe) private static var trashed: [URL] = []

    func filesStep(_ a: [String: Any], _ rec: inout [String: Any]) async throws {
        switch a["op"] as? String ?? "" {
        case "versionFrom":
            let d = try doc(), was = d.fileURL, w = d.windowControllers.first?.window
            d.viewport?.flash("", seconds: 0.01)
            try await Task.sleep(nanoseconds: 100_000_000)
            d.saveAsNewVersion(nil)
            try await waitUntil(20, "a new version, a panel or a word") {
                w?.attachedSheet is NSSavePanel || (!d.savingVersion && (d.fileURL != was || d.viewport?.flashText?.isEmpty == false))
            }
            if let p = w?.attachedSheet as? NSSavePanel {
                rec["panel"] = p.directoryURL?.path ?? ""
                w?.endSheet(p, returnCode: .cancel)
                try await Task.sleep(nanoseconds: 300_000_000)
            }
            rec["file"] = d.fileURL?.path ?? ""; rec["flash"] = d.viewport?.flashText ?? ""
        case "versionPair":
            var ds: [Document] = []
            for k in ["a", "b"] {
                let u = URL(fileURLWithPath: a[k] as? String ?? "")
                let d: Document = try await withCheckedThrowingContinuation { c in
                    NSDocumentController.shared.openDocument(withContentsOf: u, display: true) { doc, _, err in
                        if let doc = doc as? Document { c.resume(returning: doc) } else { c.resume(throwing: err ?? TestError("open failed")) }
                    }
                }
                try await ready(d); ds.append(d)
            }
            for d in ds { d.saveAsNewVersion(nil) }
            try await waitUntil(60, "both versions") { ds.allSatisfy { !$0.savingVersion } }
            rec["files"] = ds.map { $0.fileURL?.lastPathComponent ?? "" }
        case "trashFile":
            if a["do"] as? String == "clear" {
                for u in Self.trashed { try? FileManager.default.removeItem(at: u) }
                Self.trashed = []; return
            }
            let d = try doc()
            guard let u = d.fileURL else { throw TestError("no file") }
            let to: URL = try await withCheckedThrowingContinuation { c in
                NSWorkspace.shared.recycle([u]) { m, e in if let t = m.values.first { c.resume(returning: t) } else { c.resume(throwing: e ?? TestError("not moved")) } }
            }
            Self.trashed = [to, to.deletingLastPathComponent().appendingPathComponent(to.deletingPathExtension().lastPathComponent + "_v02.rendre")]
            try await Task.sleep(nanoseconds: 1_500_000_000)
            rec["trashed"] = to.path; rec["window"] = d.fileURL?.path ?? ""
        case "hdrWrite":
            let W = a["w"] as? Int ?? 960, H = a["h"] as? Int ?? 640, to = URL(fileURLWithPath: a["path"] as? String ?? "")
            let r: (Double, Double, UInt64) = try await Task.detached {
                let base = FileManager.default.temporaryDirectory.appendingPathComponent("rendre-hdrwrite-\(getpid()).png")
                defer { try? FileManager.default.removeItem(at: base) }
                let rows = try RowFile(bytesPerRow: W * 4), gain = try RowFile(bytesPerRow: W * 4)
                var p = [UInt8](repeating: 255, count: W * 4), g = [Float](repeating: 1, count: W), x: UInt32 = 1
                for y in 0 ..< H {
                    for i in 0 ..< W {
                        x = x &* 1_664_525 &+ 1_013_904_223
                        let lit = (i / 256 + y / 256) % 4 == 0
                        let v = lit ? 235 : (i * 160 / W + y * 60 / H + Int(x >> 29))
                        p[i * 4] = UInt8(v); p[i * 4 + 1] = UInt8(v * 9 / 10); p[i * 4 + 2] = UInt8(v * 4 / 5); g[i] = lit ? 4 : 1
                    }
                    try p.withUnsafeBytes { try rows.append($0) }; try g.withUnsafeBytes { try gain.append($0) }
                }
                try rows.writeImage(width: W, bitsPerComponent: 8, float: false, alpha: .noneSkipLast, space: CGColorSpace(name: CGColorSpace.sRGB)!, type: .png, to: base)
                let before = lifetimeMaxFootprint(), t = Date()
                try HDRPhoto.write(base: base, gain: gain, dpi: nil, to: to)
                return (Date().timeIntervalSince(t), Double(before), lifetimeMaxFootprint())
            }.value
            rec["seconds"] = r.0; rec["footprintBefore"] = r.1; rec["footprint"] = Double(r.2)
        default: throw TestError("no files step")
        }
    }
}
