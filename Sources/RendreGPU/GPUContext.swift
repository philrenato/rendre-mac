import Foundation
import Metal

public enum GPUError: Error, CustomStringConvertible {
    case noDevice
    case noRaytracing(String)
    case noQueue
    case compile(String)
    case missingFunction(String)
    case allocation(String)
    case commandBuffer(String)

    public var description: String {
        switch self {
        case .noDevice: return "no Metal device"
        case .noRaytracing(let n): return "\(n) does not support ray tracing"
        case .noQueue: return "could not create a command queue"
        case .compile(let m): return "MSL compile failed:\n\(m)"
        case .missingFunction(let n): return "no function named \(n) in the library"
        case .allocation(let m): return "allocation failed: \(m)"
        case .commandBuffer(let m): return "command buffer failed: \(m)"
        }
    }
}

/// The floating-point mode a kernel compiles under. macOS 15 has three (MTLMathMode); macOS 14 only fast-math on or off,
/// so there `.relaxed` and `.safe` both compile with fast math off (IEEE results, a little slower).
public enum KernelMath: Sendable {
    case safe, relaxed, fast
    public var name: String { switch self { case .safe: return "safe"; case .relaxed: return "relaxed"; case .fast: return "fast" } }
    public func apply(to o: MTLCompileOptions) {
        if #available(macOS 15, *) {
            switch self { case .safe: o.mathMode = .safe; case .relaxed: o.mathMode = .relaxed; case .fast: o.mathMode = .fast }
        } else {
            o.fastMathEnabled = self == .fast
        }
    }
}

/// What a Metal device can do, as the renderer decides on it and as the Intel check reports it.
public struct GPUCapabilities: Codable, Sendable {
    public var name: String
    public var isLowPower: Bool, isRemovable: Bool, isHeadless: Bool
    public var hasUnifiedMemory: Bool, supportsRaytracing: Bool
    /// supportsFamily(.apple1): an Apple-designed GPU, the family the native kernels were tuned on.
    public var appleFamily: Bool
    public var mac2: Bool, metal3: Bool
    public var recommendedMaxWorkingSetSize: UInt64, maxBufferLength: UInt64
    public var maxThreadgroupMemoryLength: Int
    public var registryID: UInt64

    public init(_ d: MTLDevice) {
        name = d.name
        isLowPower = d.isLowPower; isRemovable = d.isRemovable; isHeadless = d.isHeadless
        hasUnifiedMemory = d.hasUnifiedMemory; supportsRaytracing = d.supportsRaytracing
        appleFamily = d.supportsFamily(.apple1)
        mac2 = d.supportsFamily(.mac2); metal3 = d.supportsFamily(.metal3)
        recommendedMaxWorkingSetSize = d.recommendedMaxWorkingSetSize; maxBufferLength = UInt64(d.maxBufferLength)
        maxThreadgroupMemoryLength = d.maxThreadgroupMemoryLength
        registryID = d.registryID
    }

    /// A GPU with its own memory or from another maker: the compile-safe settings and private buffers apply.
    public var isPortableClass: Bool { !hasUnifiedMemory || !appleFamily }
}

/// How a kernel is compiled. The native form (Apple GPUs) takes the compiler's defaults; the portable form (any other GPU)
/// asks for size-optimized code, which AMD and Intel compilers take far less time over on a kernel this large.
public struct CompileProfile: Sendable {
    public var math: KernelMath = .relaxed
    public var sizeOptimized = false
    public init(math: KernelMath = .relaxed, sizeOptimized: Bool = false) { self.math = math; self.sizeOptimized = sizeOptimized }
    public static let native = CompileProfile()
    public static let portable = CompileProfile(sizeOptimized: true)
}

/// Settings read from the environment that force the portable paths on a GPU that would not need them, so this Mac's
/// Apple GPU exercises them: RENDRE_FORCE_PORTABLE=1 (the portable compile profile), RENDRE_FORCE_DISCRETE=1 (buffers and
/// textures in private storage filled by blits, as a GPU with its own memory needs), RENDRE_NO_RT=1 (no hardware ray tracing).
public enum GPUOverrides {
    public static func flag(_ n: String) -> Bool { ProcessInfo.processInfo.environment[n] == "1" }
    public static var portable: Bool { flag("RENDRE_FORCE_PORTABLE") }
    public static var discrete: Bool { flag("RENDRE_FORCE_DISCRETE") }
    public static var noRT: Bool { flag("RENDRE_NO_RT") }
}

