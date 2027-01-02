import AppKit
import RendreDoc
import RendreImport
import RendreScene

/* RENDRE ⇄ WRIGGLER (Wriggler's LINK.md, v1): parts go to the Wriggler app and come back rigged, in place.
   Rendre opens Wriggler with #link=<uuid> and only ever trusts a link it opened itself; a Wriggler window speaks only
   for its own link. Every message is { v:1, link, msgId, from, type } with its fields beside them; a msgId seen once is
   dropped.
     wriggler › hello {}                     sent until a part arrives
     rendre › part { parts:[{partId, name}], glb, metresPerUnit, rig, state }
                                             glb: the chosen parts, one node per part named by its id, in stage units, Y up
                                             (a rigged part in its rest pose, placed as it stands); rig + state: the last rig
                                             this group came back with (a re-edit), else null
     wriggler › rig { glb, partIds, clipNames, state }
                                             one skinned mesh node per part (named by its id) sharing one skin, same frame
     rendre › ack { ok, note }               bye {} either way when a side goes
   An accepted rig replaces each part's geometry with its skinned mesh in place: id, name, materials, Film keys and
   visibility stay, the parts share one clock, and it is one undo step. The rig file and Wriggler's state ride the parts'
   skin records as `wriggler: { state, partIds, glb? }` (glb, base64, on the first part only), as the web saves them. */

/// One link Rendre opened.
final class WrigLink {
    let link: String
    /// The parts' ids as sent; an id made for a part that had none, and that part's index then.
    let partIds: [String]
    let minted: [String: Int]
    var window: WrigglerWindow?
    var sentAt: Date?
    var closed = false
    init(link: String, partIds: [String], minted: [String: Int]) { self.link = link; self.partIds = partIds; self.minted = minted }
}

/// A document's links, the message ids it has seen, and (for scripts) what went each way.
final class WrigglerLinks {
    var links: [String: WrigLink] = [:]
    var seen: [String] = []
    var acks: [[String: Any]] = []
    var sent: [String: [String: Any]] = [:]
    var received: [String: [String: Any]] = [:]
    /// The links in the order they were opened.
    var order: [String] = []
}

extension Document {
    static let wrigglerKey = "wriggler"

    // MARK: the menu

    /// The menu item's title for these parts: Edit when they came back from Wriggler together before.
    func wrigTitle(_ idx: [Int], count: Bool = false) -> String {
        if wrigStored(idx) != nil { return "Edit in Wriggler…" }
        return count && idx.count > 1 ? "Send \(idx.count) Parts to Wriggler…" : "Send to Wriggler…"
    }

    var wrigAvailable: Bool { WrigglerWindow.available && !IntelClass.off("wriggler") }

    // MARK: open

    /// Opens a Wriggler window on a fresh link for parts `idx` (the selection when empty). The link's id.
    @discardableResult
    func wrigOpen(_ given: [Int] = []) -> String? {
        guard let vp = viewport, let r = vp.renderer else { return nil }
        var idx: [Int] = []
        for i in (given.isEmpty ? selection() : given) where i >= 0 && i < r.scene.partCount && i != r.scene.groundPart && !idx.contains(i) { idx.append(i) }
        idx.sort()
        guard !idx.contains(where: { rigs[$0]?.clip.track != nil || clipsMissing[$0] != nil }) else { vp.flash("Wriggler rigs a still mesh, not an Alembic clip.", seconds: 4); return nil }
        guard WrigglerWindow.available else { vp.flash("Wriggler is not in this copy of Rendre.", seconds: 4); return nil }
        guard !idx.isEmpty else { vp.flash("Select the parts to send to Wriggler first.", seconds: 4); return nil }
        guard isReady, !jobRunning else { vp.flash("Wait for the render to finish, then send to Wriggler.", seconds: 4); return nil }
        var ids: [String] = [], minted: [String: Int] = [:]
        for pi in idx {
            if pi < partUids.count, let u = partUids[pi], !u.isEmpty { ids.append(u); continue }
            let u = "u" + String(UInt32.random(in: 0 ... .max), radix: 36) + String(pi)
            minted[u] = pi; ids.append(u)
        }
        let link = UUID().uuidString.lowercased()
        let L = WrigLink(link: link, partIds: ids, minted: minted)
        wrig.links[link] = L
        wrig.order.append(link)
        let names = idx.map { $0 < partNames.count ? partNames[$0] : "part" }
        let w = WrigglerWindow(link: link, title: "Wriggler — " + names.joined(separator: ", "))
        w.onMessage = { [weak self, weak w] s in self?.wrigRecv(s, from: w) }
        w.onClose = { [weak self] in
            guard let self, let L = self.wrig.links[link] else { return }
            L.closed = true; L.window = nil
        }
        L.window = w
        w.showWindow(nil)
        vp.flash("Opening Wriggler with \(idx.count) part\(idx.count == 1 ? "" : "s")…", seconds: 2.4)
        return link
    }

