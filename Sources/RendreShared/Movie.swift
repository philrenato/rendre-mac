import AVFoundation
import CoreGraphics
import CoreVideo
import Foundation
import ImageIO
import VideoToolbox

public struct MovieError: Error, CustomStringConvertible {
    public let description: String
    public init(_ s: String) { description = s }
}

/// A movie written one PNG frame at a time, each frame at time count/fps.
public protocol MovieSink: AnyObject {
    var count: Int { get }
    func append(png url: URL) throws
    func finish() throws
    func cancel()
}

/// Rec. 709 primaries, transfer and matrix on every track: without the tags the encoder and AVFoundation's decoder
/// guess different matrices and a saturated red decodes 234 instead of 255 (measured on a 4444 round trip).
private var rec709: [String: Any] { [AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
                                     AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
                                     AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2] }

/// One AVAssetWriter video track fed BGRA pixel buffers; `fill` writes a frame into a locked buffer.
public class PixelBufferSink: MovieSink {
    private let writer: AVAssetWriter
    private let input: AVAssetWriterInput
    private let adaptor: AVAssetWriterInputPixelBufferAdaptor
    let fps: Int, W: Int, H: Int
    public private(set) var count = 0

    init(url: URL, fileType: AVFileType, width: Int, height: Int, fps: Int, settings: [String: Any]) throws {
        W = width; H = height; self.fps = fps
        try? FileManager.default.removeItem(at: url)
        writer = try AVAssetWriter(outputURL: url, fileType: fileType)
        var s = settings
        s[AVVideoWidthKey] = W; s[AVVideoHeightKey] = H; s[AVVideoColorPropertiesKey] = rec709
        input = AVAssetWriterInput(mediaType: .video, outputSettings: s)
        input.expectsMediaDataInRealTime = false
        adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA, kCVPixelBufferWidthKey as String: W,
            kCVPixelBufferHeightKey as String: H])
        writer.add(input)
        guard writer.startWriting() else { throw writer.error ?? MovieError("the video writer did not start") }
        writer.startSession(atSourceTime: .zero)
    }

    /// Writes the decoded frame into the buffer's BGRA bytes.
    func fill(_ img: CGImage, _ base: UnsafeMutableRawPointer, _ bytesPerRow: Int) {}

    public func append(png url: URL) throws {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil), let img = CGImageSourceCreateImageAtIndex(src, 0, nil) else { throw MovieError("frame \(count) unreadable") }
        var t0 = Date()
        while !input.isReadyForMoreMediaData {
            if Date().timeIntervalSince(t0) > 10 { throw MovieError("the video encoder stopped accepting frames") }
            Thread.sleep(forTimeInterval: 0.005)
        }
        guard let pool = adaptor.pixelBufferPool else { throw MovieError("no pixel buffer pool") }
        var pb: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(nil, pool, &pb)
        guard let pb else { throw MovieError("no pixel buffer") }
        CVPixelBufferLockBaseAddress(pb, [])
        if let base = CVPixelBufferGetBaseAddress(pb) { fill(img, base, CVPixelBufferGetBytesPerRow(pb)) }
        CVPixelBufferUnlockBaseAddress(pb, [])
        t0 = Date()
        guard adaptor.append(pb, withPresentationTime: CMTime(value: CMTimeValue(count), timescale: CMTimeScale(fps))) else {
            throw writer.error ?? MovieError("frame \(count) was not accepted")
        }
        count += 1
    }

    public func finish() throws {
        input.markAsFinished()
        let done = DispatchSemaphore(value: 0)
        writer.finishWriting { done.signal() }
        if done.wait(timeout: .now() + 120) == .timedOut { writer.cancelWriting(); throw MovieError("the video did not finish writing within two minutes") }
        if writer.status != .completed { throw writer.error ?? MovieError("the video did not finish") }
    }

    public func cancel() { writer.cancelWriting() }
}

/// H.264 in an .mp4, every frame a key frame (rtFilmRenderVideo's encoder: P-frame motion compensation smears
/// noisy path-traced frames), bitrate W·H·fps·0.35 clamped to 8–50 Mb/s. Frames are composited opaque.
public final class MP4Sink: PixelBufferSink {
    public let bitrate: Int