/// Where data lives on a device: shared (one memory) on Apple silicon, private with staged copies on a GPU with its own memory.
public enum GPUStorage {
    nonisolated(unsafe) private static var queues: [UInt64: MTLCommandQueue] = [:]
    private static let lock = NSLock()

    public static func isPrivate(_ dev: MTLDevice) -> Bool { !dev.hasUnifiedMemory || GPUOverrides.discrete }
    /// The storage mode of a texture the CPU fills and the GPU reads (or draws into and the CPU reads back through `read`).
    public static func textureMode(_ dev: MTLDevice) -> MTLStorageMode { isPrivate(dev) ? .private : .shared }

    /// One queue per device for the staged copies below.
    public static func queue(_ dev: MTLDevice) -> MTLCommandQueue {
        lock.lock(); defer { lock.unlock() }
        if let q = queues[dev.registryID] { return q }
        let q = dev.makeCommandQueue()!
        queues[dev.registryID] = q
        return q
    }

    private static func blit(_ dev: MTLDevice, _ label: String, _ encode: (MTLBlitCommandEncoder) -> Void) throws {
        guard let cb = queue(dev).makeCommandBuffer(), let e = cb.makeBlitCommandEncoder() else { throw GPUError.commandBuffer("\(label): no blit encoder") }
        cb.label = label
        encode(e)
        e.endEncoding()
        cb.commit(); cb.waitUntilCompleted()
        if let err = cb.error { throw GPUError.commandBuffer("\(label): \(err)") }
    }

    /// Writes one level and slice of `t`: replace(region:) in shared storage, else a blit from a staging buffer.
    public static func write(_ t: MTLTexture, region: MTLRegion, level: Int, slice: Int, bytes: UnsafeRawPointer, bytesPerRow: Int, bytesPerImage: Int) throws {
        if t.storageMode != .private {
            t.replace(region: region, mipmapLevel: level, slice: slice, withBytes: bytes, bytesPerRow: bytesPerRow, bytesPerImage: bytesPerImage)
            return
        }
        let total = bytesPerImage * region.size.depth
        guard let stage = t.device.makeBuffer(bytes: bytes, length: max(total, 16), options: .storageModeShared) else { throw GPUError.allocation("texture staging \(total) B") }
        try blit(t.device, "texture write") { e in
            e.copy(from: stage, sourceOffset: 0, sourceBytesPerRow: bytesPerRow, sourceBytesPerImage: bytesPerImage, sourceSize: region.size,
                   to: t, destinationSlice: slice, destinationLevel: level, destinationOrigin: region.origin)
        }
    }

    /// Bytes of a texture region (level 0, slice 0): getBytes in shared storage, else a blit into a shared buffer. Waits for the GPU's writes
    /// only through the caller (the command buffer that drew it has completed).
    public static func read(_ t: MTLTexture, region: MTLRegion, into out: UnsafeMutableRawPointer, bytesPerRow: Int) throws {
        if t.storageMode != .private {
            t.getBytes(out, bytesPerRow: bytesPerRow, from: region, mipmapLevel: 0)
            return
        }
        let total = bytesPerRow * region.size.height * region.size.depth
        guard let stage = t.device.makeBuffer(length: max(total, 16), options: .storageModeShared) else { throw GPUError.allocation("texture readback \(total) B") }
        try blit(t.device, "texture read") { e in
            e.copy(from: t, sourceSlice: 0, sourceLevel: 0, sourceOrigin: region.origin, sourceSize: region.size,
                   to: stage, destinationOffset: 0, destinationBytesPerRow: bytesPerRow, destinationBytesPerImage: bytesPerRow * region.size.height)
        }
        memcpy(out, stage.contents(), total)
    }
}

/// One Metal device and queue. Libraries compile at runtime from MSL source; there is no
/// offline metallib because the Command Line Tools ship no `metal` compiler.
public final class GPUContext: @unchecked Sendable {
    public let device: MTLDevice
    public let queue: MTLCommandQueue
    public let caps: GPUCapabilities
    public var profile: CompileProfile
    /// The hardware intersector is usable on this device (and not switched off).
    public var rayTracingAvailable: Bool { caps.supportsRaytracing && !GPUOverrides.noRT }
    /// Large buffers and textures live in private storage, filled by blits: a GPU with its own memory, or forced.
    public let privateStorage: Bool