    /// The document is going: every open link hears bye, and its window stays with the result Wriggler holds.
    func wrigCloseAll() {
        for L in wrig.links.values where !L.closed {
            wrigSend(L.link, "bye", JSONObject(), to: L.window)
            L.window?.onMessage = nil; L.window?.onClose = nil
        }
        wrig.links = [:]
    }

    // MARK: messages

    func wrigSend(_ link: String, _ type: String, _ body: JSONObject, to w: WrigglerWindow?) {
        var m = JSONObject()
        m["v"] = .num(1); m["link"] = .string(link); m["msgId"] = .string(UUID().uuidString.lowercased())
        m["from"] = .string("rendre"); m["type"] = .string(type)
        for (k, v) in body.entries { m[k] = v }
        guard let w, let s = String(data: JSONCodec.serialize(.object(m)), encoding: .utf8) else { return }
        w.deliver(s)
    }

    private func wrigAck(_ link: String, _ ok: Bool, _ note: String, to w: WrigglerWindow?) {
        var b = JSONObject(); b["ok"] = .bool(ok); b["note"] = .string(note)
        wrig.acks.append(["link": link, "ok": ok, "note": note])
        wrigSend(link, "ack", b, to: w)
    }

    func wrigRecv(_ text: String, from w: WrigglerWindow?) {
        guard let w, let j = try? JSONCodec.parse(Data(text.utf8)), let m = j.object, m["v"]?.double == 1, m["from"]?.string == "wriggler",
              let link = m["link"]?.string, let id = m["msgId"]?.string, let type = m["type"]?.string else { return }
        guard !wrig.seen.contains(id) else { return }
        wrig.seen.append(id)
        if wrig.seen.count > 500 { wrig.seen.removeFirst() }
        // a window speaks only for the link it was opened with
        guard let L = wrig.links[link], w.link == link, L.window === w else {
            if type == "rig" { wrigAck(link, false, "Rendre did not open this link", to: w) }
            return
        }
        switch type {
        case "hello": if L.sentAt.map({ Date().timeIntervalSince($0) > 3 }) ?? true { wrigSendPart(L) }
        case "rig": wrigApply(L, m)
        case "bye": L.closed = true
        default: break
        }
    }

    // MARK: part

    /// The part an id names: the live part with that uid, else the part an id was made for (while it still has none).
    func wrigResolve(_ id: String, _ L: WrigLink) -> Int? {
        if let i = partUids.firstIndex(of: id) { return i }
        if let pi = L.minted[id], pi < partUids.count, partUids[pi] == nil { return pi }
        return nil
    }

    /// The rig and state the parts came back with together, when `idx` is exactly that group.
    func wrigStored(_ idx: [Int]) -> (glb: String, state: JSON)? {
        guard let first = idx.first, rigs[first] != nil else { return nil }
        let ids = Set(idx.compactMap { $0 < partUids.count ? partUids[$0] : nil })
        guard ids.count == idx.count, let src = sourceURL, let doc = wrigSourceDoc(src) else { return nil }
        let imports = doc.parts.filter { $0.src == "import" }
        for pi in rigClockMates(first) where pi < imports.count {
            guard let w = imports[pi].raw[RigRecord.key]?.object?[Self.wrigglerKey]?.object, let g = w["glb"]?.string, !g.isEmpty,
                  let pids = w["partIds"]?.array?.compactMap(\.string), Set(pids) == ids, pids.count == ids.count else { continue }
            return (g, w["state"] ?? .null)
        }
        return nil
    }

    /// The scene source's records, read once per source file (the menu asks often).
    private func wrigSourceDoc(_ u: URL) -> RendreDocument? {
        if let c = Self.wrigDocCache, c.url == u, c.gen == sceneGeneration { return c.doc }
        guard let d = try? SceneSource.document(from: u) else { return nil }
        Self.wrigDocCache = (u, sceneGeneration, d)
        return d
    }
    nonisolated(unsafe) static var wrigDocCache: (url: URL, gen: Int, doc: RendreDocument)?

