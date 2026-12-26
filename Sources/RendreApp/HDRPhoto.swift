import Accelerate
import CoreGraphics
import CoreImage
import Foundation
import ImageIO

/// The HDR photo: a HEIC whose base picture is the still as every other format saves it, with an ISO 21496-1 gain map
/// beside it. A screen without headroom, or a reader that knows nothing of gain maps, shows the base; one with headroom
/// multiplies its highlights back up toward the light the scene had.
enum HDRPhoto {
    /// Core Image writes a gain map from an HDR rendition since macOS 15 (CIImageRepresentationOption.hdrImage).
    static var available: Bool {
        if Document.mutated("hdrUnavailable") { return false }
        if #available(macOS 15, *) { return true }
        return false
    }
    static let needs = "HDR photo needs macOS 15 or later."

    /// The most a highlight is raised over the base: three stops.
    static let maxGain: Float = 8
    /// A picture with no highlights still names a little headroom: the writer leaves the gain map out at exactly 1.
    static let leastPeak: Float = 1.02

    static func linear(_ v: Float) -> Float { v <= 0.04045 ? v / 12.92 : powf((v + 0.055) / 1.055, 2.4) }

    /// The display transform's curve for a gray of scene luminance `y` (present.metal's agx, its matrices keeping a gray gray),
    /// decoded to linear light.
    static func shown(_ y: Float) -> Float {
        let t = (min(max(log2f(max(y, 1e-10)), -12.47393), 4.026069) + 12.47393) / (4.026069 + 12.47393)
        let t2 = t * t, t4 = t2 * t2
        let c = 15.5 * t4 * t2 - 40.14 * t4 * t + 31.96 * t4 - 6.868 * t2 * t + 0.4298 * t2 + 0.1191 * t - 0.00232
        return linear(min(max(c, 0), 1))
    }
    private static let shownAtOne = shown(1)
    /// The same with True color (pbrNeutral), which leaves linear light as it is up to its shoulder.
    static func shownNeutral(_ y: Float) -> Float {
        let c = max(y, 0) - (y < 0.08 ? max(y, 0) - 6.25 * y * y : 0.04)
        return c < 0.76 ? c : 1 - 0.0576 / (c + 0.24 - 0.76)
    }
    private static let shownNeutralAtOne = shownNeutral(1)

    /// What the base is multiplied by where the scene's luminance is `y`: 1 up to diffuse white (luminance 1), then what keeps
    /// the light proportional to the scene's where the display transform rolls it off.
    static func gain(_ y: Float, trueColor: Bool) -> Float {
        guard y.isFinite, y > 1 else { return 1 }
        let one = trueColor ? shownNeutralAtOne : shownAtOne, now = trueColor ? shownNeutral(y) : shown(y)
        return min(max(y * one / max(now, 1e-4), 1), maxGain)
    }

    static func luminance(_ r: Float, _ g: Float, _ b: Float) -> Float { 0.2126 * r + 0.7152 * g + 0.0722 * b }