    /// The GPU the app draws with: an Apple GPU, else a discrete one over the integrated one, else the system's default.
    public static func preferredDevice() -> MTLDevice? {
        let all = MTLCopyAllDevices().filter { !$0.isHeadless }
        if let i = ProcessInfo.processInfo.environment["RENDRE_GPU"].flatMap({ Int($0) }), all.indices.contains(i) { return all[i] }
        if let a = all.first(where: { $0.supportsFamily(.apple1) }) { return a }
        if let d = all.first(where: { !$0.isLowPower && !$0.isRemovable }) { return d }
        return all.first ?? MTLCreateSystemDefaultDevice()
    }

    public convenience init() throws { try self.init(device: nil, requireRaytracing: true) }

    /// `requireRaytracing` false lets a device without it through (the BVH kernel runs there).
    public init(device given: MTLDevice?, requireRaytracing: Bool, profile: CompileProfile? = nil) throws {
        guard let d = given ?? Self.preferredDevice() else { throw GPUError.noDevice }
        if requireRaytracing { guard d.supportsRaytracing else { throw GPUError.noRaytracing(d.name) } }
        guard let q = d.makeCommandQueue() else { throw GPUError.noQueue }
        device = d
        queue = q
        caps = GPUCapabilities(d)
        privateStorage = !d.hasUnifiedMemory || GPUOverrides.discrete
        var p = profile ?? ((caps.isPortableClass || GPUOverrides.portable) ? .portable : .native)
        if GPUOverrides.portable && profile == nil { p = .portable }
        self.profile = p
    }

    /// Compiles MSL source. The error carries the compiler's own log with line numbers.
    /// A GPU without Metal 3 compiles at language 2.4; a compile that fails at 3.1 is tried once at 2.4.
    public func makeLibrary(source: String, label: String = "runtime") throws -> MTLLibrary {
        var versions: [MTLLanguageVersion] = caps.metal3 ? [.version3_1, .version2_4] : [.version2_4]
        var lastError: NSError?
        while let v = versions.first {
            versions.removeFirst()
            let opts = MTLCompileOptions()
            opts.languageVersion = v
            // Relaxed matches Chrome's compile of the same kernels: 99.9% of pixels bit-equal, vs 2,037 of 64,000 off under .safe.
            profile.math.apply(to: opts)
            if profile.sizeOptimized { opts.optimizationLevel = .size }
            do {
                let lib = try device.makeLibrary(source: source, options: opts)
                lib.label = label
                return lib
            } catch let e as NSError { lastError = e }
        }
        let e = lastError!
        let log = (e.userInfo[NSLocalizedDescriptionKey] as? String) ?? e.localizedDescription
        throw GPUError.compile("[\(label)] " + log)
    }

    public func makePipeline(_ library: MTLLibrary, function name: String) throws -> MTLComputePipelineState {
        guard let f = library.makeFunction(name: name) else { throw GPUError.missingFunction(name) }
        do {
            if let cache = PipelineCache.forDevice(device) { return try cache.pipeline(f) }
            return try device.makeComputePipelineState(function: f)
        }
        catch { throw GPUError.compile("pipeline \(name): \(error)") }
    }

    /// The storage mode for a texture the CPU fills and the GPU only reads: shared where memory is unified, else private.
    public var textureStorage: MTLStorageMode { privateStorage ? .private : .shared }

    /// Writes one slice and level of a texture made with `textureStorage`.
    public func write(_ t: MTLTexture, region: MTLRegion, level: Int, slice: Int, bytes: UnsafeRawPointer, bytesPerRow: Int, bytesPerImage: Int) throws {
        try GPUStorage.write(t, region: region, level: level, slice: slice, bytes: bytes, bytesPerRow: bytesPerRow, bytesPerImage: bytesPerImage)
    }

    /// One buffer past the GPU's own limit is refused in words: the largest the device holds, and its working set.
    public func checkFits(_ bytes: Int, label: String) throws {
        let gb = { (b: UInt64) in String(format: "%.1f", Double(b) / 1e9) }
        if bytes > device.maxBufferLength {
            throw GPUError.allocation("\(label) needs \(gb(UInt64(bytes))) GB in one buffer; the largest this GPU allows is \(gb(UInt64(device.maxBufferLength))) GB")
        }
        if privateStorage, UInt64(bytes) > device.recommendedMaxWorkingSetSize {
            throw GPUError.allocation("\(label) needs \(gb(UInt64(bytes))) GB; this GPU holds \(gb(device.recommendedMaxWorkingSetSize)) GB")
        }
    }

