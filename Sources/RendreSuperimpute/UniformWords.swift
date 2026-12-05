import Foundation

/// The sample-0 uniform block two machines must agree on before they trace one picture together.
public enum UniformWords {
    /// Words that may differ between two machines' blocks: u.frame, u.spp, u.rowOff, and the band words each edition sets
    /// on its own (the Mac's off-axis cut, Windows' band slot).
    public static let perMachine: Set<Int> = [11, 28, 37, 46, 190, 191]

    /// Indices of the words that differ. Two blocks of different lengths (an older edition's block ends before the lights 8 to 15 that
    /// a newer one appends) agree when they match over the shorter and every word the longer has past it is zero: the older one traces the
    /// same picture for a scene that uses none of what it lacks. `requireSameLength` is the rule before that (a gate's red).
    public static func mismatched(_ a: [UInt32], _ b: [UInt32], requireSameLength: Bool = false) -> [Int] {
        if requireSameLength && a.count != b.count { return [-1] }
        let n = min(a.count, b.count)
        var off: [Int] = []
        for i in 0 ..< n where a[i] != b[i] && !perMachine.contains(i) {
            // floats (normal or zero) may differ in their last bits: two compilers' camera bases; a word that reads as a subnormal
            // float is an integer or a flag, and must match exactly
            let x = Float(bitPattern: a[i]), y = Float(bitPattern: b[i])
            let plain = (x.isNormal || x == 0) && (y.isNormal || y == 0)
            if !plain || abs(x - y) > 1e-5 * max(abs(x), abs(y), 1) { off.append(i) }
        }
        let longer = a.count > b.count ? a : b
        for i in n ..< longer.count where longer[i] != 0 { off.append(i) }
        return off
    }
}