    private func wrigSendPart(_ L: WrigLink) {
        do {
            var idx: [Int] = []
            for id in L.partIds {
                guard let pi = wrigResolve(id, L) else { wrigAck(L.link, false, "Some of these parts are no longer in the scene", to: L.window); return }
                idx.append(pi)
            }
            let (doc, slot) = try liveDocument()
            var items: [WrigGLB.Item] = []
            for (k, pi) in idx.enumerated() {
                guard let s = slot[pi] else { wrigAck(L.link, false, "Some of these parts are no longer in the scene", to: L.window); return }
                items.append(Self.wrigItem(doc.parts[s], name: L.partIds[k]))
            }
            let stored = wrigStored(idx)
            var b = JSONObject()
            b["parts"] = .array(zip(L.partIds, idx).map { id, pi in
                var o = JSONObject(); o["partId"] = .string(id); o["name"] = .string(pi < partNames.count ? partNames[pi] : "part"); return .object(o)
            })
            let glb = WrigGLB.write(items)
            b["glb"] = WrigGLB.wire(glb)
            b["metresPerUnit"] = .num(mmPerUnit / 1000)
            if let st = stored, let bytes = Data(base64Encoded: st.glb) { b["rig"] = WrigGLB.wire(bytes); b["state"] = st.state } else { b["rig"] = .null; b["state"] = .null }
            L.sentAt = Date()
            var mn = [Double](repeating: .infinity, count: 3), mx = [Double](repeating: -.infinity, count: 3), nV = 0
            for it in items {
                nV += it.pos.count / 3
                for i in stride(from: 0, to: it.pos.count, by: 3) { for c in 0 ..< 3 { mn[c] = min(mn[c], Double(it.pos[i + c])); mx[c] = max(mx[c], Double(it.pos[i + c])) } }
            }
            wrig.sent[L.link] = ["ids": L.partIds, "names": idx.map { $0 < partNames.count ? partNames[$0] : "" }, "nV": nV, "min": mn, "max": mx,
                                 "metresPerUnit": mmPerUnit / 1000, "rigHash": stored.flatMap { Data(base64Encoded: $0.glb) }.map(WrigGLB.hash) ?? NSNull(),
                                 "state": stored.map { String(data: JSONCodec.serialize($0.state), encoding: .utf8) ?? "" } ?? NSNull()]
            wrigSend(L.link, "part", b, to: L.window)
        } catch {
            wrigAck(L.link, false, "Rendre could not send the parts: \(error)", to: L.window)
        }
    }

    /// A part as Wriggler gets it: a rigged part in its rest pose placed as it stands, any other part welded.
    static func wrigItem(_ p: RendrePart, name: String) -> WrigGLB.Item {
        if let r = RigRecord.decode(p.raw[RigRecord.key]), r.clip.geo.tri.count / 3 == p.mesh?.triangleCount {
            let g = r.clip.geo
            var pos = g.rest, nrm = g.restN ?? [Float](repeating: 0, count: g.rest.count)
            RigClip.applyXform(&pos, r.xform)
            if let m = r.xform?.m { RigClip.applyEdit(&pos, &nrm, m) }
            return WrigGLB.Item(name: name, pos: pos, nrm: nrm, idx: g.tri)
        }
        let pos = p.mesh?.positions.values ?? [], nrm = p.mesh?.resolvedNormals ?? []
        return WrigGLB.weld(pos, nrm, name: name)
    }

    // MARK: rig

