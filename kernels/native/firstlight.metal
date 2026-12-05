// First-light progressive tracer: one sample per pixel per dispatch, accumulated in float.
// Diffuse transport only: base color per part, one directional key light with a shadow ray,
// a uniform gray environment, cosine-sampled bounces. The floor is the web's analytic plane
// at groundY (no geometry in the acceleration structure).
#include <metal_stdlib>
#include <metal_raytracing>
using namespace metal;
using namespace metal::raytracing;

struct PartRec {
    device const float* pos;   // 9 floats per triangle, world space
    device const float* nrm;   // 9 floats per triangle, or null (geometric normal)
    float bx, by, bz;
    uint hasNrm;
};

struct Uniforms {
    float4 camPos;    // xyz
    float4 camRight;  // xyz, w = tan(fov/2) * aspect
    float4 camUp;     // xyz, w = tan(fov/2)
    float4 camFwd;    // xyz
    float4 sun;       // xyz direction toward the light, w = irradiance
    float4 env;       // rgb radiance, w = groundY
    float4 ground;    // rgb base, w = 1 when the floor exists
    uint4 dims;       // width, height, sample index, seed
    uint4 cfg;        // bounces, part count
};

static inline uint pcg(uint v) {
    uint s = v * 747796405u + 2891336453u;
    uint w = ((s >> ((s >> 28u) + 4u)) ^ s) * 277803737u;
    return (w >> 22u) ^ w;
}
static inline float rnd(thread uint& st) {
    st = pcg(st);
    return float(st >> 8) * (1.0f / 16777216.0f);
}

static inline float3 cosineSample(float3 n, float u1, float u2) {
    float r = sqrt(u1), phi = 2.0f * M_PI_F * u2;
    float3 t = abs(n.y) < 0.999f ? normalize(cross(float3(0, 1, 0), n)) : float3(1, 0, 0);
    float3 b = cross(n, t);
    return normalize(t * (r * cos(phi)) + b * (r * sin(phi)) + n * sqrt(max(0.0f, 1.0f - u1)));
}

struct Hit {
    float t;
    uint kind;      // 0 miss, 1 floor, 2 part
    float3 n;       // shading normal, faces the incoming ray
    float3 ng;      // geometric normal, faces the incoming ray
    float3 base;
};

static Hit traceClosest(float3 ro, float3 rd, instance_acceleration_structure accel,
                        device const PartRec* parts, constant Uniforms& u) {
    Hit h; h.t = INFINITY; h.kind = 0; h.n = float3(0, 1, 0); h.ng = h.n; h.base = float3(0);
    ray r(ro, rd, 0.0f, INFINITY);
    intersector<triangle_data, instancing> isect;
    isect.assume_geometry_type(geometry_type::triangle);
    isect.force_opacity(forced_opacity::opaque);
    auto res = isect.intersect(r, accel, 0xFF);
    if (res.type == intersection_type::triangle) {
        device const PartRec& p = parts[res.instance_id];
        uint o = res.primitive_id * 9u;
        float3 a = float3(p.pos[o], p.pos[o + 1], p.pos[o + 2]);
        float3 b = float3(p.pos[o + 3], p.pos[o + 4], p.pos[o + 5]);
        float3 c = float3(p.pos[o + 6], p.pos[o + 7], p.pos[o + 8]);
        float3 ng = cross(b - a, c - a);
        float l = length(ng);
        ng = l > 0.0f ? ng / l : float3(0, 1, 0);
        if (dot(ng, rd) > 0.0f) ng = -ng;
        float3 n = ng;
        if (p.hasNrm) {
            float2 bc = res.triangle_barycentric_coord;
            float3 na = float3(p.nrm[o], p.nrm[o + 1], p.nrm[o + 2]);
            float3 nb = float3(p.nrm[o + 3], p.nrm[o + 4], p.nrm[o + 5]);
            float3 nc = float3(p.nrm[o + 6], p.nrm[o + 7], p.nrm[o + 8]);
            float3 s = na * (1.0f - bc.x - bc.y) + nb * bc.x + nc * bc.y;
            float sl = length(s);
            if (sl > 1e-12f) {
                s /= sl;
                if (dot(s, ng) < 0.0f) s = -s;
                n = s;
            }
        }
        h.t = res.distance; h.kind = 2; h.n = n; h.ng = ng; h.base = float3(p.bx, p.by, p.bz);
    }
    if (u.ground.w > 0.5f && rd.y < 0.0f && ro.y > u.env.w) {
        float tp = (u.env.w - ro.y) / rd.y;
        if (tp > 0.0f && tp < h.t) {
            h.t = tp; h.kind = 1; h.n = float3(0, 1, 0); h.ng = h.n; h.base = u.ground.xyz;
        }
    }
    return h;
}

static bool occluded(float3 ro, float3 rd, instance_acceleration_structure accel) {
    ray r(ro, rd, 0.0f, INFINITY);
    intersector<triangle_data, instancing> isect;
    isect.assume_geometry_type(geometry_type::triangle);
    isect.force_opacity(forced_opacity::opaque);
    isect.accept_any_intersection(true);
    return isect.intersect(r, accel, 0xFF).type != intersection_type::none;
}

kernel void firstlight(instance_acceleration_structure accel [[buffer(0)]],
                       device const PartRec* parts [[buffer(1)]],
                       constant Uniforms& u [[buffer(2)]],
                       device float4* accum [[buffer(3)]],
                       device uchar* mask [[buffer(4)]],
                       uint2 gid [[thread_position_in_grid]]) {
    uint W = u.dims.x, H = u.dims.y;
    if (gid.x >= W || gid.y >= H) return;
    uint idx = gid.y * W + gid.x;
    uint st = pcg(idx ^ pcg(u.dims.z * 0x9E3779B9u ^ pcg(u.dims.w + 0x632BE5ABu)));

    float jx = rnd(st), jy = rnd(st);
    float sx = (2.0f * (float(gid.x) + jx) / float(W) - 1.0f) * u.camRight.w;
    float sy = (1.0f - 2.0f * (float(gid.y) + jy) / float(H)) * u.camUp.w;
    float3 ro = u.camPos.xyz;
    float3 rd = normalize(u.camFwd.xyz + sx * u.camRight.xyz + sy * u.camUp.xyz);

    float3 L = float3(0), thr = float3(1);
    float3 sunDir = u.sun.xyz;
    uint bounces = u.cfg.x;
    for (uint b = 0; b <= bounces; b++) {
        Hit h = traceClosest(ro, rd, accel, parts, u);
        if (b == 0 && u.dims.z == 0) mask[idx] = uchar(h.kind);
        if (h.kind == 0) { L += thr * u.env.xyz; break; }
        float3 p = ro + rd * h.t;
        float eps = 1e-4f * (1.0f + max(max(abs(p.x), abs(p.y)), abs(p.z)));
        float3 po = p + h.ng * eps;
        float cs = dot(h.n, sunDir);
        if (cs > 0.0f && dot(h.ng, sunDir) > 0.0f && !occluded(po, sunDir, accel)) {
            L += thr * h.base * (M_1_PI_F * u.sun.w * cs);
        }
        if (b == bounces) break;
        thr *= h.base;
        rd = cosineSample(h.n, rnd(st), rnd(st));
        if (dot(rd, h.ng) <= 0.0f) break;
        ro = po;
    }
    float4 prev = u.dims.z == 0 ? float4(0) : accum[idx];
    accum[idx] = prev + float4(L, 1.0f);
}
