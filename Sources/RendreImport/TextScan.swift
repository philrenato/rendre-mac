import Foundation

/// Byte-level number reading over a mapped file. No String is built per line or token.
struct ByteScanner {
    let p: UnsafePointer<UInt8>
    let end: Int
    var i: Int = 0

    init(_ p: UnsafePointer<UInt8>, count: Int) { self.p = p; self.end = count }

    @inline(__always) var atEnd: Bool { i >= end }

    @inline(__always) mutating func skipSpaces() {
        while i < end, p[i] == 0x20 || p[i] == 0x09 || p[i] == 0x0D { i += 1 }
    }
    @inline(__always) mutating func skipWhitespace() {
        while i < end, p[i] == 0x20 || p[i] == 0x09 || p[i] == 0x0D || p[i] == 0x0A { i += 1 }
    }
    @inline(__always) mutating func skipLine() {
        while i < end, p[i] != 0x0A { i += 1 }
        if i < end { i += 1 }
    }
    @inline(__always) mutating func skipToken() {
        while i < end, p[i] > 0x20 { i += 1 }
    }

    /// Parses a decimal float at the cursor (after spaces/tabs). Returns nil when no digits are found.
    /// Mantissa is gathered in a UInt64 (19 significant digits), scaled by an exact power of ten
    /// table up to 1e22 and by pow() beyond; results round to Float, which carries 7 digits.
    @inline(__always) mutating func float() -> Float? {
        skipSpaces()
        var neg = false
        if i < end, p[i] == 0x2D { neg = true; i += 1 } else if i < end, p[i] == 0x2B { i += 1 }
        var mant: UInt64 = 0, exp = 0, digits = 0, sig = 0
        while i < end {
            let d = p[i] &- 0x30
            if d > 9 { break }
            if sig < 19 { mant = mant &* 10 &+ UInt64(d); if mant != 0 { sig += 1 } } else { exp += 1 }
            digits += 1; i += 1
        }
        if i < end, p[i] == 0x2E {
            i += 1
            while i < end {
                let d = p[i] &- 0x30
                if d > 9 { break }
                if sig < 19 { mant = mant &* 10 &+ UInt64(d); if mant != 0 { sig += 1 }; exp -= 1 }
                digits += 1; i += 1
            }
        }
        if digits == 0 {
            // nan / inf spelled out: consume the token and report it as such
            let s = i
            skipToken()
            if i - s >= 3 {
                let c = p[s] | 0x20
                if c == 0x6E { return .nan }
                if c == 0x69 { return neg ? -.infinity : .infinity }
            }
            return nil
        }
        if i < end, p[i] | 0x20 == 0x65 {
            var j = i + 1, eneg = false, e = 0, ed = 0
            if j < end, p[j] == 0x2D { eneg = true; j += 1 } else if j < end, p[j] == 0x2B { j += 1 }
            while j < end {
                let d = p[j] &- 0x30
                if d > 9 { break }
                if e < 10000 { e = e * 10 + Int(d) }
                ed += 1; j += 1
            }
            if ed > 0 { i = j; exp += eneg ? -e : e }
        }
        var v = Double(mant)
        if exp != 0 {
            if exp > 0 { v *= exp <= 22 ? pow10Table[exp] : pow(10.0, Double(exp)) }
            else { v /= -exp <= 22 ? pow10Table[-exp] : pow(10.0, Double(-exp)) }
        }
        return Float(neg ? -v : v)
    }

    /// Parses a signed integer at the cursor; returns 0 when absent. Digits past 2^40 stop accumulating (the magnitude
    /// stays under 2^44), so negating it cannot overflow.
    @inline(__always) mutating func int() -> Int {
        var neg = false
        if i < end, p[i] == 0x2D { neg = true; i += 1 } else if i < end, p[i] == 0x2B { i += 1 }
        var v = 0
        while i < end {
            let d = p[i] &- 0x30
            if d > 9 { break }
            if v < 1 << 40 { v = v * 10 + Int(d) }
            i += 1
        }
        return neg ? -v : v
    }
}

let pow10Table: [Double] = (0...22).map { e in var v = 1.0; for _ in 0..<e { v *= 10 }; return v }
