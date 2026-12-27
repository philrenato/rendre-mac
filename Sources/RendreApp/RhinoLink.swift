import Foundation
import RendreDoc
import RendreScene
import RendreShared
import simd

/// A send from Rhino, Unreason or PolarEco: data only, nothing in it is run, and every field is checked before anything changes (a
/// refusal is one sentence, naming the app). The sender writes it beside its model in <link root>/<linkId>/ and opens it
/// with Rendre (a .rendrelink file, exported type design.renato.rendre.link). Unknown fields are ignored.
///   {v: 1, app: "rhino" | "unreason" | "polareco", linkId: <GUID>, seq, scope: "all" | "some", model: "send-n.3dm" | "send-n.rendre",
///    docName, camera: null | {persp, pos, tgt, up, vfovDeg} (Rhino units, Z up; a .rendre model carries its own), ids: [...], sentAt}
/// Rhino sends a .3dm; Unreason and PolarEco send their own .rendre (materials, studio and camera; every part with a stable
/// rid; PolarEco's parts carry matFrom "polareco", so a resend's material follows PolarEco until one is set here).
struct LinkEnvelope {
    enum App: String {
        case rhino, unreason, polareco
        /// the app's name in a sentence
        var name: String {
            switch self { case .rhino: return "Rhino"; case .unreason: return "Unreason"; case .polareco: return "PolarEco" }
        }
        /// what the sender is updated as, when the envelope is from another version of it
        var sender: String { self == .rhino ? "the plug-in" : name }
        /// the model a send names: Rhino's .3dm, else the sender's own .rendre scene
        var modelExtension: String { self == .rhino ? ".3dm" : ".rendre" }
    }
    enum Scope { case all, some }
    struct Camera { var pos: SIMD3<Double>, tgt: SIMD3<Double>, up: SIMD3<Double>, vfovDeg: Double }
    /// Why a send has no camera to take: none sent (null), or a parallel view.
    enum NoView { case none, parallel }

    var app: App = .rhino
    var linkId: String
    var seq: Int
    var scope: Scope
    var model: String?
    var docName: String?
    /// nil: the model is framed instead (`noView` says why).
    var camera: Camera?
    var noView: NoView = .none
    var ids: [String]?

    struct Refused: Error, CustomStringConvertible { let description: String }
    static let maxBytes = 1 << 20

    static func parse(_ data: Data) throws -> LinkEnvelope {
        func no(_ s: String) -> Refused { Refused(description: s) }
        guard data.count <= maxBytes else { throw no("The update sent to Rendre is larger than an update can be.") }
        guard let j = try? JSONCodec.parse(data), let o = j.object else { throw no("The update sent to Rendre could not be read.") }
        guard let app = o["app"]?.string.flatMap(App.init(rawValue:)) else { throw no("The update names no app Rendre takes updates from.") }
        let from = app.name
        guard let v = o["v"]?.double, v == 1 else { throw no("The update from \(from) is from another version of \(app.sender); update Rendre and \(app.sender) together.") }
        guard let id = o["linkId"]?.string, isGUID(id) else { throw no("The update from \(from) names no link.") }
        guard let q = o["seq"]?.double, q.isFinite, q >= 0, q == q.rounded(), q < 9e15 else { throw no("The update from \(from) has no send number.") }
        var scope = Scope.all
        if let sj = o["scope"], !sj.isNull {
            switch sj.string { case "all": scope = .all; case "some": scope = .some; default: throw no("The update from \(from) names a scope Rendre doesn’t know.") }
        }
        var e = LinkEnvelope(app: app, linkId: id.lowercased(), seq: Int(q), scope: scope, model: o["model"]?.string, docName: nil, camera: nil, ids: nil)
        if let n = o["docName"]?.string?.trimmingCharacters(in: .whitespacesAndNewlines), !n.isEmpty { e.docName = String(n.prefix(200)) }
        if let ij = o["ids"], !ij.isNull {
            guard let a = ij.array, a.count <= 200_000 else { throw no("The update from \(from) lists its objects wrongly.") }
            var ids: [String] = []
            ids.reserveCapacity(a.count)
            for x in a {
                guard let t = x.string, t.utf8.count <= 64 else { throw no("The update from \(from) lists its objects wrongly.") }
                ids.append(t.lowercased())
            }
            e.ids = ids
        }
        if let cj = o["camera"], !cj.isNull {
            guard let c = cj.object, let p = v3(c["pos"]), let t = v3(c["tgt"]), let u = v3(c["up"]),
                  let f = c["vfovDeg"]?.double, f.isFinite, let persp = c["persp"]?.bool else { throw no("The update from \(from) carries a camera that isn't all numbers.") }
            if persp, f > 0, f < 180 { e.camera = Camera(pos: p, tgt: t, up: u, vfovDeg: f) } else { e.noView = .parallel }
        }
        return e
    }

