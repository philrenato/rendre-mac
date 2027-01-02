import Foundation
import simd
import RendreDoc
import RendreImport
import RendreScene

/// The .abc files behind Alembic parts. A scene file names its clip (ClipRecord); the file itself is looked for beside
/// the scene, then where this Mac last read one of that name. A file is mapped from a private clone that is unlinked at
/// once, so a clip re-exported or deleted while a scene plays cannot pull the pages from under the app.
enum ClipStore {
    private struct Key: Hashable { var path: String; var size: Int; var time: Double }
    private nonisolated(unsafe) static var cache: [Key: [AlembicMesh]] = [:]
    private static let cacheLock = NSLock(), heldLock = NSLock()
    /// The meshes this run has posed parts by, each under its own word, for a Save (which may follow the file's going).
    private nonisolated(unsafe) static var held: [String: AlembicMesh] = [:]
    /// Beside a look's `_shown`: which held mesh it was. Never in a saved file.
    static let heldKey = "_mesh"

    nonisolated static func live(_ word: String) -> AlembicMesh? {
        heldLock.lock(); defer { heldLock.unlock() }
        return held[word]
    }

    nonisolated static func hold(_ mesh: AlembicMesh) -> String {
        let word = "\(UInt(bitPattern: ObjectIdentifier(mesh).hashValue))"
        heldLock.lock(); defer { heldLock.unlock() }
        if held.count >= 1024 { held = [:] }
        held[word] = mesh
        return word
    }

