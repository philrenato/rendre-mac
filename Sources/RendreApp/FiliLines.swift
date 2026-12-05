import Foundation
import Metal
import simd
import RendreGPU
import RendreScene

/// The Filigrana cage's edges drawn over a presented image (rendre.html rtFiliDrawLines / RT_FILI_WGSL): one instanced quad
/// per segment (Filigrana.segFloats), flat strokes composited premultiplied source-over, each fragment kept only where no
/// traced surface (triangles and stones; not the floor, hidden parts or the membrane) stands in front of its world point.
/// Stems (class 4) are 1 px of the viewport in lineCool at 38%. Every stroke's alpha is multiplied by the cage's opacity.
final class FiliLines: @unchecked Sendable {
    let segments: [Float]
    var count: Int { segments.count / Filigrana.segFloats }
    let hot: SIMD3<Float>, cool: SIMD3<Float>
    let crease: Bool
    let dash: Float, lineWidthPx: Float
    /// settings.opacity (spec 115 §3.2): the strokes' alpha scale.
    let opacity: Float
    /// The membrane's parts, [lo, hi): never an occluder.
    let membrane: (lo: Int, hi: Int)
    private var buffer: MTLBuffer?
    private let lock = NSLock()

    init?(_ f: Filigrana, membraneParts: Range<Int>) {
        let s = f.lineSegments()
        guard !s.isEmpty else { return nil }
        segments = s
        let h = Filigrana.hexLinear(f.palette["lineHot"]), c = Filigrana.hexLinear(f.palette["lineCool"])
        hot = SIMD3(Float(h[0]), Float(h[1]), Float(h[2])); cool = SIMD3(Float(c[0]), Float(c[1]), Float(c[2]))
        crease = f.settings.creaseDashes
        dash = Float(f.settings.dash != 0 ? f.settings.dash : 1)
        lineWidthPx = Float(f.settings.lineWidthPx != 0 ? f.settings.lineWidthPx : 1.4)
        opacity = Float(f.settings.opacity)
        membrane = (membraneParts.lowerBound, membraneParts.upperBound)
    }

    /// The camera a frame is traced with, unshifted: position, basis and vertical half-extent at unit depth.
    struct Camera {
        var position: SIMD3<Float>, right: SIMD3<Float>, up: SIMD3<Float>, forward: SIMD3<Float>
        var tanFov: Float
        /// From the trace uniform words (u[0…14]); exact for a frame whose forward is not shifted.
        init(uniform u: [UInt32]) {
            func f(_ i: Int) -> Float { Float(bitPattern: u[i]) }
            position = SIMD3(f(0), f(1), f(2)); tanFov = f(3)
            right = SIMD3(f(4), f(5), f(6)); up = SIMD3(f(8), f(9), f(10)); forward = SIMD3(f(12), f(13), f(14))
        }
        init(position: SIMD3<Float>, right: SIMD3<Float>, up: SIMD3<Float>, forward: SIMD3<Float>, tanFov: Float) {
            self.position = position; self.right = right; self.up = up; self.forward = forward; self.tanFov = tanFov
        }
    }