    private static func v3(_ j: JSON?) -> SIMD3<Double>? {
        guard let a = j?.doubles, a.count == 3, a.allSatisfy(\.isFinite) else { return nil }
        return SIMD3(a[0], a[1], a[2])
    }

    static func isGUID(_ s: String) -> Bool {
        let parts = s.split(separator: "-", omittingEmptySubsequences: false)
        guard parts.map(\.count) == [8, 4, 4, 4, 12] else { return false }
        return parts.allSatisfy { $0.unicodeScalars.allSatisfy { ("0" ... "9").contains($0) || ("a" ... "f").contains($0) || ("A" ... "F").contains($0) } }
    }
}

/// The linked scene: scene.link = {v: 1, id, app: "rhino", s, c: [cx, by, cz], doc}, the first send's placement
/// (normalized = (p − c) · s in the Y-up file frame). Later sends of the same link go through that placement, so a part
/// that did not change does not move however the model's bounds change; they keep the camera and ask nothing.
enum RhinoLink {
    static let key = "link"

    /// Rhino's Z up to the stage's Y up, as every .3dm read: (x, y, z) → (x, z, −y).
    static func yUp(_ v: SIMD3<Double>) -> SIMD3<Double> { SIMD3(v.x, v.z, -v.y) }

    /// The record's placement as [s, cx, by, cz]; nil when it is not one.
    static func frame(_ rec: JSONObject?) -> [Double]? {
        guard let rec, let s = rec["s"]?.double, let c = rec["c"]?.doubles, c.count == 3 else { return nil }
        let f = [s] + c
        return f.allSatisfy(\.isFinite) && s > 0 ? f : nil
    }

    /// The send merged into `cur`; the line the swap shows. The model is the .3dm the envelope names, already resolved.
    nonisolated static func receive(_ env: LinkEnvelope, model url: URL, into cur: RendreDocument) throws -> String {
        if url.pathExtension.lowercased() == "rendre" { return try receiveScene(env, model: url, into: cur) }
        let rec = cur.scene[key]?.object
        let held = rec?["id"]?.string == env.linkId ? frame(rec) : nil
        let incoming = try SceneSource.document(from: url, frame: Document.mutated("linkRenormalizes") ? nil : held)
        let name = env.docName ?? FileNaming.importedName(fromFile: url.lastPathComponent)
        var note: String
        if held == nil {
            // the first send: the model in place of the imports, placed as any import is, and Rhino's view
            _ = try Document.merge(incoming, into: cur, name: name, url: url, mode: .replace)
            guard let f = incoming.importFrame else { throw LoadError.empty(url.lastPathComponent) }
            var r = JSONObject()
            r["v"] = .num(1); r["id"] = .string(env.linkId); r["app"] = .string(env.app.rawValue)
            r["s"] = .num(f[0]); r["c"] = .array([.num(f[1]), .num(f[2]), .num(f[3])])
            r["doc"] = .string(name)
            cur.scene[key] = .object(r)
            let n = incoming.parts.count
            note = "Sent from Rhino: \(n) part\(n == 1 ? "" : "s")."
            if let c = env.camera {
                let s = f[0], o = SIMD3(f[1], f[2], f[3])
                var cam = RendreCamera()
                cam.position = (yUp(c.pos) - o) * s
                cam.target = (yUp(c.tgt) - o) * s
                cam.fovDegrees = c.vfovDeg
                cur.camera = cam
            } else {
                note += env.noView == .parallel ? " Rhino’s view is parallel, so Rendre framed the model." : " Rendre framed the model."
            }
        } else {
            cur.scene["explodre"] = nil   // a solve names parts by index; the next scene re-solves
            let imports = cur.parts.filter { $0.src == "import" }, rest = cur.parts.filter { $0.src != "import" }
            var added = incoming.parts
            SceneSource.mergeTextures(into: cur, from: incoming, parts: &added)
            let m = Document.updateParts(imports, with: added, unmatched: env.scope == .all ? .dropWithRid : .keep, stageOrder: true)
            cur.parts = m.parts + rest
            if Document.mutated("linkDropsCamera") { cur.camera = nil }
            var r = rec ?? JSONObject()
            r["doc"] = .string(name)
            cur.scene[key] = .object(r)
            note = "Updated from Rhino: \(m.words)."
        }
        if let n = incoming.importNote { note += " " + n }
        return note
    }