    nonisolated static func meshes(_ url: URL) throws -> [AlembicMesh] {
        let limits = AlembicLimits()
        let a = try FileManager.default.attributesOfItem(atPath: url.resolvingSymlinksInPath().path)
        guard a[.type] as? FileAttributeType == .typeRegular, let size = a[.size] as? Int else { throw CocoaError(.fileReadUnknown) }
        guard size <= limits.fileBytes else { _ = try Alembic.read(Data(count: 1), limits: tooBig(size)); throw CocoaError(.fileReadTooLarge) }
        let key = Key(path: url.standardizedFileURL.path, size: size, time: (a[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0)
        cacheLock.lock()
        let had = cache[key]
        cacheLock.unlock()
        if let had { return had }
        let out = try Alembic.read(try map(url), limits: limits)
        cacheLock.lock(); defer { cacheLock.unlock() }
        if let first = cache[key] { return first }
        if cache.count >= 8 { cache = [:] }
        cache[key] = out
        return out
    }

    private nonisolated static func tooBig(_ size: Int) -> AlembicLimits { var l = AlembicLimits(); l.fileBytes = 0; return l }

    private nonisolated static func map(_ url: URL) throws -> Data {
        let fm = FileManager.default
        let copy = fm.temporaryDirectory.appendingPathComponent("rendre-clip-" + UUID().uuidString + ".abc")
        defer { try? fm.removeItem(at: copy) }
        if clonefile(url.resolvingSymlinksInPath().path, copy.path, 0) != 0 { try fm.copyItem(at: url.resolvingSymlinksInPath(), to: copy) }
        return try Data(contentsOf: copy, options: .alwaysMapped)
    }

    private nonisolated static var registry: URL {
        let own = TestScript.path != nil && AppPaths.env("RENDRE_AUTOSAVE_DIR") == nil
        return (own ? SourceStore.root : SourceStore.root.deletingLastPathComponent()).appendingPathComponent("clips.json")
    }

    private nonisolated static func known() -> [String: String] {
        (try? Data(contentsOf: registry)).flatMap { try? JSONDecoder().decode([String: String].self, from: $0) } ?? [:]
    }

    /// Where the user's own file of this name is, for the next time a scene names it.
    nonisolated static func remember(_ url: URL, as name: String? = nil) {
        let p = url.standardizedFileURL.path
        // the movie command leaves what the app remembers as it was
        guard !CommandLine.arguments.contains("--movie"), ["abc", "glb", "gltf"].contains(url.pathExtension.lowercased()), SourceStore.folder(of: url) == nil, !p.contains("/rendre-scenes-") else { return }
        var k = known()
        k[name ?? url.lastPathComponent] = p
        if k.count > 200 { k = [url.lastPathComponent: p] }
        try? FileManager.default.createDirectory(at: registry.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? JSONEncoder().encode(k).write(to: registry, options: .atomic)
    }

    /// The file `find` would read for this name.
    nonisolated static func locate(_ name: String, beside: [URL]) -> URL? {
        let file = (name as NSString).lastPathComponent
        var candidates = beside.map { $0.appendingPathComponent(file) }
        if let p = known()[file] { candidates.append(URL(fileURLWithPath: p)) }
        return candidates.first { FileManager.default.fileExists(atPath: $0.path) }
    }

    /// The mesh a record names: same path in the archive and same number of samples.
    nonisolated static func find(_ ref: ClipRecord.Ref, beside: [URL]) -> AlembicMesh? {
        let file = (ref.file as NSString).lastPathComponent
        guard !file.isEmpty, (file as NSString).pathExtension.lowercased() == "abc" else { return nil }
        var candidates = beside.map { $0.appendingPathComponent(file) }
        if !Document.mutated("clipPathForgotten"), let p = known()[file] {
            candidates.insert(URL(fileURLWithPath: p), at: Document.mutated("clipElsewhereFirst") ? 0 : candidates.count)
        }
        for u in candidates where FileManager.default.fileExists(atPath: u.path) {
            // found: a copy of the scene saved elsewhere finds it too
            if let m = (try? meshes(u))?.first(where: { $0.name == ref.path && $0.N == ref.N }) { remember(u); return m }
        }
        return nil
    }

    private nonisolated(unsafe) static var morphCache: [Key: [RigClip]] = [:]
    private nonisolated(unsafe) static var heldClips: [String: RigClip] = [:]

    nonisolated static func liveClip(_ word: String) -> RigClip? {
        heldLock.lock(); defer { heldLock.unlock() }
        return heldClips[word]
    }

    nonisolated static func hold(clip: RigClip) -> String {
        let word = "m\(UInt(bitPattern: ObjectIdentifier(clip).hashValue))"
        heldLock.lock(); defer { heldLock.unlock() }
        if heldClips.count >= 1024 { heldClips = [:] }
        heldClips[word] = clip
        return word
    }

    /// The parts of a glTF file that carry shape keys an animation drives, each its own clip.
    nonisolated static func morphClips(_ url: URL) throws -> [RigClip] {
        let a = try FileManager.default.attributesOfItem(atPath: url.resolvingSymlinksInPath().path)
        guard a[.type] as? FileAttributeType == .typeRegular, let size = a[.size] as? Int else { throw CocoaError(.fileReadUnknown) }
        let key = Key(path: url.standardizedFileURL.path, size: size, time: (a[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0)
        cacheLock.lock()
        let had = morphCache[key]
        cacheLock.unlock()
        if let had { return had }
        let out = try Mesh.load(contentsOf: url).parts.compactMap { $0.rig?.clip }.filter { $0.geo.morph != nil }
        cacheLock.lock(); defer { cacheLock.unlock() }
        if morphCache.count >= 4 { morphCache = [:] }
        morphCache[key] = out
        return out
    }

    /// The mesh of `clips` a morph record names: its place in the file, else its node's name, with the same points and keys.
    nonisolated static func morphMatch(_ rec: JSON, _ clips: [RigClip], triangles: Int) -> RigClip? {
        let o = rec.object
        let nV = o?["nV"]?.double ?? -1, nT = o?["targets"]?.double ?? -1
        let fits = { (c: RigClip) in Double(c.geo.nV) == nV && Double(c.geo.morph?.nT ?? 0) == nT && c.geo.tri.count / 3 == triangles }
        let path = o?["path"]?.string, name = o?["name"]?.string
        return clips.first { $0.morphPath == path && fits($0) } ?? clips.first { $0.morphName == name && fits($0) }
    }

    /// A record's mesh read from its .glb, found beside the scene, then where this Mac last read one of that name.
    nonisolated static func morphFile(_ name: String, _ rec: JSON, beside: [URL], triangles: Int) -> RigClip? {
        let file = (name as NSString).lastPathComponent
        guard !file.isEmpty, ["glb", "gltf"].contains((file as NSString).pathExtension.lowercased()) else { return nil }
        var candidates = beside.map { $0.appendingPathComponent(file) }
        if !Document.mutated("clipPathForgotten"), let p = known()[file] { candidates.append(URL(fileURLWithPath: p)) }
        for u in candidates where FileManager.default.fileExists(atPath: u.path) {
            if let c = (try? morphClips(u)).flatMap({ morphMatch(rec, $0, triangles: triangles) }) { remember(u); return c }
        }
        return nil
    }

    /// Appends copies of the first corner until the soup holds `tris` triangles: the stage is built for the clip's
    /// largest sample, and a smaller one leaves the rest without area.
    nonisolated static func pad(_ pos: inout [Float], _ nrm: inout [Float], triangles tris: Int) {
        let want = tris * 9
        guard pos.count < want else { return }
        let p = pos.count >= 3 ? Array(pos[0 ..< 3]) : [0, 0, 0], n = nrm.count >= 3 ? Array(nrm[0 ..< 3]) : [0, 1, 0]
        pos.reserveCapacity(want); nrm.reserveCapacity(want)
        while pos.count < want { pos += p }
        while nrm.count < want { nrm += n }
    }

    /// The Alembic parts of `doc` (in import order): those whose file is found, their parts posed and given room for the
    /// largest sample; and those still looking. `doc` is changed in place.
    nonisolated static func link(_ doc: RendreDocument, beside: [URL]) -> (loaded: [Int: RigRecord.Loaded], missing: [Int: String]) {
        var loaded: [Int: RigRecord.Loaded] = [:], missing: [Int: String] = [:]
        let blend = (doc.scene["film"]?.object?["interpolateParts"]?.bool ?? true) && !Document.mutated("clipNoBlend")
        var i = -1
        for k in doc.parts.indices where doc.parts[k].src == "import" {
            i += 1
            var part = doc.parts[k]
            guard var rec = part.raw[ClipRecord.key]?.object, let ref = ClipRecord.ref(.object(rec)) else { continue }
            let shown = rec[RigRecord.shownKey]?.double
            rec[RigRecord.shownKey] = nil; rec[heldKey] = nil
            part.raw[ClipRecord.key] = .object(rec)
            doc.parts[k] = part
            if ClipRecord.isMorph(.object(rec)) {
                let skin = part.raw[RigRecord.key] == nil ? nil : RigRecord.decode(part.raw[RigRecord.key])
                guard var m = part.mesh, let found = morphFile(ref.file, .object(rec), beside: beside, triangles: m.triangleCount) else { missing[i] = ref.file; continue }
                if let skin {
                    // bones and shape keys: the record's rig, choices and place; the file's mesh and keys
                    guard !found.onlyMorphs, found.geo.nV == skin.clip.geo.nV, found.geo.tri == skin.clip.geo.tri else { missing[i] = ref.file; continue }
                    let c = found.wearing(rig: skin.clip.rig, rigId: skin.clip.rigId)
                    c.fps = skin.clip.fps; c.choose(skin.clip.cur)
                    loaded[i] = RigRecord.Loaded(clip: c, settings: skin.settings, xform: skin.xform, file: ref.file)
                } else {
                    guard found.onlyMorphs else { missing[i] = ref.file; continue }
                    let c = found.copy()
                    let settings = ClipRecord.morphSettings(.object(rec), clips: c.clips), xf = ClipRecord.xform(.object(rec))
                    c.choose(settings.clip)
                    if let shown {
                        let pose = c.placedMesh(shown, xf, seq: settings)
                        m.positions.values = pose.pos; if m.normals != nil { m.normals!.values = pose.nrm }
                        part.mesh = m; doc.parts[k] = part
                    }
                    loaded[i] = RigRecord.Loaded(clip: c, settings: settings, xform: xf, file: ref.file)
                }
                continue
            }
            guard var m = part.mesh, let mesh = find(ref, beside: beside), m.triangleCount <= mesh.maxTriangles else { missing[i] = ref.file; continue }
            let track = AlembicTrack(mesh, blend: blend)
            let j = JSON.object(rec)
            let clip = RigClip(track: track, name: (ref.file as NSString).deletingPathExtension, rigId: part.groupId?.string)
            let settings = ClipRecord.settings(j, N: mesh.N), xf = ClipRecord.xform(j)
            var pos = m.positions.values, nrm = m.normals?.values ?? RigClip.flatNormals(m.positions.values)
            if let shown { (pos, nrm) = clip.placedMesh(shown, xf) }
            if pos.count < mesh.maxTriangles * 9 || shown != nil {
                pad(&pos, &nrm, triangles: mesh.maxTriangles)
                m.positions.values = pos
                m.normals = RendreGeometry(values: nrm)
                m.uv = nil
                part.mesh = m; part.nrmFlat = false
                doc.parts[k] = part
            }
            loaded[i] = RigRecord.Loaded(clip: clip, settings: settings, xform: xf, file: ref.file)
        }
        return (loaded, missing)
    }
}