    private func wrigApply(_ L: WrigLink, _ m: JSONObject) {
        func refuse(_ why: String) { wrigAck(L.link, false, why, to: L.window); viewport?.flash("Wriggler: " + why, seconds: 5) }
        guard isReady, !jobRunning, canSwapScene else { return refuse("Rendre is rendering; send again when it finishes") }
        let ids = (m["partIds"]?.array ?? []).compactMap { $0.string ?? $0.double.map { String(Int($0)) } }
        guard !ids.isEmpty else { return refuse("no parts in the rig") }
        var idx: [Int] = []
        for id in ids {
            guard L.partIds.contains(id) else { return refuse("part \(id) is not part of this link") }
            guard let pi = wrigResolve(id, L) else { return refuse("part \(id) is no longer in the scene") }
            idx.append(pi)
        }
        guard let b64 = m["glb"]?.object?["__b64"]?.string, let data = Data(base64Encoded: b64), data.count >= 28 else { return refuse("the rig file is empty") }
        let mesh: Mesh
        do { mesh = try Mesh.loadGLB(data, name: "Wriggler") } catch { return refuse("the rig file could not be read (\(error))") }
        var pick: [MeshPart] = []
        for id in ids {
            guard let q = mesh.parts.first(where: { $0.name == id || $0.name.hasPrefix(id + " /") }) else { return refuse("the rig file is missing a part") }
            guard let r = q.rig, !r.clip.clips.isEmpty else { return refuse("the rig file has no animation clips") }
            pick.append(q)
        }
        let state = m["state"].flatMap { $0.object != nil ? $0 : nil } ?? .null
        do {
            let (doc, slot) = try liveDocument()
            var parts = doc.parts
            let settings = pick[0].rig!.settings
            settings.fit = "loop"
            let still = RigXform(s: 1, cx: 0, cz: 0, by: 0, dx: 0)
            var names: [String] = [], shapesGone = false
            for (k, pi) in idx.enumerated() {
                guard let s = slot[pi] else { return refuse("part \(ids[k]) is no longer in the scene") }
                var p = parts[s]
                let q = pick[k], r = q.rig!
                let a = q.firstTriangle * 9, e = (q.firstTriangle + q.triangleCount) * 9
                let pos = Array(mesh.positions[a ..< e])
                let nrm = mesh.normals.count == mesh.positions.count ? Array(mesh.normals[a ..< e]) : nil
                // the part's own look data holds only while the returned triangles are the same corners in the same order
                let old = p.mesh?.positions.values ?? []
                var same = old.count == pos.count
                if same {
                    let g = r.clip.geo
                    let size = max(1e-9, Double((old.max() ?? 0) - (old.min() ?? 0))), tol = 1e-4 * size
                    for c in 0 ..< g.tri.count where same {
                        let v = Int(g.tri[c]) * 3, o = c * 3
                        if abs(Double(g.rest[v] - old[o])) > tol || abs(Double(g.rest[v + 1] - old[o + 1])) > tol || abs(Double(g.rest[v + 2] - old[o + 2])) > tol { same = false }
                    }
                }
                let uv: RendreGeometry? = same ? p.mesh?.uv : (q.hasUV && mesh.uv.count == mesh.triangleCount * 6
                    ? RendreGeometry(values: Array(mesh.uv[q.firstTriangle * 6 ..< (q.firstTriangle + q.triangleCount) * 6])) : nil)
                p.mesh = RendreMesh(positions: RendreGeometry(values: pos), normals: nrm.map { RendreGeometry(values: $0) }, uv: uv)
                p.nrmFlat = nrm == nil
                if !same { p.raw[Self.paintKey] = nil; p.raw[Self.paintLogKey] = nil }
                p.raw[ExactRecord.key] = nil   // a moving part is its mesh: no exact surfaces to recut it
                p.raw[Placement.key] = nil
                guard var skin = RigRecord.encode(clip: r.clip, settings: r.settings, xform: still, file: "Wriggler").object else { continue }
                var wo = JSONObject()
                wo["state"] = state
                wo["partIds"] = .array(ids.map { .string($0) })
                if k == 0 { wo["glb"] = .string(b64) }
                skin[Self.wrigglerKey] = .object(wo)
                p.raw[RigRecord.key] = .object(skin)
                if ClipRecord.isMorph(p.raw[ClipRecord.key]) { p.raw[ClipRecord.key] = nil; shapesGone = true }
                p.uid = ids[k]
                parts[s] = p
                names.append(p.name ?? "part")
            }
            doc.parts = parts
            stopRigPlay()
            autoMotionPending = true
            let n = pick[0].rig!.clip.clips.count
            swapScene(to: doc, actionName: "Wriggler", message: (shapesGone ? "Shape keys stop playing on these parts. " : "") + "Wriggler: \(names.count) part\(names.count == 1 ? "" : "s") now move\(names.count == 1 ? "s" : "") (\(n) clip\(n == 1 ? "" : "s")).")
            wrig.received[L.link] = ["ids": ids, "rigHash": WrigGLB.hash(data), "state": String(data: JSONCodec.serialize(state), encoding: .utf8) ?? "",
                                     "clips": pick[0].rig!.clip.clips.map(\.name)]
            wrigAck(L.link, true, "Rendre updated " + names.joined(separator: ", "), to: L.window)
        } catch {
            refuse("Rendre could not apply the rig (\(error))")
        }
    }
}

