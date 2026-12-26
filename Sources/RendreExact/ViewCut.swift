// The view cut: an exact part's body cut again at the chord the camera asks for, by the bundle's
// viewTolerances / cutToFit (centina/exact_entry.mjs), the same code the web runs. One
// JSContext lives for the cutter's life and holds each body parsed once, by its record's hash; every call runs on
// the cutter's own serial queue.
import Foundation
import JavaScriptCore

public final class ViewCutter: @unchecked Sendable {
    /// A camera in a part's mesh space (the record's frame applied to the body): eye, focalPx = image height /
    /// (2 tan(fov/2)), near (the nearest distance a face is taken at), frustum planes (a, b, c, d), inside where
    /// a·m + d ≥ 0.
    public struct View: Sendable {
        public var frame: [Double], eye: SIMD3<Double>, focalPx: Double, near: Double, frustum: [SIMD4<Double>]
        public init(frame: [Double], eye: SIMD3<Double>, focalPx: Double, near: Double, frustum: [SIMD4<Double>]) {
            self.frame = frame; self.eye = eye; self.focalPx = focalPx; self.near = near; self.frustum = frustum
        }
    }

    /// Per face, the chord (body units) and angle (degrees) asked for; `recut` false while every face is within 2× of
    /// the cut now drawn.
    public struct Tolerance: Sendable {
        public var faceChord: [Double], faceAngle: [Double], recut: Bool, inFrame: Int, outOfFrame: [Bool] = []
    }

    /// A cut: float32 soup, Y-up, file units (the frame still to apply), per-corner exact normals.
    public struct Cut: Sendable {
        public var positions: [Float], normals: [Float], triangles: Int, faceChord: [Double], faceAngle: [Double], hash: String
    }

    public let queue = DispatchQueue(label: "rendre.viewcut", qos: .userInitiated)
    private let ctx: JSContext
    private let api: JSValue
    private var exception: String?

    public init(bundle: URL) throws {
        guard let text = try? String(contentsOf: bundle, encoding: .utf8) else { throw ExactImport.Failure.bundle("no \(bundle.lastPathComponent)") }
        guard let ctx = JSContext() else { throw ExactImport.Failure.bundle("no JavaScript context") }
        self.ctx = ctx
        ctx.evaluateScript(text + "\n;globalThis.RendreExact = RendreExact; globalThis.__bodies = new Map();", withSourceURL: bundle)
        if let e = ctx.exception { throw ExactImport.Failure.bundle(e.toString() ?? "evaluation failed") }
        guard let api = ctx.objectForKeyedSubscript("RendreExact"), api.isObject else { throw ExactImport.Failure.bundle("no RendreExact") }
        self.api = api
        ctx.exceptionHandler = { [weak self] _, e in self?.exception = e?.toString() ?? "exception" }
    }

    /// The body under `key`, parsed from `json` the first time.
    private func body(_ key: String, _ json: () -> String?) throws -> JSValue {
        let map = ctx.objectForKeyedSubscript("__bodies")!
        if map.invokeMethod("has", withArguments: [key])?.toBool() == true { return map.invokeMethod("get", withArguments: [key])! }
        guard let text = json(), let b = ctx.objectForKeyedSubscript("JSON")?.invokeMethod("parse", withArguments: [text]), exception == nil, b.isObject else {
            throw ExactImport.Failure.bundle(exception ?? "an unreadable exact body")
        }
        map.invokeMethod("set", withArguments: [key, b])
        return b
    }

    /// Bodies no longer drawn let go.
    public func keep(_ keys: Set<String>) {
        let map = ctx.objectForKeyedSubscript("__bodies")!
        let all = map.invokeMethod("keys", withArguments: []).flatMap { ctx.objectForKeyedSubscript("Array")?.invokeMethod("from", withArguments: [$0]) }?.toArray() as? [String] ?? []
        for k in all where !keys.contains(k) { map.invokeMethod("delete", withArguments: [k]) }
    }

    public func tolerances(key: String, body json: @autoclosure () -> String?, view: View, px: Double, glass: Bool, scale: Double = 1,
                           current: [Double]?) throws -> Tolerance {
        exception = nil
        let b = try body(key, json)
        let v = viewValue(view)
        let o = JSValue(newObjectIn: ctx)!
        o.setObject(px, forKeyedSubscript: "px" as NSString)
        o.setObject(glass, forKeyedSubscript: "glass" as NSString)
        o.setObject(scale, forKeyedSubscript: "scale" as NSString)
        o.setObject(key, forKeyedSubscript: "key" as NSString)
        if let current { o.setObject(current, forKeyedSubscript: "current" as NSString) }
        guard let r = api.invokeMethod("viewTolerances", withArguments: [b, v, o]), exception == nil,
              let fc = doubles(r.objectForKeyedSubscript("faceChord")), let fa = doubles(r.objectForKeyedSubscript("faceAngle")) else {
            throw ExactImport.Failure.bundle(exception ?? "viewTolerances came back unreadable")
        }
        return Tolerance(faceChord: fc, faceAngle: fa, recut: r.objectForKeyedSubscript("recut")?.toBool() ?? true,
                         inFrame: Int(r.objectForKeyedSubscript("inFrame")?.toInt32() ?? 0),
                         outOfFrame: (typedBytes(r.objectForKeyedSubscript("outOfFrame")) ?? []).map { $0 != 0 })
    }

