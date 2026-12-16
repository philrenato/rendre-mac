// Binned-SAH BVH over triangle centroids, children contiguous: a port of the web's buildBVH
// (rendre.html ~14607) that reproduces its node array and triangle order bit for bit.
//
// Precision follows the JS exactly: centroids and node/bin boxes live in Float32Arrays there, so they
// are Float here; every other quantity is a JS number, so it is Double here. A Float is widened to
// Double wherever JS reads one out of a typed array, and narrowed only where JS stores into one.
import Foundation

public struct BVH: Sendable {
    /// 8 words per node: min.xyz (f32 bits), lf (u32), max.xyz (f32 bits), count (u32).
    /// Leaf: lf = first triangle (in `order`), count = 1...4. Inner: lf = left child, right = lf + 1, count = 0.
    public var nodeWords: [UInt32]
    public var nodeCount: Int { nodeWords.count / 8 }
    /// order[i] = source triangle placed at GPU slot i.
    public var order: [UInt32]

    static let bins = 16
    static let leafMax = 4

    public static func build(positions pos: [Float], triangleCount nT: Int) -> BVH {
        precondition(pos.count >= nT * 9)
        var cent = [Float](repeating: 0, count: nT * 3)
        pos.withUnsafeBufferPointer { p in
            for i in 0..<nT {
                let o = i * 9
                // (a+b+c)/3 in double, rounded once on store
                cent[i*3]   = Float((Double(p[o])   + Double(p[o+3]) + Double(p[o+6])) / 3)
                cent[i*3+1] = Float((Double(p[o+1]) + Double(p[o+4]) + Double(p[o+7])) / 3)
                cent[i*3+2] = Float((Double(p[o+2]) + Double(p[o+5]) + Double(p[o+8])) / 3)
            }
        }
        var idx = [UInt32](unsafeUninitializedCapacity: nT) { b, n in for i in 0..<nT { b[i] = UInt32(i) }; n = nT }
        let maxNodes = max(2 * nT, 2)
        var nu = [UInt32](repeating: 0, count: maxNodes * 8)
        var nodeCount = 0
        let root = nodeCount; nodeCount += 1
        var tasks: [(Int, Int, Int)] = [(root, 0, nT)]
        let BINS = bins
        var bn = [UInt32](repeating: 0, count: BINS)
        var bb = [Float](repeating: 0, count: BINS * 6)

        pos.withUnsafeBufferPointer { p in
        cent.withUnsafeBufferPointer { c in
            while let (node, start, end) = tasks.popLast() {
                var mnx = 1e30, mny = 1e30, mnz = 1e30, mxx = -1e30, mxy = -1e30, mxz = -1e30
                var cnx = 1e30, cny = 1e30, cnz = 1e30, cxx = -1e30, cxy = -1e30, cxz = -1e30
                for i in start..<end {
                    let t = Int(idx[i]), o = t * 9
                    for v in 0..<3 {
                        let x = Double(p[o+v*3]), y = Double(p[o+v*3+1]), z = Double(p[o+v*3+2])
                        if x < mnx { mnx = x }; if y < mny { mny = y }; if z < mnz { mnz = z }
                        if x > mxx { mxx = x }; if y > mxy { mxy = y }; if z > mxz { mxz = z }
                    }
                    let cx = Double(c[t*3]), cy = Double(c[t*3+1]), cz = Double(c[t*3+2])
                    if cx < cnx { cnx = cx }; if cy < cny { cny = cy }; if cz < cnz { cnz = cz }
                    if cx > cxx { cxx = cx }; if cy > cxy { cxy = cy }; if cz > cxz { cxz = cz }
                }
                let no = node * 8
                nu[no]   = Float(mnx).bitPattern; nu[no+1] = Float(mny).bitPattern; nu[no+2] = Float(mnz).bitPattern
                nu[no+4] = Float(mxx).bitPattern; nu[no+5] = Float(mxy).bitPattern; nu[no+6] = Float(mxz).bitPattern
                let count = end - start
                if count <= leafMax { nu[no+3] = UInt32(start); nu[no+7] = UInt32(count); continue }

                let ex = cxx - cnx, ey = cxy - cny, ez = cxz - cnz
                let ax = (ex > ey && ex > ez) ? 0 : (ey > ez ? 1 : 2)
                let cmin = ax == 0 ? cnx : ax == 1 ? cny : cnz
                let cext = max(ax == 0 ? ex : ax == 1 ? ey : ez, 1e-9)

                for b in 0..<BINS {
                    bn[b] = 0
                    bb[b*6] = 1e30; bb[b*6+1] = 1e30; bb[b*6+2] = 1e30
                    bb[b*6+3] = -1e30; bb[b*6+4] = -1e30; bb[b*6+5] = -1e30
                }
                for i in start..<end {
                    let t = Int(idx[i])
                    let f = ((Double(c[t*3+ax]) - cmin) / cext * Double(BINS)).rounded(.down)
                    guard f.isFinite else { continue }   // a point that is not a number is in no bin, as on the web
                    let b = min(BINS - 1, Int(f))
                    bn[b] += 1
                    let o = t * 9, q = b * 6
                    for v in 0..<3 {
                        let x = p[o+v*3], y = p[o+v*3+1], z = p[o+v*3+2]
                        if x < bb[q] { bb[q] = x }; if y < bb[q+1] { bb[q+1] = y }; if z < bb[q+2] { bb[q+2] = z }
                        if x > bb[q+3] { bb[q+3] = x }; if y > bb[q+4] { bb[q+4] = y }; if z > bb[q+5] { bb[q+5] = z }
                    }
                }
                var bestB = -1, bestC = 1e30
                for s in 1..<BINS {
                    var nl = 0, nr = 0
                    var l: [Double] = [1e30, 1e30, 1e30, -1e30, -1e30, -1e30]
                    var r: [Double] = [1e30, 1e30, 1e30, -1e30, -1e30, -1e30]
                    for b in 0..<BINS {
                        if bn[b] == 0 { continue }
                        let q = b * 6
                        if b < s {
                            nl += Int(bn[b])
                            for k in 0..<3 {
                                if Double(bb[q+k]) < l[k] { l[k] = Double(bb[q+k]) }
                                if Double(bb[q+3+k]) > l[3+k] { l[3+k] = Double(bb[q+3+k]) }
                            }
                        } else {
                            nr += Int(bn[b])
                            for k in 0..<3 {
                                if Double(bb[q+k]) < r[k] { r[k] = Double(bb[q+k]) }
                                if Double(bb[q+3+k]) > r[3+k] { r[3+k] = Double(bb[q+3+k]) }
                            }
                        }
                    }
                    if nl == 0 || nr == 0 { continue }
                    let cost = Double(nl) * surface(l) + Double(nr) * surface(r)
                    if cost < bestC { bestC = cost; bestB = s }
                }

                var mid: Int
                if bestB < 0 {
                    mid = start + (count >> 1)
                } else {
                    var i = start, j = end - 1
                    let split = cmin + cext * Double(bestB) / Double(BINS)
                    while i <= j {
                        if Double(c[Int(idx[i])*3+ax]) < split { i += 1 }
                        else { idx.swapAt(i, j); j -= 1 }
                    }
                    mid = i
                    if mid == start || mid == end { mid = start + (count >> 1) }
                }
                let l = nodeCount; nodeCount += 2
                nu[no+3] = UInt32(l); nu[no+7] = 0
                tasks.append((l, start, mid))
                tasks.append((l + 1, mid, end))
            }
        }
        }
        nu.removeSubrange((nodeCount * 8)...)
        return BVH(nodeWords: nu, order: idx)
    }

    /// Half the surface area, summed left to right as the JS `sa` does.
    @inline(__always)
    static func surface(_ e: [Double]) -> Double {
        let dx = max(0, e[3] - e[0]), dy = max(0, e[4] - e[1]), dz = max(0, e[5] - e[2])
        return dx * dy + dy * dz + dz * dx
    }
}
