import Foundation
import Metal

/// Compiled pipelines kept between launches, one Metal binary archive per GPU, macOS build and Rendre build.
///
/// On AMD and Intel graphics the system's own shader cache does not survive a relaunch: the path tracer compiles again,
/// for minutes. A pipeline found in the archive loads in milliseconds. A miss (a new kernel, a driver that will not take
/// the archive) compiles as before and is added, and the archive is written back after each addition.
///
/// On by default only on GPUs that are not Apple's, and never under Rosetta; RENDRE_PIPELINE_CACHE=1 turns it on anywhere
/// (gates), =0 turns it off.
public final class PipelineCache: @unchecked Sendable {
    private let device: MTLDevice
    private let url: URL
    private var archive: MTLBinaryArchive?
    private let lock = NSLock()
    /// Counts for gates and the log: pipelines served from the archive, compiled and added, and failed archive operations.
    public private(set) var hits = 0, misses = 0, failures = 0

    nonisolated(unsafe) private static var shared: [UInt64: PipelineCache] = [:]
    private static let sharedLock = NSLock()
    /// Where archives go; tests point it elsewhere.
    nonisolated(unsafe) public static var directory: URL = {
        if let d = ProcessInfo.processInfo.environment["RENDRE_PIPELINE_DIR"], !d.isEmpty { return URL(fileURLWithPath: d, isDirectory: true) }
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        return base.appendingPathComponent("Rendre/Pipelines", isDirectory: true)
    }()

    public static func enabled(for d: MTLDevice) -> Bool {
        switch ProcessInfo.processInfo.environment["RENDRE_PIPELINE_CACHE"] {
        case "1": return true
        case "0": return false
        default: return !isTranslated && (!d.supportsFamily(.apple7) || !d.hasUnifiedMemory)
        }
    }

    /// An Intel build running under Rosetta on Apple silicon: Metal's binary archives fail there (the process dies adding
    /// to one), and the Apple GPU compiles in seconds anyway, so the cache stays off.
    static let isTranslated: Bool = {
        var v: Int32 = 0
        var n = MemoryLayout<Int32>.size
        return sysctlbyname("sysctl.proc_translated", &v, &n, nil, 0) == 0 && v == 1
    }()

    /// The cache for a device, made once per process; nil where it is off.
    public static func forDevice(_ d: MTLDevice) -> PipelineCache? {
        guard enabled(for: d) else { return nil }
        sharedLock.lock(); defer { sharedLock.unlock() }
        if let c = shared[d.registryID] { return c }
        let c = PipelineCache(device: d)
        shared[d.registryID] = c
        return c
    }

    /// The file name: GPU name, macOS build and Rendre build. A new macOS or Rendre starts a new file; older ones are removed.
    static func fileName(_ d: MTLDevice) -> String {
        let os = ProcessInfo.processInfo.operatingSystemVersionString
        let app = (Bundle.main.infoDictionary?["CFBundleVersion"] as? String) ?? "dev"
        let raw = "\(d.name)-\(os)-\(app)"
        let safe = raw.map { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "." ? $0 : "_" }
        return String(safe) + ".metallib"
    }

    init(device: MTLDevice) {
        self.device = device
        let fm = FileManager.default
        try? fm.createDirectory(at: Self.directory, withIntermediateDirectories: true)
        url = Self.directory.appendingPathComponent(Self.fileName(device))
        // archives from an older macOS or Rendre build for this GPU are never read again
        let prefix = String(device.name.map { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "." ? $0 : "_" }) + "-"
        for f in (try? fm.contentsOfDirectory(atPath: Self.directory.path)) ?? []
        where f.hasPrefix(prefix) && f.hasSuffix(".metallib") && f != url.lastPathComponent {
            try? fm.removeItem(at: Self.directory.appendingPathComponent(f))
        }
        let ad = MTLBinaryArchiveDescriptor()
        if fm.fileExists(atPath: url.path) { ad.url = url }
        archive = try? device.makeBinaryArchive(descriptor: ad)
        if archive == nil, ad.url != nil {
            // an unreadable file (a driver update can do that): start empty
            try? fm.removeItem(at: url)
            archive = try? device.makeBinaryArchive(descriptor: MTLBinaryArchiveDescriptor())
        }
    }

    /// A pipeline from the archive, or compiled and added to it. Metal's binary archive is not safe to use from two
    /// threads at once, so every lookup, addition and write holds the lock; a miss compiles outside it (minutes on AMD).
    public func pipeline(_ f: MTLFunction) throws -> MTLComputePipelineState {
        lock.lock()
        if let arc = archive {
            let d = MTLComputePipelineDescriptor()
            d.computeFunction = f
            d.binaryArchives = [arc]
            if let p = try? device.makeComputePipelineState(descriptor: d, options: [.failOnBinaryArchiveMiss], reflection: nil) {
                hits += 1
                lock.unlock()
                return p
            }
        }
        lock.unlock()
        let p = try device.makeComputePipelineState(function: f)
        lock.lock(); defer { lock.unlock() }
        misses += 1
        guard let arc = archive else { return p }
        do {
            let add = MTLComputePipelineDescriptor()
            add.computeFunction = f
            try arc.addComputePipelineFunctions(descriptor: add)
            // a new file each time, renamed over the old one: the archive in memory may still read from the file it was
            // loaded from, which is therefore never written to
            let tmp = url.deletingLastPathComponent().appendingPathComponent(".\(UUID().uuidString).tmp")
            try arc.serialize(to: tmp)
            if rename(tmp.path, url.path) != 0 { try? FileManager.default.removeItem(at: tmp); failures += 1 }
        } catch {
            failures += 1
        }
        return p
    }

    /// True when the archive holds nothing yet: the first compile on this Mac is ahead.
    public var isEmpty: Bool { !FileManager.default.fileExists(atPath: url.path) }
    public var fileURL: URL { url }
}
