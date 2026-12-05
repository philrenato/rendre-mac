import COIDN
import Foundation
import Metal

public enum DenoiseError: Error, CustomStringConvertible {
    case oidn(String)
    case badSize(String)
    public var description: String {
        switch self {
        case .oidn(let m): return "OIDN: \(m)"
        case .badSize(let m): return "denoise: \(m)"
        }
    }
}

/// One OIDN Metal device, created on first use and kept for the process.
/// Device creation loads the Metal backend and compiles its kernels (~hundreds of ms),
/// so it is never paid per frame.
public final class Denoiser: @unchecked Sendable {
    /// The Metal device where OIDN has one (Apple silicon), else its CPU device.
    public static let shared: Result<Denoiser, Error> = Result { if let d = try? Denoiser() { return d }; return try Denoiser(type: OIDN_DEVICE_TYPE_CPU) }

    private let device: OIDNDevice
    private let lock = NSLock()

    public init(type: OIDNDeviceType = OIDN_DEVICE_TYPE_METAL) throws {
        guard let d = oidnNewDevice(type) else { throw DenoiseError.oidn("no device of type \(type.rawValue)") }
        oidnCommitDevice(d)
        device = d
        try check()
    }

    deinit { oidnReleaseDevice(device) }

    private func check() throws {
        var msg: UnsafePointer<CChar>?
        let err = oidnGetDeviceError(device, &msg)
        if err != OIDN_ERROR_NONE {
            throw DenoiseError.oidn(msg.map { String(cString: $0) } ?? "error \(err.rawValue)")
        }
    }

    /// RT filter, hdr=true, cleanAux=true, float3 interleaved RGB, row-major, linear radiance.
    /// `albedo` is in [0,1]. `normal` is the first-hit shading normal in [-1,1] (world or view
    /// space, any length): the native C API takes raw vectors, unlike the oidn-web GPU path,
    /// which needed n*0.5+0.5. Pass nil for either aux to run color-only (albedo is required
    /// whenever normal is given).
    public func denoise(color: [Float], albedo: [Float]?, normal: [Float]?, width: Int, height: Int) throws -> [Float] {
        let n = width * height * 3
        guard width > 0, height > 0, color.count == n else { throw DenoiseError.badSize("color \(color.count) != \(n)") }
        if let a = albedo, a.count != n { throw DenoiseError.badSize("albedo \(a.count) != \(n)") }
        if let nm = normal, nm.count != n { throw DenoiseError.badSize("normal \(nm.count) != \(n)") }
        if normal != nil && albedo == nil { throw DenoiseError.badSize("normal without albedo") }

        lock.lock(); defer { lock.unlock() }
        let bytes = n * MemoryLayout<Float>.stride
        var buffers: [OIDNBuffer] = []
        defer { buffers.forEach { oidnReleaseBuffer($0) } }
        func upload(_ a: [Float]) throws -> OIDNBuffer {
            guard let b = oidnNewBuffer(device, bytes) else { try check(); throw DenoiseError.oidn("buffer alloc") }
            buffers.append(b)
            a.withUnsafeBytes { oidnWriteBuffer(b, 0, bytes, $0.baseAddress) }
            return b
        }
        let colorBuf = try upload(color)
        let albedoBuf = try albedo.map(upload)
        let normalBuf = try normal.map(upload)
        guard let outBuf = oidnNewBuffer(device, bytes) else { try check(); throw DenoiseError.oidn("buffer alloc") }
        buffers.append(outBuf)

        guard let filter = oidnNewFilter(device, "RT") else { try check(); throw DenoiseError.oidn("filter RT") }
        defer { oidnReleaseFilter(filter) }
        let w = width, h = height
        oidnSetFilterImage(filter, "color", colorBuf, OIDN_FORMAT_FLOAT3, w, h, 0, 0, 0)
        if let b = albedoBuf { oidnSetFilterImage(filter, "albedo", b, OIDN_FORMAT_FLOAT3, w, h, 0, 0, 0) }
        if let b = normalBuf { oidnSetFilterImage(filter, "normal", b, OIDN_FORMAT_FLOAT3, w, h, 0, 0, 0) }
        oidnSetFilterImage(filter, "output", outBuf, OIDN_FORMAT_FLOAT3, w, h, 0, 0, 0)
        oidnSetFilterBool(filter, "hdr", true)
        if albedoBuf != nil { oidnSetFilterBool(filter, "cleanAux", true) }
        oidnCommitFilter(filter)
        try check()
        oidnExecuteFilter(filter)
        try check()

        var out = [Float](repeating: 0, count: n)
        out.withUnsafeMutableBytes { oidnReadBuffer(outBuf, 0, bytes, $0.baseAddress) }
        try check()
        return out
    }
}

/// Denoises with the shared Metal device. See `Denoiser.denoise` for the input conventions.
public func denoise(color: [Float], albedo: [Float]?, normal: [Float]?, width: Int, height: Int) throws -> [Float] {
    try Denoiser.shared.get().denoise(color: color, albedo: albedo, normal: normal, width: width, height: height)
}

