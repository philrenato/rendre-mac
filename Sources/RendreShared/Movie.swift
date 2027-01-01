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

/// A movie written one PNG frame at a time, each frame at time count/fps. `frame` is the frame's number in the film
/// (from 0): an 8-bit codec's dither follows it.
public protocol MovieSink: AnyObject {
    var count: Int { get }
    func append(png url: URL, frame: Int) throws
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

    init(url: URL, fileType: AVFileType, width: Int, height: Int, fps: Int, settings: [String: Any],
         pixels: OSType = kCVPixelFormatType_32BGRA) throws {
        W = width; H = height; self.fps = fps
        try? FileManager.default.removeItem(at: url)
        writer = try AVAssetWriter(outputURL: url, fileType: fileType)
        var s = settings
        s[AVVideoWidthKey] = W; s[AVVideoHeightKey] = H; s[AVVideoColorPropertiesKey] = rec709
        input = AVAssetWriterInput(mediaType: .video, outputSettings: s)
        input.expectsMediaDataInRealTime = false
        adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: pixels, kCVPixelBufferWidthKey as String: W,
            kCVPixelBufferHeightKey as String: H])
        writer.add(input)
        guard writer.startWriting() else { throw writer.error ?? MovieError("the video writer did not start") }
        writer.startSession(atSourceTime: .zero)
    }

    /// Writes the decoded frame into the buffer's bytes, in the format the sink was made with.
    func fill(_ img: DeepPixels, _ pb: CVPixelBuffer, frame: Int) {}

    public func append(png url: URL) throws { try append(png: url, frame: count) }

    public func append(png url: URL, frame: Int) throws {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil), let cg = CGImageSourceCreateImageAtIndex(src, 0, nil),
              let img = DeepPixels(cg), img.width == W, img.height == H else { throw MovieError("frame \(count) unreadable") }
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
        fill(img, pb, frame: frame)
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
/// noisy path-traced frames). Constant quality, not a bitrate: at a bitrate the encoder smooths a dark gradient's
/// dither away and the bands come back (1080p, row means off by 0.67 of a level at 17 Mb/s, 0.15 at this quality,
/// 0.05 at 1.0). A file is as large as its picture needs. Frames are composited opaque.
public final class MP4Sink: PixelBufferSink {
    public static let quality = 0.94

    public init(url: URL, width: Int, height: Int, fps: Int) throws {
        try super.init(url: url, fileType: .mp4, width: width, height: height, fps: fps, settings: [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoCompressionPropertiesKey: [AVVideoQualityKey: Self.quality, AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel,
                                              AVVideoMaxKeyFrameIntervalKey: 1],
        ], pixels: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)
    }

    /// A luma or chroma value in levels, rounded with the offset `u`.
    @inline(__always) private static func level(_ v: Double, _ u: Double) -> UInt8 {
        let t = v + 0.5 + u
        return t >= 255 ? 255 : t > 0 ? UInt8(t) : 0
    }

    /// 16 bits in, straight to the codec's own 8-bit 4:2:0 (Rec. 709, video range), dithered there with the film's frame
    /// number: dithered in RGB first, two neighboring grays often become the same luma and the band comes back.
    /// Composited over black.
    override func fill(_ img: DeepPixels, _ pb: CVPixelBuffer, frame: Int) {
        guard let yBase = CVPixelBufferGetBaseAddressOfPlane(pb, 0), let cBase = CVPixelBufferGetBaseAddressOfPlane(pb, 1) else { return }
        let yRow = CVPixelBufferGetBytesPerRowOfPlane(pb, 0), cRow = CVPixelBufferGetBytesPerRowOfPlane(pb, 1)
        nonisolated(unsafe) let luma = yBase.assumingMemoryBound(to: UInt8.self), chroma = cBase.assumingMemoryBound(to: UInt8.self)
        let W = W, H = H
        img.px.withUnsafeBufferPointer { px in
            nonisolated(unsafe) let s = px
            // two picture rows and their chroma row at a time: no two touch the same bytes
            DispatchQueue.concurrentPerform(iterations: (H + 1) / 2) { cy in
                for cx in 0 ..< (W + 1) / 2 {
                    var br = 0.0, rr = 0.0, n = 0.0
                    for y in cy * 2 ..< min(cy * 2 + 2, H) {
                        for x in cx * 2 ..< min(cx * 2 + 2, W) {
                            let i = (y * W + x) * 4, a = Double(s[i + 3]) / (65535 * 65535)
                            let r = Double(s[i]) * a, g = Double(s[i + 1]) * a, b = Double(s[i + 2]) * a
                            let l = 0.2126 * r + 0.7152 * g + 0.0722 * b
                            luma[y * yRow + x] = Self.level(16 + 219 * l, Dither.offset(x: x, y: y, frame: frame))
                            br += (b - l) / 1.8556; rr += (r - l) / 1.5748; n += 1
                        }
                    }
                    let u = Dither.offset(x: cx, y: cy, frame: frame)
                    chroma[cy * cRow + cx * 2] = Self.level(128 + 224 * br / n, u)
                    chroma[cy * cRow + cx * 2 + 1] = Self.level(128 + 224 * rr / n, u)
                }
            }
        }
    }
}

/// ProRes 4444 in a QuickTime .mov with a straight alpha channel ('ap4h', 12-bit alpha), fed 16-bit ARGB so nothing is
/// rounded to 8 bits on the way in. The PNG frames' straight RGBA is copied into the buffer unchanged. Straight rather than
/// premultiplied: both decode correctly through AVFoundation (QuickTime Player, Quick Look, AVAssetImageGenerator), but
/// ffmpeg ignores the premultiplied tag and reads that file as straight, darkening every soft edge.
public final class ProResSink: PixelBufferSink {
    /// `alpha` false writes ProRes 422, which has no alpha plane (a gate's red run).
    public init(url: URL, width: Int, height: Int, fps: Int, alpha: Bool = true) throws {
        try super.init(url: url, fileType: .mov, width: width, height: height, fps: fps, settings: alpha ? [
            AVVideoCodecKey: AVVideoCodecType.proRes4444,
            AVVideoCompressionPropertiesKey: [kVTCompressionPropertyKey_AlphaChannelMode as String: kVTAlphaChannelMode_StraightAlpha],
        ] : [AVVideoCodecKey: AVVideoCodecType.proRes422], pixels: kCVPixelFormatType_64ARGB)
    }

    override func fill(_ img: DeepPixels, _ pb: CVPixelBuffer, frame: Int) {
        guard let base = CVPixelBufferGetBaseAddress(pb) else { return }
        let bpr = CVPixelBufferGetBytesPerRow(pb)
        img.px.withUnsafeBufferPointer { s in
            for y in 0 ..< H {
                let d = (base + y * bpr).assumingMemoryBound(to: UInt16.self)
                for x in 0 ..< W {
                    let i = (y * W + x) * 4
                    d[x * 4] = s[i + 3].bigEndian
                    d[x * 4 + 1] = s[i].bigEndian; d[x * 4 + 2] = s[i + 1].bigEndian; d[x * 4 + 3] = s[i + 2].bigEndian
                }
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