    private func tolValue(_ t: Tolerance) -> JSValue {
        let v = JSValue(newObjectIn: ctx)!
        v.setObject(t.faceChord, forKeyedSubscript: "faceChord" as NSString)
        v.setObject(t.faceAngle, forKeyedSubscript: "faceAngle" as NSString)
        v.setObject(t.outOfFrame, forKeyedSubscript: "outOfFrame" as NSString)
        return v
    }

    /// One part's ask for `fit`: its tolerances, the triangles drawn now, and the cut drawn (nil while it is the import's).
    public struct Item {
        public var key: String, json: String, tol: Tolerance, tris: Int, drawn: (chord: [Double], angle: [Double])?
        public init(key: String, json: String, tol: Tolerance, tris: Int, drawn: (chord: [Double], angle: [Double])?) {
            self.key = key; self.json = json; self.tol = tol; self.tris = tris; self.drawn = drawn
        }
    }
    public enum Fitted { case cut(Cut), keep, refused(String) }

    /// The parts' cuts inside `room` triangles, none coarser than the import's cut (the bundle's cutToFit): a part that
    /// cannot be made finer in its share keeps what is drawn. `scale` is the worst chord against the one asked for.
    public func fit(_ items: [Item], room: Int) throws -> (cuts: [Fitted], scale: Double) {
        exception = nil
        var list: [JSValue] = []
        for it in items {
            let v = JSValue(newObjectIn: ctx)!
            v.setObject(try body(it.key) { it.json }, forKeyedSubscript: "body" as NSString)
            v.setObject(tolValue(it.tol), forKeyedSubscript: "tol" as NSString)
            v.setObject(it.tris, forKeyedSubscript: "tris" as NSString)
            if let d = it.drawn {
                let o = JSValue(newObjectIn: ctx)!
                o.setObject(d.chord, forKeyedSubscript: "faceChord" as NSString)
                o.setObject(d.angle, forKeyedSubscript: "faceAngle" as NSString)
                v.setObject(o, forKeyedSubscript: "drawn" as NSString)
            }
            list.append(v)
        }
        guard let r = api.invokeMethod("cutToFit", withArguments: [list, room]), exception == nil, let cuts = r.objectForKeyedSubscript("cuts"), cuts.isObject else {
            throw ExactImport.Failure.bundle(exception ?? "cutToFit threw")
        }
        let out: [Fitted] = items.indices.map { i in
            guard let c = cuts.objectAtIndexedSubscript(i), c.isObject else { return .refused("no answer") }
            if c.objectForKeyedSubscript("keep")?.toBool() == true { return .keep }
            do { return .cut(try read(c)) } catch { return .refused("\(error)") }
        }
        return (out, r.objectForKeyedSubscript("scale")?.toDouble() ?? 1)
    }

    public func cut(key: String, body json: @autoclosure () -> String?, tol: Tolerance, scale k: Double = 1) throws -> Cut {
        exception = nil
        let b = try body(key, json)
        guard let r = api.invokeMethod("cutAt", withArguments: [b, tolValue(tol), k]), exception == nil else {
            throw ExactImport.Failure.bundle(exception ?? "cutAt threw")
        }
        return try read(r)
    }

    private func read(_ r: JSValue) throws -> Cut {
        guard r.objectForKeyedSubscript("ok")?.toBool() == true else {
            throw ExactImport.Failure.cut(r.objectForKeyedSubscript("reason")?.toString() ?? "refused")
        }
        guard let pos: [Float] = typed(r.objectForKeyedSubscript("pos")), let nrm: [Float] = typed(r.objectForKeyedSubscript("nrm")),
              let fc: [Double] = typed(r.objectForKeyedSubscript("faceChord")), let fa: [Double] = typed(r.objectForKeyedSubscript("faceAngle")),
              pos.count == nrm.count, pos.count % 9 == 0 else {
            throw ExactImport.Failure.bundle("the view cut came back unreadable")
        }
        return Cut(positions: pos, normals: nrm, triangles: pos.count / 9, faceChord: fc, faceAngle: fa, hash: r.objectForKeyedSubscript("hash")?.toString() ?? "")
    }