    /// Draws into an open render pass whose target is rows [bandY0, bandY0 + bandH) of a W × H image. `scale`: image pixels
    /// per viewport point (the stroke's width is lineWidthPx viewport points).
    /// `accel`, `subAccels` and `partMats` stand in for the scene's own (a still keeps those it began with).
    func encode(_ enc: MTLRenderCommandEncoder, pipeline: MTLRenderPipelineState, scene: GPUScene, camera c: Camera,
                width W: Int, height H: Int, bandY0: Int = 0, bandHeight: Int? = nil, scale: Float,
                accel: MTLAccelerationStructure? = nil, subAccels: [MTLAccelerationStructure]? = nil, partMats: MTLBuffer? = nil) {
        guard count > 0 else { return }
        lock.lock()
        if buffer == nil { buffer = segments.withUnsafeBytes { scene.kernels.ctx.device.makeBuffer(bytes: $0.baseAddress!, length: $0.count, options: .storageModeShared) } }
        let vb = buffer
        lock.unlock()
        guard let vb, let parts = scene.buf["leanParts"], let pm = partMats ?? scene.buf["partMats"], let sb = scene.buf["sphBuf"] else { return }
        let tri = accel ?? scene.accel!, subs = subAccels ?? scene.subAccels
        let widthPx = lineWidthPx * scale
        let pxWorld = 2 * c.tanFov / Float(H)
        let u: [Float] = [
            c.position.x, c.position.y, c.position.z, c.tanFov,
            c.right.x, c.right.y, c.right.z, Float(W) / Float(H),
            c.up.x, c.up.y, c.up.z, widthPx,
            c.forward.x, c.forward.y, c.forward.z, dash,
            hot.x, hot.y, hot.z, crease ? 1 : 0,
            cool.x, cool.y, cool.z, scale,
            Float(W), Float(H), pxWorld * max(3, widthPx * 1.5), 0.004,
            Float(bandY0), Float(bandHeight ?? H), Float(membrane.lo), Float(membrane.hi),
            opacity, 0, 0, 0]
        enc.setRenderPipelineState(pipeline)
        u.withUnsafeBytes { enc.setVertexBytes($0.baseAddress!, length: $0.count, index: 0); enc.setFragmentBytes($0.baseAddress!, length: $0.count, index: 0) }
        enc.setVertexBuffer(vb, offset: 0, index: 1)
        enc.setFragmentAccelerationStructure(tri, bufferIndex: 1)
        enc.setFragmentAccelerationStructure(scene.sphAccel, bufferIndex: 2)
        enc.setFragmentBuffer(sb, offset: 0, index: 3)
        enc.setFragmentBuffer(parts, offset: 0, index: 4)
        enc.setFragmentBuffer(pm, offset: 0, index: 5)
        var nR = UInt32((scene.logical["leanParts"] ?? 16) / 16), bits = scene.sphereCount > 0 ? UInt32(1) : 0
        enc.setFragmentBytes(&nR, length: 4, index: 6)
        enc.setFragmentBytes(&bits, length: 4, index: 7)
        enc.useResource(tri, usage: .read, stages: .fragment)
        for a in subs { enc.useResource(a, usage: .read, stages: .fragment) }
        enc.useResource(scene.sphAccel, usage: .read, stages: .fragment)
        enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6, instanceCount: count)
    }

    static func pipeline(_ dev: MTLDevice, format: MTLPixelFormat, instanced: Bool) throws -> MTLRenderPipelineState {
        let o = MTLCompileOptions(); KernelMath.relaxed.apply(to: o)
        let red = Document.mutated("filiLinesNoDepth") ? "#define FILI_NO_DEPTH 1\n" : ""
        let lib = try dev.makeLibrary(source: red + (instanced ? "#define LEAN_INSTANCED 1\n" : "") + msl, options: o)
        let pd = MTLRenderPipelineDescriptor()
        pd.vertexFunction = lib.makeFunction(name: "filiV"); pd.fragmentFunction = lib.makeFunction(name: "filiF")
        let a = pd.colorAttachments[0]!
        a.pixelFormat = format
        a.isBlendingEnabled = true
        a.rgbBlendOperation = .add; a.alphaBlendOperation = .add
        a.sourceRGBBlendFactor = .one; a.sourceAlphaBlendFactor = .one
        a.destinationRGBBlendFactor = .oneMinusSourceAlpha; a.destinationAlphaBlendFactor = .oneMinusSourceAlpha
        return try dev.makeRenderPipelineState(descriptor: pd)
    }

    static let msl = """
    #include <metal_stdlib>
    #include <metal_raytracing>
    using namespace metal;
    #ifdef LEAN_INSTANCED
    #define TRI_AS raytracing::instance_acceleration_structure
    #define TRI_TAGS raytracing::triangle_data, raytracing::instancing
    #define CAND_ID(q) ((q).get_candidate_user_instance_id() + (q).get_candidate_primitive_id())
    #else
    #define TRI_AS raytracing::primitive_acceleration_structure
    #define TRI_TAGS raytracing::triangle_data
    #define CAND_ID(q) ((q).get_candidate_primitive_id())
    #endif
    struct FU { float4 cam, right, up, fwd, hot, cool, vp, band, ex; };
    struct VO {
        float4 pos [[position]];
        float along; float side; float segPx;
        float2 heat [[flat]]; float2 arc [[flat]]; float3 misc [[flat]];
        float3 wa [[flat]]; float3 wb [[flat]]; float2 z [[flat]];
    };
    // a world point to pixels about the image centre (y up), through the tracer's primary-ray camera
    static float3 proj(constant FU& fu, float3 p) {
        float3 d = p - fu.cam.xyz; float z = dot(d, fu.fwd.xyz);
        float x = dot(d, fu.right.xyz) / (z * fu.cam.w * fu.right.w);
        float y = dot(d, fu.up.xyz) / (z * fu.cam.w);
        return float3(x * 0.5 * fu.vp.x, y * 0.5 * fu.vp.y, z);
    }
    static float halfWidth(constant FU& fu, float h, float cls) {
        return cls > 3.5 ? 0.5 * fu.cool.w : 0.5 * fu.up.w * (1.0 + 0.45 * h);
    }
    vertex VO filiV(uint vi [[vertex_id]], uint ii [[instance_id]], constant FU& fu [[buffer(0)]], device const float* seg [[buffer(1)]]) {
        const float2 corners[6] = { float2(0.0, -1.0), float2(1.0, -1.0), float2(1.0, 1.0), float2(0.0, -1.0), float2(1.0, 1.0), float2(0.0, 1.0) };
        float2 corner = corners[vi];
        device const float* s = seg + ii * 13u;
        float3 a = float3(s[0], s[1], s[2]), b = float3(s[3], s[4], s[5]);
        VO o;
        o.heat = float2(s[6], s[7]); o.arc = float2(s[8], s[9]); o.misc = float3(s[10], s[11], s[12]); o.wa = a; o.wb = b;
        float3 A = proj(fu, a), B = proj(fu, b);
        o.z = float2(A.z, B.z); o.along = 0.0; o.side = 0.0; o.segPx = 0.0;
        if (A.z <= 1e-5 || B.z <= 1e-5) { o.pos = float4(2.0, 2.0, 2.0, 1.0); return o; }
        float2 d = B.xy - A.xy; float len = length(d);
        float2 t = len > 1e-6 ? d / len : float2(1.0, 0.0); float2 n = float2(-t.y, t.x);
        float hw = halfWidth(fu, max(o.heat.x, o.heat.y), o.misc.y) + 1.0;
        float x = corner.x;
        float2 p = mix(A.xy, B.xy, x) + t * (x * 2.0 - 1.0) * hw + n * corner.y * hw;
        o.along = x * len + (x * 2.0 - 1.0) * hw; o.side = corner.y * hw; o.segPx = len;
        // the band's own rows: image row (from the top) 0.5 H - p.y, band row that less band.x
        float row = 0.5 * fu.vp.y - p.y - fu.band.x;
        o.pos = float4(p.x / (0.5 * fu.vp.x), 1.0 - 2.0 * row / fu.band.y, 0.5, 1.0);
        return o;
    }
    static uint partOf(uint t, device const uint4* parts, uint nR) {
        uint lo = 0u, hi = nR - 1u;
        while (lo < hi) { uint mid = (lo + hi + 1u) >> 1u; if (parts[mid].x <= t) { lo = mid; } else { hi = mid - 1u; } }
        return parts[lo].y & 1073741823u;
    }
    // the nearest traced surface along a camera ray: triangles and spheres; hidden parts and the membrane left out
    static float nearest(constant FU& fu, float3 ro, float3 rd, float tMax, TRI_AS tri, raytracing::primitive_acceleration_structure sph,
                         device const float4* sphBuf, device const uint4* parts, device const uint* partMats, uint nR, uint hasSph) {
        float tBest = tMax;
    #ifdef FILI_NO_DEPTH
        return tMax;
    #endif
        raytracing::ray r(ro, rd, 0.0001, tMax);
        raytracing::intersection_params p;
        p.assume_geometry_type(raytracing::geometry_type::triangle);
    #ifdef LEAN_INSTANCED
        p.assume_identity_transforms(true);
    #endif
        p.force_opacity(raytracing::forced_opacity::non_opaque);
        p.accept_any_intersection(false);
        raytracing::intersection_query<TRI_TAGS> q(r, tri, p);
        while (q.next()) {
            uint mp = partOf(CAND_ID(q), parts, nR);
            if ((partMats[mp] & 2147483648u) != 0u || (float(mp) >= fu.band.z && float(mp) < fu.band.w)) { continue; }
            q.commit_triangle_intersection();
        }
        if (q.get_committed_intersection_type() == raytracing::intersection_type::triangle) { tBest = q.get_committed_distance(); }
        if (hasSph == 0u) { return tBest; }
        raytracing::ray rs(ro, rd, 0.0, tBest);
        raytracing::intersection_params ps;
        ps.assume_geometry_type(raytracing::geometry_type::bounding_box);
        ps.accept_any_intersection(false);
        raytracing::intersection_query<> qs(rs, sph, ps);
        while (qs.next()) {
            uint i = qs.get_candidate_primitive_id();
            float4 s = sphBuf[1u + 2u * i];
            uint mp = partOf(as_type<uint>(sphBuf[2u + 2u * i].x), parts, nR);
            if ((partMats[mp] & 2147483648u) != 0u) { continue; }
            float3 oc = ro - s.xyz; float bq = dot(oc, rd); float3 qq = oc - bq * rd; float disc = s.w * s.w - dot(qq, qq);
            if (disc >= 0.0) { float t = -bq - sqrt(disc); if (t > 1e-4 && t < tBest) { tBest = t; qs.commit_bounding_box_intersection(t); } }
        }
        return tBest;
    }
    static float capsule(float ax, float lo, float hi, float side, float hw) {
        float dx = ax < lo ? lo - ax : (ax > hi ? ax - hi : 0.0);
        return 1.0 - smoothstep(hw - 0.6, hw + 0.6, length(float2(dx, side)));
    }
    fragment float4 filiF(VO v [[stage_in]], constant FU& fu [[buffer(0)]], TRI_AS tri [[buffer(1)]],
                          raytracing::primitive_acceleration_structure sph [[buffer(2)]], device const float4* sphBuf [[buffer(3)]],
                          device const uint4* parts [[buffer(4)]], device const uint* partMats [[buffer(5)]],
                          constant uint& nR [[buffer(6)]], constant uint& hasSph [[buffer(7)]]) {
        // dashes anchored at the edge's midpoint: smooth dashed, semi-sharp long dashes, sharp solid, boundary dash-dot
        float span = max(v.arc.y - v.arc.x, 1e-9);
        float ppw = v.segPx / span;
        float s = v.arc.x + v.along / max(ppw, 1e-9);
        float L = v.misc.x;
        float u = s - 0.5 * L;
        float h = clamp(mix(v.heat.x, v.heat.y, clamp(s / max(L, 1e-9), 0.0, 1.0)), 0.0, 1.0);
        float hw = halfWidth(fu, h, v.misc.y);
        bool stem = v.misc.y > 3.5;
        float cls = stem ? 2.0 : (fu.hot.w > 0.5 ? v.misc.y : 0.0);
        float alpha;
        if (cls > 1.5 && cls < 2.5) {
            alpha = capsule(u * ppw, -0.5 * L * ppw, 0.5 * L * ppw, v.side, hw);
        } else {
            float N = max(1.0, floor(L / (v.misc.z * fu.fwd.w) + 0.5));
            float P = L / N;
            float frac = (cls > 0.5 && cls < 1.5) ? 0.8 : (cls > 2.5 ? 0.5 : 0.48);
            float c = floor(u / P + 0.5) * P;
            float lo = max(c - 0.5 * frac * P, -0.5 * L) * ppw + hw;
            float hi = min(c + 0.5 * frac * P, 0.5 * L) * ppw - hw;
            if (hi < lo) { float m = 0.5 * (lo + hi); lo = m; hi = m; }
            alpha = capsule(u * ppw, lo, hi, v.side, hw);
            if (cls > 2.5) {
                float c2 = (floor(u / P) + 0.5) * P;
                if (abs(c2) < 0.5 * L) { alpha = max(alpha, capsule(u * ppw, c2 * ppw, c2 * ppw, v.side, hw)); }
            }
        }
        if (alpha <= 0.0) { discard_fragment(); }
        // the world point under this fragment: screen-linear along the segment, perspective-corrected
        float xs = clamp(v.along / max(v.segPx, 1e-6), 0.0, 1.0);
        float tw = (xs / v.z.y) / max((1.0 - xs) / v.z.x + xs / v.z.y, 1e-12);
        float3 P3 = mix(v.wa, v.wb, tw);
        float3 dv = P3 - fu.cam.xyz; float dist = length(dv);
        float bias = fu.vp.z * dist + fu.vp.w;
        if (nearest(fu, fu.cam.xyz, dv / dist, dist, tri, sph, sphBuf, parts, partMats, nR, hasSph) < dist - bias) { discard_fragment(); }
        float3 col = stem ? fu.cool.rgb : mix(fu.cool.rgb, fu.hot.rgb, smoothstep(0.0, 1.0, h));
        float a = alpha * (stem ? 0.38 : mix(0.6, 1.0, h)) * fu.ex.x;
        return float4(col * a, a);
    }
    """
}
