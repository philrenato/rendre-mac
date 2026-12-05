/// IEEE 754 binary16 as bits. Swift's Float16 does not exist on Intel Macs, and the half-float pictures (the environment's
/// rgba16float texels, EXR HALF channels, the AfterImage layers) are read and written the same way on both.
public enum Half {
    /// The binary16 nearest `f`, ties to even; overflow becomes infinity and NaN stays NaN, as Float16(Float) does.
    public static func bits(_ f: Float) -> UInt16 {
        let x = f.bitPattern
        let sign = UInt16(truncatingIfNeeded: x >> 16) & 0x8000
        let exp = Int((x >> 23) & 0xff)
        var man = x & 0x7f_ffff
        if exp == 0xff { return sign | 0x7c00 | (man != 0 ? 0x0200 | UInt16(truncatingIfNeeded: man >> 13) : 0) }
        let e = exp - 127 + 15
        if e >= 0x1f { return sign | 0x7c00 }
        if e <= 0 {
            if e < -10 { return sign }
            man |= 0x80_0000
            let shift = UInt32(14 - e)
            var h = man >> shift
            let rem = man & ((1 << shift) - 1), half = UInt32(1) << (shift - 1)
            if rem > half || (rem == half && h & 1 == 1) { h += 1 }
            return sign | UInt16(truncatingIfNeeded: h)
        }
        var h = UInt32(e) << 10 | man >> 13
        let rem = man & 0x1fff
        if rem > 0x1000 || (rem == 0x1000 && h & 1 == 1) { h += 1 }   // a carry out of the mantissa rounds up the exponent, to infinity at most
        return sign | UInt16(truncatingIfNeeded: h)
    }

    public static func float(_ h: UInt16) -> Float {
        let sign = UInt32(h & 0x8000) << 16
        let exp = UInt32((h >> 10) & 0x1f), man = UInt32(h & 0x3ff)
        if exp == 0 {
            if man == 0 { return Float(bitPattern: sign) }
            let f = Float(man) * Float(sign: .plus, exponent: -24, significand: 1)
            return sign != 0 ? -f : f
        }
        if exp == 0x1f { return Float(bitPattern: sign | 0x7f80_0000 | man << 13) }
        return Float(bitPattern: sign | (exp + 112) << 23 | man << 13)
    }
}
