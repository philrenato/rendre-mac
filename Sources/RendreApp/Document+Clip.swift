import AppKit
import UniformTypeIdentifiers
import RendreDoc
import RendreImport
import RendreScene

extension Document {
    /// Right-click › Find Clip File…: the .abc an Alembic part stands still without.
    func findClip(_ pi: Int) {
        guard let w = window, clipsMissing[pi] != nil, canSwapScene else { return }
        if let u = Self.scriptImportURL { relinkClip(pi, u); return }
        let p = NSOpenPanel()
        p.allowedContentTypes = [UTType(filenameExtension: "abc")].compactMap { $0 }
        p.allowsMultipleSelection = false
        p.message = "Choose \(clipsMissing[pi] ?? "the clip")."
        p.beginSheetModal(for: w) { [weak self] r in
            MainActor.assumeIsolated {
                guard r == .OK, let u = p.url else { return }
                self?.relinkClip(pi, u)
            }
        }
    }

    /// The web's relink: every part of the group still looking takes its mesh of the chosen file, by path, else by
    /// position. The records are rewritten and the scene reloaded, one undo step.
    func relinkClip(_ pi: Int, _ url: URL) {
        guard let vp = viewport, canSwapScene else { return }
        do {
            let meshes = try ClipStore.meshes(url)
            let look = try composedLook(), back = try sceneFile(), to = try sceneFile()
            let cur = try RendreDocument.load(data: try Document.saved(look: look, over: sourceURL))
            try cur.data().write(to: back)
            let imports = cur.parts.indices.filter { cur.parts[$0].src == "import" }
            guard pi < imports.count else { return }
            let gid = cur.parts[imports[pi]].groupId?.string
            var mates: [Int] = []
            for (i, k) in imports.enumerated() where clipsMissing[i] != nil {
                if i == pi || (gid != nil && cur.parts[k].groupId?.string == gid) { mates.append(k) }
            }
            var other = false
            for (idx, k) in mates.enumerated() {
                var part = cur.parts[k]
                guard var rec = part.raw[ClipRecord.key]?.object, let ref = ClipRecord.ref(.object(rec)) else { continue }
                let mesh = meshes.first { $0.name == ref.path } ?? meshes[min(idx, meshes.count - 1)]
                if mesh.N != ref.N || mesh.name != ref.path { other = true }
                rec["file"] = .string(url.lastPathComponent); rec["N"] = .num(Double(mesh.N)); rec["fps"] = .num(mesh.fps); rec["path"] = .string(mesh.name)
                part.raw[ClipRecord.key] = .object(rec)
                // a mesh larger than the new clip's largest sample cannot be posed by it: it takes the clip's first sample
                if var m = part.mesh, m.triangleCount > mesh.maxTriangles {
                    let clip = RigClip(track: AlembicTrack(mesh), name: "", rigId: nil)
                    let pose = clip.placedMesh(0, ClipRecord.xform(.object(rec)))
                    m.positions.values = pose.pos; m.normals = RendreGeometry(values: pose.nrm); m.uv = nil
                    part.mesh = m
                }
                cur.parts[k] = part
            }
            ClipStore.remember(url)
            try cur.data().write(to: to)
            // the same records as before (the file was only somewhere else): nothing to undo
            let same = (try? Data(contentsOf: to)) == (try? Data(contentsOf: back))
            commitSwap(to: to, back: back, actionName: "Find Clip File",
                       message: other ? "\(url.lastPathComponent) doesn’t match what was saved; check how it plays." : "\(url.lastPathComponent) plays again.", undoable: !same, changed: !same)
        } catch {
            vp.flash("\(url.lastPathComponent): \(error)", seconds: 7)
        }
    }
}
