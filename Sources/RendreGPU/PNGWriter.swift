import Foundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers

public enum PNGDepth: Sendable { case eight, sixteen }

/// Linear → sRGB transfer (IEC 61966-2-1), clamped to [0, 1].
@inline(__always) public func linearToSRGB(_ x: Float) -> Float {
    let v = min(max(x, 0), 1)
    return v <= 0.0031308 ? v * 12.92 : 1.055 * powf(v, 1 / 2.4) - 0.055
}

/// Writes linear float RGBA (row 0 = top, w·h·4 floats) as an sRGB-encoded PNG.
/// Color is encoded with the sRGB curve; alpha stays linear and is stored unpremultiplied.
public func writePNG(_ rgba: [Float], width: Int, height: Int, depth: PNGDepth, to url: URL) throws {
    precondition(rgba.count == width * height * 4, "rgba must hold width*height*4 floats")
    let space = CGColorSpace(name: CGColorSpace.sRGB)!
    let data: Data
    let bpc: Int
    var info: UInt32 = CGImageAlphaInfo.last.rawValue
    switch depth {
    case .eight:
        bpc = 8
        var out = [UInt8](repeating: 0, count: rgba.count)
        for i in stride(from: 0, to: rgba.count, by: 4) {
            for c in 0..<3 { out[i + c] = UInt8((linearToSRGB(rgba[i + c]) * 255 + 0.5).rounded(.down)) }
            out[i + 3] = UInt8((min(max(rgba[i + 3], 0), 1) * 255 + 0.5).rounded(.down))
        }
        data = Data(out)
    case .sixteen:
        bpc = 16
        info |= CGBitmapInfo.byteOrder16Little.rawValue
        var out = [UInt16](repeating: 0, count: rgba.count)
        for i in stride(from: 0, to: rgba.count, by: 4) {
            for c in 0..<3 { out[i + c] = UInt16((linearToSRGB(rgba[i + c]) * 65535 + 0.5).rounded(.down)).littleEndian }
            out[i + 3] = UInt16((min(max(rgba[i + 3], 0), 1) * 65535 + 0.5).rounded(.down)).littleEndian
        }
        data = out.withUnsafeBytes { Data($0) }
    }
    guard let provider = CGDataProvider(data: data as CFData),
          let img = CGImage(width: width, height: height, bitsPerComponent: bpc, bitsPerPixel: bpc * 4,
                            bytesPerRow: width * bpc / 2, space: space, bitmapInfo: CGBitmapInfo(rawValue: info),
                            provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent),
          let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else {
        throw GPUError.allocation("CGImage/PNG destination for \(url.path)")
    }
    CGImageDestinationAddImage(dest, img, nil)
    guard CGImageDestinationFinalize(dest) else { throw GPUError.allocation("PNG finalize \(url.path)") }
}