    /// The body cut at one chord and angle, as the import cut it (the bundle's solveCut): the cut a saved part's
    /// record names, by its hash.
    public func solve(key: String, body json: @autoclosure () -> String?, chord: Double, angle: Double) throws -> (positions: [Float], normals: [Float], hash: String) {
        exception = nil
        let b = try body(key, json)
        guard let r = api.invokeMethod("solveCut", withArguments: [b, chord, angle]), exception == nil else {
            throw ExactImport.Failure.bundle(exception ?? "solveCut threw")
        }
        guard r.objectForKeyedSubscript("ok")?.toBool() == true else {
            throw ExactImport.Failure.cut(r.objectForKeyedSubscript("reason")?.toString() ?? "refused")
        }
        guard let pos: [Float] = typed(r.objectForKeyedSubscript("pos")), let nrm: [Float] = typed(r.objectForKeyedSubscript("nrm")),
              pos.count == nrm.count, pos.count % 9 == 0, !pos.isEmpty else {
            throw ExactImport.Failure.bundle("the cut came back unreadable")
        }
        return (pos, nrm, r.objectForKeyedSubscript("hash")?.toString() ?? "")
    }

    /// The drawn cut (faceChord, faceAngle as cut) measured from `view` in projected pixels (the bundle's measureView).
    public func measure(key: String, body json: @autoclosure () -> String?, view: View, drawn: (chord: [Double], angle: [Double])) throws
        -> (worstPx: Double, worstChord: Double, samples: Int, triangles: Int) {
        exception = nil
        let b = try body(key, json)
        let v = viewValue(view)
        let o = JSValue(newObjectIn: ctx)!
        o.setObject(key, forKeyedSubscript: "key" as NSString)
        let d = JSValue(newObjectIn: ctx)!
        d.setObject(drawn.chord, forKeyedSubscript: "faceChord" as NSString)
        d.setObject(drawn.angle, forKeyedSubscript: "faceAngle" as NSString)
        o.setObject(d, forKeyedSubscript: "drawn" as NSString)
        guard let r = api.invokeMethod("measureView", withArguments: [b, v, o]), exception == nil, r.objectForKeyedSubscript("ok")?.toBool() == true else {
            throw ExactImport.Failure.bundle(exception ?? "measureView refused")
        }
        func n(_ k: String) -> Double { r.objectForKeyedSubscript(k)?.toDouble() ?? .nan }
        return (n("worstPx"), n("worstChord"), Int(n("samples")), Int(n("triangles")))
    }

    private func viewValue(_ view: View) -> JSValue {
        let v = JSValue(newObjectIn: ctx)!
        v.setObject(view.frame, forKeyedSubscript: "frame" as NSString)
        v.setObject([view.eye.x, view.eye.y, view.eye.z], forKeyedSubscript: "eye" as NSString)
        v.setObject(view.focalPx, forKeyedSubscript: "focalPx" as NSString)
        v.setObject(view.near, forKeyedSubscript: "near" as NSString)
        v.setObject(view.frustum.map { [$0.x, $0.y, $0.z, $0.w] }, forKeyedSubscript: "frustum" as NSString)
        return v
    }

    private func doubles(_ v: JSValue?) -> [Double]? {
        if let t: [Double] = typed(v) { return t }
        return v?.toArray()?.compactMap { ($0 as? NSNumber)?.doubleValue }
    }

    private func typedBytes(_ v: JSValue?) -> [UInt8]? {
        guard let v, let o = JSValueToObject(ctx.jsGlobalContextRef, v.jsValueRef, nil),
              JSValueGetTypedArrayType(ctx.jsGlobalContextRef, v.jsValueRef, nil) == kJSTypedArrayTypeUint8Array,
              let p = JSObjectGetTypedArrayBytesPtr(ctx.jsGlobalContextRef, o, nil) else { return nil }
        return Array(UnsafeBufferPointer(start: p.assumingMemoryBound(to: UInt8.self), count: JSObjectGetTypedArrayByteLength(ctx.jsGlobalContextRef, o, nil)))
    }

    /// A Float32Array or Float64Array's elements, copied.
    private func typed<T: BinaryFloatingPoint>(_ v: JSValue?) -> [T]? {
        guard let v, let o = JSValueToObject(ctx.jsGlobalContextRef, v.jsValueRef, nil) else { return nil }
        let type = JSValueGetTypedArrayType(ctx.jsGlobalContextRef, v.jsValueRef, nil)
        let want: JSTypedArrayType = MemoryLayout<T>.size == 4 ? kJSTypedArrayTypeFloat32Array : kJSTypedArrayTypeFloat64Array
        guard type == want, let p = JSObjectGetTypedArrayBytesPtr(ctx.jsGlobalContextRef, o, nil) else { return nil }
        let n = JSObjectGetTypedArrayByteLength(ctx.jsGlobalContextRef, o, nil) / MemoryLayout<T>.size
        return Array(UnsafeBufferPointer(start: p.assumingMemoryBound(to: T.self), count: n))
    }
}
