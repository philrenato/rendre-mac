import Foundation

/// A banded still's per-light layers sit one after another in one buffer, layer l at l·W·bandHeight rows. The rows a
/// band shares with the one before move to the top of each layer's new place. When the band is taller than the last,
/// layer l's new place reaches into layer l+1's old rows, so the layers move last first; when shorter, first first.
public enum BandCarry {
    public static func layers(_ base: UnsafeMutableRawPointer, count nL: Int, rowBytes: Int, height bh: Int, previousHeight prevBH: Int,
                              from: Int, carried: Int) {
        let order = bh > prevBH ? Array((0 ..< nL).reversed()) : Array(0 ..< nL)
        for l in order { memmove(base + l * bh * rowBytes, base + (l * prevBH + from) * rowBytes, carried * rowBytes) }
    }
}
