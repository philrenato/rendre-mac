import AppKit
import Foundation
import Metal
import WebKit
import RendreDoc
import RendreGPU
import RendreScene

/// What a feature needs from the GPU, tried on this Mac: the report says each one's result, so what stays off on a class of Mac is
/// decided from evidence.
enum Features {
    /// Seconds for the work Explodre and the Gumball do on every move: a new acceleration structure over the moved triangles
    /// (hardware ray tracing) or a new BVH (the BVH kernel's CPU build), on the heavy scene's triangles.
    static func moveCost(_ doc: RendreDocument, shared: URL, device d: MTLDevice, ray: Bool) -> [String: Any] {
        var o: [String: Any] = [:]
        do {
            var pos: [Float] = []
            for p in doc.parts where p.src == "import" { pos += p.mesh?.positions.values ?? [] }
            let n = pos.count / 9
            o["triangles"] = n
            let t0 = Date()
            _ = BVH.build(positions: pos, triangleCount: n)
            o["bvhBuildSeconds"] = Date().timeIntervalSince(t0)
            if ray {
                let ctx = try GPUContext(device: d, requireRaytracing: true)
                var flat = [Float](); flat.reserveCapacity(n * 9)
                flat = pos
                var times: [Double] = []
                for _ in 0 ..< 3 {
                    let vb = try flat.withUnsafeBytes { try ctx.makeInputBuffer(bytes: $0.baseAddress, length: n * 36, label: "positions") }
                    let t = Date()
                    _ = try buildTriangleAccel(ctx, vertices: vb, stride: 12, triangleCount: n)
                    times.append(Date().timeIntervalSince(t))
                }
                o["accelBuildSeconds"] = times
            }
            o["ok"] = true
        } catch { o["ok"] = false; o["error"] = Machine.scrub("\(error)") }
        return o
    }

    /// Paint as the kernels read it: three corners of (r, g, b, coverage) per triangle, all red.
    static func paintData(triangles n: Int) -> Data {
        var f = [Float](); f.reserveCapacity(n * 12)
        for _ in 0 ..< n * 3 { f += [1, 0, 0, 1] }
        return f.withUnsafeBytes { Data($0) }
    }

    /// Whether this kernel has the region box (a render of part of the frame): the web's BVH kernel does not.
    static func hasRegionBox(_ slots: TraceSlots?) -> Bool { slots?.buffer["regionBox"] != nil }

    /// Wriggler is a page in a web view: does this Mac's web view give it WebGL 2? Run from a thread other than the main one.
    static func webGL(seconds: Double = 25) -> [String: Any] {
        let sem = DispatchSemaphore(value: 0)
        let box = Box<[String: Any]>(["ok": false, "error": "no answer in \(Int(seconds)) s"])
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                let v = WKWebView(frame: NSRect(x: 0, y: 0, width: 200, height: 200))
                let d = Probe(box: box, sem: sem)
                v.navigationDelegate = d
                probes.append(d)
                holder.append(v)
                v.loadHTMLString("<canvas id=c></canvas>", baseURL: nil)
            }
        }
        _ = sem.wait(timeout: .now() + seconds)
        return box.get()
    }
    @MainActor private static var holder: [WKWebView] = []
    @MainActor private static var probes: [Probe] = []

    @MainActor final class Probe: NSObject, WKNavigationDelegate {
        let box: Box<[String: Any]>, sem: DispatchSemaphore
        init(box: Box<[String: Any]>, sem: DispatchSemaphore) { self.box = box; self.sem = sem }
        func webView(_ w: WKWebView, didFinish navigation: WKNavigation!) {
            let js = "(()=>{const g=document.getElementById('c').getContext('webgl2');if(!g)return 'none';const e=g.getExtension('WEBGL_debug_renderer_info');return e?g.getParameter(e.UNMASKED_RENDERER_WEBGL):'webgl2';})()"
            w.evaluateJavaScript(js) { r, e in
                if let s = r as? String { self.box.set(["ok": s != "none", "renderer": s]) } else { self.box.set(["ok": false, "error": "\(e?.localizedDescription ?? "no result")"]) }
                self.sem.signal()
            }
        }
        func webView(_ w: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { box.set(["ok": false, "error": "\(error.localizedDescription)"]); sem.signal() }
    }
}
