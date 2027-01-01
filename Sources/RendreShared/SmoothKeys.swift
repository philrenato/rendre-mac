import Foundation

/// Smooth camera keys, the same numbers on Mac, Windows and web: each channel by itself is a cubic Hermite through its
/// keys, with Fritsch-Butland slopes, so it passes through every key and never goes past one. End slopes are 0, so the
/// camera starts and stops softly; when the animation loops and the first and last key hold the same values, the two
/// ends are each other's neighbors and share one slope. Before the first key and after the last, the value is held.
public enum SmoothKeys {
    /// The slope at a key between a segment of length `h0` with secant `d0` and the next of length `h1` with secant `d1`.
    public static func slope(h0: Double, d0: Double, h1: Double, d1: Double) -> Double {
        if d0 * d1 <= 0 { return 0 }
        let w1 = 2 * h1 + h0, w2 = h1 + 2 * h0
        return (w1 + w2) / (w1 / d0 + w2 / d1)
    }

    /// Channels 1 … width−1 of `keys` (rows [t, v…] sorted by t) at `t`, as a row of `width` (the first number is the
    /// time of the segment's first key). nil when a row is short.
    public static func sample(_ keys: [[Double]], at t: Double, width: Int, loop: Bool) -> [Double]? {
        let n = keys.count
        guard n > 0, keys.allSatisfy({ $0.count >= width }) else { return nil }
        if t <= keys[0][0] || n == 1 { return Array(keys[0].prefix(width)) }
        if t >= keys[n - 1][0] { return Array(keys[n - 1].prefix(width)) }
        var lo = 0, hi = n - 1
        while hi - lo > 1 { let m = (lo + hi) / 2; if keys[m][0] <= t { lo = m } else { hi = m } }
        let closed = loop && n > 2 && (1 ..< width).allSatisfy { keys[0][$0] == keys[n - 1][$0] }
        func h(_ i: Int) -> Double { max(keys[i + 1][0] - keys[i][0], 1e-9) }
        func d(_ i: Int, _ c: Int) -> Double { (keys[i + 1][c] - keys[i][c]) / h(i) }
        func m(_ i: Int, _ c: Int) -> Double {
            if i > 0 && i < n - 1 { return slope(h0: h(i - 1), d0: d(i - 1, c), h1: h(i), d1: d(i, c)) }
            return closed ? slope(h0: h(n - 2), d0: d(n - 2, c), h1: h(0), d1: d(0, c)) : 0
        }
        let a = keys[lo], b = keys[hi], len = h(lo), u = (t - a[0]) / len, u2 = u * u, u3 = u2 * u
        var out = a
        out.removeSubrange(width...)
        for c in 1 ..< width {
            out[c] = (2 * u3 - 3 * u2 + 1) * a[c] + (u3 - 2 * u2 + u) * len * m(lo, c)
                + (-2 * u3 + 3 * u2) * b[c] + (u3 - u2) * len * m(hi, c)
        }
        return out
    }
}