    /// A send whose model is a whole scene (Unreason's .rendre: its parts in Rendre's frame, every one with a stable rid,
    /// its materials, studio and camera). The first send of a link is that scene, as written; later sends swap the
    /// geometry part by part as Rhino's do (by rid; materials, visibility, groups and labels set here kept; scope all
    /// drops a part whose rid is gone) and keep the camera, the studio and everything else tuned here. The sender keeps
    /// its own placement from send to send, so nothing is re-placed here.
    nonisolated static func receiveScene(_ env: LinkEnvelope, model url: URL, into cur: RendreDocument) throws -> String {
        let incoming = try SceneSource.document(from: url)
        let from = env.app.name
        let name = env.docName ?? FileNaming.importedName(fromFile: url.lastPathComponent)
        var sent = incoming.parts.filter { $0.src == "import" }
        guard !sent.isEmpty else { throw LoadError.empty(url.lastPathComponent) }
        var r = JSONObject()
        if cur.scene[key]?.object?["id"]?.string == env.linkId {
            cur.scene["explodre"] = nil   // a solve names parts by index; the next scene re-solves
            let imports = cur.parts.filter { $0.src == "import" }, rest = cur.parts.filter { $0.src != "import" }
            SceneSource.mergeTextures(into: cur, from: incoming, parts: &sent)
            let m = Document.updateParts(imports, with: sent, unmatched: env.scope == .all ? .dropWithRid : .keep, stageOrder: true)
            cur.parts = m.parts + rest
            r = cur.scene[key]?.object ?? JSONObject()
            r["doc"] = .string(name)
            cur.scene[key] = .object(r)
            return "Updated from \(from): \(m.words)."
        }
        // the first send: the scene as the sender wrote it, in place of what this window held
        cur.scene = incoming.scene
        cur.parts = incoming.parts
        cur.importedName = name
        r["v"] = .num(1); r["id"] = .string(env.linkId); r["app"] = .string(env.app.rawValue); r["doc"] = .string(name)
        cur.scene[key] = .object(r)
        let n = sent.count
        return "Sent from \(from): \(n) part\(n == 1 ? "" : "s")."
    }

    /// Where the plug-in writes its sends: ~/Library/Application Support/Rendre/Link (RENDRE_LINK_ROOT in a dev build).
    static var root: URL {
        if let d = AppPaths.env("RENDRE_LINK_ROOT") { return URL(fileURLWithPath: d, isDirectory: true) }
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        return base.appendingPathComponent("Rendre/Link", isDirectory: true)
    }
    static let maxModelBytes: Int64 = 2 << 30