/// OIDN on the caller's Metal command queue, reading and writing the caller's MTLBuffers in place (no copies).
/// Images are float3 at a pixel stride (16 B reads the rgb of a float4 buffer). `normal` is in [-1,1]: the
/// native API transforms it to the network's n*0.5+0.5 itself.
public final class MetalDenoiser: @unchecked Sendable {
    private let device: OIDNDevice
    private let lock = NSLock()
    /// No Metal device (an Intel Mac): OIDN's CPU device reads and writes the same buffers through their CPU addresses.
    public let usesCPU: Bool

    public init(queue: MTLCommandQueue) throws {
        let qs: [MTLCommandQueue_id?] = [queue]
        if let d = qs.withUnsafeBufferPointer({ oidnNewMetalDevice($0.baseAddress, 1) }) {
            oidnCommitDevice(d)
            device = d
            usesCPU = false
        } else {
            guard let d = oidnNewDevice(OIDN_DEVICE_TYPE_CPU) else { throw DenoiseError.oidn("no Metal device on the queue, and no CPU device") }
            oidnCommitDevice(d)
            device = d
            usesCPU = true
        }
        try check()
    }

    deinit { oidnReleaseDevice(device) }

    private func check() throws {
        var msg: UnsafePointer<CChar>?
        let err = oidnGetDeviceError(device, &msg)
        if err != OIDN_ERROR_NONE { throw DenoiseError.oidn(msg.map { String(cString: $0) } ?? "error \(err.rawValue)") }
    }

    /// The RT filter's tiling constraints: band offsets and sizes that are multiples of `alignment`, overlapping
    /// by `overlap` pixels, denoise as the whole image would.
    public func tiling() throws -> (alignment: Int, overlap: Int) {
        // the filter reports them once committed on images; 16 × 16 stand-ins with the same inputs as a still
        guard let f = oidnNewFilter(device, "RT") else { try check(); throw DenoiseError.oidn("filter RT") }
        defer { oidnReleaseFilter(f) }
        guard let buf = oidnNewBuffer(device, 16 * 16 * 12) else { try check(); throw DenoiseError.oidn("buffer alloc") }
        defer { oidnReleaseBuffer(buf) }
        for name in ["color", "albedo", "normal", "output"] { oidnSetFilterImage(f, name, buf, OIDN_FORMAT_FLOAT3, 16, 16, 0, 0, 0) }
        oidnSetFilterBool(f, "hdr", true)
        oidnSetFilterBool(f, "cleanAux", true)
        oidnCommitFilter(f)
        try check()
        return (Int(oidnGetFilterInt(f, "tileAlignment")), Int(oidnGetFilterInt(f, "tileOverlap")))
    }

    /// Denoises `width` × `height` pixels. `inputScale` multiplies color before the network (the output keeps the
    /// input's scale), so an accumulation sum is passed with 1 / samples.
    public func denoise(color: MTLBuffer, albedo: MTLBuffer?, normal: MTLBuffer?, output: MTLBuffer,
                        width: Int, height: Int, pixelStride: Int, inputScale: Float, maxMemoryMB: Int) throws {
        lock.lock(); defer { lock.unlock() }
        var held: [OIDNBuffer] = []
        defer { held.forEach { oidnReleaseBuffer($0) } }
        func wrap(_ b: MTLBuffer) throws -> OIDNBuffer {
            let made = usesCPU ? (b.storageMode == .private ? nil : oidnNewSharedBuffer(device, b.contents(), b.length)) : oidnNewSharedBufferFromMetal(device, b)
            guard let o = made else {
                try check(); throw DenoiseError.oidn("shared buffer")
            }
            held.append(o)
            return o
        }
        guard let filter = oidnNewFilter(device, "RT") else { try check(); throw DenoiseError.oidn("filter RT") }
        defer { oidnReleaseFilter(filter) }
        let row = width * pixelStride
        oidnSetFilterImage(filter, "color", try wrap(color), OIDN_FORMAT_FLOAT3, width, height, 0, pixelStride, row)
        if let a = albedo { oidnSetFilterImage(filter, "albedo", try wrap(a), OIDN_FORMAT_FLOAT3, width, height, 0, pixelStride, row) }
        if let n = normal { oidnSetFilterImage(filter, "normal", try wrap(n), OIDN_FORMAT_FLOAT3, width, height, 0, pixelStride, row) }
        oidnSetFilterImage(filter, "output", try wrap(output), OIDN_FORMAT_FLOAT3, width, height, 0, pixelStride, row)
        oidnSetFilterBool(filter, "hdr", true)
        if albedo != nil { oidnSetFilterBool(filter, "cleanAux", true) }
        oidnSetFilterFloat(filter, "inputScale", inputScale)
        oidnSetFilterInt(filter, "maxMemoryMB", Int32(maxMemoryMB))   // above it the filter tiles internally
        oidnCommitFilter(filter)
        try check()
        oidnExecuteFilter(filter)
        try check()
    }
}
