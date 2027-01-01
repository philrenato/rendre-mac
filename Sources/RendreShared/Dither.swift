import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Where a display-encoded float picture becomes 8 bits, it is dithered by one level so a slow gradient does not band.
/// The numbers are a contract shared with Rendre for Windows and for the web: the same pixel of the same frame gives the
/// same byte everywhere. One offset for R, G and B; alpha is never dithered; a color already on an 8-bit level stays on
/// it; 16-bit, HDR and data pictures are not touched.
public enum Dither {
    /// Gates only: plain rounding in Float, byte for byte what was written before the dither.
    nonisolated(unsafe) public static var off: Bool = {
        let e = ProcessInfo.processInfo.environment
        return e["RENDRE_TEST_SCRIPT"] != nil && (e["RENDRE_GATE_MUTATION"] ?? "").split(separator: ",").contains("ditherOff")
    }()

    /// The offset in levels, in ±0.499, of pixel (x, y) of the whole picture (origin top left) in film frame `frame` (0 for a still).
    @inline(__always) public static func offset(x: Int, y: Int, frame: Int) -> Double {
        if off { return 0 }
        var h = (UInt32(truncatingIfNeeded: x) &* 0x9E37_79B1) ^ (UInt32(truncatingIfNeeded: y) &* 0x85EB_CA77) ^ (UInt32(truncatingIfNeeded: frame) &* 0xC2B2_AE3D)
        h ^= h >> 15; h &*= 0x2C1B_3C6D; h ^= h >> 12; h &*= 0x297A_2D39; h ^= h >> 15
        return min(max(Double(h >> 8) / 16_777_216 - 0.5, -0.499), 0.499)
    }

    /// floor(v · 255 + 0.5 + u), kept in 0…255.
    @inline(__always) public static func byte(_ v: Double, _ u: Double) -> UInt8 {
        if off { return alpha(v) }
        let t = v * 255 + 0.5 + u
        return t >= 255 ? 255 : t > 0 ? UInt8(t) : 0
    }

    /// Alpha: rounded (in Float, as it always was), never dithered.
    @inline(__always) public static func alpha(_ a: Double) -> UInt8 {
        let t = Float(a) * 255 + 0.5
        return t >= 255 ? 255 : t > 0 ? UInt8(t) : 0
    }

    /// Straight float RGBA (rows of the whole picture from `y0` down, `width` across) as 8-bit RGBA. A pixel of alpha 0 is
    /// rounded plainly. `opaque` writes alpha 255 whatever the floats hold.
    public static func rgba8(_ f: [Float], width W: Int, y0: Int, frame: Int = 0, opaque: Bool) -> [UInt8] {
        var o = [UInt8](repeating: 0, count: f.count)
        f.withUnsafeBufferPointer { s in
            o.withUnsafeMutableBufferPointer { d in
                for p in 0 ..< f.count / 4 {
                    let i = p * 4, a = opaque ? 255 : alpha(Double(s[i + 3]))
                    let u = a == 0 ? 0 : offset(x: p % W, y: y0 + p / W, frame: frame)
                    for c in 0 ..< 3 { d[i + c] = byte(Double(s[i + c]), u) }
                    d[i + 3] = a
                }
            }
        }
        return o
    }
}

/// A PNG's pixels as straight 16-bit RGBA, read from its own bytes (nothing is premultiplied or color matched on the way).
/// An 8-bit picture is widened (v · 257), so dithering it back gives the same bytes.
public struct DeepPixels {
    public let width: Int, height: Int, hasAlpha: Bool
    public var px: [UInt16]