    /// The model an envelope names: a bare .3dm file name, read only from the link's own folder (<root>/<linkId>, where
    /// the envelope itself must sit), both through symlinks; a regular file of at most 2 GiB.
    static func model(of env: LinkEnvelope, at envelope: URL) throws -> URL {
        func no(_ s: String) -> LinkEnvelope.Refused { LinkEnvelope.Refused(description: s) }
        guard let m = env.model, m.utf8.count > 4, m.utf8.count <= 255, !m.contains("/"), !m.contains("\\"), !m.contains(":"), !m.contains(".."),
              m.lowercased().hasSuffix(env.app.modelExtension) else { throw no("The update from \(env.app.name) names no model Rendre may read.") }
        // the envelope itself through symlinks, then its folder: a link in the folder that points elsewhere is refused
        let folder = envelope.resolvingSymlinksInPath().deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL
        let own = root.appendingPathComponent(env.linkId, isDirectory: true).resolvingSymlinksInPath().standardizedFileURL
        guard folder.path == own.path else { throw no("The update from \(env.app.name) isn’t in its link’s folder.") }
        let u = folder.appendingPathComponent(m).resolvingSymlinksInPath().standardizedFileURL
        let a = try? FileManager.default.attributesOfItem(atPath: u.path)
        guard u.deletingLastPathComponent().path == folder.path, a?[.type] as? FileAttributeType == .typeRegular else {
            throw no("The model sent from \(env.app.name) is missing from its link’s folder.")
        }
        guard ((a?[.size] as? NSNumber)?.int64Value ?? .max) <= maxModelBytes else { throw no("The model sent from \(env.app.name) is larger than Rendre reads.") }
        return u
    }

    /// An envelope's bytes, refused unread past LinkEnvelope.maxBytes.
    static func read(_ u: URL) throws -> Data {
        let n = ((try? FileManager.default.attributesOfItem(atPath: u.path))?[.size] as? NSNumber)?.intValue ?? .max
        guard n <= LinkEnvelope.maxBytes else { throw LinkEnvelope.Refused(description: "The update sent to Rendre is larger than an update can be.") }
        guard let d = FileManager.default.contents(atPath: u.path) else { throw LinkEnvelope.Refused(description: "The update sent to Rendre could not be read.") }
        return d
    }

    /// `Rendre --link-run <job.json>` (bare dev executable only): the link's merge with no window and no GPU, for the
    /// gates. job: {op: "send", scene?: <.rendre in>, envelope: <path>, out: <.rendre out>} or {op: "save", scene, out}
    /// (the scene read as Save reads its source and written as Save writes it). Prints {"note": ...} or {"error": ...}.
    @MainActor static func runJob(_ path: String) -> Bool {
        func say(_ k: String, _ v: String) {
            var o = JSONObject(); o[k] = .string(v)
            print(String(decoding: JSONCodec.serialize(.object(o)), as: UTF8.self))
        }
        do {
            guard let j = try JSONCodec.parse(Data(contentsOf: URL(fileURLWithPath: path))).object,
                  let out = j["out"]?.string else { say("error", "bad job"); return false }
            Document.cliGate = true
            Prefs.scriptExact3dm = false
            let cur: RendreDocument
            if let s = j["scene"]?.string { cur = try SceneSource.document(from: URL(fileURLWithPath: s)) } else {
                var root = JSONObject(); root["parts"] = .array([]); cur = try RendreDocument(root: root)
            }
            var note = ""
            if j["op"]?.string == "send" {
                guard let e = j["envelope"]?.string else { say("error", "no envelope"); return false }
                let eu = URL(fileURLWithPath: e)
                let env = try LinkEnvelope.parse(try read(eu))
                note = try receive(env, model: try model(of: env, at: eu), into: cur)
            }
            if !Document.mutated("placeNotBaked") { Placement.bake(cur) }
            try Document.encoded(cur, forDisk: true).write(to: URL(fileURLWithPath: out))
            say("note", note)
            return true
        } catch {
            say("error", "\(error)")
            return false
        }
    }
}
