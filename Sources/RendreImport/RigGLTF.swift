// A glTF skin and its animations read into a Rig (the web's _rigFromGltf): the joint nodes and their ancestors, parents
// before children; translation, rotation and scale channels with their time keys (CUBICSPLINE keeps its value
// elements); a clip's length is the span of every channel's keys, played or not.
import Foundation

/// A rigged part's clip and its shared clock, as an import hands them to the scene.
public struct RigAttachment: @unchecked Sendable {
    public var clip: RigClip
    public var settings: RigSettings
    public init(clip: RigClip, settings: RigSettings) { self.clip = clip; self.settings = settings }
}

extension Rig {
    /// `read(accessor)` returns an accessor's values (normalized components applied) with its element count and width.
    static func fromGltf(nodes: [[String: Any]], skin: [String: Any], animations: [[String: Any]],
                         read: (Int) throws -> (data: [Float], count: Int, ncomp: Int)) throws -> Rig? {
        func int(_ a: Any?) -> Int? { (a as? NSNumber)?.intValue }
        func floats(_ a: Any?, _ n: Int) -> [Double]? {
            guard let v = a as? [NSNumber], v.count == n else { return nil }
            return v.map(\.doubleValue)
        }
        guard let jointList = (skin["joints"] as? [NSNumber])?.map(\.intValue), !jointList.isEmpty,
              jointList.allSatisfy({ $0 >= 0 && $0 < nodes.count }) else { return nil }
        var parentOf = [Int](repeating: -1, count: nodes.count)
        for (i, nd) in nodes.enumerated() { for c in (nd["children"] as? [NSNumber]) ?? [] where c.intValue >= 0 && c.intValue < nodes.count { parentOf[c.intValue] = i } }
        var need = Set<Int>()
        for j in jointList {
            var k = j
            while k >= 0, !need.contains(k) { need.insert(k); k = parentOf[k] }
        }
        // parents before children: walk down from each root, keep the needed nodes in visiting order
        var order: [Int] = [], map: [Int: Int] = [:], seen = Set<Int>()
        func visit(_ i: Int) {
            guard seen.insert(i).inserted else { return }
            if need.contains(i) { map[i] = order.count; order.append(i) }
            for c in (nodes[i]["children"] as? [NSNumber]) ?? [] where c.intValue >= 0 && c.intValue < nodes.count { visit(c.intValue) }
        }
        for i in nodes.indices where parentOf[i] < 0 { visit(i) }
        let n = order.count
        guard n == need.count else { return nil }
        var parent = [Int32](repeating: -1, count: n), T = [Float](repeating: 0, count: n * 3), R = [Float](repeating: 0, count: n * 4), S = [Float](repeating: 0, count: n * 3)
        var names: [String] = []
        for k in 0 ..< n {
            let nd = nodes[order[k]], pi = parentOf[order[k]]
            parent[k] = pi >= 0 ? Int32(map[pi] ?? -1) : -1
            names.append((nd["name"] as? String) ?? "node \(order[k])")
            var t: [Float] = (floats(nd["translation"], 3) ?? [0, 0, 0]).map { Float($0) }
            var r: [Float] = (floats(nd["rotation"], 4) ?? [0, 0, 0, 1]).map { Float($0) }
            var s: [Float] = (floats(nd["scale"], 3) ?? [1, 1, 1]).map { Float($0) }
            if let m = floats(nd["matrix"], 16) { let d = decompose(m); t = d.t; r = d.r; s = d.s }
            for q in 0 ..< 3 { T[k * 3 + q] = t[q]; S[k * 3 + q] = s[q] }
            for q in 0 ..< 4 { R[k * 4 + q] = r[q] }
        }
        let joints = jointList.map { Int32(map[$0] ?? 0) }
        var ibm = [Float](repeating: 0, count: joints.count * 16)
        if let ai = int(skin["inverseBindMatrices"]) {
            let A = try read(ai).data
            for q in 0 ..< ibm.count { ibm[q] = q < A.count ? A[q] : ((q % 16) % 5 == 0 ? 1 : 0) }
        } else { for j in 0 ..< joints.count { ibm[j * 16] = 1; ibm[j * 16 + 5] = 1; ibm[j * 16 + 10] = 1; ibm[j * 16 + 15] = 1 } }
        var anims: [RigAnim] = []
        for (ai, a) in animations.enumerated() {
            var t0 = Double.infinity, t1 = -Double.infinity
            var ch: [RigChannel] = []
            let samplers = (a["samplers"] as? [[String: Any]]) ?? []
            for c in (a["channels"] as? [[String: Any]]) ?? [] {
                let tg = (c["target"] as? [String: Any]) ?? [:]
                guard let si = int(c["sampler"]), si >= 0, si < samplers.count, let node = int(tg["node"]), let inA = int(samplers[si]["input"]) else { continue }
                let sm = samplers[si]
                let path = ["translation": 0, "rotation": 1, "scale": 2][tg["path"] as? String ?? ""]
                let tin = try read(inA).data
                for x in tin { if Double(x) < t0 { t0 = Double(x) }; if Double(x) > t1 { t1 = Double(x) } }   // every channel counts toward the clip's length, played or not
                guard let path, let mapped = map[node], let outA = int(sm["output"]) else { continue }
                let w = path == 1 ? 4 : 3
                let out = try read(outA).data
                let interp = (sm["interpolation"] as? String) ?? "LINEAR"
                var v: [Float]
                if interp == "CUBICSPLINE" {
                    guard out.count >= (tin.count * 3) * w else { continue }
                    v = [Float](repeating: 0, count: tin.count * w)
                    for i in 0 ..< tin.count { for k in 0 ..< w { v[i * w + k] = out[(i * 3 + 1) * w + k] } }
                } else {
                    guard out.count >= tin.count * w else { continue }
                    v = Array(out[0 ..< tin.count * w])
                }
                ch.append(RigChannel(n: mapped, path: path, step: interp == "STEP", t: tin, v: v))
            }
            if !(t1 >= t0) { t0 = 0; t1 = 0 }
            anims.append(RigAnim(name: (a["name"] as? String) ?? "clip \(ai + 1)", t0: t0, dur: t1 - t0, ch: ch))
        }
        return Rig(parent: parent, T: T, R: R, S: S, names: names, joints: joints, ibm: ibm, anims: anims)
    }
}