    /// Writes `dest` from the finished still at `base` (8-bit sRGB) and `gain` (one Float32 a pixel, rows top to bottom), beside
    /// and then swapped in, `dpi` the print resolution. A scene recipe stays out: Rendre opens one from a PNG only.
    static func write(base: URL, gain: RowFile, dpi: Double?, to dest: URL) throws {
        guard #available(macOS 15, *) else { throw StillJob.Failure(description: needs) }
        guard let src = CGImageSourceCreateWithURL(base as CFURL, nil), let img = CGImageSourceCreateImageAtIndex(src, 0, nil) else {
            throw StillJob.Failure(description: "the still could not be read back")
        }
        let W = img.width, H = img.height
        guard gain.rows == H, gain.bytesPerRow == W * 4 else { throw StillJob.Failure(description: "the highlights do not match the still") }
        let srgb = CGColorSpace(name: CGColorSpace.sRGB)!, ext = CGColorSpace(name: CGColorSpace.extendedLinearSRGB)!
        // the base's own bytes: what the highlights are multiplied from is what is encoded
        var px = Data(count: W * H * 4)
        try px.withUnsafeMutableBytes { raw in
            guard let c = CGContext(data: raw.baseAddress, width: W, height: H, bitsPerComponent: 8, bytesPerRow: W * 4, space: srgb,
                                    bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { throw StillJob.Failure(description: "no context") }
            c.setBlendMode(.copy)
            c.interpolationQuality = .none
            c.draw(img, in: CGRect(x: 0, y: 0, width: W, height: H))
        }
        let lut = (0 ..< 256).map { linear(Float($0) / 255) }
        let gains = try gain.mapped()
        let hdr = try RowFile(bytesPerRow: W * 8)   // half floats, mapped: the frame is never held in the heap
        var row = [Float](repeating: 1, count: W * 4), half = [UInt16](repeating: 0, count: W * 4), peak: Float = leastPeak
        for y in 0 ..< H {
            gains.withUnsafeBytes { g in px.withUnsafeBytes { p in
                let gr = g.baseAddress!.advanced(by: y * W * 4).assumingMemoryBound(to: Float.self)
                for x in 0 ..< W {
                    let i = (y * W + x) * 4, k = gr[x]
                    for c in 0 ..< 3 {
                        let v = lut[Int(p[i + c])] * k
                        row[x * 4 + c] = v
                        if v > peak { peak = v }
                    }
                }
            } }
            row.withUnsafeMutableBytes { f in
                half.withUnsafeMutableBytes { h in
                    var a = vImage_Buffer(data: f.baseAddress, height: 1, width: vImagePixelCount(W * 4), rowBytes: W * 16)
                    var b = vImage_Buffer(data: h.baseAddress, height: 1, width: vImagePixelCount(W * 4), rowBytes: W * 8)
                    vImageConvert_PlanarFtoPlanar16F(&a, &b, 0)
                }
            }
            try half.withUnsafeBytes { try hdr.append($0) }
        }
        func image(_ d: Data, bits: Int, _ space: CGColorSpace, _ info: UInt32) throws -> CGImage {
            guard let p = CGDataProvider(data: d as CFData),
                  let i = CGImage(width: W, height: H, bitsPerComponent: bits, bitsPerPixel: bits * 4, bytesPerRow: W * bits / 2, space: space,
                                  bitmapInfo: CGBitmapInfo(rawValue: info), provider: p, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
            else { throw NoImage.none }
            return i
        }
        let baseImage = try image(px, bits: 8, srgb, CGImageAlphaInfo.noneSkipLast.rawValue)
        let hdrImage = try image(try hdr.mapped(), bits: 16, ext,
                                 CGImageAlphaInfo.noneSkipLast.rawValue | CGBitmapInfo.floatComponents.rawValue | CGBitmapInfo.byteOrder16Little.rawValue)
        var props: [String: Any] = [:]
        if let dpi { props[kCGImagePropertyDPIWidth as String] = dpi; props[kCGImagePropertyDPIHeight as String] = dpi }
        let ci = CIContext(options: [.workingColorSpace: ext, .workingFormat: CIFormat.RGBAh, .cacheIntermediates: false])
        var options: [CIImageRepresentationOption: Any] = [
            CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String): StillFormat.jpegQuality]
        if !Document.mutated("hdrNoGainMap") { options[.hdrImage] = CIImage(cgImage: hdrImage, options: [.contentHeadroom: peak]) }
        let part = dest.deletingLastPathComponent().appendingPathComponent(".\(dest.lastPathComponent).\(getpid()).part")
        do {
            try ci.writeHEIFRepresentation(of: CIImage(cgImage: baseImage).settingProperties(props), to: part, format: .RGBA8, colorSpace: srgb, options: options)
            if FileManager.default.fileExists(atPath: dest.path) { _ = try FileManager.default.replaceItemAt(dest, withItemAt: part) }
            else { try FileManager.default.moveItem(at: part, to: dest) }
        } catch { try? FileManager.default.removeItem(at: part); throw error }
    }

    private enum NoImage: Error, CustomStringConvertible {
        case none
        var description: String { "the HDR picture could not be made" }
    }
}