/// The small GLB the link sends: one indexed triangle mesh per node, Float32 positions and normals, Uint32 indices.
enum WrigGLB {
    struct Item { var name: String; var pos: [Float]; var nrm: [Float]; var idx: [UInt32] }

    /// A triangle soup as an indexed mesh: corners at one position share a vertex (and its first corner's normal).
    static func weld(_ pos: [Float], _ nrm: [Float], name: String) -> Item {
        var map: [SIMD3<UInt32>: UInt32] = [:], P: [Float] = [], N: [Float] = [], idx: [UInt32] = []
        idx.reserveCapacity(pos.count / 3)
        for c in 0 ..< pos.count / 3 {
            let x = pos[c * 3], y = pos[c * 3 + 1], z = pos[c * 3 + 2]
            let key = SIMD3(x.bitPattern, y.bitPattern, z.bitPattern)
            if let v = map[key] { idx.append(v); continue }
            let v = UInt32(P.count / 3)
            map[key] = v
            P += [x + 0, y + 0, z + 0]
            N += nrm.count == pos.count ? [nrm[c * 3], nrm[c * 3 + 1], nrm[c * 3 + 2]] : [0, 0, 0]
            idx.append(v)
        }
        return Item(name: name, pos: P, nrm: N, idx: idx)
    }

    static func write(_ items: [Item]) -> Data {
        var bin = Data(), views: [Any] = [], accs: [Any] = [], meshes: [Any] = [], nodes: [Any] = []
        func put<T>(_ a: [T], _ target: Int) -> Int {
            let d = a.withUnsafeBytes { Data($0) }
            views.append(["buffer": 0, "byteOffset": bin.count, "byteLength": d.count, "target": target])
            bin.append(d)
            return views.count - 1
        }
        for (i, it) in items.enumerated() {
            var mn = [Float](repeating: .infinity, count: 3), mx = [Float](repeating: -.infinity, count: 3)
            for k in stride(from: 0, to: it.pos.count, by: 3) { for c in 0 ..< 3 { mn[c] = min(mn[c], it.pos[k + c]); mx[c] = max(mx[c], it.pos[k + c]) } }
            let nV = it.pos.count / 3
            accs.append(["bufferView": put(it.pos, 34962), "componentType": 5126, "count": nV, "type": "VEC3", "min": mn.map(Double.init), "max": mx.map(Double.init)])
            accs.append(["bufferView": put(it.nrm, 34962), "componentType": 5126, "count": nV, "type": "VEC3"])
            accs.append(["bufferView": put(it.idx, 34963), "componentType": 5125, "count": it.idx.count, "type": "SCALAR"])
            meshes.append(["name": it.name, "primitives": [["attributes": ["POSITION": accs.count - 3, "NORMAL": accs.count - 2], "indices": accs.count - 1, "mode": 4]]])
            nodes.append(["name": it.name, "mesh": i])
        }
        let root: [String: Any] = ["asset": ["version": "2.0", "generator": "Rendre"], "scene": 0, "scenes": [["nodes": Array(0 ..< nodes.count)]],
                                   "nodes": nodes, "meshes": meshes, "accessors": accs, "bufferViews": views, "buffers": [["byteLength": bin.count]]]
        var json = (try? JSONSerialization.data(withJSONObject: root, options: [.sortedKeys])) ?? Data("{}".utf8)
        while json.count % 4 != 0 { json.append(0x20) }
        while bin.count % 4 != 0 { bin.append(0) }
        var out = Data()
        func u32(_ v: Int) { var x = UInt32(v).littleEndian; withUnsafeBytes(of: &x) { out.append(contentsOf: $0) } }
        u32(0x4654_6C67); u32(2); u32(12 + 8 + json.count + 8 + bin.count)
        u32(json.count); u32(0x4E4F_534A); out.append(json)
        u32(bin.count); u32(0x004E_4942); out.append(bin)
        return out
    }

    /// An ArrayBuffer as the bridge carries it.
    static func wire(_ d: Data) -> JSON { var o = JSONObject(); o["__b64"] = .string(d.base64EncodedString()); return .object(o) }

    /// FNV-1a over the bytes, as hex (scripts compare files by it).
    static func hash(_ d: Data) -> String {
        var h: UInt64 = 1469598103934665603
        for b in d { h = (h ^ UInt64(b)) &* 1099511628211 }
        return String(h, radix: 16)
    }
}
