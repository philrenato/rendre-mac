import Foundation
import Metal
import RendreGPU

/// The hardware facts the report carries. Nothing that names a person or a machine: no user name, host name or serial number.
enum Machine {
    static func sysctlString(_ name: String) -> String? {
        var n = 0
        guard sysctlbyname(name, nil, &n, nil, 0) == 0, n > 0 else { return nil }
        var b = [CChar](repeating: 0, count: n)
        guard sysctlbyname(name, &b, &n, nil, 0) == 0 else { return nil }
        return String(decoding: b.prefix { $0 != 0 }.map(UInt8.init(bitPattern:)), as: UTF8.self)
    }

    static func sysctlInt(_ name: String) -> Int? {
        var v: Int64 = 0
        var n = MemoryLayout<Int64>.size
        guard sysctlbyname(name, &v, &n, nil, 0) == 0 else { return nil }
        return Int(v)
    }

    /// The slice of this binary that is running.
    static var slice: String {
        #if arch(x86_64)
        return "x86_64"
        #else
        return "arm64"
        #endif
    }

    static func info() -> [String: Any] {
        let v = ProcessInfo.processInfo.operatingSystemVersion
        var d: [String: Any] = [
            "model": sysctlString("hw.model") ?? "?",
            "cpu": sysctlString("machdep.cpu.brand_string") ?? sysctlString("hw.targettype") ?? "?",
            "cores": sysctlInt("hw.physicalcpu") ?? 0,
            "threads": sysctlInt("hw.logicalcpu") ?? 0,
            "memoryBytes": sysctlInt("hw.memsize") ?? 0,
            "macOS": "\(v.majorVersion).\(v.minorVersion).\(v.patchVersion)",
            "macOSBuild": sysctlString("kern.osversion") ?? "?",
            "slice": slice,
            "underRosetta": (sysctlInt("sysctl.proc_translated") ?? 0) == 1,
        ]
        if let hw = sysctlString("hw.optional.avx2_0") { d["avx2"] = hw }
        if let a = sysctlInt("hw.optional.avx2_0") { d["avx2"] = a == 1 }
        return d
    }

    /// system_profiler's display adapters, reduced to chip, memory and bus (the full record names the attached displays).
    static func displayAdapters() -> [[String: Any]] {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/sbin/system_profiler")
        p.arguments = ["SPDisplaysDataType", "-json"]
        let out = Pipe()
        p.standardOutput = out; p.standardError = Pipe()
        do { try p.run() } catch { return [["error": "\(error)"]] }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        guard let j = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let list = j["SPDisplaysDataType"] as? [[String: Any]] else { return [] }
        let keep = ["sppci_model", "spdisplays_vram", "spdisplays_vram_shared", "spdisplays_vendor", "sppci_bus", "sppci_cores",
                    "spdisplays_metal", "spdisplays_mtlgpufamilysupport", "spdisplays_device-id", "spdisplays_revision-id"]
        return list.map { e in
            var o: [String: Any] = [:]
            for k in keep { if let v = e[k] { o[k] = v } }
            return o
        }
    }

    static func device(_ d: MTLDevice, index: Int) -> [String: Any] {
        let c = GPUCapabilities(d)
        var o: [String: Any] = [
            "index": index, "name": c.name, "lowPower": c.isLowPower, "removable": c.isRemovable, "headless": c.isHeadless,
            "hasUnifiedMemory": c.hasUnifiedMemory, "supportsRaytracing": c.supportsRaytracing, "appleFamily": c.appleFamily,
            "mac2": c.mac2, "metal3": c.metal3,
            "recommendedMaxWorkingSetSize": c.recommendedMaxWorkingSetSize, "maxBufferLength": c.maxBufferLength,
            "maxThreadgroupMemoryLength": c.maxThreadgroupMemoryLength,
        ]
        var fams: [String] = []
        let all: [(MTLGPUFamily, String)] = [(.apple1, "apple1"), (.apple2, "apple2"), (.apple3, "apple3"), (.apple4, "apple4"), (.apple5, "apple5"),
                                              (.apple6, "apple6"), (.apple7, "apple7"), (.apple8, "apple8"), (.apple9, "apple9"),
                                              (.mac2, "mac2"), (.common1, "common1"), (.common2, "common2"), (.common3, "common3"), (.metal3, "metal3")]
        for (f, n) in all where d.supportsFamily(f) { fams.append(n) }
        o["families"] = fams
        o["profile"] = (c.isPortableClass ? "portable" : "native")
        o["location"] = d.location == .builtIn ? "built-in" : d.location == .slot ? "slot" : d.location == .external ? "external" : "unspecified"
        return o
    }

    /// A message with this person's name and home folder taken out.
    static func scrub(_ s: String) -> String {
        var t = s
        let home = NSHomeDirectory()
        if !home.isEmpty { t = t.replacingOccurrences(of: home, with: "~") }
        let user = NSUserName()
        if user.count > 2 { t = t.replacingOccurrences(of: user, with: "user") }
        return t
    }
}