    /// Bytes at `p` as a buffer the GPU reads: shared storage, or (private storage) a private buffer filled by blits through
    /// a staging buffer of at most 128 MiB, so a multi-gigabyte scene is never held twice.
    public func makeInputBuffer(bytes p: UnsafeRawPointer?, length n: Int, label: String? = nil) throws -> MTLBuffer {
        let len = max(n, 16)
        try checkFits(len, label: label ?? "buffer")
        if !privateStorage {
            guard let b = mallocBuffer(device, length: len) else { throw GPUError.allocation("\(label ?? "buffer") \(n) B") }
            if let p, n > 0 { memcpy(b.contents(), p, n) }
            if n < 16 { memset(b.contents() + n, 0, 16 - n) }
            return b
        }
        guard let dst = device.makeBuffer(length: len, options: .storageModePrivate) else { throw GPUError.allocation("\(label ?? "buffer") \(n) B in private storage") }
        let chunk = min(len, 128 << 20)
        guard let stage = device.makeBuffer(length: chunk, options: .storageModeShared) else { throw GPUError.allocation("staging \(chunk) B") }
        var off = 0
        while off < len {
            let m = min(chunk, len - off)
            let have = max(0, min(m, n - off))
            if have > 0, let p { memcpy(stage.contents(), p + off, have) }
            if have < m { memset(stage.contents() + have, 0, m - have) }
            try run("upload") { cb in
                guard let e = cb.makeBlitCommandEncoder() else { throw GPUError.commandBuffer("blit encoder") }
                e.copy(from: stage, sourceOffset: 0, to: dst, destinationOffset: off, size: m)
                e.endEncoding()
            }
            off += m
        }
        return dst
    }

    /// A zeroed buffer the GPU writes and the CPU reads back through `readback`: shared on unified memory, else private.
    public func makeTarget(length n: Int, label: String) throws -> MTLBuffer {
        try checkFits(n, label: label)
        if !privateStorage {
            guard let b = device.makeBuffer(length: n, options: .storageModeShared) else { throw GPUError.allocation(label) }
            memset(b.contents(), 0, n)
            return b
        }
        guard let b = device.makeBuffer(length: n, options: .storageModePrivate) else { throw GPUError.allocation("\(label) \(n) B in private storage") }
        try clear(b)
        return b
    }

    /// Zeroes a target made by makeTarget.
    public func clear(_ b: MTLBuffer) throws {
        if !privateStorage { memset(b.contents(), 0, b.length); return }
        try run("clear") { cb in
            guard let e = cb.makeBlitCommandEncoder() else { throw GPUError.commandBuffer("blit encoder") }
            e.fill(buffer: b, range: 0 ..< b.length, value: 0)
            e.endEncoding()
        }
    }

    /// `n` bytes of a target from `offset`, as a copy the CPU can read.
    public func readback(_ b: MTLBuffer, offset: Int = 0, length n: Int) throws -> Data {
        if !privateStorage { return Data(bytes: b.contents() + offset, count: n) }
        guard let stage = device.makeBuffer(length: max(n, 16), options: .storageModeShared) else { throw GPUError.allocation("readback \(n) B") }
        try run("readback") { cb in
            guard let e = cb.makeBlitCommandEncoder() else { throw GPUError.commandBuffer("blit encoder") }
            e.copy(from: b, sourceOffset: offset, to: stage, destinationOffset: 0, size: n)
            e.endEncoding()
        }
        return Data(bytes: stage.contents(), count: n)
    }

    /// Commits a command buffer filled by `encode`, waits, and surfaces its error.
    /// Returns the GPU time in seconds (gpuEndTime − gpuStartTime).
    @discardableResult
    public func run(_ label: String = "cb", _ encode: (MTLCommandBuffer) throws -> Void) throws -> Double {
        guard let cb = queue.makeCommandBuffer() else { throw GPUError.commandBuffer("makeCommandBuffer") }
        cb.label = label
        try encode(cb)
        cb.commit()
        cb.waitUntilCompleted()
        if let e = cb.error { throw GPUError.commandBuffer("\(label): \(e)") }
        return cb.gpuEndTime - cb.gpuStartTime
    }
}

/// Memory the process holds as the kernel counts it (task_info phys_footprint); includes
/// shared-storage Metal buffers, which live in the same unified pool.
public func processFootprintBytes() -> UInt64 {
    var info = task_vm_info_data_t()
    var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
    let kr = withUnsafeMutablePointer(to: &info) {
        $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
            task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
        }
    }
    return kr == KERN_SUCCESS ? UInt64(info.phys_footprint) : 0
}