    public init?(_ img: CGImage) {
        let W = img.width, H = img.height, bpc = img.bitsPerComponent, ch = img.bitsPerPixel / max(bpc, 1)
        guard bpc == 8 || bpc == 16, ch == 3 || ch == 4, img.colorSpace?.model == .rgb,
              let data = img.dataProvider?.data, let base = CFDataGetBytePtr(data),
              CFDataGetLength(data) >= (H - 1) * img.bytesPerRow + W * img.bitsPerPixel / 8 else { return nil }
        let info = img.alphaInfo, order = img.bitmapInfo.intersection(.byteOrderMask)
        guard info != .first, info != .premultipliedFirst, info != .noneSkipFirst, info != .alphaOnly else { return nil }
        // 8-bit data in a swapped order is not a layout a PNG decodes to
        if bpc == 8 && !(order == [] || order == .byteOrder32Big) { return nil }
        let alpha = ch == 4 && (info == .last || info == .premultipliedLast), premultiplied = info == .premultipliedLast
        let little = order == .byteOrder16Little || order == .byteOrder32Little
        width = W; height = H; hasAlpha = alpha
        var out = [UInt16](repeating: 65535, count: W * H * 4)
        out.withUnsafeMutableBufferPointer { d in
            for y in 0 ..< H {
                let row = base + y * img.bytesPerRow
                for x in 0 ..< W {
                    let k = (y * W + x) * 4
                    for c in 0 ..< (alpha ? 4 : 3) {
                        if bpc == 8 { d[k + c] = UInt16(row[x * ch + c]) * 257 }
                        else {
                            let o = (x * ch + c) * 2
                            d[k + c] = little ? UInt16(row[o]) | UInt16(row[o + 1]) << 8 : UInt16(row[o]) << 8 | UInt16(row[o + 1])
                        }
                    }
                    if premultiplied {
                        let a = UInt32(d[k + 3])
                        for c in 0 ..< 3 where a > 0 { d[k + c] = UInt16(min(65535, (UInt32(d[k + c]) * 65535 + a / 2) / a)) }
                    }
                }
            }
        }
        px = out
    }

    public init?(data: Data) {
        guard let src = CGImageSourceCreateWithData(data as CFData, nil), let img = CGImageSourceCreateImageAtIndex(src, 0, nil) else { return nil }
        self.init(img)
    }

    /// The 8-bit RGBA picture of film frame `frame`.
    public func rgba8(frame: Int) -> [UInt8] {
        var o = [UInt8](repeating: 0, count: px.count)
        px.withUnsafeBufferPointer { s in
            o.withUnsafeMutableBufferPointer { d in
                for p in 0 ..< s.count / 4 {
                    let i = p * 4, a = Dither.alpha(Double(s[i + 3]) / 65535)
                    let u = a == 0 ? 0 : Dither.offset(x: p % width, y: p / width, frame: frame)
                    for c in 0 ..< 3 { d[i + c] = Dither.byte(Double(s[i + c]) / 65535, u) }
                    d[i + 3] = a
                }
            }
        }
        return o
    }

    /// A film frame as an 8-bit PNG at `url` (its text chunks kept): what a PNG frames folder holds.
    public static func writePNG8(_ png: Data, frame: Int, to url: URL) throws {
        guard let p = DeepPixels(data: png) else { throw MovieError("frame \(frame) unreadable") }
        let px = p.rgba8(frame: frame)
        let out = NSMutableData()
        guard let prov = CGDataProvider(data: Data(px) as CFData),
              let img = CGImage(width: p.width, height: p.height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: p.width * 4,
                                space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                bitmapInfo: CGBitmapInfo(rawValue: p.hasAlpha ? CGImageAlphaInfo.last.rawValue : CGImageAlphaInfo.noneSkipLast.rawValue),
                                provider: prov, decode: nil, shouldInterpolate: false, intent: .defaultIntent),
              let d = CGImageDestinationCreateWithData(out, UTType.png.identifier as CFString, 1, nil) else { throw MovieError("frame \(frame) could not be written") }
        CGImageDestinationAddImage(d, img, nil)
        guard CGImageDestinationFinalize(d) else { throw MovieError("frame \(frame) could not be written") }
        let text = PNGText.entries(png)
        try (text.isEmpty ? out as Data : PNGText.add(out as Data, text)).write(to: url, options: .atomic)
    }
}