    public init(url: URL, width: Int, height: Int, fps: Int) throws {
        let b = min(50_000_000, max(8_000_000, Int((Double(width * height * fps) * 0.35).rounded())))
        bitrate = b
        try super.init(url: url, fileType: .mp4, width: width, height: height, fps: fps, settings: [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: b, AVVideoMaxKeyFrameIntervalKey: 1, AVVideoExpectedSourceFrameRateKey: fps],
        ])
    }

    override func fill(_ img: CGImage, _ base: UnsafeMutableRawPointer, _ bpr: Int) {
        let ctx = CGContext(data: base, width: W, height: H, bitsPerComponent: 8, bytesPerRow: bpr, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
        ctx?.draw(img, in: CGRect(x: 0, y: 0, width: W, height: H))
    }
}

/// ProRes 4444 in a QuickTime .mov with a straight alpha channel ('ap4h', 12-bit alpha). The PNG frames' straight
/// RGBA is copied into the buffer unchanged. Straight rather than premultiplied: both decode correctly through
/// AVFoundation (QuickTime Player, Quick Look, AVAssetImageGenerator), but ffmpeg ignores the premultiplied tag
/// and reads that file as straight, darkening every soft edge; straight round-trips 8-bit values exactly.
public final class ProResSink: PixelBufferSink {
    /// `alpha` false writes ProRes 422, which has no alpha plane (a gate's red run).
    public init(url: URL, width: Int, height: Int, fps: Int, alpha: Bool = true) throws {
        try super.init(url: url, fileType: .mov, width: width, height: height, fps: fps, settings: alpha ? [
            AVVideoCodecKey: AVVideoCodecType.proRes4444,
            AVVideoCompressionPropertiesKey: [kVTCompressionPropertyKey_AlphaChannelMode as String: kVTAlphaChannelMode_StraightAlpha],
        ] : [AVVideoCodecKey: AVVideoCodecType.proRes422])
    }

    override func fill(_ img: CGImage, _ base: UnsafeMutableRawPointer, _ bpr: Int) {
        let dst = base.assumingMemoryBound(to: UInt8.self)
        let order = img.bitmapInfo.intersection(.byteOrderMask)
        let plain = img.bitsPerComponent == 8 && img.bitsPerPixel == 32 && img.width == W && img.height == H
            && (order == [] || order == .byteOrder32Big) && (img.alphaInfo == .last || img.alphaInfo == .noneSkipLast)
        if plain, let data = img.dataProvider?.data, let src = CFDataGetBytePtr(data) {
            let sbpr = img.bytesPerRow, opaque = img.alphaInfo == .noneSkipLast
            for y in 0 ..< H {
                let s = src + y * sbpr, d = dst + y * bpr
                for x in 0 ..< W {
                    let k = x * 4
                    d[k] = s[k + 2]; d[k + 1] = s[k + 1]; d[k + 2] = s[k]; d[k + 3] = opaque ? 255 : s[k + 3]
                }
            }
            return
        }
        // Any other layout: composite premultiplied, then divide the alpha back out.
        guard let ctx = CGContext(data: base, width: W, height: H, bitsPerComponent: 8, bytesPerRow: bpr, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue) else { return }
        ctx.clear(CGRect(x: 0, y: 0, width: W, height: H))
        ctx.draw(img, in: CGRect(x: 0, y: 0, width: W, height: H))
        for y in 0 ..< H {
            let d = dst + y * bpr
            for x in 0 ..< W {
                let k = x * 4, a = Int(d[k + 3])
                guard a > 0 && a < 255 else { continue }
                for c in 0 ..< 3 { d[k + c] = UInt8(min(255, (Int(d[k + c]) * 255 + a / 2) / a)) }
            }
        }
    }
}

/// The README written beside a transparent PNG sequence.
public func movieFramesReadme(frames: Int, width: Int, height: Int, fps: Int, samples: Int) -> String {
    """
    Rendre — transparent animation output
    ====================================

    \(frames) PNG frames, \(width)x\(height), \(fps) fps, \(samples) samples each.
    Every frame carries a real alpha channel. H.264 (.mp4) has no alpha plane, so that
    video file cannot hold a cutout; the Movie (.mov) choice writes ProRes 4444 with alpha.

    Import as an image sequence in After Effects / Premiere / Resolve / Final Cut, or:

      ffmpeg -framerate \(fps) -i frame_%04d.png -c:v prores_ks -profile:v 4444 -pix_fmt yuva444p10le out.mov

    ProRes 4444 keeps the alpha. Most other codecs will silently flatten it onto black.

    """
}
