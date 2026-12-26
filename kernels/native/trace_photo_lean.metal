// wgsl2msl binding map (source: trace_photo.wgsl)
//   @binding(0) u -> [[buffer(0)]]
//   @binding(1) accum -> [[buffer(1)]]
//   @binding(2) idBuf -> [[buffer(2)]]
//   @binding(3) nodes -> [[buffer(3)]]
//   @binding(4) tris -> [[buffer(4)]]
//   @binding(5) norms -> [[buffer(5)]]
//   @binding(6) mats -> [[buffer(6)]]
//   @binding(7) envAux -> [[buffer(7)]]
//   @binding(8) envTex -> [[texture(8)]]
//   @binding(9) envSamp -> [[sampler(0)]]
//   @binding(10) partMats -> [[buffer(10)]]
//   @binding(11) decalTex -> [[texture(11)]]
//   @binding(12) decalSamp -> [[sampler(1)]]
//   @binding(20) matTex -> [[texture(20)]]
//   @binding(21) matSamp -> [[sampler(2)]]
//   @binding(13) decal -> [[buffer(13)]]
//   @binding(14) paintBuf -> [[buffer(14)]]
//   @binding(16) sdfTex -> [[texture(16)]]
//   @binding(17) volInfo -> [[buffer(17)]]
//   @binding(15) accumLights -> [[buffer(15)]]
//   @binding(29) ph -> [[buffer(29)]]
//   @binding(26) pl -> [[buffer(26)]]
//   @binding(27) roomTex -> [[texture(27)]]
//   @binding(28) roomSamp -> [[sampler(3)]]
//   @binding(22) aovAlb -> [[buffer(22)]]
//   @binding(23) aovNrm -> [[buffer(23)]]
//   _mslBufferSizes.size1 = byte size of accum ([[buffer(30)]])
//   _mslBufferSizes.size2 = byte size of idBuf ([[buffer(30)]])
//   _mslBufferSizes.size3 = byte size of nodes ([[buffer(30)]])
//   _mslBufferSizes.size4 = byte size of tris ([[buffer(30)]])
//   _mslBufferSizes.size5 = byte size of norms ([[buffer(30)]])
//   _mslBufferSizes.size6 = byte size of mats ([[buffer(30)]])
//   _mslBufferSizes.size7 = byte size of envAux ([[buffer(30)]])
//   _mslBufferSizes.size10 = byte size of partMats ([[buffer(30)]])
//   _mslBufferSizes.size16 = byte size of paintBuf ([[buffer(30)]])
//   _mslBufferSizes.size19 = byte size of accumLights ([[buffer(30)]])
//   _mslBufferSizes.size28 = byte size of aovAlb ([[buffer(30)]])
//   _mslBufferSizes.size29 = byte size of aovNrm ([[buffer(30)]])
// language: metal3.0
#include <metal_stdlib>
#include <simd/simd.h>
#include <metal_raytracing>

using metal::uint;

// ---- acceleration structure (kernels/native/trace_lean.metal only) ----
// LEAN_INSTANCED (defined by the host ahead of this source): an instance structure, identity
// transforms, over primitive structures of contiguous triangle ranges in original order; each
// instance's user id is its first triangle. Building in ranges bounds the build's scratch and
// uncompacted structure to one range at a time.
#ifdef LEAN_INSTANCED
#define LEAN_AS metal::raytracing::instance_acceleration_structure
#define LEAN_TAGS metal::raytracing::triangle_data, metal::raytracing::instancing
#define LEAN_HIT_ID(r) ((r).user_instance_id + (r).primitive_id)
#define LEAN_CAND_ID(q) ((q).get_candidate_user_instance_id() + (q).get_candidate_primitive_id())
#define LEAN_COMMIT_ID(q) ((q).get_committed_user_instance_id() + (q).get_committed_primitive_id())
#define LEAN_IDENTITY(x) (x).assume_identity_transforms(true)
#else
#define LEAN_AS metal::raytracing::primitive_acceleration_structure
#define LEAN_TAGS metal::raytracing::triangle_data
#define LEAN_HIT_ID(r) ((r).primitive_id)
#define LEAN_CAND_ID(q) ((q).get_candidate_primitive_id())
#define LEAN_COMMIT_ID(q) ((q).get_committed_primitive_id())
#define LEAN_IDENTITY(x) ((void)0)
#endif

// ---- indexed geometry (kernels/native/trace_lean.metal only) ----
// leanParts[r] = (first triangle, part index | bit 31 uv | bit 30 flat, normal offset, range count).
// Ranges cover the triangles in order, one per part that owns triangles. A part with stored normals
// reads leanNrm[vertex + offset]; a flat part (no stored normals) reads one normal per triangle,
// leanNrm[triangle + offset], the web's flatNormals (double precision, rounded to float) written by
// the CPU: computed here in float it moves Dolomite's mirror tiles by up to 3.5e-4 on a scene whose
// seed-to-seed difference is exactly 0 (binary16 normals: 1.4e-3). A uv part's vertices carry the
// half2 bits _rtPackUV writes, so the rebuilt records are the web's bit for bit.
struct LeanGeom {
    device metal::packed_float3 const* pos;
    device metal::packed_float3 const* nrm;
    device uint const* idx;
    device uint const* uv;
    device metal::uint4 const* parts;

    metal::uint4 range(uint t) const {
        uint lo = 0u;
        uint hi = parts[0].w - 1u;
        while (lo < hi) {
            uint mid = (lo + hi + 1u) >> 1u;
            if (parts[mid].x <= t) { lo = mid; } else { hi = mid - 1u; }
        }
        return parts[lo];
    }
    metal::float3 corner(uint i) const { return metal::float3(pos[idx[i]]); }
    metal::float3 normal(uint i, metal::uint4 r) const {
        return metal::float3(nrm[((r.y & 1073741824u) != 0u ? i / 3u : idx[i]) + r.z]);
    }
    float uvBits(uint i, metal::uint4 r) const {
        return (r.y & 2147483648u) != 0u ? as_type<float>(uv[idx[i]]) : 0.0;
    }
};

// tris[3t + k]: (v_k, k == 0 ? part : uv_k bits)
struct LeanTris {
    LeanGeom g;
    metal::float4 operator[](uint i) const {
        uint k = i % 3u;
        metal::uint4 r = g.range(i / 3u);
        float w = k == 0u ? as_type<float>(r.y & 1073741823u) : g.uvBits(i, r);
        return metal::float4(g.corner(i), w);
    }
};

// norms[3t + k]: (n_k, k == 0 ? uv_0 bits : k == 1 ? (uv ? 1 : 0) : 0)
struct LeanNorms {
    LeanGeom g;
    metal::float4 operator[](uint i) const {
        uint k = i % 3u;
        metal::uint4 r = g.range(i / 3u);
        float w = k == 0u ? g.uvBits(i, r) : ((k == 1u && (r.y & 2147483648u) != 0u) ? 1.0 : 0.0);
        return metal::float4(g.normal(i, r), w);
    }
};

// The view axis of a frustum whose forward vector was shifted along `up` (a tiled still's band) and `right`.
inline metal::float3 lean_view_axis(metal::float3 fwd, metal::float3 up, metal::float3 right) {
    metal::float3 f = fwd - metal::dot(fwd, up) * up;
    float a = metal::dot(f, right);
    if (metal::abs(a) > 0.00001) { f = f - a * right; }
    return metal::normalize(f);
}

// The scene's structures: triangles (`tri`), and the analytic spheres' boxes (`sph`) with their records in `sphBuf`:
// sphBuf[0] = (count, first placeholder triangle, end, 0) as uint bits; sphere i at sphBuf[1 + 2i] = (centre, radius),
// sphBuf[2 + 2i].x = its placeholder triangle (uint bits), the triangle whose part and id it answers with.
// filiFrom: the first part this path leaves out (Filigrana opacity, rtFiliFrom), 0xffffffff for none.
struct LeanScene {
    LEAN_AS tri;
    metal::raytracing::primitive_acceleration_structure sph;
    device metal::float4 const* sphBuf;
    uint filiFrom;
};

struct _mslBufferSizes {
    uint size1;
    uint size2;
    uint size3;
    uint size4;
    uint size5;
    uint size6;
    uint size7;
    uint size10;
    uint size16;
    uint size19;
    uint size28;
    uint size29;
};

struct type_5 {
    metal::float4 inner[32];
};
struct type_6 {
    metal::float4 inner[2];
};
struct U {
    metal::packed_float3 camPos;
    float tanFov;
    metal::packed_float3 camRight;
    float aspect;
    metal::packed_float3 camUp;
    uint frame;
    metal::packed_float3 camFwd;
    uint bounces;
    uint w;
    uint h;
    float envRot;
    float envInt;
    uint envVis;
    uint cdfW;
    uint cdfH;
    float groundY;
    metal::packed_float3 bgColor;
    int selPart;
    float spp;
    float exposure;
    uint condOff;
    uint pdfOff;
    uint groundPart;
    float envH;
    float aperture;
    float focusDist;
    float denoise;
    float rowOff;
    float bloomIntensity;
    float bloomSpread;
    float bloomThreshold;
    float caAmount;
    float caFalloff;
    float numLights;
    float dispMode;
    float cutAxis;
    float cutPos;
    float cutSign;
    type_5 lights;
    metal::float4 backdrop;
    type_6 lightK;
    metal::float4 stage;
    type_5 lights2_;
    type_6 lightK2_;
};
struct type_8 {
    metal::float3 inner[81];
};
typedef metal::float4 type_9[1];
typedef uint type_10[1];
typedef float type_11[1];
struct type_14 {
    metal::float4 inner[192];
};
struct Labels {
    metal::float4 hdr;
    type_14 rec;
};
struct VolLayer {
    metal::float4 fao;
    metal::float4 drift;
    metal::float4 seedT;
};
struct type_17 {
    VolLayer inner[4];
};
struct VolInfo {
    metal::float4 origin;
    metal::float4 dims;
    metal::float4 shape;
    metal::float4 mix;
    type_17 layers;
};
struct Light {
    metal::packed_float3 pos;
    float radius;
    metal::packed_float3 nrm;
    float kind;
    float scaleU;
    float scaleV;
    float rot;
    float contrast;
    float softness;
    float phaseU;
    float phaseV;
    float seed;
};
struct Hit {
    float t;
    char _pad1[12];
    metal::float3 n;
    metal::packed_float3 gn;
    uint mp;
    uint triId;
    float bu;
    float bv;
    bool carved;
    char _pad8[3];
};
struct Mat {
    metal::packed_float3 base;
    float metallic;
    float rough;
    float ior;
    float trans;
    float alpha;
    metal::packed_float3 emis;
    float sheen;
    float coat;
    float coatRough;
    float kind;
    float structure;
    metal::float3 veinCol;
    metal::packed_float3 clastCol;
    float veinScale;
    float veinContrast;
    float warp;
    float redox;
    float speckle;
    float clastScale;
    float clastRand;
    float hue;
    float seed;
    float absorb;
    float aniso;
    float sss;
    float dispersion;
    float bump;
    float bumpScale;
    char _pad29[8];
    metal::packed_float3 grainAxis;
    float phantom;
    float frontOp;
    float edgeOp;
    float falloff;
    float filmIor;
    float thicknessNm;
    float isolate;
    float mottleSoft;
    float reliefDepth;
    float texLayer;
    float texScale;
    float texMode;
    float texRough;
    float texNormal;
    float texMetal;
    float texAspect;
    float weaveFade;
    metal::float3 fiberT;
};
struct Weave {
    float h;
    float overU;
    float tint;
};
struct PrintOut {
    float h;
    float groove;
    float layerVar;
    float gloss;
};
struct type_23 {
    uint inner[40];
};
struct ShadowHit {
    float t;
    uint mp;
    bool hit;
    bool shell;
    char _pad4[2];
};
struct EnvS {
    metal::float3 dir;
    metal::packed_float3 rad;
    float pdf;
};
struct LS {
    metal::packed_float3 dir;
    float dist;
    float pdf;
    char _pad3[12];
};
struct MarbleOut {
    metal::packed_float3 col;
    float rough;
};
struct LabelUV {
    metal::float2 uv;
    char _pad1[8];
    metal::float3 tU;
    metal::packed_float3 tV;
    bool ok;
    char _pad4[3];
};
struct Lobes {
    float wCoat;
    float wSpec;
    float wTrans;
    float wDiff;
    metal::packed_float3 f0_;
    float fCoat;
    float opaqueW;
    float tot;
    char _pad8[8];
};
struct FP {
    metal::packed_float3 f;
    float pdf;
};
struct BS {
    metal::float3 dir;
    metal::packed_float3 tput;
    float pdf;
    bool delta;
    bool ok;
    bool glass;
    char _pad6[13];
};
struct type_25 {
    metal::float4 inner[16];
};
struct PhotoT {
    metal::float4 opt;
    type_25 light;
};
struct type_26 {
    metal::float4 inner[5];
};
struct type_27 {
    metal::float4 inner[2048];
};
struct PhotoP {
    metal::float4 frame;
    metal::float4 uv;
    metal::float4 org;
    metal::float4 sky;
    type_26 edge;
    type_27 fill;
};
struct type_29 {
    metal::float3 inner[16];
};
constant float RT_DELTA_ROUGH = 0.07;
constant type_8 CIE_CMF = type_8 {{metal::float3(0.001368, 0.000039, 0.00645), metal::float3(0.002236, 0.000064, 0.01055), metal::float3(0.004243, 0.00012, 0.02005), metal::float3(0.00765, 0.000217, 0.03621), metal::float3(0.01431, 0.000396, 0.06785), metal::float3(0.02319, 0.00064, 0.1102), metal::float3(0.04351, 0.00121, 0.2074), metal::float3(0.07763, 0.00218, 0.3713), metal::float3(0.13438, 0.004, 0.6456), metal::float3(0.21477, 0.0073, 1.03905), metal::float3(0.2839, 0.0116, 1.3856), metal::float3(0.3285, 0.01684, 1.62296), metal::float3(0.34828, 0.023, 1.74706), metal::float3(0.34806, 0.0298, 1.7826), metal::float3(0.3362, 0.038, 1.77211), metal::float3(0.3187, 0.048, 1.7441), metal::float3(0.2908, 0.06, 1.6692), metal::float3(0.2511, 0.0739, 1.5281), metal::float3(0.19536, 0.09098, 1.28764), metal::float3(0.1421, 0.1126, 1.0419), metal::float3(0.09564, 0.13902, 0.81295), metal::float3(0.05795, 0.1693, 0.6162), metal::float3(0.03201, 0.20802, 0.46518), metal::float3(0.0147, 0.2586, 0.3533), metal::float3(0.0049, 0.323, 0.272), metal::float3(0.0024, 0.4073, 0.2123), metal::float3(0.0093, 0.503, 0.1582), metal::float3(0.0291, 0.6082, 0.1117), metal::float3(0.06327, 0.71, 0.07825), metal::float3(0.1096, 0.7932, 0.05725), metal::float3(0.1655, 0.862, 0.04216), metal::float3(0.22575, 0.91485, 0.02984), metal::float3(0.2904, 0.954, 0.0203), metal::float3(0.3597, 0.9803, 0.0134), metal::float3(0.43345, 0.99495, 0.00875), metal::float3(0.51205, 1.0, 0.00575), metal::float3(0.5945, 0.995, 0.0039), metal::float3(0.6784, 0.9786, 0.00275), metal::float3(0.7621, 0.952, 0.0021), metal::float3(0.8425, 0.9154, 0.0018), metal::float3(0.9163, 0.87, 0.00165), metal::float3(0.9786, 0.8163, 0.0014), metal::float3(1.0263, 0.757, 0.0011), metal::float3(1.0567, 0.6949, 0.001), metal::float3(1.0622, 0.631, 0.0008), metal::float3(1.0456, 0.5668, 0.0006), metal::float3(1.0026, 0.503, 0.00034), metal::float3(0.9384, 0.4412, 0.00024), metal::float3(0.85445, 0.381, 0.00019), metal::float3(0.7514, 0.321, 0.0001), metal::float3(0.6424, 0.265, 0.00005), metal::float3(0.5419, 0.217, 0.00003), metal::float3(0.4479, 0.175, 0.00002), metal::float3(0.3608, 0.1382, 0.00001), metal::float3(0.2835, 0.107, -0.0), metal::float3(0.2187, 0.0816, 0.0), metal::float3(0.1649, 0.061, 0.0), metal::float3(0.1212, 0.04458, 0.0), metal::float3(0.0874, 0.032, 0.0), metal::float3(0.0636, 0.0232, 0.0), metal::float3(0.04677, 0.017, 0.0), metal::float3(0.0329, 0.01192, 0.0), metal::float3(0.0227, 0.00821, 0.0), metal::float3(0.01584, 0.005723, 0.0), metal::float3(0.011359, 0.004102, 0.0), metal::float3(0.008111, 0.002929, 0.0), metal::float3(0.00579, 0.002091, 0.0), metal::float3(0.004109, 0.001484, 0.0), metal::float3(0.002899, 0.001047, 0.0), metal::float3(0.002049, 0.00074, 0.0), metal::float3(0.00144, 0.00052, 0.0), metal::float3(0.001, 0.000361, 0.0), metal::float3(0.00069, 0.000249, 0.0), metal::float3(0.000476, 0.000172, 0.0), metal::float3(0.000332, 0.00012, 0.0), metal::float3(0.000235, 0.000085, 0.0), metal::float3(0.000166, 0.00006, 0.0), metal::float3(0.000117, 0.000042, 0.0), metal::float3(0.000083, 0.00003, 0.0), metal::float3(0.000059, 0.000021, 0.0), metal::float3(0.000042, 0.000015, 0.0)}};
constant metal::float3 RT_SPEC_NORM = metal::float3(3.1070287, 3.9469368, 4.120118);
constant uint RT_LABELS = 32u;
constant uint RELIEF_STEPS = 24u;
constant float RELIEF_STEPS_MAX = 96.0;
constant uint RELIEF_REFINE = 5u;
constant uint VOL_SHELL_TRI = 4294967294u;
constant uint SHADOW_GROUND_MP = 4294967294u;
constant float MED_SHADOW_STEPS_PER_R = 8.0;
constant float MED_SHADOW_STEPS_MAX = 96.0;

metal::float3 agxContrast(
    metal::float3 x
) {
    metal::float3 x2_ = x * x;
    metal::float3 x4_ = x2_ * x2_;
    return (((((((15.5 * x4_) * x2_) - ((40.14 * x4_) * x)) + (31.96 * x4_)) - ((6.868 * x2_) * x)) + (0.4298 * x2_)) + (0.1191 * x)) - metal::float3(0.00232);
}

metal::float3 agx(
    metal::float3 cIn
) {
    metal::float3 c_1 = {};
    metal::float3x3 M = metal::float3x3(metal::float3(0.84247905, 0.042328242, 0.042375654), metal::float3(0.0784336, 0.87846863, 0.0784336), metal::float3(0.079223745, 0.07916613, 0.879143));
    metal::float3x3 Minv = metal::float3x3(metal::float3(1.196879, -0.052896854, -0.052971635), metal::float3(-0.09802088, 1.1519032, -0.09804345), metal::float3(-0.09902974, -0.098961174, 1.1510737));
    c_1 = M * metal::max(cIn, metal::float3(0.0000000001));
    metal::float3 _e34 = c_1;
    c_1 = metal::clamp(metal::log2(_e34), metal::float3(-12.47393), metal::float3(4.026069));
    metal::float3 _e39 = c_1;
    c_1 = (_e39 - metal::float3(-12.47393)) / metal::float3(4.026069 - -12.47393);
    metal::float3 _e45 = c_1;
    metal::float3 _e46 = agxContrast(_e45);
    c_1 = _e46;
    metal::float3 _e47 = c_1;
    return metal::clamp(Minv * _e47, metal::float3(0.0), metal::float3(1.0));
}

uint naga_f2u32(float value) {
    return static_cast<uint>(metal::clamp(value, 0.0, 4294967000.0));
}

metal::float3 wavelengthToXYZ(
    float lambda
) {
    float t_6 = metal::clamp((lambda - 380.0) / 5.0, 0.0, 80.0);
    uint i0_ = naga_f2u32(metal::floor(t_6));
    uint i1_ = metal::min(i0_ + 1u, 80u);
    float f = t_6 - metal::floor(t_6);
    return metal::mix(CIE_CMF.inner[i0_], CIE_CMF.inner[i1_], f);
}

metal::float3 xyzToLinearSRGB(
    metal::float3 xyz
) {
    metal::float3x3 M_1 = metal::float3x3(metal::float3(3.2406, -0.9689, 0.0557), metal::float3(-1.5372, 1.8758, -0.204), metal::float3(-0.4986, 0.0415, 1.057));
    return M_1 * xyz;
}

metal::float3 wavelengthToRGBMask(
    float lambda_1
) {
    metal::float3 _e2 = wavelengthToXYZ(lambda_1);
    metal::float3 _e3 = xyzToLinearSRGB(_e2);
    return RT_SPEC_NORM * _e3;
}

float cauchyIorAtLambda(
    float iorBase,
    float dispersionMag,
    float lambda_2
) {
    if (dispersionMag <= 0.0) {
        return iorBase;
    }
    float nR = iorBase - (dispersionMag * 0.1);
    float nB = iorBase + (dispersionMag * 0.1);
    float Bc = (nB - nR) / (0.000004624812 - 0.0000025195263);
    float Ac = nR - (Bc * 0.0000025195263);
    return Ac + (Bc / (lambda_2 * lambda_2));
}

Light getLight(
    uint li_2,
    constant U& u
) {
    metal::float4 a = {};
    metal::float4 b_1 = {};
    metal::float4 c_2 = {};
    metal::float4 d = {};
    Light l = {};
    if (li_2 < 8u) {
        metal::float4 _e12 = u.lights.inner[li_2 * 4u];
        a = _e12;
        metal::float4 _e20 = u.lights.inner[(li_2 * 4u) + 1u];
        b_1 = _e20;
        metal::float4 _e28 = u.lights.inner[(li_2 * 4u) + 2u];
        c_2 = _e28;
        metal::float4 _e36 = u.lights.inner[(li_2 * 4u) + 3u];
        d = _e36;
    } else {
        uint k_7 = (li_2 - 8u) * 4u;
        metal::float4 _e44 = u.lights2_.inner[k_7];
        a = _e44;
        metal::float4 _e50 = u.lights2_.inner[k_7 + 1u];
        b_1 = _e50;
        metal::float4 _e56 = u.lights2_.inner[k_7 + 2u];
        c_2 = _e56;
        metal::float4 _e62 = u.lights2_.inner[k_7 + 3u];
        d = _e62;
    }
    metal::float4 _e65 = a;
    l.pos = _e65.xyz;
    float _e69 = a.w;
    l.radius = _e69;
    metal::float4 _e71 = b_1;
    l.nrm = _e71.xyz;
    float _e75 = b_1.w;
    l.kind = _e75;
    float _e78 = c_2.x;
    l.scaleU = _e78;
    float _e81 = c_2.y;
    l.scaleV = _e81;
    float _e84 = c_2.z;
    l.rot = _e84;
    float _e87 = c_2.w;
    l.contrast = _e87;
    float _e90 = d.x;
    l.softness = _e90;
    float _e93 = d.y;
    l.phaseU = _e93;
    float _e96 = d.z;
    l.phaseV = _e96;
    float _e99 = d.w;
    l.seed = _e99;
    Light _e100 = l;
    return _e100;
}

metal::float2 rot2_(
    metal::float2 uv,
    float a_1
) {
    float c_11 = metal::cos(a_1);
    float s_9 = metal::sin(a_1);
    return metal::float2((c_11 * uv.x) - (s_9 * uv.y), (s_9 * uv.x) + (c_11 * uv.y));
}

float mHash21_(
    metal::float2 p0_
) {
    metal::float2 p = {};
    p = metal::fract(p0_ * metal::float2(123.34, 456.21));
    metal::float2 _e7 = p;
    metal::float2 _e8 = p;
    metal::float2 _e9 = p;
    p = _e7 + metal::float2(metal::dot(_e8, _e9 + metal::float2(45.32)));
    float _e17 = p.x;
    float _e19 = p.y;
    return metal::fract(_e17 * _e19);
}

float mVnoise(
    metal::float2 x_1,
    float seed
) {
    metal::float2 i_16 = metal::floor(x_1);
    metal::float2 f_1 = metal::fract(x_1);
    metal::float2 u_1 = (f_1 * f_1) * (metal::float2(3.0) - (2.0 * f_1));
    float _e13 = mHash21_(i_16 + metal::float2(seed));
    float _e20 = mHash21_((i_16 + metal::float2(1.0, 0.0)) + metal::float2(seed));
    float _e27 = mHash21_((i_16 + metal::float2(0.0, 1.0)) + metal::float2(seed));
    float _e34 = mHash21_((i_16 + metal::float2(1.0, 1.0)) + metal::float2(seed));
    return metal::mix(metal::mix(_e13, _e20, u_1.x), metal::mix(_e27, _e34, u_1.x), u_1.y);
}

float mFbm(
    metal::float2 x0_,
    int oct,
    float seed_1
) {
    float v = 0.0;
    float a_2 = 0.5;
    metal::float2 xx = {};
    int i = 0;
    xx = x0_;
    uint2 loop_bound = uint2(4294967295u);
    bool loop_init = true;
    while(true) {
        if (metal::all(loop_bound == uint2(0u))) { break; }
        loop_bound -= uint2(loop_bound.y == 0u, 1u);
        if (!loop_init) {
            int _e28 = i;
            i = as_type<int>(as_type<uint>(_e28) + as_type<uint>(1));
        }
        loop_init = false;
        int _e10 = i;
        if (_e10 < 8) {
        } else {
            break;
        }
        {
            int _e13 = i;
            if (_e13 >= oct) {
                break;
            }
            float _e15 = v;
            float _e16 = a_2;
            metal::float2 _e17 = xx;
            float _e18 = mVnoise(_e17, seed_1);
            v = _e15 + (_e16 * _e18);
            metal::float2 _e21 = xx;
            xx = _e21 * 2.0;
            float _e24 = a_2;
            a_2 = _e24 * 0.5;
        }
    }
    float _e30 = v;
    return _e30;
}

metal::float2 mHash22_(
    metal::float2 p_1
) {
    metal::float3 a_3 = {};
    a_3 = metal::fract(p_1.xyx * metal::float3(123.34, 234.34, 345.65));
    metal::float3 _e9 = a_3;
    metal::float3 _e10 = a_3;
    metal::float3 _e11 = a_3;
    a_3 = _e9 + metal::float3(metal::dot(_e10, _e11 + metal::float3(34.45)));
    float _e19 = a_3.x;
    float _e21 = a_3.y;
    float _e24 = a_3.y;
    float _e26 = a_3.z;
    return metal::fract(metal::float2(_e19 * _e21, _e24 * _e26));
}

metal::float3 mVoro(
    metal::float2 x_2,
    float jit,
    float seed_2
) {
    metal::float2 mr = metal::float2(0.0);
    metal::float2 mg = metal::float2(0.0);
    float md = 8.0;
    float cid = 0.0;
    int j = -1;
    int i_1 = {};
    metal::float2 o = {};
    float md2_ = 8.0;
    int j_1 = -2;
    int i_2 = {};
    metal::float2 o_1 = {};
    metal::float2 n_20 = metal::floor(x_2);
    metal::float2 f_2 = metal::fract(x_2);
    uint2 loop_bound_1 = uint2(4294967295u);
    bool loop_init_1 = true;
    while(true) {
        if (metal::all(loop_bound_1 == uint2(0u))) { break; }
        loop_bound_1 -= uint2(loop_bound_1.y == 0u, 1u);
        if (!loop_init_1) {
            int _e57 = j;
            j = as_type<int>(as_type<uint>(_e57) + as_type<uint>(1));
        }
        loop_init_1 = false;
        int _e17 = j;
        if (_e17 <= 1) {
        } else {
            break;
        }
        {
            i_1 = -1;
            uint2 loop_bound_2 = uint2(4294967295u);
            bool loop_init_2 = true;
            while(true) {
                if (metal::all(loop_bound_2 == uint2(0u))) { break; }
                loop_bound_2 -= uint2(loop_bound_2.y == 0u, 1u);
                if (!loop_init_2) {
                    int _e54 = i_1;
                    i_1 = as_type<int>(as_type<uint>(_e54) + as_type<uint>(1));
                }
                loop_init_2 = false;
                int _e22 = i_1;
                if (_e22 <= 1) {
                } else {
                    break;
                }
                {
                    int _e25 = i_1;
                    int _e27 = j;
                    metal::float2 g_2 = metal::float2(static_cast<float>(_e25), static_cast<float>(_e27));
                    metal::float2 _e33 = mHash22_((n_20 + g_2) + metal::float2(seed_2));
                    o = _e33;
                    metal::float2 _e37 = o;
                    o = metal::float2(0.5) + ((_e37 - metal::float2(0.5)) * jit);
                    metal::float2 _e43 = o;
                    metal::float2 r_4 = (g_2 + _e43) - f_2;
                    float d_7 = metal::dot(r_4, r_4);
                    float _e47 = md;
                    if (d_7 < _e47) {
                        md = d_7;
                        mr = r_4;
                        mg = g_2;
                        float _e52 = mHash21_((n_20 + g_2) + metal::float2(seed_2));
                        cid = _e52;
                    }
                }
            }
        }
    }
    uint2 loop_bound_3 = uint2(4294967295u);
    bool loop_init_3 = true;
    while(true) {
        if (metal::all(loop_bound_3 == uint2(0u))) { break; }
        loop_bound_3 -= uint2(loop_bound_3.y == 0u, 1u);
        if (!loop_init_3) {
            int _e115 = j_1;
            j_1 = as_type<int>(as_type<uint>(_e115) + as_type<uint>(1));
        }
        loop_init_3 = false;
        int _e63 = j_1;
        if (_e63 <= 2) {
        } else {
            break;
        }
        {
            i_2 = -2;
            uint2 loop_bound_4 = uint2(4294967295u);
            bool loop_init_4 = true;
            while(true) {
                if (metal::all(loop_bound_4 == uint2(0u))) { break; }
                loop_bound_4 -= uint2(loop_bound_4.y == 0u, 1u);
                if (!loop_init_4) {
                    int _e112 = i_2;
                    i_2 = as_type<int>(as_type<uint>(_e112) + as_type<uint>(1));
                }
                loop_init_4 = false;
                int _e68 = i_2;
                if (_e68 <= 2) {
                } else {
                    break;
                }
                {
                    metal::float2 _e71 = mg;
                    int _e72 = i_2;
                    int _e74 = j_1;
                    metal::float2 g_3 = _e71 + metal::float2(static_cast<float>(_e72), static_cast<float>(_e74));
                    metal::float2 _e81 = mHash22_((n_20 + g_3) + metal::float2(seed_2));
                    o_1 = _e81;
                    metal::float2 _e85 = o_1;
                    o_1 = metal::float2(0.5) + ((_e85 - metal::float2(0.5)) * jit);
                    metal::float2 _e91 = o_1;
                    metal::float2 r_5 = (g_3 + _e91) - f_2;
                    metal::float2 _e94 = mr;
                    metal::float2 _e96 = mr;
                    if (metal::dot(_e94 - r_5, _e96 - r_5) > 0.0001) {
                        float _e101 = md2_;
                        metal::float2 _e102 = mr;
                        metal::float2 _e106 = mr;
                        md2_ = metal::min(_e101, metal::dot(0.5 * (_e102 + r_5), metal::normalize(r_5 - _e106)));
                    }
                }
            }
        }
    }
    float _e117 = md;
    float _e119 = cid;
    float _e120 = md2_;
    return metal::float3(metal::sqrt(_e117), _e119, _e120);
}

float maskEval(
    float kind,
    metal::float2 uv_1,
    float seed_3,
    float soft
) {
    float s_10 = metal::max(soft, 0.001);
    if (kind < 1.5) {
        float f_3 = metal::fract(uv_1.y);
        return metal::smoothstep(0.0, s_10, f_3) * metal::smoothstep(1.0, 1.0 - s_10, f_3);
    }
    if (kind < 2.5) {
        float _e26 = mFbm((uv_1 * 3.0) + metal::float2(seed_3 * 17.0), 4, seed_3);
        return metal::smoothstep(0.35 - soft, 0.35 + soft, _e26);
    }
    if (kind < 3.5) {
        metal::float3 _e41 = mVoro((uv_1 * 2.5) + metal::float2(seed_3 * 11.0), 1.0, seed_3);
        return metal::smoothstep(0.0, metal::max(soft, 0.02), _e41.z);
    }
    if (kind < 4.5) {
        float bx = metal::smoothstep(0.0, s_10, metal::fract(uv_1.x)) * metal::smoothstep(1.0, 1.0 - s_10, metal::fract(uv_1.x));
        float by = metal::smoothstep(0.0, s_10, metal::fract(uv_1.y)) * metal::smoothstep(1.0, 1.0 - s_10, metal::fract(uv_1.y));
        return metal::min(bx, by);
    }
    if (kind < 5.5) {
        float _e81 = mFbm((uv_1 * 1.2) + metal::float2(seed_3 * 23.0), 5, seed_3);
        return metal::smoothstep(0.4 - soft, 0.4 + soft, _e81);
    }
    if (kind < 6.5) {
        float r_6 = metal::length(uv_1);
        return 1.0 - metal::smoothstep(0.8 - soft, 0.8 + soft, r_6);
    }
    if (kind < 7.5) {
        float _e106 = mFbm((uv_1 * 0.7) + metal::float2(seed_3 * 5.0), 3, seed_3);
        float _e118 = mFbm(((uv_1 * 0.7) + metal::float2(5.2, 1.3)) + metal::float2(seed_3 * 5.0), 3, seed_3);
        metal::float2 wq = uv_1 + (1.8 * (metal::float2(_e106, _e118) - metal::float2(0.5)));
        metal::float3 _e133 = mVoro((wq * 1.3) + metal::float2(seed_3 * 13.0), 1.0, seed_3);
        float a_10 = _e133.z;
        metal::float2 _e136 = rot2_(wq, 0.9);
        metal::float3 _e150 = mVoro(((_e136 * 2.1) + metal::float2(3.1, 7.7)) + metal::float2(seed_3 * 7.0), 1.0, seed_3 + 1.0);
        float b_3 = _e150.z;
        float w_2 = 0.018 + (soft * 0.06);
        return 0.3 + (1.6 * (((metal::exp(-(a_10) / w_2) + (0.35 * metal::exp(-(a_10) / (5.0 * w_2)))) + (0.45 * metal::exp(-(b_3) / (0.8 * w_2)))) + (0.15 * metal::exp(-(b_3) / (5.0 * w_2)))));
    }
    return 1.0;
}

float breakupFactor(
    Light lt,
    metal::float3 P
) {
    metal::float2 uv_2 = {};
    if (lt.kind < 0.5) {
        return 1.0;
    }
    metal::float3 w_3 = metal::normalize(P - lt.pos);
    metal::float3 f_4 = lt.nrm;
    metal::float3 up0_ = (metal::abs(lt.nrm[1]) > 0.99) ? metal::float3(1.0, 0.0, 0.0) : metal::float3(0.0, 1.0, 0.0);
    metal::float3 right = metal::normalize(metal::cross(up0_, f_4));
    metal::float3 up = metal::cross(f_4, right);
    float d_8 = metal::dot(w_3, f_4);
    if (d_8 <= 0.0001) {
        return 1.0;
    }
    uv_2 = metal::float2(metal::dot(w_3, right), metal::dot(w_3, up)) / metal::float2(d_8);
    metal::float2 _e36 = uv_2;
    metal::float2 _e38 = rot2_(_e36, lt.rot);
    uv_2 = (_e38 * metal::float2(lt.scaleU, lt.scaleV)) + metal::float2(lt.phaseU, lt.phaseV);
    metal::float2 _e48 = uv_2;
    float _e51 = maskEval(lt.kind, _e48, lt.seed, lt.softness);
    return metal::mix(1.0, _e51, lt.contrast);
}

uint pcg(
    thread uint& s
) {
    uint _e1 = s;
    uint st_2 = (_e1 * 747796405u) + 2891336453u;
    s = st_2;
    uint w_4 = ((st_2 >> ((st_2 >> 28u) + 4u)) ^ st_2) * 277803737u;
    return (w_4 >> 22u) ^ w_4;
}

uint ldHash(
    uint a_4,
    uint b_2
) {
    uint x_3 = {};
    x_3 = (a_4 * 2654435761u) ^ ((b_2 + 2135587861u) * 2246822519u);
    uint _e10 = x_3;
    uint _e11 = x_3;
    x_3 = _e10 ^ (_e11 >> 15u);
    uint _e15 = x_3;
    x_3 = _e15 * 739982445u;
    uint _e18 = x_3;
    uint _e19 = x_3;
    x_3 = _e18 ^ (_e19 >> 12u);
    uint _e23 = x_3;
    x_3 = _e23 * 695872825u;
    uint _e26 = x_3;
    uint _e27 = x_3;
    x_3 = _e26 ^ (_e27 >> 15u);
    uint _e31 = x_3;
    return _e31;
}

float rnd(
    thread uint& s_1,
    thread bool& ldOn,
    thread uint& ldDim,
    thread uint& ldSample,
    thread uint& ldPix
) {
    bool local_56 = {};
    bool _e2 = ldOn;
    if (_e2) {
        uint _e6 = ldDim;
        local_56 = _e6 < 16u;
    } else {
        local_56 = false;
    }
    bool _e10 = local_56;
    if (_e10) {
        uint _e12 = ldDim;
        uint pr = _e12 >> 1u;
        uint _e16 = ldPix;
        uint _e17 = ldHash(_e16, pr);
        uint _e19 = ldSample;
        uint j_4 = (((_e19 & 63u) ^ (_e17 & 63u)) * ((((_e17 >> 6u) & 31u) * 2u) + 1u)) & 63u;
        uint _e37 = ldSample;
        uint t_7 = (_e37 & 4294967232u) | j_4;
        uint _e42 = ldPix;
        uint _e46 = ldDim;
        uint _e52 = ldHash(_e42, (pr + 977u) + ((_e46 & 1u) * 131u));
        uint _e56 = ldDim;
        uint v_5 = _e52 + (t_7 * (((_e56 & 1u) == 1u) ? 2447445414u : 3242174889u));
        uint _e66 = ldDim;
        ldDim = _e66 + 1u;
        return static_cast<float>(v_5 >> 8u) * 0.000000059604645;
    }
    uint _e74 = pcg(s_1);
    return static_cast<float>(_e74) * 0.00000000023283064;
}

void triHit(
    uint ti,
    metal::float3 ro_2,
    metal::float3 rd_2,
    thread float& tBest,
    thread Hit& h,
    constant U& u,
    LeanTris tris,
    LeanNorms norms,
    device type_10 const& partMats,
    constant _mslBufferSizes& _buffer_sizes
) {
    bool local_57 = {};
    bool local_58 = {};
    bool local_59 = {};
    metal::float3 sn = {};
    metal::float3 gn_1 = {};
    metal::float4 a_11 = tris[ti * 3u];
    metal::float4 b_4 = tris[(ti * 3u) + 1u];
    metal::float4 c_12 = tris[(ti * 3u) + 2u];
    uint _e28 = partMats[as_type<uint>(a_11.w)];
    if ((_e28 & 2147483648u) != 0u) {
        return;
    }
    metal::float3 e1_ = b_4.xyz - a_11.xyz;
    metal::float3 e2_ = c_12.xyz - a_11.xyz;
    metal::float3 pv_1 = metal::cross(rd_2, e2_);
    float det_1 = metal::dot(e1_, pv_1);
    if (metal::abs(det_1) < 0.0000000001) {
        return;
    }
    float inv_1 = 1.0 / det_1;
    metal::float3 tv = ro_2 - a_11.xyz;
    float uu_1 = metal::dot(tv, pv_1) * inv_1;
    if (!((uu_1 < 0.0))) {
        local_57 = uu_1 > 1.0;
    } else {
        local_57 = true;
    }
    bool _e58 = local_57;
    if (_e58) {
        return;
    }
    metal::float3 qv = metal::cross(tv, e1_);
    float vv_1 = metal::dot(rd_2, qv) * inv_1;
    if (!((vv_1 < 0.0))) {
        local_58 = (uu_1 + vv_1) > 1.0;
    } else {
        local_58 = true;
    }
    bool _e71 = local_58;
    if (_e71) {
        return;
    }
    float t_8 = metal::dot(e2_, qv) * inv_1;
    if (!((t_8 < 0.0001))) {
        float _e79 = tBest;
        local_59 = t_8 >= _e79;
    } else {
        local_59 = true;
    }
    bool _e82 = local_59;
    if (_e82) {
        return;
    }
    float _e85 = u.cutAxis;
    if (_e85 >= 0.0) {
        metal::float3 p_12 = ro_2 + (rd_2 * t_8);
        float _e94 = u.cutAxis;
        float _e101 = u.cutAxis;
        float _e107 = u.cutSign;
        float c_13 = ((_e101 < 0.5) ? p_12.x : ((_e94 < 1.5) ? p_12.y : p_12.z)) * _e107;
        float _e111 = u.cutPos;
        if (c_13 > _e111) {
            return;
        }
    }
    tBest = t_8;
    metal::float4 n0_ = norms[ti * 3u];
    metal::float4 n1_3 = norms[(ti * 3u) + 1u];
    metal::float4 n2_4 = norms[(ti * 3u) + 2u];
    sn = metal::normalize(((n0_.xyz * ((1.0 - uu_1) - vv_1)) + (n1_3.xyz * uu_1)) + (n2_4.xyz * vv_1));
    gn_1 = metal::normalize(metal::cross(e1_, e2_));
    metal::float3 _e148 = gn_1;
    metal::float3 _e149 = sn;
    if (metal::dot(_e148, _e149) < 0.0) {
        metal::float3 _e153 = gn_1;
        gn_1 = -(_e153);
    }
    h.t = t_8;
    metal::float3 _e157 = sn;
    h.n = _e157;
    metal::float3 _e159 = gn_1;
    h.gn = _e159;
    h.mp = as_type<uint>(a_11.w);
    h.triId = ti;
    h.bu = uu_1;
    h.bv = vv_1;
    h.carved = false;
    return;
}

float boxT(
    uint ni,
    metal::float3 ro_3,
    metal::float3 inv,
    float tBest_1,
    device type_9 const& nodes,
    constant _mslBufferSizes& _buffer_sizes
) {
    metal::float4 _e8 = nodes[ni * 2u];
    metal::float3 mn = _e8.xyz;
    metal::float4 _e16 = nodes[(ni * 2u) + 1u];
    metal::float3 mx = _e16.xyz;
    metal::float3 t0_ = (mn - ro_3) * inv;
    metal::float3 t1_2 = (mx - ro_3) * inv;
    metal::float3 tmin = metal::min(t0_, t1_2);
    metal::float3 tmax = metal::max(t0_, t1_2);
    float a_12 = metal::max(metal::max(tmin.x, tmin.y), metal::max(tmin.z, 0.0));
    float b_5 = metal::min(metal::min(tmax.x, tmax.y), metal::min(tmax.z, tBest_1));
    return (a_12 <= b_5) ? a_12 : 1000000000000000000000000000000.0;
}

float reliefSteps(
    float span,
    float lateral,
    float depth
) {
    return metal::clamp(metal::ceil((span * lateral) / metal::max(depth * 0.5, 0.000001)), 24.0, RELIEF_STEPS_MAX);
}

metal::float3x3 onb(
    metal::float3 n_1
) {
    float s_11 = (n_1.z >= 0.0) ? 1.0 : -1.0;
    float a_13 = -1.0 / (s_11 + n_1.z);
    float b_6 = (n_1.x * n_1.y) * a_13;
    return metal::float3x3(metal::float3(1.0 + (((s_11 * n_1.x) * n_1.x) * a_13), s_11 * b_6, -(s_11) * n_1.x), metal::float3(b_6, s_11 + ((n_1.y * n_1.y) * a_13), -(n_1.y)), n_1);
}

bool hasGrainAxis(
    Mat m_1
) {
    return metal::dot(m_1.grainAxis, m_1.grainAxis) > 0.000001;
}

metal::float3x3 grainRot(
    Mat m_2
) {
    bool _e7 = hasGrainAxis(m_2);
    metal::float3x3 _e9 = onb(_e7 ? metal::normalize(m_2.grainAxis) : metal::float3(0.0, 1.0, 0.0));
    return _e9;
}

metal::float3 grainWP(
    Mat m_3,
    metal::float3x3 rot,
    metal::float3 wp
) {
    bool _e5 = hasGrainAxis(m_3);
    return _e5 ? (metal::transpose(rot) * wp) : wp;
}

metal::float3 grainN(
    Mat m_4,
    metal::float3x3 rot_1,
    metal::float3 n_2
) {
    bool _e5 = hasGrainAxis(m_4);
    return _e5 ? (metal::transpose(rot_1) * n_2) : n_2;
}

float wovenPitch(
    Mat m_5
) {
    return metal::clamp(m_5.veinScale * 3.0, 3.0, 120.0);
}

float wMod(
    float a_5,
    float n_3
) {
    return metal::fract(a_5 / n_3) * n_3;
}

float weaveOver(
    metal::float2 c_3,
    float st
) {
    if (st < 0.5) {
        return metal::step(0.25, metal::fract((c_3.x + c_3.y) * 0.5));
    }
    if (st < 1.5) {
        float _e18 = wMod(c_3.x - c_3.y, 4.0);
        return 1.0 - metal::step(2.0, _e18);
    }
    if (st < 2.5) {
        float _e31 = wMod(c_3.x - (2.0 * c_3.y), 5.0);
        return 1.0 - metal::step(1.0, _e31);
    }
    if (st < 3.5) {
        return metal::step(0.25, metal::fract((metal::floor(c_3.x * 0.5) + metal::floor(c_3.y * 0.5)) * 0.5));
    }
    return metal::step(0.25, metal::fract(c_3.y * 0.5));
}

Weave wovenCell(
    metal::float2 uv_3,
    float pitch,
    float irregular,
    float seed_4,
    float st_1
) {
    metal::float2 aspect = metal::float2(1.0, 1.0);
    float dip = 0.45;
    bool local_60 = {};
    bool local_61 = {};
    Weave w = {};
    if (st_1 > 1.5) {
        local_60 = st_1 < 2.5;
    } else {
        local_60 = false;
    }
    bool _e18 = local_60;
    if (_e18) {
        dip = 0.16;
    } else {
        if (st_1 > 2.5) {
            local_61 = st_1 < 3.5;
        } else {
            local_61 = false;
        }
        bool _e27 = local_61;
        if (_e27) {
            aspect = metal::float2(0.55, 0.55);
            dip = 0.5;
        } else {
            if (st_1 > 3.5) {
                aspect = metal::float2(1.0, 0.42);
                dip = 0.6;
            }
        }
    }
    metal::float2 _e39 = aspect;
    metal::float2 p_13 = (uv_3 * pitch) * _e39;
    metal::float2 cell_1 = metal::floor(p_13);
    metal::float2 f_5 = metal::fract(p_13);
    float _e49 = mHash21_(metal::float2(cell_1.x, (seed_4 * 1.7) + 3.1));
    float _e56 = mHash21_(metal::float2((seed_4 * 2.3) + 31.7, cell_1.y));
    float _e65 = mVnoise(metal::float2(p_13.y * 0.35, (cell_1.x * 1.37) + seed_4), seed_4);
    float wobW = _e65 - 0.5;
    float _e78 = mVnoise(metal::float2(p_13.x * 0.35, ((cell_1.y * 1.37) + seed_4) + 9.1), seed_4);
    float wobF = _e78 - 0.5;
    float cw = 0.5 + ((((_e49 - 0.5) * 0.12) + (wobW * 0.22)) * irregular);
    float cf = 0.5 + ((((_e56 - 0.5) * 0.12) + (wobF * 0.22)) * irregular);
    float rw = (0.46 * (1.0 + (((_e49 - 0.5) * 0.3) * irregular))) * (1.0 + ((wobW * 0.25) * irregular));
    float rf = (0.46 * (1.0 + (((_e56 - 0.5) * 0.3) * irregular))) * (1.0 + ((wobF * 0.25) * irregular));
    float dw = (f_5.x - cw) / rw;
    float df = (f_5.y - cf) / rf;
    float sw = metal::max(1.0 - (dw * dw), 0.0);
    float sf = metal::max(1.0 - (df * df), 0.0);
    float _e147 = weaveOver(cell_1, st_1);
    float ny = (f_5.y > 0.5) ? 1.0 : -1.0;
    float nx = (f_5.x > 0.5) ? 1.0 : -1.0;
    float _e163 = weaveOver(cell_1 + metal::float2(0.0, ny), st_1);
    float oW = metal::mix(_e147, _e163, 0.5 * metal::smoothstep(0.0, 0.5, metal::abs(f_5.y - 0.5)));
    float _e179 = weaveOver(cell_1 + metal::float2(nx, 0.0), st_1);
    float oF = metal::mix(1.0 - _e147, 1.0 - _e179, 0.5 * metal::smoothstep(0.0, 0.5, metal::abs(f_5.x - 0.5)));
    float _e201 = mVnoise(metal::float2(p_13.x * 11.0, p_13.y * 1.6), seed_4 + 3.3);
    float _e211 = mVnoise(metal::float2(p_13.x * 1.6, p_13.y * 11.0), seed_4 + 5.9);
    float _e212 = dip;
    float hW = (sw * (1.0 - (_e212 * (1.0 - oW)))) * (0.88 + (0.24 * _e201));
    float _e224 = dip;
    float hF = (sf * (1.0 - (_e224 * (1.0 - oF)))) * (0.88 + (0.24 * _e211));
    w.h = 0.28 + (0.72 * metal::max(hW, hF));
    w.overU = (hW >= hF) ? 1.0 : 0.0;
    w.tint = ((hW >= hF) ? _e49 : _e56) - 0.5;
    Weave _e253 = w;
    return _e253;
}

float perFloor(
    float scale,
    float lo,
    float s0_
) {
    return lo * metal::clamp(scale / s0_, 0.0, 1.0);
}

float gridCellDist(
    metal::float2 cell,
    float structure
) {
    if (structure < 0.5) {
        return metal::max(metal::abs(cell.x), metal::abs(cell.y));
    } else {
        if (structure < 1.5) {
            return metal::length(cell);
        } else {
            return metal::abs(cell.x) + metal::abs(cell.y);
        }
    }
}

float gridBarHeight(
    metal::float2 uv_4,
    float per,
    float thickness,
    float structure_1
) {
    metal::float2 cell_2 = metal::fract(uv_4 * per) - metal::float2(0.5);
    float _e9 = gridCellDist(cell_2, structure_1);
    return 1.0 - metal::smoothstep(thickness - 0.02, thickness + 0.02, _e9);
}

float printBead(
    float t
) {
    return metal::sqrt(metal::max(0.0, 1.0 - (((2.0 * t) - 1.0) * ((2.0 * t) - 1.0))));
}

PrintOut printField(
    Mat m_6,
    metal::float3 wp_1,
    metal::float3 n_4
) {
    float hz = {};
    bool local_62 = {};
    float li_3 = {};
    float t_1 = {};
    bool local_63 = {};
    bool local_64 = {};
    bool local_65 = {};
    bool local_66 = {};
    bool local_67 = {};
    PrintOut o_2 = {};
    metal::float3x3 _e3 = grainRot(m_6);
    metal::float3 lp = metal::transpose(_e3) * wp_1;
    metal::float3 ln = metal::transpose(_e3) * n_4;
    metal::float3 lc = metal::transpose(_e3) * m_6.veinCol;
    metal::float2 q_2 = lp.xy - lc.xy;
    float L_2 = metal::max(m_6.veinScale, 1.0);
    float hb = (lp.z - lc.z) * L_2;
    float O = m_6.redox;
    hz = hb - O;
    if (metal::abs(m_6.hue) > 0.5) {
        local_62 = hb >= m_6.clastCol[1];
    } else {
        local_62 = false;
    }
    bool _e34 = local_62;
    if (_e34) {
        float _e35 = hz;
        hz = _e35 - (metal::sign(m_6.hue) * metal::fract((metal::atan2(q_2.y, q_2.x) - m_6.clastCol[0]) * 0.15915494));
    }
    float _e49 = hz;
    li_3 = metal::floor(_e49);
    float _e52 = hz;
    float _e53 = li_3;
    t_1 = _e52 - _e53;
    if (O > 0.0) {
        local_63 = hb >= 0.0;
    } else {
        local_63 = false;
    }
    bool _e63 = local_63;
    if (_e63) {
        local_64 = hb < O;
    } else {
        local_64 = false;
    }
    bool _e68 = local_64;
    if (_e68) {
        li_3 = -1.0;
        t_1 = hb / O;
    }
    float _e71 = li_3;
    float _e76 = mHash21_(metal::float2(_e71, m_6.seed * 7.0));
    float wob = metal::clamp(m_6.warp, 0.0, 1.0);
    float _e81 = t_1;
    float _e82 = printBead(_e81);
    float bead = _e82 * (1.0 + ((wob * 0.6) * (_e76 - 0.5)));
    float beadAmp = (m_6.structure > 0.5) ? 0.15 : 0.4;
    float _e99 = t_1;
    float hSide = metal::mix(beadAmp * bead, ln.z * (_e99 - 0.5), ln.z * ln.z);
    float Lw = metal::max(m_6.clastScale, 1.0);
    float bot = m_6.clastRand;
    if (ln.z < 0.0) {
        local_65 = bot > 0.5;
    } else {
        local_65 = false;
    }
    bool down = local_65;
    if (down) {
        local_66 = bot > 2.5;
    } else {
        local_66 = false;
    }
    bool _e125 = local_66;
    if (_e125) {
        local_67 = hb <= (metal::max(O, 1.0) + 0.25);
    } else {
        local_67 = false;
    }
    bool glass = local_67;
    float fm = down ? ((bot > 2.5) ? 1.0 : (bot - 1.0)) : m_6.speckle;
    float tq = (fm > 0.5) ? metal::fract(metal::length(q_2) * Lw) : metal::fract(((q_2.x + q_2.y) * 0.70710677) * Lw);
    float _e156 = printBead(tq);
    float wTop = (m_6.structure < 0.5) ? metal::smoothstep(0.985, 0.999, metal::abs(ln.z)) : 0.0;
    o_2.h = metal::mix(hSide, 0.4 * _e156, wTop);
    float _e173 = t_1;
    float _e174 = printBead(_e173);
    o_2.groove = metal::mix(metal::pow(1.0 - metal::clamp(_e174, 0.0, 1.0), 1.5), metal::pow(1.0 - _e156, 1.5), wTop);
    o_2.layerVar = 1.0 + ((wob * 0.1) * (_e76 - 0.5));
    o_2.gloss = 0.0;
    if (glass) {
        float wg = metal::smoothstep(0.985, 0.999, -(ln.z));
        float _e204 = o_2.h;
        o_2.h = metal::mix(_e204, 0.04 * _e156, wg);
        float _e210 = o_2.groove;
        o_2.groove = metal::mix(_e210, 0.12 * metal::pow(1.0 - _e156, 1.5), wg);
        o_2.gloss = wg;
    }
    PrintOut _e219 = o_2;
    return _e219;
}

metal::float2 mWarp(
    metal::float2 uv_5,
    float per_1,
    float amt,
    float seed_5
) {
    if (per_1 <= 0.0) {
        return uv_5;
    }
    float _e12 = mFbm((uv_5 * per_1) + metal::float2(0.0, 0.0), 4, seed_5);
    float _e19 = mFbm((uv_5 * per_1) + metal::float2(5.2, 1.3), 4, seed_5);
    float _e30 = mFbm(((uv_5 * per_1) + (3.0 * metal::float2(_e12, _e19))) + metal::float2(1.7, 9.2), 4, seed_5);
    float _e41 = mFbm(((uv_5 * per_1) + (3.0 * metal::float2(_e12, _e19))) + metal::float2(8.3, 2.8), 4, seed_5);
    return uv_5 + ((amt * (metal::float2(_e30, _e41) - metal::float2(0.5))) / metal::float2(per_1));
}

float bumpField(
    metal::float2 uv_6,
    float per_2,
    float warp,
    float seed_6
) {
    metal::float2 _e4 = mWarp(uv_6, per_2, warp, seed_6);
    float _e7 = mFbm(_e4 * per_2, 5, seed_6);
    return _e7;
}

float bumpHeight(
    Mat m_7,
    metal::float3 wp_2,
    metal::float3 n_5
) {
    bool local_68 = {};
    bool local_69 = {};
    bool local_70 = {};
    bool local_71 = {};
    bool local_72 = {};
    metal::float3 an = metal::pow(metal::abs(n_5), metal::float3(4.0));
    float wsum = ((an.x + an.y) + an.z) + 0.00001;
    float scaleDiv = metal::clamp((m_7.bumpScale <= 0.0) ? 1.0 : m_7.bumpScale, 0.1, 30.0);
    if (m_7.kind > 1.5) {
        local_68 = m_7.kind < 2.5;
    } else {
        local_68 = false;
    }
    bool _e32 = local_68;
    if (_e32) {
        metal::float3x3 _e33 = grainRot(m_7);
        metal::float3 _e34 = grainWP(m_7, _e33, wp_2);
        metal::float3 _e35 = grainN(m_7, _e33, n_5);
        metal::float3 ang = metal::pow(metal::abs(_e35), metal::float3(4.0));
        float wsumg = ((ang.x + ang.y) + ang.z) + 0.00001;
        float _e47 = wovenPitch(m_7);
        float pitch_1 = _e47 / scaleDiv;
        Weave _e53 = wovenCell(_e34.yz, pitch_1, m_7.warp, m_7.seed, m_7.structure);
        Weave _e58 = wovenCell(_e34.zx, pitch_1, m_7.warp, m_7.seed, m_7.structure);
        Weave _e63 = wovenCell(_e34.xy, pitch_1, m_7.warp, m_7.seed, m_7.structure);
        return (((_e53.h * ang.x) + (_e58.h * ang.y)) + (_e63.h * ang.z)) / wsumg;
    }
    if (m_7.kind > 2.5) {
        local_69 = m_7.kind < 3.5;
    } else {
        local_69 = false;
    }
    bool _e85 = local_69;
    if (_e85) {
        metal::float3x3 _e86 = grainRot(m_7);
        metal::float3 _e87 = grainWP(m_7, _e86, wp_2);
        metal::float3 _e88 = grainN(m_7, _e86, n_5);
        metal::float3 ang_1 = metal::pow(metal::abs(_e88), metal::float3(4.0));
        float wsumg_1 = ((ang_1.x + ang_1.y) + ang_1.z) + 0.00001;
        float _e106 = perFloor(m_7.veinScale, 2.0, 0.5);
        float per1_ = metal::min(metal::max(m_7.veinScale * 4.0, _e106), 40.0) / scaleDiv;
        float _e117 = perFloor(m_7.veinScale, 1.5, 0.5);
        float per2_ = metal::min(metal::max(m_7.veinScale * 3.0, _e117), 30.0) / scaleDiv;
        float _e131 = mFbm(metal::float2(_e87.y * per1_, (_e87.z * per1_) / 6.0), 5, m_7.seed);
        float _e140 = mFbm(metal::float2(_e87.x * per1_, (_e87.z * per1_) / 6.0), 5, m_7.seed);
        float _e147 = mFbm(metal::float2(_e87.x, _e87.y) * per2_, 4, m_7.seed);
        return (((_e131 * ang_1.x) + (_e140 * ang_1.y)) + (_e147 * ang_1.z)) / wsumg_1;
    }
    if (m_7.kind > 3.5) {
        local_70 = m_7.kind < 4.5;
    } else {
        local_70 = false;
    }
    bool _e166 = local_70;
    if (_e166) {
        metal::float3x3 _e167 = grainRot(m_7);
        metal::float3 _e168 = grainWP(m_7, _e167, wp_2);
        metal::float3 _e169 = grainN(m_7, _e167, n_5);
        metal::float3 ang_2 = metal::pow(metal::abs(_e169), metal::float3(4.0));
        float wsumg_2 = ((ang_2.x + ang_2.y) + ang_2.z) + 0.00001;
        float per_3 = metal::clamp(m_7.veinScale * 4.0, 2.0, 160.0) / scaleDiv;
        float thickness_1 = 0.5 * (1.0 - metal::clamp(m_7.veinContrast, 0.0, 0.92));
        float _e198 = gridBarHeight(_e168.yz, per_3, thickness_1, m_7.structure);
        float _e201 = gridBarHeight(_e168.zx, per_3, thickness_1, m_7.structure);
        float _e204 = gridBarHeight(_e168.xy, per_3, thickness_1, m_7.structure);
        return (((_e198 * ang_2.x) + (_e201 * ang_2.y)) + (_e204 * ang_2.z)) / wsumg_2;
    }
    if (m_7.kind > 6.5) {
        local_71 = m_7.kind < 7.5;
    } else {
        local_71 = false;
    }
    bool _e223 = local_71;
    if (_e223) {
        PrintOut _e224 = printField(m_7, wp_2, n_5);
        return _e224.h;
    }
    float _e238 = perFloor(m_7.veinScale, 2.0, 0.5);
    if (m_7.kind > 0.5) {
        local_72 = m_7.kind < 5.5;
    } else {
        local_72 = false;
    }
    bool _e251 = local_72;
    float vper = _e251 ? metal::min(metal::max(m_7.veinScale * 2.0, _e238), 20.0) : metal::clamp(m_7.veinScale * 2.0, 2.0, 20.0);
    float per_4 = vper / scaleDiv;
    float _e257 = bumpField(wp_2.yz, per_4, m_7.warp, m_7.seed);
    float _e261 = bumpField(wp_2.zx, per_4, m_7.warp, m_7.seed);
    float _e265 = bumpField(wp_2.xy, per_4, m_7.warp, m_7.seed);
    return (((_e257 * an.x) + (_e261 * an.y)) + (_e265 * an.z)) / wsum;
}

float reliefSurfaceY(
    Mat m_8,
    metal::float3 p_2,
    float depth_1,
    constant U& u
) {
    float _e7 = bumpHeight(m_8, p_2, metal::float3(0.0, 1.0, 0.0));
    float hb_1 = metal::clamp(_e7, 0.0, 1.0);
    float _e13 = u.groundY;
    return _e13 - (depth_1 * (1.0 - hb_1));
}

float reliefF(
    Mat m_9,
    metal::float3 ro_4,
    metal::float3 rd_3,
    float t_2,
    float depth_2,
    constant U& u
) {
    metal::float3 p_14 = ro_4 + (rd_3 * t_2);
    float _e8 = reliefSurfaceY(m_9, p_14, depth_2, u);
    return p_14.y - _e8;
}

float reliefCoveF(
    Mat m_10,
    metal::float3 cen,
    float coveR,
    metal::float3 ro_5,
    metal::float3 rd_4,
    float t_3,
    float depth_3
) {
    metal::float3 p_15 = ro_5 + (rd_4 * t_3);
    float d_9 = metal::length(p_15 - cen);
    metal::float3 nn = (cen - p_15) / metal::float3(metal::max(d_9, 0.000001));
    float _e16 = bumpHeight(m_10, p_15, nn);
    float hb_2 = metal::clamp(_e16, 0.0, 1.0);
    return (coveR + (depth_3 * (1.0 - hb_2))) - d_9;
}

Mat getMat(
    uint i_3,
    device type_9 const& mats,
    constant _mslBufferSizes& _buffer_sizes
) {
    Mat m_11 = {};
    metal::float4 a_14 = mats[i_3 * 13u];
    metal::float4 b_7 = mats[(i_3 * 13u) + 1u];
    metal::float4 c_14 = mats[(i_3 * 13u) + 2u];
    metal::float4 d_10 = mats[(i_3 * 13u) + 3u];
    metal::float4 e_1 = mats[(i_3 * 13u) + 4u];
    metal::float4 g_4 = mats[(i_3 * 13u) + 5u];
    metal::float4 h2_ = mats[(i_3 * 13u) + 6u];
    metal::float4 k2_ = mats[(i_3 * 13u) + 7u];
    metal::float4 x2_1 = mats[(i_3 * 13u) + 8u];
    metal::float4 x3_ = mats[(i_3 * 13u) + 9u];
    metal::float4 x4_1 = mats[(i_3 * 13u) + 10u];
    metal::float4 x5_ = mats[(i_3 * 13u) + 11u];
    metal::float4 x6_ = mats[(i_3 * 13u) + 12u];
    m_11.base = a_14.xyz;
    m_11.metallic = a_14.w;
    m_11.rough = b_7.x;
    m_11.ior = b_7.y;
    m_11.trans = b_7.z;
    m_11.alpha = b_7.w;
    m_11.emis = c_14.xyz;
    m_11.sheen = c_14.w;
    m_11.coat = d_10.x;
    m_11.coatRough = d_10.y;
    m_11.kind = d_10.z;
    m_11.structure = d_10.w;
    m_11.veinCol = e_1.xyz;
    m_11.veinScale = e_1.w;
    m_11.clastCol = g_4.xyz;
    m_11.veinContrast = g_4.w;
    m_11.warp = h2_.x;
    m_11.redox = h2_.y;
    m_11.speckle = h2_.z;
    m_11.clastScale = h2_.w;
    m_11.clastRand = k2_.x;
    m_11.hue = k2_.y;
    m_11.seed = k2_.z;
    m_11.absorb = k2_.w;
    m_11.aniso = x2_1.x;
    m_11.sss = x2_1.y;
    m_11.dispersion = x2_1.z;
    m_11.bump = x2_1.w;
    m_11.bumpScale = x3_.x;
    m_11.grainAxis = x3_.yzw;
    m_11.phantom = x4_1.x;
    m_11.frontOp = x4_1.y;
    m_11.edgeOp = x4_1.z;
    m_11.falloff = x4_1.w;
    m_11.filmIor = x5_.x;
    m_11.thicknessNm = x5_.y;
    m_11.isolate = x5_.z;
    m_11.reliefDepth = x6_.x;
    m_11.texLayer = x6_.y;
    m_11.texScale = x6_.z;
    float mapsF = metal::floor(x6_.w / 524288.0);
    float mapsW = x6_.w - mapsF * 524288.0;
    m_11.texAspect = 1.0;
    if (mapsF > 0.5) {
        float aspS = metal::floor(x6_.z / 2048.0);
        m_11.texScale = aspS / 100.0;
        m_11.texAspect = metal::exp2((x6_.z - aspS * 2048.0 - 1024.0) / 128.0);
    }
    float mapsQ = metal::floor(mapsW / 8.0);
    float mapsR = mapsW - mapsQ * 8.0;
    m_11.texMetal = metal::floor(mapsR / 4.0);
    m_11.texMode = mapsR - m_11.texMetal * 4.0;
    m_11.texNormal = metal::floor(mapsQ / 256.0);
    m_11.texRough = mapsQ - m_11.texNormal * 256.0;
    m_11.mottleSoft = x5_.w;
    Mat _e175 = m_11;
    return _e175;
}

void groundHit(
    metal::float3 ro_6,
    metal::float3 rd_5,
    thread float& tBest_2,
    thread Hit& h_1,
    bool primary,
    constant U& u,
    device type_9 const& mats,
    device type_10 const& partMats,
    constant _mslBufferSizes& _buffer_sizes
) {
    bool local_73 = {};
    bool local_74 = {};
    bool local_75 = {};
    bool local_76 = {};
    float tPrevC = {};
    float hitC = -1.0;
    uint i_4 = 1u;
    float lo_1 = {};
    float hi = {};
    uint k_1 = {};
    bool local_77 = {};
    bool local_78 = {};
    float tA = {};
    float tPrev = {};
    float hitT = -1.0;
    uint i_5 = 1u;
    float lo_2 = {};
    float hi_1 = {};
    uint k_2 = {};
    bool local_79 = {};
    uint _e7 = u.groundPart;
    if (_e7 == 4294967295u) {
        return;
    }
    uint _e13 = u.groundPart;
    uint _e15 = partMats[_e13];
    if ((_e15 & 2147483648u) != 0u) {
        return;
    }
    if (primary) {
        uint _e24 = u.envVis;
        local_73 = _e24 == 0u;
    } else {
        local_73 = false;
    }
    bool _e28 = local_73;
    if (_e28) {
        float _e34 = u.backdrop.x;
        local_74 = _e34 < 0.5;
    } else {
        local_74 = false;
    }
    bool _e38 = local_74;
    if (_e38) {
        float _e42 = u.camPos[0];
        float _e46 = u.camPos[1];
        float _e49 = u.groundY;
        float _e54 = u.camPos[2];
        float D = metal::length(metal::float3(_e42, _e46 - _e49, _e54));
        float _e60 = u.stage.x;
        float coveR_1 = metal::max(_e60, 8.0 * D);
        float _e66 = u.groundY;
        metal::float3 cen_1 = metal::float3(0.0, _e66 + coveR_1, 0.0);
        metal::float3 oc = ro_6 - cen_1;
        float c2_ = metal::dot(oc, oc);
        if (c2_ < (coveR_1 * coveR_1)) {
            float bq = metal::dot(oc, rd_5);
            float disc = (bq * bq) - (c2_ - (coveR_1 * coveR_1));
            float t_9 = -(bq) + metal::sqrt(metal::max(disc, 0.0));
            uint _e88 = u.groundPart;
            uint _e90 = partMats[_e88];
            uint gmiC = _e90 & 2147483647u;
            float _e100 = mats[(gmiC * 13u) + 12u].x;
            float depthC = metal::max(_e100, 0.0);
            if (t_9 > 0.0001) {
                local_75 = depthC > 0.0;
            } else {
                local_75 = false;
            }
            bool _e110 = local_75;
            if (_e110) {
                float _e113 = tBest_2;
                local_76 = t_9 < _e113;
            } else {
                local_76 = false;
            }
            bool _e116 = local_76;
            if (_e116) {
                float rOut = coveR_1 + depthC;
                float disc2_ = (bq * bq) - (c2_ - (rOut * rOut));
                float t2_2 = -(bq) + metal::sqrt(metal::max(disc2_, 0.0));
                Mat _e127 = getMat(gmiC, mats, _buffer_sizes);
                metal::float3 radAt = metal::normalize((ro_6 + (rd_5 * t_9)) - cen_1);
                float latC = metal::length(rd_5 - (radAt * metal::dot(rd_5, radAt)));
                float _e137 = reliefSteps(t2_2 - t_9, latC, depthC);
                float dtC = (t2_2 - t_9) / _e137;
                tPrevC = t_9;
                float _e143 = reliefCoveF(_e127, cen_1, coveR_1, ro_6, rd_5, t_9, depthC);
                if (_e143 <= 0.0) {
                    hitC = t_9;
                } else {
                    uint2 loop_bound_5 = uint2(4294967295u);
                    bool loop_init_5 = true;
                    while(true) {
                        if (metal::all(loop_bound_5 == uint2(0u))) { break; }
                        loop_bound_5 -= uint2(loop_bound_5.y == 0u, 1u);
                        if (!loop_init_5) {
                            uint _e179 = i_4;
                            i_4 = _e179 + 1u;
                        }
                        loop_init_5 = false;
                        uint _e148 = i_4;
                        if (_e148 <= naga_f2u32(_e137)) {
                        } else {
                            break;
                        }
                        {
                            uint _e151 = i_4;
                            float tc = t_9 + (dtC * static_cast<float>(_e151));
                            float _e155 = reliefCoveF(_e127, cen_1, coveR_1, ro_6, rd_5, tc, depthC);
                            if (_e155 <= 0.0) {
                                float _e158 = tPrevC;
                                lo_1 = _e158;
                                hi = tc;
                                k_1 = 0u;
                                uint2 loop_bound_6 = uint2(4294967295u);
                                bool loop_init_6 = true;
                                while(true) {
                                    if (metal::all(loop_bound_6 == uint2(0u))) { break; }
                                    loop_bound_6 -= uint2(loop_bound_6.y == 0u, 1u);
                                    if (!loop_init_6) {
                                        uint _e175 = k_1;
                                        k_1 = _e175 + 1u;
                                    }
                                    loop_init_6 = false;
                                    uint _e163 = k_1;
                                    if (_e163 < RELIEF_REFINE) {
                                    } else {
                                        break;
                                    }
                                    {
                                        float _e166 = lo_1;
                                        float _e167 = hi;
                                        float mid = 0.5 * (_e166 + _e167);
                                        float _e171 = reliefCoveF(_e127, cen_1, coveR_1, ro_6, rd_5, mid, depthC);
                                        if (_e171 <= 0.0) {
                                            hi = mid;
                                        } else {
                                            lo_1 = mid;
                                        }
                                    }
                                }
                                float _e177 = hi;
                                hitC = _e177;
                                break;
                            }
                            tPrevC = tc;
                        }
                    }
                }
                float _e181 = hitC;
                if (_e181 < 0.0) {
                    hitC = t_9;
                }
                float _e184 = hitC;
                tBest_2 = _e184;
                float _e185 = hitC;
                metal::float3 pC = ro_6 + (rd_5 * _e185);
                float dC = metal::length(pC - cen_1);
                metal::float3 inw = (cen_1 - pC) / metal::float3(metal::max(dC, 0.000001));
                metal::float3x3 _e195 = onb(inw);
                metal::float3 tu = _e195[0];
                metal::float3 tv_1 = _e195[1];
                float epsC = metal::clamp(dtC * latC, 0.0002, 0.05);
                float _e202 = bumpHeight(_e127, pC, inw);
                float c0_ = depthC * (1.0 - metal::clamp(_e202, 0.0, 1.0));
                float _e211 = bumpHeight(_e127, pC + (tu * epsC), inw);
                float cu = depthC * (1.0 - metal::clamp(_e211, 0.0, 1.0));
                float _e220 = bumpHeight(_e127, pC + (tv_1 * epsC), inw);
                float cv = depthC * (1.0 - metal::clamp(_e220, 0.0, 1.0));
                metal::float3 nC = metal::normalize((inw + (((cu - c0_) / epsC) * tu)) + (((cv - c0_) / epsC) * tv_1));
                float _e237 = hitC;
                h_1.t = _e237;
                h_1.n = nC;
                h_1.gn = inw;
                uint _e243 = u.groundPart;
                h_1.mp = _e243;
                h_1.carved = true;
                return;
            }
            if (t_9 > 0.0001) {
                float _e250 = tBest_2;
                local_77 = t_9 < _e250;
            } else {
                local_77 = false;
            }
            bool _e253 = local_77;
            if (_e253) {
                tBest_2 = t_9;
                metal::float3 n_21 = metal::normalize(cen_1 - (ro_6 + (rd_5 * t_9)));
                h_1.t = t_9;
                h_1.n = n_21;
                h_1.gn = n_21;
                uint _e264 = u.groundPart;
                h_1.mp = _e264;
                h_1.carved = false;
            }
            return;
        }
    }
    if (metal::abs(rd_5.y) < 0.0000001) {
        return;
    }
    float _e273 = u.groundY;
    float tPlane = (_e273 - ro_6.y) / rd_5.y;
    uint _e281 = u.groundPart;
    uint _e283 = partMats[_e281];
    uint gmi = _e283 & 2147483647u;
    float _e293 = mats[(gmi * 13u) + 12u].x;
    float depth_4 = metal::max(_e293, 0.0);
    if (depth_4 <= 0.0) {
        if (!((tPlane < 0.0001))) {
            float _e303 = tBest_2;
            local_78 = tPlane >= _e303;
        } else {
            local_78 = true;
        }
        bool _e306 = local_78;
        if (_e306) {
            return;
        }
        tBest_2 = tPlane;
        h_1.t = tPlane;
        h_1.n = metal::float3(0.0, 1.0, 0.0);
        h_1.gn = metal::float3(0.0, 1.0, 0.0);
        uint _e321 = u.groundPart;
        h_1.mp = _e321;
        h_1.carved = false;
        return;
    }
    float _e326 = u.groundY;
    float tFloor = ((_e326 - depth_4) - ro_6.y) / rd_5.y;
    tA = metal::max(metal::min(tPlane, tFloor), 0.0001);
    float _e337 = tBest_2;
    float tB = metal::min(metal::max(tPlane, tFloor), _e337);
    float _e339 = tA;
    if (_e339 >= tB) {
        return;
    }
    Mat _e341 = getMat(gmi, mats, _buffer_sizes);
    float _e342 = tA;
    float _e348 = reliefSteps(tB - _e342, metal::length(metal::float2(rd_5.x, rd_5.z)), depth_4);
    float _e349 = tA;
    float dt = (tB - _e349) / _e348;
    uint stepCount = naga_f2u32(_e348);
    float _e353 = tA;
    tPrev = _e353;
    float _e357 = tA;
    float _e358 = reliefF(_e341, ro_6, rd_5, _e357, depth_4, u);
    if (_e358 <= 0.0) {
        float _e361 = tA;
        hitT = _e361;
    } else {
        uint2 loop_bound_7 = uint2(4294967295u);
        bool loop_init_7 = true;
        while(true) {
            if (metal::all(loop_bound_7 == uint2(0u))) { break; }
            loop_bound_7 -= uint2(loop_bound_7.y == 0u, 1u);
            if (!loop_init_7) {
                uint _e395 = i_5;
                i_5 = _e395 + 1u;
            }
            loop_init_7 = false;
            uint _e364 = i_5;
            if (_e364 <= stepCount) {
            } else {
                break;
            }
            {
                float _e366 = tA;
                uint _e367 = i_5;
                float tc_1 = _e366 + (dt * static_cast<float>(_e367));
                float _e371 = reliefF(_e341, ro_6, rd_5, tc_1, depth_4, u);
                if (_e371 <= 0.0) {
                    float _e374 = tPrev;
                    lo_2 = _e374;
                    hi_1 = tc_1;
                    k_2 = 0u;
                    uint2 loop_bound_8 = uint2(4294967295u);
                    bool loop_init_8 = true;
                    while(true) {
                        if (metal::all(loop_bound_8 == uint2(0u))) { break; }
                        loop_bound_8 -= uint2(loop_bound_8.y == 0u, 1u);
                        if (!loop_init_8) {
                            uint _e391 = k_2;
                            k_2 = _e391 + 1u;
                        }
                        loop_init_8 = false;
                        uint _e379 = k_2;
                        if (_e379 < RELIEF_REFINE) {
                        } else {
                            break;
                        }
                        {
                            float _e382 = lo_2;
                            float _e383 = hi_1;
                            float mid_1 = 0.5 * (_e382 + _e383);
                            float _e387 = reliefF(_e341, ro_6, rd_5, mid_1, depth_4, u);
                            if (_e387 <= 0.0) {
                                hi_1 = mid_1;
                            } else {
                                lo_2 = mid_1;
                            }
                        }
                    }
                    float _e393 = hi_1;
                    hitT = _e393;
                    break;
                }
                tPrev = tc_1;
            }
        }
    }
    float _e397 = hitT;
    if (_e397 < 0.0) {
        if (rd_5.y >= 0.0) {
            return;
        }
        hitT = tPlane;
        float _e403 = hitT;
        if (!((_e403 < 0.0001))) {
            float _e409 = hitT;
            float _e410 = tBest_2;
            local_79 = _e409 >= _e410;
        } else {
            local_79 = true;
        }
        bool _e413 = local_79;
        if (_e413) {
            return;
        }
    }
    float _e414 = hitT;
    tBest_2 = _e414;
    float _e415 = hitT;
    metal::float3 hp_6 = ro_6 + (rd_5 * _e415);
    float eps_1 = metal::clamp(dt * metal::length(metal::float2(rd_5.x, rd_5.z)), 0.0002, 0.05);
    float _e426 = reliefSurfaceY(_e341, hp_6, depth_4, u);
    float _e431 = reliefSurfaceY(_e341, hp_6 + metal::float3(eps_1, 0.0, 0.0), depth_4, u);
    float dX = (_e431 - _e426) / eps_1;
    float _e438 = reliefSurfaceY(_e341, hp_6 + metal::float3(0.0, 0.0, eps_1), depth_4, u);
    float dZ = (_e438 - _e426) / eps_1;
    metal::float3 rn = metal::normalize(metal::float3(-(dX), 1.0, -(dZ)));
    float _e447 = hitT;
    h_1.t = _e447;
    h_1.n = rn;
    h_1.gn = metal::float3(0.0, 1.0, 0.0);
    uint _e457 = u.groundPart;
    h_1.mp = _e457;
    h_1.carved = true;
    return;
}

void volShellHit(
    metal::float3 ro_7,
    metal::float3 rd_6,
    thread float& tBest_3,
    thread Hit& h_2,
    device type_10 const& partMats,
    constant VolInfo& volInfo,
    constant _mslBufferSizes& _buffer_sizes
) {
    bool local_80 = {};
    bool local_81 = {};
    float _e7 = volInfo.dims.w;
    if (_e7 < 0.0) {
        return;
    }
    float _e14 = volInfo.dims.w;
    uint _e17 = partMats[naga_f2u32(_e14)];
    if ((_e17 & 2147483648u) != 0u) {
        return;
    }
    metal::float4 _e24 = volInfo.origin;
    metal::float3 lo_5 = _e24.xyz;
    metal::float4 _e28 = volInfo.dims;
    float _e33 = volInfo.origin.w;
    metal::float3 hi_4 = lo_5 + (_e28.xyz * _e33);
    metal::float3 inv_2 = metal::float3(1.0) / rd_6;
    metal::float3 a_15 = (lo_5 - ro_7) * inv_2;
    metal::float3 b_8 = (hi_4 - ro_7) * inv_2;
    metal::float3 tn = metal::min(a_15, b_8);
    metal::float3 tf = metal::max(a_15, b_8);
    float t0_1 = metal::max(metal::max(tn.x, tn.y), tn.z);
    float t1_3 = metal::min(metal::min(tf.x, tf.y), tf.z);
    if (!((t1_3 <= t0_1))) {
        local_80 = t1_3 <= 0.0001;
    } else {
        local_80 = true;
    }
    bool _e62 = local_80;
    if (_e62) {
        return;
    }
    float t_10 = (t0_1 > 0.0001) ? t0_1 : t1_3;
    float _e66 = tBest_3;
    if (!((t_10 >= _e66))) {
        local_81 = t_10 <= 0.0001;
    } else {
        local_81 = true;
    }
    bool _e74 = local_81;
    if (_e74) {
        return;
    }
    h_2.t = t_10;
    float _e80 = volInfo.dims.w;
    h_2.mp = naga_f2u32(_e80);
    h_2.n = metal::float3(0.0, 1.0, 0.0);
    metal::float3 _e89 = h_2.n;
    h_2.gn = _e89;
    h_2.triId = VOL_SHELL_TRI;
    h_2.carved = false;
    tBest_3 = t_10;
    return;
}

// ---- Metal intersector in place of the web BVH (kernels/native only) ----
// u.backdrop.y carries filter bits written by the native render path; the web writes 0 there and
// the shader reads only backdrop.x. bit 0: some part is hidden (partMats bit 31). bit 1: some part
// is phantom or a field medium (the shadow walk skips both). With no bit set and the section cut
// off every triangle is an unconditional opaque hit, so the traversal never returns to the shader;
// otherwise triangles are forced non-opaque and each candidate is filtered by triHit's rules.
// The original triangle index (LEAN_HIT_ID) is the index into tris/norms/paintBuf.
// Triangles are two-sided in both (triHit tests |det|, Metal culls nothing by default).
bool rtTriAdmits(
    uint ti,
    float t,
    metal::float3 ro,
    metal::float3 rd,
    constant U& u,
    LeanTris tris,
    device type_10 const& partMats
) {
    uint mp = (tris.g.range(ti).y & 1073741823u);
    if ((partMats[mp] & 2147483648u) != 0u) {
        return false;
    }
    if (u.cutAxis >= 0.0) {
        metal::float3 p = ro + (rd * t);
        float c = ((u.cutAxis < 0.5) ? p.x : ((u.cutAxis < 1.5) ? p.y : p.z)) * u.cutSign;
        if (c > u.cutPos) {
            return false;
        }
    }
    return true;
}

// triHit's hit record from the intersector's distance and barycentrics. Metal's (x, y) weight v1 and
// v2, the same roles as triHit's (uu, vv): n = n0 (1 - uu - vv) + n1 uu + n2 vv.
void rtHitRecord(
    uint ti,
    float t,
    metal::float2 bc,
    thread Hit& h,
    LeanTris tris,
    LeanNorms norms
) {
    LeanGeom g = tris.g;
    metal::uint4 r = g.range(ti);
    metal::float3 a = g.corner(ti * 3u);
    metal::float3 e1_ = g.corner((ti * 3u) + 1u) - a;
    metal::float3 e2_ = g.corner((ti * 3u) + 2u) - a;
    float uu = bc.x;
    float vv = bc.y;
    metal::float3 n0_ = g.normal(ti * 3u, r);
    metal::float3 n1_ = g.normal((ti * 3u) + 1u, r);
    metal::float3 n2_ = g.normal((ti * 3u) + 2u, r);
    metal::float3 sn = metal::normalize(((n0_ * ((1.0 - uu) - vv)) + (n1_ * uu)) + (n2_ * vv));
    metal::float3 gn = metal::normalize(metal::cross(e1_, e2_));
    if (metal::dot(gn, sn) < 0.0) {
        gn = -(gn);
    }
    h.t = t;
    h.n = sn;
    h.gn = gn;
    h.mp = r.y & 1073741823u;
    h.triId = ti;
    h.bu = uu;
    h.bv = vv;
    h.carved = false;
}

// intersect()'s triangle pass: nearest admitted triangle with 1e-4 <= t <= tBest (tBest already
// holds the ground / volume-shell hit). Lowers tBest and rewrites h only on a triangle hit.
// Filigrana opacity (spec 115 §3.2; rendre.html filiDecide): a path leaves every cage part out with probability
// u.backdrop.z, drawn per pixel from a rotated golden-ratio sequence over the sample index, so the paths with and without
// the cage come in proportion every few samples. The cage's parts come last; the first rides in u.backdrop.y above the
// filter bits (bits 4 and up). Returns that part for a path that leaves the cage out, else 0xffffffff.
uint rtFiliFrom(constant U& u, uint pix, uint k) {
    if (u.backdrop.z <= 0.0) { return 4294967295u; }
    float x = float(ldHash(pix, 3857u) >> 8u) * 5.9604644775390625e-8 + float(k) * 0.6180339887;
    return (x - metal::floor(x)) < u.backdrop.z ? (uint(u.backdrop.y) >> 4u) : 4294967295u;
}

// A triangle this path keeps: not a cage part when the path leaves the cage out.
bool rtFiliKeeps(uint ti, LeanScene nodes, LeanTris tris) {
    return nodes.filiFrom == 4294967295u || (tris.g.range(ti).y & 1073741823u) < nodes.filiFrom;
}

// sphereHit (rendre.html): the closest-approach form, near root else far root, both past 1e-4, under tBest; a hit beyond
// the section cut is dropped (its far root is not tried, as the web does).
bool rtSphereT(metal::float4 s, metal::float3 ro, metal::float3 rd, float tBest, constant U& u, thread float& tOut) {
    metal::float3 oc = ro - s.xyz;
    float dd = metal::dot(rd, rd);
    float bq = metal::dot(oc, rd) / dd;
    metal::float3 q = oc - bq * rd;
    float disc = s.w * s.w - metal::dot(q, q);
    if (disc < 0.0) { return false; }
    float sq = metal::sqrt(disc / dd);
    float t = -bq - sq;
    if (t < 0.0001) { t = -bq + sq; }
    if (t < 0.0001 || t >= tBest) { return false; }
    if (u.cutAxis >= 0.0) {
        metal::float3 p = ro + rd * t;
        float c = ((u.cutAxis < 0.5) ? p.x : ((u.cutAxis < 1.5) ? p.y : p.z)) * u.cutSign;
        if (c > u.cutPos) { return false; }
    }
    tOut = t;
    return true;
}

// The nearest visible sphere under tBest: its index, or 0xffffffff; tBest lowered to its distance.
uint rtSphereNearest(metal::float3 ro, metal::float3 rd, thread float& tBest, constant U& u, LeanScene nodes, LeanTris tris,
                     device type_10 const& partMats) {
    // every stone is a cage part: a path that leaves the cage out sees none
    if ((uint(u.backdrop.y) & 8u) == 0u || nodes.filiFrom != 4294967295u) { return 4294967295u; }
    metal::raytracing::ray r(ro, rd, 0.0, tBest);
    metal::raytracing::intersection_params p;
    p.assume_geometry_type(metal::raytracing::geometry_type::bounding_box);
    p.accept_any_intersection(false);
    metal::raytracing::intersection_query<> q(r, nodes.sph, p);
    uint best = 4294967295u;
    while (q.next()) {
        uint i = q.get_candidate_primitive_id();
        uint ti = as_type<uint>(nodes.sphBuf[2u + 2u * i].x);
        if ((partMats[tris.g.range(ti).y & 1073741823u] & 2147483648u) != 0u) { continue; }
        float t;
        if (rtSphereT(nodes.sphBuf[1u + 2u * i], ro, rd, tBest, u, t)) {
            tBest = t; best = i;
            q.commit_bounding_box_intersection(t);
        }
    }
    return best;
}

// intersect()'s sphere pass, after the triangles: a nearer sphere rewrites h (normal (p - c) / r, no uv).
void rtSphereHit(metal::float3 ro, metal::float3 rd, thread float& tBest, thread Hit& h, constant U& u, LeanScene nodes,
                 LeanTris tris, device type_10 const& partMats) {
    uint i = rtSphereNearest(ro, rd, tBest, u, nodes, tris, partMats);
    if (i == 4294967295u) { return; }
    metal::float4 s = nodes.sphBuf[1u + 2u * i];
    uint ti = as_type<uint>(nodes.sphBuf[2u + 2u * i].x);
    metal::float3 n = ((ro + rd * tBest) - s.xyz) / s.w;
    h.t = tBest;
    h.n = n;
    h.gn = n;
    h.mp = tris.g.range(ti).y & 1073741823u;
    h.triId = ti;
    h.bu = 0.0;
    h.bv = 0.0;
    h.carved = false;
}

// nearestShadowHit()'s sphere pass, after the triangles: a sphere nearer than what they found.
void rtSphereShadow(metal::float3 ro, metal::float3 rd, thread ShadowHit& out, constant U& u, LeanScene nodes, LeanTris tris,
                    device type_10 const& partMats) {
    float t = out.t;
    uint i = rtSphereNearest(ro, rd, t, u, nodes, tris, partMats);
    if (i == 4294967295u) { return; }
    out.hit = true;
    out.t = t;
    out.mp = tris.g.range(as_type<uint>(nodes.sphBuf[2u + 2u * i].x)).y & 1073741823u;
}

// A hit on a sphere (its placeholder triangle), for the bounce budget.
bool rtIsSphere(uint ti, constant U& u, LeanScene nodes) {
    if ((uint(u.backdrop.y) & 8u) == 0u) { return false; }
    metal::uint4 hd = as_type<metal::uint4>(nodes.sphBuf[0]);
    return ti >= hd.y && ti < hd.z;
}

void rtClosestHit(
    metal::float3 ro,
    metal::float3 rd,
    thread float& tBest,
    thread Hit& h,
    constant U& u,
    LeanScene nodes,
    LeanTris tris,
    LeanNorms norms,
    device type_10 const& partMats
) {
    metal::raytracing::ray r(ro, rd, 0.0001, tBest);
    uint bits = uint(u.backdrop.y) & 3u;
    if ((bits & 1u) == 0u && u.cutAxis < 0.0 && nodes.filiFrom == 4294967295u) {
        metal::raytracing::intersector<LEAN_TAGS> is;
        is.assume_geometry_type(metal::raytracing::geometry_type::triangle);
        LEAN_IDENTITY(is);
        is.accept_any_intersection(false);
        auto res = is.intersect(r, nodes.tri);
        if (res.type == metal::raytracing::intersection_type::triangle) {
            tBest = res.distance;
            rtHitRecord(LEAN_HIT_ID(res), res.distance, res.triangle_barycentric_coord, h, tris, norms);
        }
        return;
    }
    metal::raytracing::intersection_params p;
    p.assume_geometry_type(metal::raytracing::geometry_type::triangle);
    LEAN_IDENTITY(p);
    p.force_opacity(metal::raytracing::forced_opacity::non_opaque);
    p.accept_any_intersection(false);
    metal::raytracing::intersection_query<LEAN_TAGS> q(r, nodes.tri, p);
    while (q.next()) {
        uint ci = LEAN_CAND_ID(q);
        if (rtTriAdmits(ci, q.get_candidate_triangle_distance(), ro, rd, u, tris, partMats) && rtFiliKeeps(ci, nodes, tris)) {
            q.commit_triangle_intersection();
        }
    }
    if (q.get_committed_intersection_type() == metal::raytracing::intersection_type::triangle) {
        float t = q.get_committed_distance();
        tBest = t;
        rtHitRecord(LEAN_COMMIT_ID(q), t, q.get_committed_triangle_barycentric_coord(), h, tris, norms);
    }
}

Hit intersect(
    metal::float3 ro_8,
    metal::float3 rd_7,
    bool primary_1,
    constant U& u,
    LeanScene nodes,
    LeanTris tris,
    LeanNorms norms,
    device type_9 const& mats,
    device type_10 const& partMats,
    constant VolInfo& volInfo,
    constant _mslBufferSizes& _buffer_sizes
) {
    Hit h_3 = {};
    float tBest_4 = 1000000000000000000000000000000.0;
    type_23 stack = {};
    int sp = 0;
    uint node = 0u;
    uint i_6 = {};
    uint n1_ = {};
    uint n2_ = {};
    float t1_ = {};
    float t2_ = {};
    bool local_82 = {};
    bool local_83 = {};
    h_3.t = -1.0;
    h_3.triId = 4294967295u;
    metal::float3 inv_3 = metal::float3(1.0) / rd_7;
    groundHit(ro_8, rd_7, tBest_4, h_3, primary_1, u, mats, partMats, _buffer_sizes);
    volShellHit(ro_8, rd_7, tBest_4, h_3, partMats, volInfo, _buffer_sizes);
    rtClosestHit(ro_8, rd_7, tBest_4, h_3, u, nodes, tris, norms, partMats);
    rtSphereHit(ro_8, rd_7, tBest_4, h_3, u, nodes, tris, partMats);
    float _e116 = h_3.t;
    if (_e116 > 0.0) {
        float _e121 = tBest_4;
        local_83 = _e121 < 1000000000000000000000000000000.0;
    } else {
        local_83 = false;
    }
    bool _e125 = local_83;
    if (_e125) {
        float _e127 = tBest_4;
        h_3.t = _e127;
    } else {
        float _e128 = tBest_4;
        if (_e128 < 1000000000000000000000000000000.0) {
            float _e132 = tBest_4;
            h_3.t = _e132;
        }
    }
    Hit _e133 = h_3;
    return _e133;
}

metal::float3 medSigmaT(
    Mat m_12
) {
    return -(metal::log(metal::clamp(m_12.base, metal::float3(0.001), metal::float3(1.0)))) * metal::max(m_12.veinScale, 0.0);
}

bool isMedium(
    Mat m_13
) {
    bool local_84 = {};
    if (m_13.kind > 5.5) {
        local_84 = m_13.kind < 6.5;
    } else {
        local_84 = false;
    }
    bool _e10 = local_84;
    return _e10;
}

metal::float3 medAlbedo(
    Mat m_14
) {
    return metal::clamp(m_14.veinCol, metal::float3(0.0), metal::float3(1.0));
}

float medPhaseG(
    Mat m_15
) {
    return metal::clamp(m_15.redox, -0.95, 0.95);
}

uint medMaxScatter(
    Mat m_16
) {
    return naga_f2u32(metal::clamp(m_16.clastScale, 1.0, 256.0));
}

bool medScatters(
    Mat m_17
) {
    metal::float3 _e1 = medAlbedo(m_17);
    return metal::max(_e1.x, metal::max(_e1.y, _e1.z)) > 0.0001;
}

bool medHasField(
    Mat m_18,
    uint mp,
    constant VolInfo& volInfo
) {
    bool local_85 = {};
    bool local_86 = {};
    if (m_18.structure > 0.5) {
        float _e10 = volInfo.dims.w;
        local_85 = _e10 >= 0.0;
    } else {
        local_85 = false;
    }
    bool _e14 = local_85;
    if (_e14) {
        float _e20 = volInfo.dims.w;
        local_86 = naga_f2u32(_e20) == mp;
    } else {
        local_86 = false;
    }
    bool _e24 = local_86;
    return _e24;
}

bool medUsesTracking(
    Mat m_19,
    uint mp_1,
    constant VolInfo& volInfo
) {
    bool local_87 = {};
    bool _e2 = medScatters(m_19);
    if (!(_e2)) {
        bool _e6 = medHasField(m_19, mp_1, volInfo);
        local_87 = _e6;
    } else {
        local_87 = true;
    }
    bool _e8 = local_87;
    return _e8;
}

float medSigmaScalar(
    Mat m_20
) {
    metal::float3 _e1 = medSigmaT(m_20);
    return metal::max(_e1.x, metal::max(_e1.y, _e1.z));
}

metal::float3 medSpanSigma(
    metal::float3 absorb,
    float sigS,
    bool scattering
) {
    return scattering ? metal::float3(sigS) : absorb;
}

float hgPhase(
    float g,
    float cosT
) {
    float g2_ = g * g;
    float d_11 = metal::max((1.0 + g2_) - ((2.0 * g) * cosT), 0.000001);
    return (1.0 - g2_) / ((12.566371 * d_11) * metal::sqrt(d_11));
}

metal::int3 naga_f2i32(metal::float3 value) {
    return static_cast<metal::int3>(metal::clamp(value, -2147483600.0, 2147483500.0));
}

float sdfAt(
    metal::float3 wp_3,
    metal::texture3d<float, metal::access::sample> sdfTex,
    constant VolInfo& volInfo
) {
    float acc = 0.0;
    uint k_3 = 0u;
    metal::float4 _e3 = volInfo.dims;
    metal::float3 d_12 = _e3.xyz;
    metal::float4 _e7 = volInfo.origin;
    float _e13 = volInfo.origin.w;
    metal::float3 f_6 = ((wp_3 - _e7.xyz) / metal::float3(_e13)) - metal::float3(0.5);
    metal::float3 i0_1 = metal::floor(f_6);
    metal::float3 t_11 = f_6 - i0_1;
    metal::float3 mx_1 = d_12 - metal::float3(1.0);
    uint2 loop_bound_11 = uint2(4294967295u);
    bool loop_init_10 = true;
    while(true) {
        if (metal::all(loop_bound_11 == uint2(0u))) { break; }
        loop_bound_11 -= uint2(loop_bound_11.y == 0u, 1u);
        if (!loop_init_10) {
            uint _e96 = k_3;
            k_3 = _e96 + 1u;
        }
        loop_init_10 = false;
        uint _e28 = k_3;
        if (_e28 < 8u) {
        } else {
            break;
        }
        {
            uint _e31 = k_3;
            uint _e35 = k_3;
            uint _e41 = k_3;
            metal::float3 o_15 = metal::float3(static_cast<float>(_e31 & 1u), static_cast<float>((_e35 >> 1u) & 1u), static_cast<float>((_e41 >> 2u) & 1u));
            metal::float3 c_15 = metal::clamp(i0_1 + o_15, metal::float3(0.0), mx_1);
            float w_5 = (((o_15.x * t_11.x) + ((1.0 - o_15.x) * (1.0 - t_11.x))) * ((o_15.y * t_11.y) + ((1.0 - o_15.y) * (1.0 - t_11.y)))) * ((o_15.z * t_11.z) + ((1.0 - o_15.z) * (1.0 - t_11.z)));
            float _e87 = acc;
            metal::float4 _e91 = sdfTex.read(metal::uint3(naga_f2i32(c_15)), 0);
            acc = _e87 + (w_5 * _e91.x);
        }
    }
    float _e98 = acc;
    return _e98;
}

float vHash31_(
    metal::float3 p0_1
) {
    metal::float3 p_3 = {};
    p_3 = metal::fract(p0_1 * metal::float3(0.1031, 0.103, 0.0973));
    metal::float3 _e8 = p_3;
    metal::float3 _e9 = p_3;
    metal::float3 _e10 = p_3;
    p_3 = _e8 + metal::float3(metal::dot(_e9, _e10.yzx + metal::float3(33.33)));
    float _e19 = p_3.x;
    float _e21 = p_3.y;
    float _e24 = p_3.z;
    return metal::fract((_e19 + _e21) * _e24);
}

float vNoise3_(
    metal::float3 x_4
) {
    metal::float3 i_17 = metal::floor(x_4);
    metal::float3 f_7 = metal::fract(x_4);
    metal::float3 u_2 = (f_7 * f_7) * (metal::float3(3.0) - (2.0 * f_7));
    float _e15 = vHash31_(i_17 + metal::float3(0.0, 0.0, 0.0));
    float _e21 = vHash31_(i_17 + metal::float3(1.0, 0.0, 0.0));
    float _e27 = vHash31_(i_17 + metal::float3(0.0, 1.0, 0.0));
    float _e33 = vHash31_(i_17 + metal::float3(1.0, 1.0, 0.0));
    float _e39 = vHash31_(i_17 + metal::float3(0.0, 0.0, 1.0));
    float _e45 = vHash31_(i_17 + metal::float3(1.0, 0.0, 1.0));
    float _e51 = vHash31_(i_17 + metal::float3(0.0, 1.0, 1.0));
    float _e57 = vHash31_(i_17 + metal::float3(1.0, 1.0, 1.0));
    return metal::mix(metal::mix(metal::mix(_e15, _e21, u_2.x), metal::mix(_e27, _e33, u_2.x), u_2.y), metal::mix(metal::mix(_e39, _e45, u_2.x), metal::mix(_e51, _e57, u_2.x), u_2.y), u_2.z);
}

float vFbm3_(
    metal::float3 x0_1,
    uint oct_1,
    float seed_7
) {
    float v_1 = 0.0;
    float a_6 = 0.5;
    float norm = 0.0;
    metal::float3 xx_1 = {};
    uint i_7 = 0u;
    xx_1 = x0_1 + metal::float3(seed_7 * 17.13, seed_7 * 9.71, seed_7 * 23.29);
    uint2 loop_bound_12 = uint2(4294967295u);
    bool loop_init_11 = true;
    while(true) {
        if (metal::all(loop_bound_12 == uint2(0u))) { break; }
        loop_bound_12 -= uint2(loop_bound_12.y == 0u, 1u);
        if (!loop_init_11) {
            uint _e41 = i_7;
            i_7 = _e41 + 1u;
        }
        loop_init_11 = false;
        uint _e20 = i_7;
        if (_e20 < 6u) {
        } else {
            break;
        }
        {
            uint _e23 = i_7;
            if (_e23 >= oct_1) {
                break;
            }
            float _e25 = v_1;
            float _e26 = a_6;
            metal::float3 _e27 = xx_1;
            float _e28 = vNoise3_(_e27);
            v_1 = _e25 + (_e26 * _e28);
            float _e31 = norm;
            float _e32 = a_6;
            norm = _e31 + _e32;
            metal::float3 _e34 = xx_1;
            xx_1 = _e34 * 2.02;
            float _e37 = a_6;
            a_6 = _e37 * 0.5;
        }
    }
    float _e43 = v_1;
    float _e44 = norm;
    float _e46 = norm;
    return (_e46 > 0.0) ? (_e43 / _e44) : 0.0;
}

float volDetail(
    metal::float3 p_4,
    uint li_4,
    constant VolInfo& volInfo
) {
    VolLayer L_3 = volInfo.layers.inner[li_4];
    metal::float3 q_3 = (p_4 - (L_3.drift.xyz * (L_3.seedT.y * L_3.drift.w))) * L_3.fao.x;
    float _e26 = vFbm3_(q_3, naga_f2u32(metal::clamp(L_3.fao.z, 1.0, 6.0)), L_3.seedT.x);
    float a_16 = metal::clamp(L_3.fao.y, 0.0, 1.0);
    return metal::mix(1.0 - a_16, 1.0, metal::clamp(_e26, 0.0, 1.0));
}

float volLayer(
    metal::float3 p_5,
    uint li_5,
    constant VolInfo& volInfo
) {
    bool local_88 = {};
    VolLayer L_4 = volInfo.layers.inner[li_5];
    float kind_1 = L_4.fao.w;
    if (!((kind_1 < 0.5))) {
        local_88 = kind_1 > 2.5;
    } else {
        local_88 = true;
    }
    bool _e16 = local_88;
    if (_e16) {
        return 0.0;
    }
    metal::float3 q_4 = (p_5 - (L_4.drift.xyz * (L_4.seedT.y * L_4.drift.w))) * L_4.fao.x;
    float _e38 = vFbm3_(q_4, naga_f2u32(metal::clamp(L_4.fao.z, 1.0, 6.0)), L_4.seedT.x);
    float s_12 = (kind_1 > 1.5) ? ((0.5 - metal::abs(_e38 - 0.5)) - 0.25) : (_e38 - 0.5);
    return s_12 * L_4.fao.y;
}

float volPotentialC(
    metal::float3 p_6,
    uint li_6,
    uint c_4,
    constant VolInfo& volInfo
) {
    VolLayer L_5 = volInfo.layers.inner[li_6];
    uint oct_2 = naga_f2u32(metal::clamp(L_5.fao.z, 1.0, 6.0));
    metal::float3 q_5 = (p_6 - (L_5.drift.xyz * (L_5.seedT.y * L_5.drift.w))) * L_5.fao.x;
    float so_1 = (c_4 == 2u) ? 97.0 : ((c_4 == 1u) ? 41.0 : 0.0);
    float _e37 = vFbm3_(q_5, oct_2, L_5.seedT.x + so_1);
    return _e37;
}

metal::float3 volPotential(
    metal::float3 p_7,
    uint li_7,
    constant VolInfo& volInfo
) {
    float _e3 = volPotentialC(p_7, li_7, 0u, volInfo);
    float _e5 = volPotentialC(p_7, li_7, 1u, volInfo);
    float _e7 = volPotentialC(p_7, li_7, 2u, volInfo);
    return metal::float3(_e3, _e5, _e7);
}

metal::float3 volCurl(
    metal::float3 p_8,
    uint li_8,
    constant VolInfo& volInfo
) {
    float _e5 = volInfo.origin.w;
    float h_6 = metal::max(_e5, 0.0001);
    metal::float3 _e8 = volPotential(p_8, li_8, volInfo);
    metal::float3 px = p_8 + metal::float3(h_6, 0.0, 0.0);
    metal::float3 py = p_8 + metal::float3(0.0, h_6, 0.0);
    metal::float3 pz = p_8 + metal::float3(0.0, 0.0, h_6);
    float _e22 = volPotentialC(px, li_8, 1u, volInfo);
    float _e24 = volPotentialC(px, li_8, 2u, volInfo);
    float _e26 = volPotentialC(py, li_8, 0u, volInfo);
    float _e28 = volPotentialC(py, li_8, 2u, volInfo);
    float _e30 = volPotentialC(pz, li_8, 0u, volInfo);
    float _e32 = volPotentialC(pz, li_8, 1u, volInfo);
    metal::float3 c_16 = metal::float3((_e28 - _e8.z) - (_e32 - _e8.y), (_e30 - _e8.x) - (_e24 - _e8.z), (_e22 - _e8.y) - (_e26 - _e8.x)) / metal::float3(h_6);
    float m_46 = metal::length(c_16);
    return (m_46 > 0.000001) ? (c_16 / metal::float3(m_46)) : metal::float3(0.0);
}

float medFieldDensity(
    metal::float3 wp_4,
    metal::texture3d<float, metal::access::sample> sdfTex,
    constant VolInfo& volInfo
) {
    metal::float3 x_5 = {};
    float acc_1 = 0.0;
    float det = 1.0;
    uint i_8 = 0u;
    float _e4 = volInfo.shape.w;
    float R = metal::max(_e4, 0.000001);
    float _e10 = volInfo.mix.x;
    uint n_22 = naga_f2u32(metal::clamp(_e10, 0.0, 4.0));
    x_5 = wp_4;
    uint2 loop_bound_13 = uint2(4294967295u);
    bool loop_init_12 = true;
    while(true) {
        if (metal::all(loop_bound_13 == uint2(0u))) { break; }
        loop_bound_13 -= uint2(loop_bound_13.y == 0u, 1u);
        if (!loop_init_12) {
            uint _e62 = i_8;
            i_8 = _e62 + 1u;
        }
        loop_init_12 = false;
        uint _e22 = i_8;
        if (_e22 < 4u) {
        } else {
            break;
        }
        {
            uint _e25 = i_8;
            if (_e25 >= n_22) {
                break;
            }
            uint _e29 = i_8;
            float kind_2 = volInfo.layers.inner[_e29].fao.w;
            if (kind_2 > 3.5) {
                float _e36 = det;
                metal::float3 _e37 = x_5;
                uint _e38 = i_8;
                float _e39 = volDetail(_e37, _e38, volInfo);
                det = _e36 * _e39;
            } else {
                if (kind_2 > 2.5) {
                    metal::float3 _e43 = x_5;
                    metal::float3 _e44 = x_5;
                    uint _e45 = i_8;
                    metal::float3 _e46 = volCurl(_e44, _e45, volInfo);
                    uint _e49 = i_8;
                    float _e53 = volInfo.layers.inner[_e49].fao.y;
                    x_5 = _e43 + (_e46 * _e53);
                } else {
                    float _e56 = acc_1;
                    metal::float3 _e57 = x_5;
                    uint _e58 = i_8;
                    float _e59 = volLayer(_e57, _e58, volInfo);
                    acc_1 = _e56 + _e59;
                }
            }
        }
    }
    metal::float3 _e64 = x_5;
    float _e65 = sdfAt(_e64, sdfTex, volInfo);
    float _e67 = acc_1;
    float F_1 = (_e65 / R) + _e67;
    float lo_6 = volInfo.shape.x;
    float _e76 = volInfo.shape.y;
    float hi_5 = metal::max(_e76, lo_6 + 0.00001);
    float _e83 = volInfo.shape.z;
    float _e88 = det;
    return (1.0 - metal::smoothstep(lo_6, hi_5, F_1 + _e83)) * _e88;
}

metal::float3 hgSample(
    float g_1,
    metal::float3 wProp,
    thread uint& s_2,
    thread bool& ldOn,
    thread uint& ldDim,
    thread uint& ldSample,
    thread uint& ldPix
) {
    float cosT_1 = {};
    float _e3 = rnd(s_2, ldOn, ldDim, ldSample, ldPix);
    float _e4 = rnd(s_2, ldOn, ldDim, ldSample, ldPix);
    if (metal::abs(g_1) < 0.001) {
        cosT_1 = 1.0 - (2.0 * _e3);
    } else {
        float sq = (1.0 - (g_1 * g_1)) / ((1.0 + g_1) - ((2.0 * g_1) * _e3));
        cosT_1 = ((1.0 + (g_1 * g_1)) - (sq * sq)) / (2.0 * g_1);
    }
    float _e31 = cosT_1;
    float _e32 = cosT_1;
    float sinT = metal::sqrt(metal::max(0.0, 1.0 - (_e31 * _e32)));
    float phi = 6.2831855 * _e4;
    metal::float3x3 _e41 = onb(wProp);
    float _e46 = cosT_1;
    return _e41 * metal::float3(sinT * metal::cos(phi), sinT * metal::sin(phi), _e46);
}

// nearestShadowHit()'s triangle pass: the nearest triangle that is admitted, not phantom and not a
// field medium's own surface, with 1e-4 <= t <= maxT. The skip budgets (17th phantom, 65th field
// triangle ends the walk with what was found so far) count candidates in the intersector's order,
// which is not the web BVH's, so only a walk that exhausts a budget can differ from the web.
void rtShadowHit(
    metal::float3 ro,
    metal::float3 rd,
    float maxT,
    thread ShadowHit& out,
    constant U& u,
    LeanScene nodes,
    LeanTris tris,
    device type_9 const& mats,
    device type_10 const& partMats,
    constant VolInfo& volInfo,
    constant _mslBufferSizes& _buffer_sizes
) {
    metal::raytracing::ray r(ro, rd, 0.0001, maxT);
    uint bits = uint(u.backdrop.y) & 3u;
    if (bits == 0u && u.cutAxis < 0.0 && nodes.filiFrom == 4294967295u) {
        metal::raytracing::intersector<LEAN_TAGS> is;
        is.assume_geometry_type(metal::raytracing::geometry_type::triangle);
        LEAN_IDENTITY(is);
        is.accept_any_intersection(false);
        auto res = is.intersect(r, nodes.tri);
        if (res.type == metal::raytracing::intersection_type::triangle) {
            out.hit = true;
            out.t = res.distance;
            out.mp = (tris.g.range(LEAN_HIT_ID(res)).y & 1073741823u);
        }
        return;
    }
    metal::raytracing::intersection_params p;
    p.assume_geometry_type(metal::raytracing::geometry_type::triangle);
    LEAN_IDENTITY(p);
    p.force_opacity(metal::raytracing::forced_opacity::non_opaque);
    p.accept_any_intersection(false);
    metal::raytracing::intersection_query<LEAN_TAGS> q(r, nodes.tri, p);
    uint phantomSkips = 0u;
    uint fieldSkips = 0u;
    while (q.next()) {
        uint ci = LEAN_CAND_ID(q);
        if (!rtTriAdmits(ci, q.get_candidate_triangle_distance(), ro, rd, u, tris, partMats) || !rtFiliKeeps(ci, nodes, tris)) {
            continue;
        }
        uint mp = (tris.g.range(ci).y & 1073741823u);
        Mat pm = getMat(partMats[mp] & 2147483647u, mats, _buffer_sizes);
        if (pm.phantom > 0.5) {
            phantomSkips = phantomSkips + 1u;
            if (phantomSkips > 16u) { q.abort(); break; }
            continue;
        }
        if (isMedium(pm) && medHasField(pm, mp, volInfo)) {
            fieldSkips = fieldSkips + 1u;
            if (fieldSkips > 64u) { q.abort(); break; }
            continue;
        }
        q.commit_triangle_intersection();
    }
    if (q.get_committed_intersection_type() == metal::raytracing::intersection_type::triangle) {
        out.hit = true;
        out.t = q.get_committed_distance();
        out.mp = (tris.g.range(LEAN_COMMIT_ID(q)).y & 1073741823u);
    }
}

ShadowHit nearestShadowHit(
    metal::float3 ro_9,
    metal::float3 rd_8,
    float maxT,
    constant U& u,
    LeanScene nodes,
    LeanTris tris,
    LeanNorms norms,
    device type_9 const& mats,
    device type_10 const& partMats,
    constant VolInfo& volInfo,
    constant _mslBufferSizes& _buffer_sizes
) {
    ShadowHit out = {};
    float tBest_5 = {};
    Hit h_4 = {};
    float shellT = -1.0;
    uint shellMp = 0u;
    float sT = {};
    Hit sh = {};
    type_23 stack_1 = {};
    int sp_1 = 0;
    uint node_1 = 0u;
    uint phantomSkips = 0u;
    uint fieldSkips = 0u;
    bool bail = false;
    bool local_89 = {};
    uint i_9 = {};
    bool local_90 = {};
    bool local_91 = {};
    uint n1_1 = {};
    uint n2_1 = {};
    float t1_1 = {};
    float t2_1 = {};
    bool local_92 = {};
    bool local_93 = {};
    bool local_94 = {};
    out.hit = false;
    out.t = maxT;
    out.mp = 0u;
    out.shell = false;
    tBest_5 = maxT;
    groundHit(ro_9, rd_8, tBest_5, h_4, false, u, mats, partMats, _buffer_sizes);
    float _e14 = tBest_5;
    if (_e14 < maxT) {
        out.hit = true;
        float _e19 = tBest_5;
        out.t = _e19;
        out.mp = SHADOW_GROUND_MP;
        ShadowHit _e22 = out;
        return _e22;
    }
    {
        sT = maxT;
        volShellHit(ro_9, rd_8, sT, sh, partMats, volInfo, _buffer_sizes);
        float _e29 = sT;
        if (_e29 < maxT) {
            float _e31 = sT;
            shellT = _e31;
            uint _e33 = sh.mp;
            shellMp = _e33;
        }
    }
    rtShadowHit(ro_9, rd_8, maxT, out, u, nodes, tris, mats, partMats, volInfo, _buffer_sizes);
    rtSphereShadow(ro_9, rd_8, out, u, nodes, tris, partMats);
    float _e208 = shellT;
    if (_e208 > 0.0) {
        bool _e214 = out.hit;
        if (!(!(_e214))) {
            float _e219 = shellT;
            float _e221 = out.t;
            local_94 = _e219 < _e221;
        } else {
            local_94 = true;
        }
        bool _e224 = local_94;
        local_93 = _e224;
    } else {
        local_93 = false;
    }
    bool _e226 = local_93;
    if (_e226) {
        out.hit = true;
        float _e230 = shellT;
        out.t = _e230;
        uint _e232 = shellMp;
        out.mp = _e232;
        out.shell = true;
    }
    ShadowHit _e235 = out;
    return _e235;
}

metal::float3 medSpanAtten(
    metal::float3 ro_10,
    metal::float3 rd_9,
    float len,
    metal::float3 sigma,
    bool isField,
    metal::texture3d<float, metal::access::sample> sdfTex,
    constant VolInfo& volInfo
) {
    float tau = 0.0;
    uint q = 0u;
    if (!(isField)) {
        return metal::exp(-(sigma) * len);
    }
    float _e14 = volInfo.shape.w;
    float steps = metal::clamp(metal::ceil((len * MED_SHADOW_STEPS_PER_R) / metal::max(_e14, 0.000001)), 8.0, MED_SHADOW_STEPS_MAX);
    uint N = naga_f2u32(steps);
    float dt_1 = len / steps;
    uint2 loop_bound_16 = uint2(4294967295u);
    bool loop_init_14 = true;
    while(true) {
        if (metal::all(loop_bound_16 == uint2(0u))) { break; }
        loop_bound_16 -= uint2(loop_bound_16.y == 0u, 1u);
        if (!loop_init_14) {
            uint _e41 = q;
            q = _e41 + 1u;
        }
        loop_init_14 = false;
        uint _e28 = q;
        if (_e28 < N) {
        } else {
            break;
        }
        {
            float _e30 = tau;
            uint _e31 = q;
            float _e38 = medFieldDensity(ro_10 + (rd_9 * (dt_1 * (static_cast<float>(_e31) + 0.5))), sdfTex, volInfo);
            tau = _e30 + _e38;
        }
    }
    float _e44 = tau;
    return metal::exp(-(sigma) * (_e44 * dt_1));
}

metal::float3 transmittanceFrom(
    metal::float3 ro0_,
    metal::float3 rd_10,
    float maxT0_,
    bool startIn,
    metal::float3 startSigma,
    bool startField,
    constant U& u,
    LeanScene nodes,
    LeanTris tris,
    LeanNorms norms,
    device type_9 const& mats,
    device type_10 const& partMats,
    metal::texture3d<float, metal::access::sample> sdfTex,
    constant VolInfo& volInfo,
    constant _mslBufferSizes& _buffer_sizes
) {
    metal::float3 Tr = metal::float3(1.0);
    metal::float3 ro_11 = {};
    float maxT_1 = {};
    bool inMed_1 = {};
    metal::float3 sigma_1 = {};
    bool local_95 = {};
    bool spanField = {};
    uint i_10 = 0u;
    bool local_96 = {};
    bool local_97 = {};
    bool local_98 = {};
    ro_11 = ro0_;
    maxT_1 = maxT0_;
    inMed_1 = startIn;
    sigma_1 = startSigma;
    if (startIn) {
        local_95 = startField;
    } else {
        local_95 = false;
    }
    bool _e16 = local_95;
    spanField = _e16;
    uint2 loop_bound_17 = uint2(4294967295u);
    bool loop_init_15 = true;
    while(true) {
        if (metal::all(loop_bound_17 == uint2(0u))) { break; }
        loop_bound_17 -= uint2(loop_bound_17.y == 0u, 1u);
        if (!loop_init_15) {
            uint _e105 = i_10;
            i_10 = _e105 + 1u;
        }
        loop_init_15 = false;
        uint _e20 = i_10;
        if (_e20 < 64u) {
        } else {
            break;
        }
        {
            metal::float3 _e23 = ro_11;
            float _e24 = maxT_1;
            ShadowHit _e25 = nearestShadowHit(_e23, rd_10, _e24, u, nodes, tris, norms, mats, partMats, volInfo, _buffer_sizes);
            if (!(_e25.hit)) {
                bool _e28 = inMed_1;
                if (_e28) {
                    bool _e31 = spanField;
                    local_96 = _e31;
                } else {
                    local_96 = false;
                }
                bool _e33 = local_96;
                if (_e33) {
                    float _e36 = maxT_1;
                    local_97 = _e36 < 100000000000000000000000000000.0;
                } else {
                    local_97 = false;
                }
                bool _e40 = local_97;
                if (_e40) {
                    metal::float3 _e41 = Tr;
                    metal::float3 _e42 = ro_11;
                    float _e43 = maxT_1;
                    metal::float3 _e44 = sigma_1;
                    bool _e45 = spanField;
                    metal::float3 _e46 = medSpanAtten(_e42, rd_10, _e43, _e44, _e45, sdfTex, volInfo);
                    Tr = _e41 * _e46;
                }
                break;
            }
            if (_e25.mp == SHADOW_GROUND_MP) {
                return metal::float3(0.0);
            }
            uint _e56 = partMats[_e25.mp];
            Mat _e59 = getMat(_e56 & 2147483647u, mats, _buffer_sizes);
            if (_e59.kind < 5.5) {
                return metal::float3(0.0);
            }
            if (!(_e25.shell)) {
                bool _e70 = medHasField(_e59, _e25.mp, volInfo);
                local_98 = _e70;
            } else {
                local_98 = false;
            }
            bool passThrough = local_98;
            bool _e73 = inMed_1;
            bool entering = !(_e73);
            bool _e75 = inMed_1;
            if (_e75) {
                metal::float3 _e76 = Tr;
                metal::float3 _e77 = ro_11;
                metal::float3 _e79 = sigma_1;
                bool _e80 = spanField;
                metal::float3 _e81 = medSpanAtten(_e77, rd_10, _e25.t, _e79, _e80, sdfTex, volInfo);
                Tr = _e76 * _e81;
            }
            if (!(passThrough)) {
                bool _e84 = inMed_1;
                inMed_1 = !(_e84);
                metal::float3 _e88 = medSigmaT(_e59);
                bool _e89 = inMed_1;
                sigma_1 = _e89 ? _e88 : metal::float3(0.0);
                if (entering) {
                    bool _e92 = medHasField(_e59, _e25.mp, volInfo);
                    spanField = _e92;
                }
            }
            float adv = _e25.t + 0.0002;
            metal::float3 _e96 = ro_11;
            ro_11 = _e96 + (rd_10 * adv);
            float _e99 = maxT_1;
            maxT_1 = _e99 - adv;
            float _e101 = maxT_1;
            if (_e101 <= 0.0) {
                break;
            }
        }
    }
    metal::float3 _e107 = Tr;
    return _e107;
}

metal::float3 transmittanceTo(
    metal::float3 ro0_1,
    metal::float3 rd_11,
    float maxT0_1,
    constant U& u,
    LeanScene nodes,
    LeanTris tris,
    LeanNorms norms,
    device type_9 const& mats,
    device type_10 const& partMats,
    metal::texture3d<float, metal::access::sample> sdfTex,
    constant VolInfo& volInfo,
    constant _mslBufferSizes& _buffer_sizes
) {
    metal::float3 _e7 = transmittanceFrom(ro0_1, rd_11, maxT0_1, false, metal::float3(0.0), false, u, nodes, tris, norms, mats, partMats, sdfTex, volInfo, _buffer_sizes);
    return _e7;
}

metal::float3 transmittance(
    metal::float3 ro_12,
    metal::float3 rd_12,
    bool startIn_1,
    metal::float3 startSigma_1,
    bool startField_1,
    constant U& u,
    LeanScene nodes,
    LeanTris tris,
    LeanNorms norms,
    device type_9 const& mats,
    device type_10 const& partMats,
    metal::texture3d<float, metal::access::sample> sdfTex,
    constant VolInfo& volInfo,
    constant _mslBufferSizes& _buffer_sizes
) {
    metal::float3 _e6 = transmittanceFrom(ro_12, rd_12, 1000000000000000000000000000000.0, startIn_1, startSigma_1, startField_1, u, nodes, tris, norms, mats, partMats, sdfTex, volInfo, _buffer_sizes);
    return _e6;
}

metal::float2 dirToUV(
    metal::float3 d0_,
    constant U& u
) {
    float _e3 = u.envH;
    metal::float3 d_13 = metal::normalize(d0_ + metal::float3(0.0, _e3, 0.0));
    float _e18 = u.envRot;
    float uu_2 = ((metal::atan2(d_13.z, d_13.x) + 3.1415927) / 6.2831855) - _e18;
    return metal::float2(metal::fract(uu_2), metal::acos(metal::clamp(d_13.y, -1.0, 1.0)) / 3.1415927);
}

float rtLumT(
    metal::float3 c_5
) {
    return metal::dot(c_5, metal::float3(0.2126, 0.7152, 0.0722));
}

metal::float3 envEval(
    metal::float3 d_1,
    constant U& u,
    metal::texture2d<float, metal::access::sample> envTex,
    metal::sampler envSamp
) {
    metal::float2 _e3 = dirToUV(d_1, u);
    metal::float4 _e5 = envTex.sample(envSamp, _e3, metal::level(0.0));
    float _e9 = u.envInt;
    return _e5.xyz * _e9;
}

float envPdfDir(
    metal::float3 d_2,
    constant U& u,
    device type_11 const& envAux,
    constant _mslBufferSizes& _buffer_sizes
) {
    metal::float2 _e1 = dirToUV(d_2, u);
    uint _e5 = u.cdfW;
    uint _e11 = u.cdfW;
    uint x_9 = metal::min(naga_f2u32(_e1.x * static_cast<float>(_e5)), _e11 - 1u);
    uint _e18 = u.cdfH;
    uint _e24 = u.cdfH;
    uint y_1 = metal::min(naga_f2u32(_e1.y * static_cast<float>(_e18)), _e24 - 1u);
    uint _e31 = u.pdfOff;
    uint _e34 = u.cdfW;
    float p_16 = envAux[(_e31 + (y_1 * _e34)) + x_9];
    return p_16 / (19.739208 * metal::max(metal::sin(_e1.y * 3.1415927), 0.0001));
}

uint naga_div(uint lhs, uint rhs) {
    return lhs / metal::select(rhs, 1u, rhs == 0u);
}

EnvS envSample(
    thread uint& s_3,
    constant U& u,
    device type_11 const& envAux,
    metal::texture2d<float, metal::access::sample> envTex,
    metal::sampler envSamp,
    thread bool& ldOn,
    thread uint& ldDim,
    thread uint& ldSample,
    thread uint& ldPix,
    constant _mslBufferSizes& _buffer_sizes
) {
    EnvS es_2 = {};
    uint lo_3 = 0u;
    uint hi_2 = {};
    metal::float3 td = {};
    es_2.pdf = 0.0;
    float _e4 = rnd(s_3, ldOn, ldDim, ldSample, ldPix);
    float _e5 = rnd(s_3, ldOn, ldDim, ldSample, ldPix);
    uint _e10 = u.cdfH;
    hi_2 = _e10;
    uint2 loop_bound_18 = uint2(4294967295u);
    while(true) {
        if (metal::all(loop_bound_18 == uint2(0u))) { break; }
        loop_bound_18 -= uint2(loop_bound_18.y == 0u, 1u);
        uint _e12 = hi_2;
        uint _e13 = lo_3;
        if ((_e12 - _e13) > 1u) {
        } else {
            break;
        }
        {
            uint _e17 = lo_3;
            uint _e18 = hi_2;
            uint mid_2 = naga_div(_e17 + _e18, 2u);
            float _e24 = envAux[mid_2];
            if (_e24 <= _e4) {
                lo_3 = mid_2;
            } else {
                hi_2 = mid_2;
            }
        }
    }
    uint y_2 = lo_3;
    float my0_ = envAux[y_2];
    float my1_ = envAux[y_2 + 1u];
    uint _e47 = u.cdfH;
    float fv = (static_cast<float>(y_2) + metal::clamp((_e4 - my0_) / metal::max(my1_ - my0_, 0.000000001), 0.0, 1.0)) / static_cast<float>(_e47);
    uint _e52 = u.condOff;
    uint _e55 = u.cdfW;
    uint co = _e52 + (y_2 * (_e55 + 1u));
    lo_3 = 0u;
    uint _e63 = u.cdfW;
    hi_2 = _e63;
    uint2 loop_bound_19 = uint2(4294967295u);
    while(true) {
        if (metal::all(loop_bound_19 == uint2(0u))) { break; }
        loop_bound_19 -= uint2(loop_bound_19.y == 0u, 1u);
        uint _e64 = hi_2;
        uint _e65 = lo_3;
        if ((_e64 - _e65) > 1u) {
        } else {
            break;
        }
        {
            uint _e69 = lo_3;
            uint _e70 = hi_2;
            uint mid_3 = naga_div(_e69 + _e70, 2u);
            float _e77 = envAux[co + mid_3];
            if (_e77 <= _e5) {
                lo_3 = mid_3;
            } else {
                hi_2 = mid_3;
            }
        }
    }
    uint x_10 = lo_3;
    float cx0_ = envAux[co + x_10];
    float cx1_ = envAux[(co + x_10) + 1u];
    uint _e102 = u.cdfW;
    float fu = (static_cast<float>(x_10) + metal::clamp((_e5 - cx0_) / metal::max(cx1_ - cx0_, 0.000000001), 0.0, 1.0)) / static_cast<float>(_e102);
    float theta = fv * 3.1415927;
    float _e109 = u.envRot;
    float phi_1 = (((fu + _e109) * 2.0) * 3.1415927) - 3.1415927;
    float st_3 = metal::sin(theta);
    td = metal::float3(st_3 * metal::cos(phi_1), metal::cos(theta), st_3 * metal::sin(phi_1));
    float _e127 = u.envH;
    if (metal::abs(_e127) > 0.0001) {
        float h_7 = u.envH;
        float _e135 = td.y;
        float _e139 = td.y;
        float _e141 = td.y;
        float s2_ = (h_7 * _e135) + metal::sqrt(metal::max(1.0 - ((h_7 * h_7) * (1.0 - (_e139 * _e141))), 0.0));
        metal::float3 _e152 = td;
        td = metal::normalize((_e152 * s2_) - metal::float3(0.0, h_7, 0.0));
    }
    metal::float3 _e160 = td;
    es_2.dir = _e160;
    uint _e164 = u.pdfOff;
    uint _e167 = u.cdfW;
    float p_17 = envAux[(_e164 + (y_2 * _e167)) + x_10];
    es_2.pdf = p_17 / (19.739208 * metal::max(st_3, 0.0001));
    metal::float4 _e184 = envTex.sample(envSamp, metal::float2(fu, fv), metal::level(0.0));
    float _e188 = u.envInt;
    es_2.rad = _e184.xyz * _e188;
    EnvS _e190 = es_2;
    return _e190;
}

bool lightIsEmitter(
    Light l_1
) {
    return l_1.kind < -0.5;
}

bool lightIsRect(
    Light l_2
) {
    bool local_99 = {};
    if (l_2.kind < -0.5) {
        local_99 = l_2.phaseV > 0.5;
    } else {
        local_99 = false;
    }
    bool _e10 = local_99;
    return _e10;
}

LS sampleLight(
    Light l_3,
    metal::float3 hp,
    thread uint& s_4,
    thread bool& ldOn,
    thread uint& ldDim,
    thread uint& ldSample,
    thread uint& ldPix
) {
    LS ls = {};
    metal::float3 samplePos = {};
    float area = {};
    ls.pdf = 0.0;
    float _e6 = rnd(s_4, ldOn, ldDim, ldSample, ldPix);
    float _e7 = rnd(s_4, ldOn, ldDim, ldSample, ldPix);
    bool _e10 = lightIsRect(l_3);
    if (_e10) {
        metal::float3 tt_2 = metal::float3(l_3.scaleU, l_3.scaleV, l_3.rot);
        samplePos = (l_3.pos + (tt_2 * (l_3.contrast * ((2.0 * _e6) - 1.0)))) + (metal::cross(l_3.nrm, tt_2) * (l_3.softness * ((2.0 * _e7) - 1.0)));
        area = (4.0 * l_3.contrast) * l_3.softness;
    } else {
        float rr = metal::sqrt(_e6) * l_3.radius;
        float phi_2 = 6.2831855 * _e7;
        metal::float3x3 _e46 = onb(l_3.nrm);
        samplePos = l_3.pos + (_e46 * metal::float3(rr * metal::cos(phi_2), rr * metal::sin(phi_2), 0.0));
        area = (3.1415927 * l_3.radius) * l_3.radius;
    }
    metal::float3 _e60 = samplePos;
    metal::float3 toL = _e60 - hp;
    float dist2_ = metal::dot(toL, toL);
    if (dist2_ < 0.00000001) {
        LS _e65 = ls;
        return _e65;
    }
    float dist = metal::sqrt(dist2_);
    metal::float3 dir = toL / metal::float3(dist);
    float cosL = metal::dot(-(dir), l_3.nrm);
    if (cosL <= 0.0001) {
        LS _e74 = ls;
        return _e74;
    }
    ls.dir = dir;
    ls.dist = dist;
    float _e78 = area;
    ls.pdf = dist2_ / (cosL * _e78);
    LS _e81 = ls;
    return _e81;
}

float lightShadowT(
    Light l_4,
    metal::float3 so,
    LS ls_1
) {
    bool _e3 = lightIsEmitter(l_4);
    if (!(_e3)) {
        return ls_1.dist - 0.0004;
    }
    float dn_1 = metal::min(metal::dot(ls_1.dir, l_4.nrm), -0.001);
    return (metal::dot(l_4.pos - so, l_4.nrm) / dn_1) - (0.0004 / metal::max(-(dn_1), 0.05));
}

float emitNeeWeight(
    float lightPdf,
    float bsdfPdf,
    constant U& u
) {
    float _e5 = u.stage.w;
    uint mode = naga_f2u32(_e5);
    if (mode == 1u) {
        return 1.0;
    }
    if (mode == 2u) {
        return 1.0;
    }
    if (mode == 3u) {
        return 0.0;
    }
    return lightPdf / (lightPdf + bsdfPdf);
}

float emitMisWeight(
    metal::float3 hp_1,
    metal::float3 rd_13,
    float t_4,
    uint mp_2,
    float bsdfPdf_1,
    constant U& u
) {
    uint li_9 = 0u;
    bool local_100 = {};
    bool inside = {};
    float area_1 = {};
    float tol = {};
    bool local_101 = {};
    bool local_102 = {};
    bool local_103 = {};
    float _e7 = u.numLights;
    uint nL = metal::min(naga_f2u32(_e7), 16u);
    uint2 loop_bound_20 = uint2(4294967295u);
    bool loop_init_16 = true;
    while(true) {
        if (metal::all(loop_bound_20 == uint2(0u))) { break; }
        loop_bound_20 -= uint2(loop_bound_20.y == 0u, 1u);
        if (!loop_init_16) {
            uint _e132 = li_9;
            li_9 = _e132 + 1u;
        }
        loop_init_16 = false;
        uint _e13 = li_9;
        if (_e13 < nL) {
        } else {
            break;
        }
        {
            uint _e15 = li_9;
            Light _e16 = getLight(_e15, u);
            bool _e17 = lightIsEmitter(_e16);
            if (!(!(_e17))) {
                local_100 = naga_f2u32(_e16.phaseU) != mp_2;
            } else {
                local_100 = true;
            }
            bool _e26 = local_100;
            if (_e26) {
                continue;
            }
            float cosL_1 = -(metal::dot(rd_13, _e16.nrm));
            if (cosL_1 <= 0.0001) {
                continue;
            }
            metal::float3 rel = hp_1 - _e16.pos;
            float pd = metal::dot(rel, _e16.nrm);
            inside = false;
            area_1 = 0.0;
            tol = 0.0;
            bool _e42 = lightIsRect(_e16);
            if (_e42) {
                metal::float3 tt_3 = metal::float3(_e16.scaleU, _e16.scaleV, _e16.rot);
                tol = (0.002 * metal::max(_e16.contrast, _e16.softness)) + 0.00001;
                float _e57 = tol;
                if (metal::abs(metal::dot(rel, tt_3)) <= (_e16.contrast + _e57)) {
                    float _e67 = tol;
                    local_101 = metal::abs(metal::dot(rel, metal::cross(_e16.nrm, tt_3))) <= (_e16.softness + _e67);
                } else {
                    local_101 = false;
                }
                bool _e71 = local_101;
                inside = _e71;
                area_1 = (4.0 * _e16.contrast) * _e16.softness;
            } else {
                tol = (0.002 * _e16.radius) + 0.00001;
                float _e87 = tol;
                inside = metal::length(rel - (_e16.nrm * pd)) <= (_e16.radius + _e87);
                area_1 = (3.1415927 * _e16.radius) * _e16.radius;
            }
            float _e96 = tol;
            if (metal::abs(pd) <= _e96) {
                bool _e100 = inside;
                local_102 = _e100;
            } else {
                local_102 = false;
            }
            bool _e102 = local_102;
            if (_e102) {
                float _e104 = area_1;
                float pdfL = (t_4 * t_4) / (cosL_1 * metal::max(_e104, 0.000000000001));
                float _e112 = u.stage.w;
                uint mode_1 = naga_f2u32(_e112);
                if (!((mode_1 == 1u))) {
                    local_103 = mode_1 == 3u;
                } else {
                    local_103 = true;
                }
                bool _e122 = local_103;
                if (_e122) {
                    return 1.0;
                }
                if (mode_1 == 2u) {
                    return 0.0;
                }
                return bsdfPdf_1 / metal::max(bsdfPdf_1 + pdfL, 0.000000000001);
            }
        }
    }
    return 1.0;
}

int naga_f2i32(float value) {
    return static_cast<int>(metal::clamp(value, -2147483600.0, 2147483500.0));
}

metal::float3 imageShade(
    Mat m_21,
    Hit hh_1,
    metal::float3 hp_2,
    float foot,
    constant U& u,
    LeanTris tris,
    LeanNorms norms,
    metal::texture2d_array<float, metal::access::sample> matTex,
    metal::sampler matSamp,
    constant _mslBufferSizes& _buffer_sizes
) {
    bool local_104 = {};
    bool local_105 = {};
    bool local_106 = {};
    bool local_107 = {};
    metal::float2 uv0_ = {};
    float lod = 0.0;
    metal::float3 w_1 = {};
    int layer = naga_f2i32(m_21.texLayer - 0.5);
    float sc = metal::max(m_21.texScale, 0.0001);
    float tsz = static_cast<float>(metal::uint2(matTex.get_width(), matTex.get_height()).x);
    if (!((m_21.texMode < 0.5))) {
        local_104 = m_21.texMode > 1.5;
    } else {
        local_104 = true;
    }
    bool _e25 = local_104;
    if (_e25) {
        uint _e31 = u.groundPart;
        local_105 = hh_1.mp != _e31;
    } else {
        local_105 = false;
    }
    bool _e34 = local_105;
    if (_e34) {
        local_106 = hh_1.triId != VOL_SHELL_TRI;
    } else {
        local_106 = false;
    }
    bool _e41 = local_106;
    if (_e41) {
        float _e52 = norms[(hh_1.triId * 3u) + 1u].w;
        local_107 = _e52 > 0.5;
    } else {
        local_107 = false;
    }
    bool _e56 = local_107;
    if (_e56) {
        float _e63 = norms[hh_1.triId * 3u].w;
        metal::float2 t0_2 = float2(as_type<half2>(as_type<uint>(_e63)));
        float _e74 = tris[(hh_1.triId * 3u) + 1u].w;
        metal::float2 t1_4 = float2(as_type<half2>(as_type<uint>(_e74)));
        float _e85 = tris[(hh_1.triId * 3u) + 2u].w;
        metal::float2 t2_3 = float2(as_type<half2>(as_type<uint>(_e85)));
        uv0_ = ((t0_2 * ((1.0 - hh_1.bu) - hh_1.bv)) + (t1_4 * hh_1.bu)) + (t2_3 * hh_1.bv);
        if (m_21.texMode > 1.5) {
            float _e106 = uv0_.y;
            uv0_.y = 1.0 - _e106;
        }
        metal::float2 _e109 = uv0_;
        metal::float2 uv_15 = _e109 * sc;
        if (foot > 0.0) {
            metal::float4 _e120 = tris[hh_1.triId * 3u];
            metal::float3 a_17 = _e120.xyz;
            metal::float4 _e129 = tris[(hh_1.triId * 3u) + 1u];
            metal::float3 e1_1 = _e129.xyz - a_17;
            metal::float4 _e139 = tris[(hh_1.triId * 3u) + 2u];
            metal::float3 e2_1 = _e139.xyz - a_17;
            metal::float2 d1_1 = t1_4 - t0_2;
            metal::float2 d2_1 = t2_3 - t0_2;
            float uvA = metal::abs((d1_1.x * d2_1.y) - (d1_1.y * d2_1.x));
            float wA = metal::length(metal::cross(e1_1, e2_1));
            lod = metal::log2(metal::max(((foot * metal::sqrt(uvA / metal::max(wA, 0.00000000000000000001))) * sc) * tsz, 1.0));
        }
        float _e166 = lod;
        metal::float4 _e167 = matTex.sample(matSamp, uv_15, layer, metal::level(_e166));
        return _e167.xyz;
    }
    float lod_1 = (foot > 0.0) ? metal::log2(metal::max((foot * sc) * tsz, 1.0)) : 0.0;
    metal::float3 p_18 = hp_2 * sc;
    w_1 = metal::abs(hh_1.n);
    metal::float3 _e182 = w_1;
    metal::float3 _e183 = w_1;
    w_1 = _e182 * _e183;
    metal::float3 _e185 = w_1;
    metal::float3 _e186 = w_1;
    w_1 = _e185 * _e186;
    metal::float3 _e188 = w_1;
    float _e190 = w_1.x;
    float _e192 = w_1.y;
    float _e195 = w_1.z;
    w_1 = _e188 / metal::float3(metal::max((_e190 + _e192) + _e195, 0.000001));
    metal::float4 _e207 = matTex.sample(matSamp, metal::float2(p_18.z / m_21.texAspect, -(p_18.y)), layer, metal::level(lod_1));
    metal::float3 cx = _e207.xyz;
    metal::float4 _e214 = matTex.sample(matSamp, metal::float2(p_18.x / m_21.texAspect, p_18.z), layer, metal::level(lod_1));
    metal::float3 cy = _e214.xyz;
    metal::float4 _e222 = matTex.sample(matSamp, metal::float2(p_18.x / m_21.texAspect, -(p_18.y)), layer, metal::level(lod_1));
    metal::float3 cz = _e222.xyz;
    float _e225 = w_1.x;
    float _e228 = w_1.y;
    float _e232 = w_1.z;
    return ((cx * _e225) + (cy * _e228)) + (cz * _e232);
}

// ---- roughness and normal maps (kernels/native only) ----
// The record's x6.w carries, above the web's texMode (0 UV, 1 Box, 2 UV flipped):
//   w = mode + 4 metal + 8 (rough layer + 1) + 2048 (normal layer + 1)
// so a material without maps packs the web's value. 2^19 above that flags Box with a non-square picture: x6.z then
// carries 2048 (repeat × 100) + 128 log2(aspect) + 1024, and Box divides its horizontal coordinate by the aspect. The rough map's green scales rough, its blue scales
// metallic when the metal bit is set (glTF's metallicRoughnessTexture). The normal map is tangent space
// (OpenGL convention, +Y up in UV) on the mesh's UVs; Box mode and UV-less triangles keep their normal.
// Maps are data, not color: they are sampled through matData, a linear (non-sRGB) view of matTex's storage, so
// filtering and mip levels average the stored bytes themselves (a map's layer is resampled and mipped raw on the CPU).

metal::float3 rtNormalMap(
    Mat m,
    Hit hh,
    metal::float3 n,
    constant U& u,
    LeanTris tris,
    LeanNorms norms,
    metal::texture2d_array<float, metal::access::sample> matData,
    metal::sampler matSamp
) {
    if (m.texMode > 0.5 && m.texMode < 1.5) { return n; }
    if (hh.mp == u.groundPart || hh.triId == VOL_SHELL_TRI) { return n; }
    uint b = hh.triId * 3u;
    if (norms[b + 1u].w <= 0.5) { return n; }
    metal::float2 t0 = float2(as_type<half2>(as_type<uint>(norms[b].w)));
    metal::float2 t1 = float2(as_type<half2>(as_type<uint>(tris[b + 1u].w)));
    metal::float2 t2 = float2(as_type<half2>(as_type<uint>(tris[b + 2u].w)));
    if (m.texMode > 1.5) { t0.y = 1.0 - t0.y; t1.y = 1.0 - t1.y; t2.y = 1.0 - t2.y; }
    metal::float3 a = tris[b].xyz;
    metal::float3 e1 = tris[b + 1u].xyz - a;
    metal::float3 e2 = tris[b + 2u].xyz - a;
    metal::float2 d1 = t1 - t0;
    metal::float2 d2 = t2 - t0;
    float det = d1.x * d2.y - d1.y * d2.x;
    if (metal::abs(det) < 1e-12) { return n; }
    metal::float3 T = (e1 * d2.y - e2 * d1.y) / det;
    metal::float3 B = (e2 * d1.x - e1 * d2.x) / det;
    T = T - n * metal::dot(n, T);
    if (metal::length(T) < 1e-12) { return n; }
    T = metal::normalize(T);
    metal::float3 Bo = metal::cross(n, T);
    if (metal::dot(Bo, B) < 0.0) { Bo = -Bo; }
    metal::float2 uv = (t0 * ((1.0 - hh.bu) - hh.bv) + t1 * hh.bu + t2 * hh.bv) * metal::max(m.texScale, 0.0001);
    metal::float3 c = matData.sample(matSamp, uv, naga_f2i32(m.texNormal - 0.5), metal::level(0.0)).xyz;
    metal::float3 ts = c * 2.0 - 1.0;
    metal::float3 r = T * ts.x + Bo * ts.y + n * metal::max(ts.z, 0.0);
    if (metal::length(r) < 1e-6) { return n; }
    r = metal::normalize(r);
    return metal::dot(r, n) < 0.05 ? n : r;
}

metal::float3 rtMapSample(
    Mat m_21,
    Hit hh_1,
    metal::float3 hp_2,
    float foot,
    int mapLayer,
    constant U& u,
    LeanTris tris,
    LeanNorms norms,
    metal::texture2d_array<float, metal::access::sample> matTex,
    metal::sampler matSamp,
    constant _mslBufferSizes& _buffer_sizes
) {
    bool local_104 = {};
    bool local_105 = {};
    bool local_106 = {};
    bool local_107 = {};
    metal::float2 uv0_ = {};
    float lod = 0.0;
    metal::float3 w_1 = {};
    int layer = mapLayer;
    float sc = metal::max(m_21.texScale, 0.0001);
    float tsz = static_cast<float>(metal::uint2(matTex.get_width(), matTex.get_height()).x);
    if (!((m_21.texMode < 0.5))) {
        local_104 = m_21.texMode > 1.5;
    } else {
        local_104 = true;
    }
    bool _e25 = local_104;
    if (_e25) {
        uint _e31 = u.groundPart;
        local_105 = hh_1.mp != _e31;
    } else {
        local_105 = false;
    }
    bool _e34 = local_105;
    if (_e34) {
        local_106 = hh_1.triId != VOL_SHELL_TRI;
    } else {
        local_106 = false;
    }
    bool _e41 = local_106;
    if (_e41) {
        float _e52 = norms[(hh_1.triId * 3u) + 1u].w;
        local_107 = _e52 > 0.5;
    } else {
        local_107 = false;
    }
    bool _e56 = local_107;
    if (_e56) {
        float _e63 = norms[hh_1.triId * 3u].w;
        metal::float2 t0_2 = float2(as_type<half2>(as_type<uint>(_e63)));
        float _e74 = tris[(hh_1.triId * 3u) + 1u].w;
        metal::float2 t1_4 = float2(as_type<half2>(as_type<uint>(_e74)));
        float _e85 = tris[(hh_1.triId * 3u) + 2u].w;
        metal::float2 t2_3 = float2(as_type<half2>(as_type<uint>(_e85)));
        uv0_ = ((t0_2 * ((1.0 - hh_1.bu) - hh_1.bv)) + (t1_4 * hh_1.bu)) + (t2_3 * hh_1.bv);
        if (m_21.texMode > 1.5) {
            float _e106 = uv0_.y;
            uv0_.y = 1.0 - _e106;
        }
        metal::float2 _e109 = uv0_;
        metal::float2 uv_15 = _e109 * sc;
        if (foot > 0.0) {
            metal::float4 _e120 = tris[hh_1.triId * 3u];
            metal::float3 a_17 = _e120.xyz;
            metal::float4 _e129 = tris[(hh_1.triId * 3u) + 1u];
            metal::float3 e1_1 = _e129.xyz - a_17;
            metal::float4 _e139 = tris[(hh_1.triId * 3u) + 2u];
            metal::float3 e2_1 = _e139.xyz - a_17;
            metal::float2 d1_1 = t1_4 - t0_2;
            metal::float2 d2_1 = t2_3 - t0_2;
            float uvA = metal::abs((d1_1.x * d2_1.y) - (d1_1.y * d2_1.x));
            float wA = metal::length(metal::cross(e1_1, e2_1));
            lod = metal::log2(metal::max(((foot * metal::sqrt(uvA / metal::max(wA, 0.00000000000000000001))) * sc) * tsz, 1.0));
        }
        float _e166 = lod;
        metal::float4 _e167 = matTex.sample(matSamp, uv_15, layer, metal::level(_e166));
        return _e167.xyz;
    }
    float lod_1 = (foot > 0.0) ? metal::log2(metal::max((foot * sc) * tsz, 1.0)) : 0.0;
    metal::float3 p_18 = hp_2 * sc;
    w_1 = metal::abs(hh_1.n);
    metal::float3 _e182 = w_1;
    metal::float3 _e183 = w_1;
    w_1 = _e182 * _e183;
    metal::float3 _e185 = w_1;
    metal::float3 _e186 = w_1;
    w_1 = _e185 * _e186;
    metal::float3 _e188 = w_1;
    float _e190 = w_1.x;
    float _e192 = w_1.y;
    float _e195 = w_1.z;
    w_1 = _e188 / metal::float3(metal::max((_e190 + _e192) + _e195, 0.000001));
    metal::float4 _e207 = matTex.sample(matSamp, metal::float2(p_18.z / m_21.texAspect, -(p_18.y)), layer, metal::level(lod_1));
    metal::float3 cx = _e207.xyz;
    metal::float4 _e214 = matTex.sample(matSamp, metal::float2(p_18.x / m_21.texAspect, p_18.z), layer, metal::level(lod_1));
    metal::float3 cy = _e214.xyz;
    metal::float4 _e222 = matTex.sample(matSamp, metal::float2(p_18.x / m_21.texAspect, -(p_18.y)), layer, metal::level(lod_1));
    metal::float3 cz = _e222.xyz;
    float _e225 = w_1.x;
    float _e228 = w_1.y;
    float _e232 = w_1.z;
    return ((cx * _e225) + (cy * _e228)) + (cz * _e232);
}

metal::float3 mHueShift(
    metal::float3 c_6,
    float hsh
) {
    metal::float3 k_8 = metal::float3(0.57735);
    float cs = metal::cos(hsh * 6.2831855);
    float sn_1 = metal::sin(hsh * 6.2831855);
    return ((c_6 * cs) + (metal::cross(k_8, c_6) * sn_1)) + ((k_8 * metal::dot(k_8, c_6)) * (1.0 - cs));
}

MarbleOut marble2D(
    metal::float2 uv_7,
    Mat m_22
) {
    metal::float3 col = {};
    float rough = {};
    float ao = 1.0;
    MarbleOut o_3 = {};
    float seed_10 = m_22.seed;
    float _e9 = perFloor(m_22.veinScale, 2.0, 0.5);
    float per_5 = metal::min(metal::max(m_22.veinScale * 2.0, _e9), 20.0);
    float _e19 = perFloor(m_22.clastScale, 2.0, 1.0);
    float cper = metal::min(metal::max(m_22.clastScale * 1.4, _e19), 24.0);
    float _e29 = perFloor(m_22.clastScale, 6.0, 1.0);
    float sper = metal::min(metal::max(m_22.clastScale * 2.2, _e29), 40.0);
    metal::float3 base = m_22.base;
    metal::float3 vein = m_22.veinCol;
    metal::float3 clast = m_22.clastCol;
    col = base;
    rough = m_22.rough;
    float st_4 = m_22.structure;
    if (st_4 < 0.5) {
        metal::float2 _e45 = mWarp(uv_7, per_5, m_22.warp, seed_10);
        float _e48 = mFbm(_e45 * per_5, 6, seed_10);
        float band = metal::sin(6.2831855 * (((_e45.x * per_5) * 0.5) + (_e48 * 1.2)));
        float sharp_2 = metal::mix(0.55, 0.045, m_22.veinContrast);
        float vn_1 = 1.0 - metal::smoothstep(0.0, sharp_2, metal::abs(band));
        metal::float2 _e71 = mWarp(uv_7, per_5, m_22.warp * 0.6, seed_10);
        float _e78 = mFbm((_e71 * per_5) * 2.0, 4, seed_10);
        float band2_ = metal::sin(6.2831855 * ((_e71.y * per_5) + (_e78 * 0.8)));
        float vn2_ = (1.0 - metal::smoothstep(0.0, sharp_2 * 1.6, metal::abs(band2_))) * 0.45;
        float tone = (_e48 - 0.5) * 0.18;
        col = base * (1.0 + tone);
        metal::float3 _e101 = col;
        col = metal::mix(_e101, vein, metal::clamp(vn_1 + vn2_, 0.0, 1.0));
        rough = m_22.rough + ((vn_1 + vn2_) * 0.05);
        ao = 1.0 - ((vn_1 + vn2_) * 0.1);
    } else {
        if (st_4 < 1.5) {
            metal::float2 _e120 = mWarp(uv_7, per_5, m_22.warp, seed_10);
            float _e125 = mFbm((_e120 * per_5) * 0.55, 5, seed_10);
            float _e133 = mFbm(((_e120 * per_5) * 1.7) + metal::float2(11.0), 4, seed_10);
            metal::float3 deep = base * metal::float3(0.72, 0.58, 0.46);
            col = metal::mix(base * 1.1, deep, metal::smoothstep(0.34, 0.74, _e125));
            metal::float3 _e145 = col;
            col = _e145 * metal::mix(0.9, 1.07, _e133);
            float _e152 = mFbm(_e120 * per_5, 5, seed_10);
            float vw = metal::mix(0.11, 0.022, m_22.veinContrast);
            float v1_ = 1.0 - metal::smoothstep(0.0, vw, metal::abs(metal::sin(6.2831855 * (((_e120.x * per_5) * 0.5) + (_e152 * 1.7)))));
            float v2_ = 1.0 - metal::smoothstep(0.0, vw * 1.3, metal::abs(metal::sin(6.2831855 * (((_e120.y * per_5) * 0.42) + (_e152 * 1.3)))));
            float frac = metal::max(v1_, v2_ * 0.65);
            metal::float3 _e192 = col;
            col = metal::mix(_e192, vein, (frac * m_22.veinContrast) * 0.9);
            rough = m_22.rough + (frac * 0.04);
            ao = (1.0 - (frac * 0.12)) - ((1.0 - _e125) * 0.05);
        } else {
            if (st_4 < 2.5) {
                metal::float2 _e218 = mWarp(uv_7, cper, (0.45 * m_22.warp) + 0.25, seed_10);
                metal::float3 _e221 = mVoro(_e218 * cper, m_22.clastRand, seed_10);
                float cid_2 = _e221.y;
                float isClast = metal::step(cid_2, m_22.redox);
                float _e230 = mHash21_(metal::float2(cid_2 * 7.0, cid_2 * 3.1));
                float jit_2 = metal::mix(0.05, 0.4, isClast);
                metal::float3 clastCol = clast * (1.0 + (((_e230 - 0.5) * jit_2) * 2.0));
                metal::float3 matrixCol = base * (1.0 + ((_e230 - 0.5) * 0.1));
                metal::float3 cellCol = metal::mix(matrixCol, clastCol, isClast);
                float vn_2 = 1.0 - metal::smoothstep(0.0, 0.03, _e221.z);
                col = metal::mix(cellCol, vein, (metal::clamp(vn_2, 0.0, 1.0) * m_22.veinContrast) * (0.35 + (0.65 * isClast)));
                if (m_22.speckle > 0.001) {
                    float fp = metal::max(3.0, metal::floor(cper * 2.5));
                    metal::float3 _e277 = mVoro(uv_7 * fp, 1.0, seed_10);
                    float _e294 = mHash21_((metal::float2(_e277.y, _e277.y * 1.7) + metal::float2(seed_10)) + metal::float2(3.1));
                    float fl = (1.0 - metal::smoothstep(0.05, 0.11, _e277.x)) * metal::step(_e294, m_22.speckle * 0.6);
                    metal::float3 _e300 = col;
                    col = metal::mix(_e300, vein * 1.02, (fl * 0.55) * (1.0 - isClast));
                }
                rough = (m_22.rough + (vn_2 * 0.06)) + (isClast * 0.015);
                ao = 1.0 - (vn_2 * 0.26);
            } else {
                if (st_4 < 3.5) {
                    float _e324 = mFbm(uv_7 * per_5, 3, seed_10);
                    col = base * metal::mix(0.86, 1.12, _e324);
                    metal::float3 _e331 = mVoro(uv_7 * sper, 0.95, seed_10);
                    float spotSize = metal::mix(0.05, 0.17, m_22.speckle);
                    float _e351 = mHash21_(metal::float2(_e331.y, _e331.y * 1.7) + metal::float2(seed_10));
                    float spot = (1.0 - metal::smoothstep(spotSize - 0.03, spotSize + 0.012, _e331.x)) * metal::step(_e351, m_22.speckle);
                    metal::float3 _e359 = mVoro((uv_7 * sper) * 0.5, 0.9, seed_10);
                    float _e373 = mHash21_(metal::float2(_e359.y * 2.3, _e359.y) + metal::float2(seed_10));
                    float spot2_ = (1.0 - metal::smoothstep(0.14, 0.17, _e359.x)) * metal::step(_e373, m_22.speckle * 0.3);
                    float ph_1 = metal::clamp(spot + spot2_, 0.0, 1.0);
                    float _e388 = mHash21_(metal::float2(_e331.y * 3.0, _e331.y));
                    metal::float3 phc = vein * metal::mix(0.8, 1.06, _e388);
                    metal::float3 _e393 = col;
                    col = metal::mix(_e393, phc, ph_1);
                    rough = m_22.rough + (ph_1 * 0.025);
                    ao = 1.0 - (ph_1 * 0.05);
                } else {
                    metal::float2 _e406 = mWarp(uv_7, per_5, m_22.warp * 0.5, seed_10);
                    float _e409 = mFbm(_e406 * per_5, 4, seed_10);
                    col = base * metal::mix(0.85, 1.18, _e409);
                    float _e418 = mFbm((_e406 * per_5) * 1.3, 4, seed_10);
                    float hair = metal::sin(6.2831855 * ((_e406.x * per_5) + (_e418 * 1.4)));
                    float hairM = (1.0 - metal::smoothstep(0.0, 0.018, metal::abs(hair))) * 0.5;
                    metal::float3 _e435 = col;
                    col = metal::mix(_e435, vein, hairM * m_22.veinContrast);
                    rough = m_22.rough + (hairM * 0.03);
                    ao = 1.0 - (hairM * 0.08);
                }
            }
        }
    }
    metal::float3 _e447 = col;
    metal::float3 _e449 = mHueShift(_e447, m_22.hue);
    col = _e449;
    metal::float3 _e450 = col;
    float _e451 = ao;
    col = _e450 * metal::mix(1.0, _e451, 0.6);
    metal::float3 _e458 = col;
    o_3.col = metal::max(_e458, metal::float3(0.0));
    float _e463 = rough;
    o_3.rough = metal::clamp(_e463, 0.02, 1.0);
    MarbleOut _e467 = o_3;
    return _e467;
}

MarbleOut marbleShade(
    Mat m_23,
    metal::float3 wp_5,
    metal::float3 n_6
) {
    MarbleOut o_4 = {};
    metal::float3 an_1 = metal::pow(metal::abs(n_6), metal::float3(4.0));
    float wsum_1 = ((an_1.x + an_1.y) + an_1.z) + 0.00001;
    MarbleOut _e15 = marble2D(wp_5.yz, m_23);
    MarbleOut _e17 = marble2D(wp_5.zx, m_23);
    MarbleOut _e19 = marble2D(wp_5.xy, m_23);
    o_4.col = (((_e15.col * an_1.x) + (_e17.col * an_1.y)) + (_e19.col * an_1.z)) / metal::float3(wsum_1);
    o_4.rough = (((_e15.rough * an_1.x) + (_e17.rough * an_1.y)) + (_e19.rough * an_1.z)) / wsum_1;
    MarbleOut _e48 = o_4;
    return _e48;
}

metal::float3 wovenFiber(
    Mat m_24,
    metal::float3 hp_3,
    metal::float3 n_7,
    float far
) {
    metal::float2 uv_8 = {};
    metal::float3 du = metal::float3(1.0, 0.0, 0.0);
    metal::float3 dv = metal::float3(0.0, 1.0, 0.0);
    bool local_108 = {};
    metal::float3 d_3 = {};
    bool local_109 = {};
    metal::float3x3 _e4 = grainRot(m_24);
    metal::float3 _e5 = grainWP(m_24, _e4, hp_3);
    metal::float3 _e6 = grainN(m_24, _e4, n_7);
    metal::float3 a_18 = metal::abs(_e6);
    uv_8 = _e5.xy;
    if (a_18.x >= a_18.y) {
        local_108 = a_18.x >= a_18.z;
    } else {
        local_108 = false;
    }
    bool _e29 = local_108;
    if (_e29) {
        uv_8 = _e5.yz;
        du = metal::float3(0.0, 1.0, 0.0);
        dv = metal::float3(0.0, 0.0, 1.0);
    } else {
        if (a_18.y >= a_18.z) {
            uv_8 = _e5.zx;
            du = metal::float3(0.0, 0.0, 1.0);
            dv = metal::float3(1.0, 0.0, 0.0);
        }
    }
    metal::float2 _e51 = uv_8;
    float _e52 = wovenPitch(m_24);
    Weave _e56 = wovenCell(_e51, _e52, m_24.warp, m_24.seed, m_24.structure);
    metal::float3 _e57 = du;
    metal::float3 _e58 = dv;
    d_3 = (_e56.overU > 0.5) ? _e58 : _e57;
    if (m_24.structure > 1.5) {
        local_109 = m_24.structure < 2.5;
    } else {
        local_109 = false;
    }
    bool _e73 = local_109;
    if (_e73) {
        metal::float3 _e74 = d_3;
        metal::float3 _e75 = du;
        d_3 = metal::normalize(metal::mix(_e74, _e75, far));
    }
    metal::float3 _e78 = d_3;
    metal::float3 _e79 = d_3;
    bool _e81 = hasGrainAxis(m_24);
    return _e81 ? (_e4 * _e79) : _e78;
}

MarbleOut woven2D(
    metal::float2 uv_9,
    Mat m_25
) {
    metal::float3 col_1 = {};
    MarbleOut o_5 = {};
    bool local_110 = {};
    bool local_111 = {};
    float dip_1 = 0.45;
    bool local_112 = {};
    float _e2 = wovenPitch(m_25);
    Weave _e6 = wovenCell(uv_9, _e2, m_25.warp, m_25.seed, m_25.structure);
    col_1 = metal::mix(m_25.veinCol, m_25.base, _e6.overU) * (1.0 + ((_e6.tint * 0.1) * metal::clamp(m_25.warp + 0.3, 0.0, 1.0)));
    metal::float3 _e25 = col_1;
    col_1 = _e25 * metal::mix(1.0 - (0.26 * m_25.veinContrast), 1.0, (_e6.h - 0.28) / 0.72);
    metal::float3 _e39 = col_1;
    metal::float3 _e41 = mHueShift(_e39, m_25.hue);
    col_1 = _e41;
    metal::float3 _e44 = col_1;
    o_5.col = metal::max(_e44, metal::float3(0.0));
    o_5.rough = metal::clamp(m_25.rough + (((1.0 - _e6.h) * 0.18) * m_25.veinContrast), 0.02, 1.0);
    if (m_25.structure > 1.5) {
        local_110 = m_25.structure < 2.5;
    } else {
        local_110 = false;
    }
    bool _e70 = local_110;
    if (_e70) {
        float _e73 = o_5.rough;
        o_5.rough = metal::clamp(_e73 - (0.22 * m_25.rough), 0.02, 1.0);
    }
    if (m_25.weaveFade > 0.0) {
        if (m_25.structure > 1.5) {
            local_111 = m_25.structure < 2.5;
        } else {
            local_111 = false;
        }
        bool satin = local_111;
        if (satin) {
            dip_1 = 0.16;
        } else {
            if (m_25.structure > 2.5) {
                local_112 = m_25.structure < 3.5;
            } else {
                local_112 = false;
            }
            bool _e106 = local_112;
            if (_e106) {
                dip_1 = 0.5;
            } else {
                if (m_25.structure > 3.5) {
                    dip_1 = 0.6;
                }
            }
        }
        float _e118 = dip_1;
        metal::float3 _e127 = mHueShift(metal::mix(m_25.veinCol, m_25.base, satin ? 0.2 : 0.5) * (1.0 - ((0.2 * _e118) * m_25.veinContrast)), m_25.hue);
        metal::float3 _e130 = o_5.col;
        o_5.col = metal::mix(_e130, metal::max(_e127, metal::float3(0.0)), m_25.weaveFade);
        float _e138 = o_5.rough;
        float _e144 = dip_1;
        o_5.rough = metal::clamp(metal::mix(_e138, (m_25.rough * (satin ? 0.78 : 1.0)) + (0.27 * _e144), m_25.weaveFade), 0.02, 1.0);
    }
    MarbleOut _e153 = o_5;
    return _e153;
}

MarbleOut wovenShade(
    Mat m_26,
    metal::float3 wp_6,
    metal::float3 n_8
) {
    MarbleOut o_6 = {};
    metal::float3 an_2 = metal::pow(metal::abs(n_8), metal::float3(4.0));
    float wsum_2 = ((an_2.x + an_2.y) + an_2.z) + 0.00001;
    MarbleOut _e15 = woven2D(wp_6.yz, m_26);
    MarbleOut _e17 = woven2D(wp_6.zx, m_26);
    MarbleOut _e19 = woven2D(wp_6.xy, m_26);
    o_6.col = (((_e15.col * an_2.x) + (_e17.col * an_2.y)) + (_e19.col * an_2.z)) / metal::float3(wsum_2);
    o_6.rough = (((_e15.rough * an_2.x) + (_e17.rough * an_2.y)) + (_e19.rough * an_2.z)) / wsum_2;
    MarbleOut _e48 = o_6;
    return _e48;
}

MarbleOut grainSide2D(
    metal::float2 uv_10,
    Mat m_27
) {
    MarbleOut o_7 = {};
    float seed_11 = m_27.seed;
    float _e9 = perFloor(m_27.veinScale, 2.0, 0.5);
    float per_6 = metal::min(metal::max(m_27.veinScale * 4.0, _e9), 40.0);
    metal::float2 stretched = metal::float2(uv_10.x * per_6, (uv_10.y * per_6) / 6.0);
    float _e21 = mFbm(stretched, 5, seed_11);
    float _e31 = mFbm((stretched * 3.3) + metal::float2(11.0, 0.0), 4, seed_11 + 7.0);
    float streak = metal::clamp((_e21 * 0.6) + (_e31 * 0.4), 0.0, 1.0);
    float contrast = metal::clamp(m_27.veinContrast, 0.0, 1.0);
    o_7.col = metal::max(metal::mix(m_27.base, m_27.veinCol, streak * contrast), metal::float3(0.0));
    o_7.rough = metal::clamp(m_27.rough + ((streak * 0.08) * contrast), 0.02, 1.0);
    MarbleOut _e62 = o_7;
    return _e62;
}

MarbleOut grainEnd2D(
    metal::float2 uv_11,
    Mat m_28
) {
    MarbleOut o_8 = {};
    float seed_12 = m_28.seed;
    float _e9 = perFloor(m_28.veinScale, 1.5, 0.5);
    float per_7 = metal::min(metal::max(m_28.veinScale * 3.0, _e9), 30.0);
    float r_7 = metal::length(uv_11) * per_7;
    float _e23 = mFbm(((uv_11 * per_7) * 0.4) + metal::float2(seed_12, seed_12 * 1.3), 4, seed_12);
    float rings = metal::sin(6.2831855 * ((r_7 * 1.3) + (_e23 * 0.6)));
    float contrast_1 = metal::clamp(m_28.veinContrast, 0.0, 1.0);
    float band_1 = 1.0 - metal::smoothstep(0.0, metal::mix(0.6, 0.1, contrast_1), metal::abs(rings));
    o_8.col = metal::max(metal::mix(m_28.base, m_28.veinCol, band_1 * contrast_1), metal::float3(0.0));
    o_8.rough = metal::clamp(m_28.rough + (band_1 * 0.05), 0.02, 1.0);
    MarbleOut _e61 = o_8;
    return _e61;
}

MarbleOut grainShade(
    Mat m_29,
    metal::float3 wpG,
    metal::float3 nG
) {
    MarbleOut o_9 = {};
    metal::float3 an_3 = metal::pow(metal::abs(nG), metal::float3(4.0));
    float wsum_3 = ((an_3.x + an_3.y) + an_3.z) + 0.00001;
    MarbleOut _e17 = grainSide2D(metal::float2(wpG.y, wpG.z), m_29);
    MarbleOut _e21 = grainSide2D(metal::float2(wpG.x, wpG.z), m_29);
    MarbleOut _e25 = grainEnd2D(metal::float2(wpG.x, wpG.y), m_29);
    o_9.col = (((_e17.col * an_3.x) + (_e21.col * an_3.y)) + (_e25.col * an_3.z)) / metal::float3(wsum_3);
    o_9.rough = (((_e17.rough * an_3.x) + (_e21.rough * an_3.y)) + (_e25.rough * an_3.z)) / wsum_3;
    MarbleOut _e54 = o_9;
    return _e54;
}

MarbleOut grid2D(
    metal::float2 uv_12,
    Mat m_30
) {
    MarbleOut o_10 = {};
    float per_8 = metal::clamp(m_30.veinScale * 4.0, 2.0, 160.0);
    float thickness_2 = 0.5 * (1.0 - metal::clamp(m_30.veinContrast, 0.0, 0.92));
    float _e17 = gridBarHeight(uv_12, per_8, thickness_2, m_30.structure);
    o_10.col = metal::max(metal::mix(m_30.base, m_30.veinCol, _e17), metal::float3(0.0));
    o_10.rough = metal::clamp(m_30.rough + (_e17 * 0.05), 0.02, 1.0);
    MarbleOut _e34 = o_10;
    return _e34;
}

MarbleOut gridShade(
    Mat m_31,
    metal::float3 wp_7,
    metal::float3 n_9
) {
    MarbleOut o_11 = {};
    metal::float3 an_4 = metal::pow(metal::abs(n_9), metal::float3(4.0));
    float wsum_4 = ((an_4.x + an_4.y) + an_4.z) + 0.00001;
    MarbleOut _e15 = grid2D(wp_7.yz, m_31);
    MarbleOut _e17 = grid2D(wp_7.zx, m_31);
    MarbleOut _e19 = grid2D(wp_7.xy, m_31);
    o_11.col = (((_e15.col * an_4.x) + (_e17.col * an_4.y)) + (_e19.col * an_4.z)) / metal::float3(wsum_4);
    o_11.rough = (((_e15.rough * an_4.x) + (_e17.rough * an_4.y)) + (_e19.rough * an_4.z)) / wsum_4;
    MarbleOut _e48 = o_11;
    return _e48;
}

metal::float4 mVoroF1F2_(
    metal::float2 x_6,
    float jit_1,
    float seed_8
) {
    float d1_ = 8.0;
    float id1_ = 0.0;
    float d2_ = 8.0;
    float id2_ = 0.0;
    int j_2 = -1;
    int i_11 = {};
    metal::float2 o_12 = {};
    metal::float2 n_23 = metal::floor(x_6);
    metal::float2 f_8 = metal::fract(x_6);
    uint2 loop_bound_21 = uint2(4294967295u);
    bool loop_init_17 = true;
    while(true) {
        if (metal::all(loop_bound_21 == uint2(0u))) { break; }
        loop_bound_21 -= uint2(loop_bound_21.y == 0u, 1u);
        if (!loop_init_17) {
            int _e59 = j_2;
            j_2 = as_type<int>(as_type<uint>(_e59) + as_type<uint>(1));
        }
        loop_init_17 = false;
        int _e15 = j_2;
        if (_e15 <= 1) {
        } else {
            break;
        }
        {
            i_11 = -1;
            uint2 loop_bound_22 = uint2(4294967295u);
            bool loop_init_18 = true;
            while(true) {
                if (metal::all(loop_bound_22 == uint2(0u))) { break; }
                loop_bound_22 -= uint2(loop_bound_22.y == 0u, 1u);
                if (!loop_init_18) {
                    int _e56 = i_11;
                    i_11 = as_type<int>(as_type<uint>(_e56) + as_type<uint>(1));
                }
                loop_init_18 = false;
                int _e20 = i_11;
                if (_e20 <= 1) {
                } else {
                    break;
                }
                {
                    int _e23 = i_11;
                    int _e25 = j_2;
                    metal::float2 g_5 = metal::float2(static_cast<float>(_e23), static_cast<float>(_e25));
                    metal::float2 _e31 = mHash22_((n_23 + g_5) + metal::float2(seed_8));
                    o_12 = _e31;
                    metal::float2 _e35 = o_12;
                    o_12 = metal::float2(0.5) + ((_e35 - metal::float2(0.5)) * jit_1);
                    metal::float2 _e41 = o_12;
                    metal::float2 r_8 = (g_5 + _e41) - f_8;
                    float d_14 = metal::dot(r_8, r_8);
                    float _e48 = mHash21_((n_23 + g_5) + metal::float2(seed_8));
                    float _e49 = d1_;
                    if (d_14 < _e49) {
                        float _e51 = d1_;
                        d2_ = _e51;
                        float _e52 = id1_;
                        id2_ = _e52;
                        d1_ = d_14;
                        id1_ = _e48;
                    } else {
                        float _e53 = d2_;
                        if (d_14 < _e53) {
                            d2_ = d_14;
                            id2_ = _e48;
                        }
                    }
                }
            }
        }
    }
    float _e61 = d1_;
    float _e63 = id1_;
    float _e64 = d2_;
    float _e66 = id2_;
    return metal::float4(metal::sqrt(_e61), _e63, metal::sqrt(_e64), _e66);
}

metal::float3 mottleTone(
    float cid_1,
    Mat m_32,
    float seed_9
) {
    float _e12 = mHash21_(metal::float2((cid_1 * 7.0) + seed_9, (cid_1 * 3.1) + (seed_9 * 1.7)));
    if (_e12 < 0.34) {
        return m_32.base;
    } else {
        if (_e12 < 0.67) {
            return m_32.veinCol;
        } else {
            return m_32.clastCol;
        }
    }
}

MarbleOut mottle2D(
    metal::float2 uv_13,
    Mat m_33
) {
    metal::float3 col_2 = {};
    MarbleOut o_13 = {};
    float seed_13 = m_33.seed;
    float _e9 = perFloor(m_33.veinScale, 1.0, 0.5);
    float per_9 = metal::min(metal::max(m_33.veinScale * 2.0, _e9), 20.0);
    metal::float2 _e14 = mWarp(uv_13, per_9, m_33.warp, seed_13);
    if (m_33.mottleSoft > 0.001) {
        metal::float4 _e21 = mVoroF1F2_(_e14 * per_9, 0.9, seed_13);
        metal::float3 _e23 = mottleTone(_e21.y, m_33, seed_13);
        metal::float3 _e25 = mottleTone(_e21.w, m_33, seed_13);
        float width = metal::mix(0.004, 0.6, m_33.mottleSoft);
        float t_12 = metal::smoothstep(0.0, width, _e21.z - _e21.x);
        col_2 = metal::mix(_e25, _e23, t_12);
    } else {
        metal::float3 _e38 = mVoro(_e14 * per_9, 0.9, seed_13);
        float _e50 = mHash21_(metal::float2((_e38.y * 7.0) + seed_13, (_e38.y * 3.1) + (seed_13 * 1.7)));
        if (_e50 < 0.34) {
            col_2 = m_33.base;
        } else {
            if (_e50 < 0.67) {
                col_2 = m_33.veinCol;
            } else {
                col_2 = m_33.clastCol;
            }
        }
    }
    metal::float3 _e60 = col_2;
    o_13.col = metal::max(_e60, metal::float3(0.0));
    o_13.rough = m_33.rough;
    MarbleOut _e66 = o_13;
    return _e66;
}

MarbleOut mottleShade(
    Mat m_34,
    metal::float3 wp_8,
    metal::float3 n_10
) {
    MarbleOut o_14 = {};
    metal::float3 an_5 = metal::pow(metal::abs(n_10), metal::float3(4.0));
    float wsum_5 = ((an_5.x + an_5.y) + an_5.z) + 0.00001;
    MarbleOut _e15 = mottle2D(wp_8.yz, m_34);
    MarbleOut _e17 = mottle2D(wp_8.zx, m_34);
    MarbleOut _e19 = mottle2D(wp_8.xy, m_34);
    o_14.col = (((_e15.col * an_5.x) + (_e17.col * an_5.y)) + (_e19.col * an_5.z)) / metal::float3(wsum_5);
    o_14.rough = (((_e15.rough * an_5.x) + (_e17.rough * an_5.y)) + (_e19.rough * an_5.z)) / wsum_5;
    MarbleOut _e48 = o_14;
    return _e48;
}

MarbleOut printShade(
    Mat m_35,
    metal::float3 wp_9,
    metal::float3 n_11
) {
    MarbleOut r = {};
    PrintOut _e3 = printField(m_35, wp_9, n_11);
    float c_17 = metal::clamp(m_35.veinContrast, 0.0, 1.0);
    r.col = (m_35.base * (1.0 - (c_17 * _e3.groove))) * _e3.layerVar;
    r.rough = metal::clamp(m_35.rough + ((c_17 * 0.3) * _e3.groove), 0.0, 1.0);
    if (_e3.gloss > 0.0) {
        float _e33 = r.rough;
        r.rough = metal::mix(_e33, metal::min(m_35.rough, 0.06), _e3.gloss);
    }
    MarbleOut _e39 = r;
    return _e39;
}

metal::float4 labelTexel(
    metal::float4 rect,
    float uu,
    float vv,
    metal::texture2d<float, metal::access::sample> decalTex,
    metal::sampler decalSamp
) {
    metal::float2 dim = static_cast<metal::float2>(metal::uint2(decalTex.get_width(), decalTex.get_height()));
    metal::float2 lo_7 = rect.xy + (metal::float2(0.5) / dim);
    metal::float2 hi_6 = metal::max(rect.zw - (metal::float2(0.5) / dim), lo_7);
    metal::float2 st_5 = metal::clamp(metal::mix(rect.xy, rect.zw, metal::float2(uu, 1.0 - vv)), lo_7, hi_6);
    metal::float4 _e27 = decalTex.sample(decalSamp, st_5, metal::level(0.0));
    return _e27;
}

LabelUV labelMeshUV(
    Hit hh_2,
    constant U& u,
    LeanTris tris,
    LeanNorms norms,
    constant _mslBufferSizes& _buffer_sizes
) {
    LabelUV r_1 = {};
    bool local_113 = {};
    bool local_114 = {};
    bool local_115 = {};
    r_1.ok = false;
    r_1.uv = metal::float2(0.0);
    r_1.tU = metal::float3(1.0, 0.0, 0.0);
    r_1.tV = metal::float3(0.0, 1.0, 0.0);
    uint _e20 = u.groundPart;
    if (!((hh_2.mp == _e20))) {
        local_113 = hh_2.triId >= VOL_SHELL_TRI;
    } else {
        local_113 = true;
    }
    bool _e29 = local_113;
    if (!(_e29)) {
        float _e41 = norms[(hh_2.triId * 3u) + 1u].w;
        local_114 = _e41 <= 0.5;
    } else {
        local_114 = true;
    }
    bool _e45 = local_114;
    if (_e45) {
        LabelUV _e46 = r_1;
        return _e46;
    }
    float _e53 = norms[hh_2.triId * 3u].w;
    metal::float2 t0_3 = float2(as_type<half2>(as_type<uint>(_e53)));
    float _e64 = tris[(hh_2.triId * 3u) + 1u].w;
    metal::float2 t1_5 = float2(as_type<half2>(as_type<uint>(_e64)));
    float _e75 = tris[(hh_2.triId * 3u) + 2u].w;
    metal::float2 t2_4 = float2(as_type<half2>(as_type<uint>(_e75)));
    r_1.uv = ((t0_3 * ((1.0 - hh_2.bu) - hh_2.bv)) + (t1_5 * hh_2.bu)) + (t2_4 * hh_2.bv);
    metal::float4 _e96 = tris[hh_2.triId * 3u];
    metal::float3 a_19 = _e96.xyz;
    metal::float4 _e105 = tris[(hh_2.triId * 3u) + 1u];
    metal::float3 e1_2 = _e105.xyz - a_19;
    metal::float4 _e115 = tris[(hh_2.triId * 3u) + 2u];
    metal::float3 e2_2 = _e115.xyz - a_19;
    metal::float2 d1_2 = t1_5 - t0_3;
    metal::float2 d2_2 = t2_4 - t0_3;
    float det_2 = (d1_2.x * d2_2.y) - (d1_2.y * d2_2.x);
    if (metal::abs(det_2) > 0.000000000001) {
        metal::float3 pu_1 = ((e1_2 * d2_2.y) - (e2_2 * d1_2.y)) / metal::float3(det_2);
        metal::float3 pv_2 = ((e2_2 * d1_2.x) - (e1_2 * d2_2.x)) / metal::float3(det_2);
        if (metal::dot(pu_1, pu_1) > 0.00000000000000000001) {
            local_115 = metal::dot(pv_2, pv_2) > 0.00000000000000000001;
        } else {
            local_115 = false;
        }
        bool _e153 = local_115;
        if (_e153) {
            r_1.tU = metal::normalize(pu_1);
            r_1.tV = metal::normalize(pv_2);
        }
    }
    r_1.ok = true;
    LabelUV _e160 = r_1;
    return _e160;
}

metal::float3 applyLabels(
    thread Mat& m_36,
    Hit hh_3,
    metal::float3 hp_4,
    constant U& u,
    LeanTris tris,
    LeanNorms norms,
    metal::texture2d<float, metal::access::sample> decalTex,
    metal::sampler decalSamp,
    constant Labels& decal,
    constant _mslBufferSizes& _buffer_sizes
) {
    metal::float3 dn = metal::float3(0.0);
    uint i_12 = 0u;
    bool local_116 = {};
    bool local_117 = {};
    float un = {};
    float vn = {};
    bool ok = {};
    bool fullWrap = {};
    metal::float3 tU = {};
    metal::float3 tV = {};
    bool local_118 = {};
    bool local_119 = {};
    metal::float3 pu = {};
    metal::float3 pv = {};
    metal::float3 pn = {};
    bool local_120 = {};
    bool local_121 = {};
    bool local_122 = {};
    bool local_123 = {};
    bool local_124 = {};
    bool local_125 = {};
    bool local_126 = {};
    float _e9 = decal.hdr.x;
    uint cnt = metal::min(naga_f2u32(_e9), RT_LABELS);
    float pid = static_cast<float>(hh_3.mp + 1u);
    uint2 loop_bound_23 = uint2(4294967295u);
    bool loop_init_19 = true;
    while(true) {
        if (metal::all(loop_bound_23 == uint2(0u))) { break; }
        loop_bound_23 -= uint2(loop_bound_23.y == 0u, 1u);
        if (!loop_init_19) {
            uint _e462 = i_12;
            i_12 = _e462 + 1u;
        }
        loop_init_19 = false;
        uint _e19 = i_12;
        if (_e19 < cnt) {
        } else {
            break;
        }
        {
            uint _e23 = i_12;
            metal::float4 r0_ = decal.rec.inner[_e23 * 6u];
            float lblN = metal::floor(r0_.z * 0.5);
            r0_.z = r0_.z - 2.0 * lblN;
            float lblS = metal::floor(r0_.w * 0.25);
            r0_.w = r0_.w - 4.0 * lblS;
            if (r0_.y != pid) {
                if (r0_.y == 0.0) {
                    uint _e40 = u.groundPart;
                    local_117 = hh_3.mp != _e40;
                } else {
                    local_117 = false;
                }
                bool _e43 = local_117;
                local_116 = !(_e43);
            } else {
                local_116 = false;
            }
            bool _e46 = local_116;
            if (_e46) {
                continue;
            }
            uint _e49 = i_12;
            metal::float4 r1_ = decal.rec.inner[(_e49 * 6u) + 1u];
            uint _e58 = i_12;
            metal::float4 r2_ = decal.rec.inner[(_e58 * 6u) + 2u];
            uint _e67 = i_12;
            metal::float4 r3_ = decal.rec.inner[(_e67 * 6u) + 3u];
            uint _e76 = i_12;
            metal::float4 r4_ = decal.rec.inner[(_e76 * 6u) + 4u];
            uint _e85 = i_12;
            metal::float4 r5_ = decal.rec.inner[(_e85 * 6u) + 5u];
            un = 0.0;
            vn = 0.0;
            ok = false;
            fullWrap = false;
            tU = r2_.xyz;
            tV = r3_.xyz;
            if (r0_.x < 0.5) {
                metal::float3 rel_1 = hp_4 - r1_.xyz;
                un = metal::dot(rel_1, r2_.xyz) / r1_.w;
                vn = metal::dot(rel_1, r3_.xyz) / r2_.w;
                metal::float3 projDir = metal::normalize(metal::cross(r2_.xyz, r3_.xyz));
                if (metal::dot(hh_3.gn, projDir) > 0.0) {
                    if (!((r5_.z <= 0.0))) {
                        local_119 = metal::abs(metal::dot(rel_1, projDir)) <= r5_.z;
                    } else {
                        local_119 = true;
                    }
                    bool _e138 = local_119;
                    local_118 = _e138;
                } else {
                    local_118 = false;
                }
                bool _e140 = local_118;
                ok = _e140;
            } else {
                if (r0_.x < 1.5) {
                    metal::float3 rel_2 = hp_4 - r1_.xyz;
                    metal::float3 onAxis = metal::dot(rel_2, r3_.xyz) * r3_.xyz;
                    metal::float3 radial = rel_2 - onAxis;
                    float rlen = metal::length(radial);
                    vn = metal::dot(rel_2, r3_.xyz) / r2_.w;
                    if (rlen > 0.00001) {
                        metal::float3 axisW = metal::cross(r3_.xyz, r2_.xyz);
                        float ang_3 = metal::atan2(metal::dot(radial, axisW), metal::dot(radial, r2_.xyz));
                        un = ang_3 / r3_.w;
                        ok = true;
                        fullWrap = r3_.w >= 6.2831;
                        tU = metal::cross(r3_.xyz, radial / metal::float3(rlen));
                    }
                } else {
                    if (r0_.x < 2.5) {
                        LabelUV _e178 = labelMeshUV(hh_3, u, tris, norms, _buffer_sizes);
                        if (_e178.ok) {
                            un = (_e178.uv.x - r1_.x) / r1_.w;
                            vn = (_e178.uv.y - r1_.y) / r2_.w;
                            ok = true;
                            tU = _e178.tU;
                            tV = _e178.tV;
                        }
                    } else {
                        metal::float3 rel_3 = hp_4 - r1_.xyz;
                        metal::float3 nz = metal::normalize(metal::cross(r2_.xyz, r3_.xyz));
                        float au = metal::dot(hh_3.n, r2_.xyz);
                        float av = metal::dot(hh_3.n, r3_.xyz);
                        float an_6 = metal::dot(hh_3.n, nz);
                        pu = r2_.xyz;
                        pv = r3_.xyz;
                        pn = nz;
                        if (metal::abs(au) >= metal::abs(av)) {
                            local_120 = metal::abs(au) >= metal::abs(an_6);
                        } else {
                            local_120 = false;
                        }
                        bool _e223 = local_120;
                        if (_e223) {
                            pu = -(nz) * metal::sign(au);
                            pn = r2_.xyz;
                        } else {
                            if (metal::abs(av) >= metal::abs(an_6)) {
                                pv = -(nz) * metal::sign(av);
                                pn = r3_.xyz;
                            } else {
                                pu = r2_.xyz * metal::sign(an_6);
                            }
                        }
                        metal::float3 _e238 = pu;
                        un = metal::dot(rel_3, _e238) / r1_.w;
                        metal::float3 _e242 = pv;
                        vn = metal::dot(rel_3, _e242) / r2_.w;
                        if (!((r5_.z <= 0.0))) {
                            metal::float3 _e252 = pn;
                            local_121 = metal::abs(metal::dot(rel_3, _e252)) <= r5_.z;
                        } else {
                            local_121 = true;
                        }
                        bool _e258 = local_121;
                        ok = _e258;
                        metal::float3 _e259 = pu;
                        tU = _e259;
                        metal::float3 _e260 = pv;
                        tV = _e260;
                    }
                }
            }
            bool _e261 = ok;
            if (!(_e261)) {
                continue;
            }
            if (!((r5_.y != 0.0))) {
                local_122 = r5_.x != 1.0;
            } else {
                local_122 = true;
            }
            bool _e273 = local_122;
            if (_e273) {
                float _e274 = un;
                float x_11 = _e274 * r1_.w;
                float _e277 = vn;
                float y_3 = _e277 * r2_.w;
                un = ((x_11 * r5_.x) + (y_3 * r5_.y)) / r1_.w;
                vn = ((y_3 * r5_.x) - (x_11 * r5_.y)) / r2_.w;
            }
            float _e294 = un;
            float uu_3 = _e294 + 0.5;
            float _e297 = vn;
            float vv_2 = _e297 + 0.5;
            if (!((vv_2 < 0.0))) {
                local_123 = vv_2 > 1.0;
            } else {
                local_123 = true;
            }
            bool _e308 = local_123;
            if (!(_e308)) {
                bool _e312 = fullWrap;
                if (!(_e312)) {
                    if (!((uu_3 < 0.0))) {
                        local_126 = uu_3 > 1.0;
                    } else {
                        local_126 = true;
                    }
                    bool _e324 = local_126;
                    local_125 = _e324;
                } else {
                    local_125 = false;
                }
                bool _e326 = local_125;
                local_124 = _e326;
            } else {
                local_124 = true;
            }
            bool _e328 = local_124;
            if (_e328) {
                continue;
            }
            float cellsV = lblN * r2_.w / metal::max(r1_.w, 1e-9);
            float texPx = 1.0e9;
            if (lblN > 0.5) { texPx = (r1_.w / lblN) / metal::max(hh_3.t * 2.0 * u.tanFov / static_cast<float>(u.h), 1e-9); }
            float uuS = uu_3, vvS = vv_2;
            if (lblN > 0.5) { uuS = (metal::floor(uu_3 * lblN) + 0.5) / lblN; vvS = (metal::floor(vv_2 * cellsV) + 0.5) / metal::max(cellsV, 1.0); }
            metal::float4 _e329 = labelTexel(r4_, uuS, vvS, decalTex, decalSamp);
            if (lblN > 0.5) { _e329 = metal::mix(labelTexel(r4_, uu_3, vv_2, decalTex, decalSamp), _e329, metal::smoothstep(1.0, 2.5, texPx)); }
            if (lblS > 0.5 && lblN > 0.5) {
                float vis = (lblS * 0.1) * metal::smoothstep(1.5, 4.0, texPx);
                if (vis > 0.0) {
                    float fx = uu_3 * lblN, fy = vv_2 * cellsV;
                    fx = fx - metal::floor(fx); fy = fy - metal::floor(fy);
                    float cx = fx * 3.0; float ci = metal::floor(cx); float lx = cx - ci;
                    float gx = metal::smoothstep(0.0, 0.14, lx) * (1.0 - metal::smoothstep(0.86, 1.0, lx));
                    float gy = metal::smoothstep(0.0, 0.1, fy) * (1.0 - metal::smoothstep(0.9, 1.0, fy));
                    metal::float3 sel = metal::float3(ci < 0.5 ? 1.0 : 0.0, (ci > 0.5 && ci < 1.5) ? 1.0 : 0.0, ci > 1.5 ? 1.0 : 0.0);
                    _e329.xyz = metal::mix(metal::float3(1.0), sel * (gx * gy * 3.4), vis) * _e329.xyz;
                }
            }
            float a_20 = _e329.w * r0_.z;
            if (r5_.w > 0.0) { m_36.emis = m_36.emis + _e329.xyz * (a_20 * r5_.w); }
            if (r0_.w < 0.5) {
                metal::float3 _e338 = m_36.base;
                m_36.base = metal::mix(_e338, _e329.xyz, a_20);
            } else {
                if (r0_.w < 1.5) {
                    metal::float3 _e346 = m_36.base;
                    m_36.base = metal::mix(_e346, _e329.xyz, a_20);
                    float _e351 = m_36.metallic;
                    m_36.metallic = metal::mix(_e351, 1.0, a_20);
                    float _e356 = m_36.rough;
                    m_36.rough = metal::mix(_e356, 0.12, a_20);
                    float _e361 = m_36.trans;
                    m_36.trans = metal::mix(_e361, 0.0, a_20);
                    float _e366 = m_36.sheen;
                    m_36.sheen = metal::mix(_e366, 0.0, a_20);
                } else {
                    if (r0_.w < 2.5) {
                        metal::float3 _e374 = m_36.base;
                        metal::float3 _e376 = m_36.base;
                        m_36.base = metal::mix(_e374, _e376 * 0.22, a_20);
                        float _e382 = m_36.rough;
                        m_36.rough = metal::mix(_e382, 0.85, a_20);
                    } else {
                        metal::float2 dim_1 = static_cast<metal::float2>(metal::uint2(decalTex.get_width(), decalTex.get_height()));
                        float ew = 1.5 / metal::max((r4_.z - r4_.x) * dim_1.x, 1.0);
                        float eh = 1.5 / metal::max((r4_.w - r4_.y) * dim_1.y, 1.0);
                        metal::float4 _e407 = labelTexel(r4_, uu_3 + ew, vv_2, decalTex, decalSamp);
                        metal::float4 _e410 = labelTexel(r4_, uu_3 - ew, vv_2, decalTex, decalSamp);
                        float gU = ((_e407.w - _e410.w) * r0_.z) / (2.0 * ew);
                        metal::float4 _e419 = labelTexel(r4_, uu_3, vv_2 + eh, decalTex, decalSamp);
                        metal::float4 _e422 = labelTexel(r4_, uu_3, vv_2 - eh, decalTex, decalSamp);
                        float gV = ((_e419.w - _e422.w) * r0_.z) / (2.0 * eh);
                        float dx = ((gU * r5_.x) / r1_.w) - ((gV * r5_.y) / r2_.w);
                        float dy = ((gU * r5_.y) / r1_.w) + ((gV * r5_.x) / r2_.w);
                        metal::float3 _e448 = dn;
                        metal::float3 _e449 = tU;
                        metal::float3 _e451 = tV;
                        dn = _e448 + (((_e449 * dx) + (_e451 * dy)) * (0.004 * metal::max(r1_.w, r2_.w)));
                    }
                }
            }
        }
    }
    metal::float3 _e464 = dn;
    return _e464;
}

metal::float3 applyBump(
    Mat m_37,
    metal::float3 wp_10,
    metal::float3 n_12
) {
    bool local_127 = {};
    bool local_128 = {};
    float eps = {};
    metal::float2 grad = {};
    metal::float2 sl = {};
    if (m_37.bump <= 0.001) {
        return n_12;
    }
    if (m_37.kind > 6.5) {
        local_127 = m_37.kind < 7.5;
    } else {
        local_127 = false;
    }
    bool isPrint = local_127;
    float L_6 = metal::max(m_37.veinScale, 1.0);
    if (m_37.kind > 1.5) {
        local_128 = m_37.kind < 2.5;
    } else {
        local_128 = false;
    }
    bool isWoven = local_128;
    float _e29 = wovenPitch(m_37);
    float wPitch = _e29 / metal::clamp((m_37.bumpScale <= 0.0) ? 1.0 : m_37.bumpScale, 0.1, 30.0);
    eps = isPrint ? (0.04 / L_6) : 0.015;
    if (isWoven) {
        eps = 0.2 / wPitch;
    }
    metal::float3x3 _e47 = onb(n_12);
    metal::float3 t_13 = _e47[0];
    metal::float3 b_9 = _e47[1];
    float _e50 = bumpHeight(m_37, wp_10, n_12);
    float _e51 = eps;
    float _e54 = bumpHeight(m_37, wp_10 + (t_13 * _e51), n_12);
    float _e55 = eps;
    float _e58 = bumpHeight(m_37, wp_10 + (b_9 * _e55), n_12);
    float _e62 = eps;
    grad = metal::float2(_e54 - _e50, _e58 - _e50) / metal::float2(_e62);
    if (isPrint) {
        metal::float2 _e66 = grad;
        grad = _e66 * (2.857 / L_6);
        metal::float2 _e70 = grad;
        float gl = metal::length(_e70);
        if (gl > 7.0) {
            metal::float2 _e74 = grad;
            grad = _e74 * (7.0 / gl);
        }
    }
    if (isWoven) {
        metal::float2 _e78 = grad;
        sl = _e78 * (((m_37.bump * 0.65) * (1.0 - m_37.weaveFade)) / wPitch);
        metal::float2 _e89 = sl;
        float sll = metal::length(_e89);
        if (sll > 0.84) {
            metal::float2 _e93 = sl;
            sl = _e93 * (0.84 / sll);
        }
        float _e98 = sl.x;
        float _e101 = sl.y;
        return metal::normalize(n_12 - ((_e98 * t_13) + (_e101 * b_9)));
    }
    float strength = m_37.bump * 0.35;
    float _e110 = grad.x;
    float _e113 = grad.y;
    return metal::normalize(n_12 - (strength * ((_e110 * t_13) + (_e113 * b_9))));
}

metal::float3 schlick3_(
    metal::float3 f0_,
    float c_7
) {
    float m_47 = metal::pow(1.0 - c_7, 5.0);
    return f0_ + ((metal::float3(1.0) - f0_) * m_47);
}

float fresnelDiel(
    float ci,
    float etaI,
    float etaT
) {
    float si = metal::sqrt(metal::max(0.0, 1.0 - (ci * ci)));
    float st_6 = (etaI / etaT) * si;
    if (st_6 >= 1.0) {
        return 1.0;
    }
    float ct = metal::sqrt(metal::max(0.0, 1.0 - (st_6 * st_6)));
    float rs = ((etaI * ci) - (etaT * ct)) / ((etaI * ci) + (etaT * ct));
    float rp = ((etaT * ci) - (etaI * ct)) / ((etaT * ci) + (etaI * ct));
    return 0.5 * ((rs * rs) + (rp * rp));
}

float thinFilmChannel(
    float cosTheta0_,
    float n1_2,
    float thicknessNm,
    float n2_2,
    float lambdaNm
) {
    float sinT0sq = metal::clamp(1.0 - (cosTheta0_ * cosTheta0_), 0.0, 1.0);
    float cosT1_ = metal::sqrt(metal::max(0.0, 1.0 - (sinT0sq / (n1_2 * n1_2))));
    float r1_1 = (cosTheta0_ - (n1_2 * cosT1_)) / metal::max(cosTheta0_ + (n1_2 * cosT1_), 0.0001);
    float cosT2_ = metal::sqrt(metal::max(0.0, 1.0 - (sinT0sq / (n2_2 * n2_2))));
    float r2_1 = ((n1_2 * cosT1_) - (n2_2 * cosT2_)) / metal::max((n1_2 * cosT1_) + (n2_2 * cosT2_), 0.0001);
    float phi_3 = (((12.566371 * n1_2) * thicknessNm) * cosT1_) / metal::max(lambdaNm, 1.0);
    float cosPhi = metal::cos(phi_3);
    float num = ((r1_1 * r1_1) + (r2_1 * r2_1)) + (((2.0 * r1_1) * r2_1) * cosPhi);
    float den = (1.0 + (((r1_1 * r1_1) * r2_1) * r2_1)) + (((2.0 * r1_1) * r2_1) * cosPhi);
    return metal::clamp(num / metal::max(den, 0.0001), 0.0, 1.0);
}

metal::float3 thinFilmTint(
    float cosTheta0_1,
    Mat m_38,
    metal::float3 f0_1
) {
    metal::float3 n2_3 = {};
    float n1_4 = metal::max(m_38.filmIor, 1.001);
    n2_3 = metal::float3(metal::max(m_38.ior, 1.01));
    if (m_38.metallic > 0.5) {
        metal::float3 sf0_ = metal::sqrt(metal::clamp(f0_1, metal::float3(0.0), metal::float3(0.98)));
        n2_3 = (metal::float3(1.0) + sf0_) / metal::max(metal::float3(1.0) - sf0_, metal::float3(0.02));
    }
    float _e32 = n2_3.x;
    float _e34 = thinFilmChannel(cosTheta0_1, n1_4, m_38.thicknessNm, _e32, 630.0);
    float _e37 = n2_3.y;
    float _e39 = thinFilmChannel(cosTheta0_1, n1_4, m_38.thicknessNm, _e37, 532.0);
    float _e42 = n2_3.z;
    float _e44 = thinFilmChannel(cosTheta0_1, n1_4, m_38.thicknessNm, _e42, 465.0);
    return metal::float3(_e34, _e39, _e44);
}

float ggxD(
    float a2_,
    float nh
) {
    float d_15 = ((nh * nh) * (a2_ - 1.0)) + 1.0;
    return a2_ / metal::max((3.1415927 * d_15) * d_15, 0.00000001);
}

float ggxDan(
    float ax,
    float ay,
    metal::float3 ht
) {
    float d_16 = (((ht.x * ht.x) / (ax * ax)) + ((ht.y * ht.y) / (ay * ay))) + (ht.z * ht.z);
    return 1.0 / metal::max((((3.1415927 * ax) * ay) * d_16) * d_16, 0.00000001);
}

float smithG(
    float a2_1,
    float nv,
    float nl
) {
    float gv = nv * metal::sqrt(a2_1 + (((1.0 - a2_1) * nl) * nl));
    float gl_1 = nl * metal::sqrt(a2_1 + (((1.0 - a2_1) * nv) * nv));
    return ((2.0 * nv) * nl) / metal::max(gv + gl_1, 0.00000001);
}

metal::float3 sampleGGXH(
    metal::float3 n_13,
    float a_7,
    thread uint& s_5,
    thread bool& ldOn,
    thread uint& ldDim,
    thread uint& ldSample,
    thread uint& ldPix
) {
    float _e3 = rnd(s_5, ldOn, ldDim, ldSample, ldPix);
    float _e4 = rnd(s_5, ldOn, ldDim, ldSample, ldPix);
    float ct_1 = metal::sqrt((1.0 - _e3) / (1.0 + (((a_7 * a_7) - 1.0) * _e3)));
    float st_7 = metal::sqrt(metal::max(0.0, 1.0 - (ct_1 * ct_1)));
    float phi_4 = 6.2831855 * _e4;
    metal::float3x3 _e23 = onb(n_13);
    return metal::normalize(_e23 * metal::float3(st_7 * metal::cos(phi_4), st_7 * metal::sin(phi_4), ct_1));
}

metal::float3x3 anisoFrame(
    Mat m_39,
    metal::float3 n_14
) {
    metal::float3 ft = m_39.fiberT - (n_14 * metal::dot(m_39.fiberT, n_14));
    if (metal::dot(ft, ft) > 0.0001) {
        metal::float3 T_1 = metal::normalize(ft);
        return metal::float3x3(T_1, metal::cross(n_14, T_1), n_14);
    }
    metal::float3 upT0_ = (metal::abs(n_14.y) > 0.999) ? metal::float3(1.0, 0.0, 0.0) : metal::float3(0.0, 1.0, 0.0);
    bool _e28 = hasGrainAxis(m_39);
    metal::float3 upT = _e28 ? metal::normalize(m_39.grainAxis) : upT0_;
    metal::float3 T_2 = metal::normalize(metal::cross((metal::abs(metal::dot(upT, n_14)) > 0.999) ? upT0_ : upT, n_14));
    return metal::float3x3(T_2, metal::cross(n_14, T_2), n_14);
}

metal::float2 anisoAxes(
    Mat m_40,
    float a_8
) {
    bool local_129 = {};
    bool local_130 = {};
    float asp = metal::sqrt(1.0 - (0.9 * m_40.aniso));
    if (m_40.kind < 0.5) {
        local_129 = m_40.structure > 0.5;
    } else {
        local_129 = false;
    }
    bool _e17 = local_129;
    if (_e17) {
        local_130 = m_40.structure < 1.5;
    } else {
        local_130 = false;
    }
    bool _e24 = local_130;
    if (_e24) {
        return metal::float2(metal::max(a_8 * asp, 0.0001), metal::max(a_8 / asp, 0.0001));
    }
    return metal::float2(metal::max(a_8 / asp, 0.0001), metal::max(a_8 * asp, 0.0001));
}

metal::float3 sampleGGXHAniso(
    Mat m_41,
    metal::float3 n_15,
    float a_9,
    thread uint& s_6,
    thread bool& ldOn,
    thread uint& ldDim,
    thread uint& ldSample,
    thread uint& ldPix
) {
    metal::float2 _e4 = anisoAxes(m_41, a_9);
    float ax_1 = _e4.x;
    metal::float2 _e6 = anisoAxes(m_41, a_9);
    float ay_1 = _e6.y;
    float _e8 = rnd(s_6, ldOn, ldDim, ldSample, ldPix);
    float _e9 = rnd(s_6, ldOn, ldDim, ldSample, ldPix);
    float p_19 = 6.2831855 * _e9;
    float phi_5 = metal::atan2(ay_1 * metal::sin(p_19), ax_1 * metal::cos(p_19));
    float cp = metal::cos(phi_5);
    float sp_2 = metal::sin(phi_5);
    float d_17 = ((cp * cp) / (ax_1 * ax_1)) + ((sp_2 * sp_2) / (ay_1 * ay_1));
    float t2_5 = _e8 / metal::max((1.0 - _e8) * d_17, 0.000000001);
    float ct_2 = 1.0 / metal::sqrt(1.0 + t2_5);
    float st_8 = metal::sqrt(metal::max(0.0, 1.0 - (ct_2 * ct_2)));
    metal::float3x3 _e43 = anisoFrame(m_41, n_15);
    return metal::normalize(_e43 * metal::float3(st_8 * cp, st_8 * sp_2, ct_2));
}

metal::float3 cosHemi(
    metal::float3 n_16,
    thread uint& s_7,
    thread bool& ldOn,
    thread uint& ldDim,
    thread uint& ldSample,
    thread uint& ldPix
) {
    float _e2 = rnd(s_7, ldOn, ldDim, ldSample, ldPix);
    float _e3 = rnd(s_7, ldOn, ldDim, ldSample, ldPix);
    float r_9 = metal::sqrt(_e2);
    float phi_6 = 6.2831855 * _e3;
    metal::float3x3 _e7 = onb(n_16);
    return metal::normalize(_e7 * metal::float3(r_9 * metal::cos(phi_6), r_9 * metal::sin(phi_6), metal::sqrt(metal::max(0.0, 1.0 - _e2))));
}

float lum(
    metal::float3 c_8
) {
    return metal::dot(c_8, metal::float3(0.2126, 0.7152, 0.0722));
}

Lobes lobes(
    Mat m_42,
    float nv_1
) {
    Lobes L_1 = {};
    float f0d = (m_42.ior - 1.0) / (m_42.ior + 1.0);
    L_1.f0_ = metal::mix(metal::float3(f0d * f0d), m_42.base, m_42.metallic);
    L_1.fCoat = m_42.coat * (0.04 + (0.96 * metal::pow(1.0 - nv_1, 5.0)));
    float transW = (1.0 - m_42.metallic) * m_42.trans;
    L_1.opaqueW = 1.0 - transW;
    metal::float3 _e36 = L_1.f0_;
    metal::float3 _e37 = schlick3_(_e36, nv_1);
    float _e38 = lum(_e37);
    float _e41 = L_1.fCoat;
    L_1.wCoat = _e41;
    float _e44 = L_1.fCoat;
    float _e48 = L_1.opaqueW;
    L_1.wSpec = ((1.0 - _e44) * _e48) * _e38;
    float _e53 = L_1.fCoat;
    L_1.wTrans = (1.0 - _e53) * transW;
    float _e59 = L_1.fCoat;
    float _e63 = L_1.opaqueW;
    float _e69 = lum(m_42.base);
    L_1.wDiff = ((((1.0 - _e59) * _e63) * (1.0 - _e38)) * metal::max((_e69 + (0.2 * m_42.sheen)) * (1.0 - m_42.metallic), 0.0)) + 0.00001;
    float _e85 = L_1.wCoat;
    float _e87 = L_1.wSpec;
    float _e90 = L_1.wTrans;
    float _e93 = L_1.wDiff;
    L_1.tot = metal::max(((_e85 + _e87) + _e90) + _e93, 0.000001);
    float _e98 = L_1.wCoat;
    float _e100 = L_1.tot;
    L_1.wCoat = _e98 / _e100;
    float _e103 = L_1.wSpec;
    float _e105 = L_1.tot;
    L_1.wSpec = _e103 / _e105;
    float _e108 = L_1.wTrans;
    float _e110 = L_1.tot;
    L_1.wTrans = _e108 / _e110;
    float _e113 = L_1.wDiff;
    float _e115 = L_1.tot;
    L_1.wDiff = _e113 / _e115;
    Lobes _e117 = L_1;
    return _e117;
}

FP evalBSDF(
    Mat m_43,
    metal::float3 n_17,
    metal::float3 v_2,
    metal::float3 l_5
) {
    FP r_2 = {};
    bool local_131 = {};
    metal::float3 F = {};
    metal::float3 fd = {};
    r_2.f = metal::float3(0.0);
    r_2.pdf = 0.0;
    float nv_2 = metal::dot(n_17, v_2);
    float nl_1 = metal::dot(n_17, l_5);
    if (!((nv_2 <= 0.0))) {
        local_131 = nl_1 <= 0.0;
    } else {
        local_131 = true;
    }
    bool _e20 = local_131;
    if (_e20) {
        FP _e21 = r_2;
        return _e21;
    }
    metal::float3 h_8 = metal::normalize(v_2 + l_5);
    float nh_1 = metal::max(metal::dot(n_17, h_8), 0.0);
    float vh = metal::max(metal::dot(v_2, h_8), 0.0001);
    Lobes _e30 = lobes(m_43, nv_2);
    float a_21 = metal::max(m_43.rough * m_43.rough, 0.001);
    float a2_2 = a_21 * a_21;
    if (_e30.wSpec > 0.0) {
        metal::float3 _e41 = schlick3_(_e30.f0_, vh);
        F = _e41;
        if (m_43.thicknessNm > 0.5) {
            metal::float3 _e47 = thinFilmTint(vh, m_43, _e30.f0_);
            F = _e47;
        }
        if (m_43.aniso > 0.0) {
            metal::float3x3 _e51 = anisoFrame(m_43, n_17);
            metal::float2 _e52 = anisoAxes(m_43, a_21);
            float ax_2 = _e52.x;
            float ay_2 = _e52.y;
            metal::float3 ht_1 = metal::float3(metal::dot(h_8, _e51[0]), metal::dot(h_8, _e51[1]), nh_1);
            float _e60 = ggxDan(ax_2, ay_2, ht_1);
            metal::float3 _e61 = F;
            float _e64 = smithG(ax_2 * ay_2, nv_2, nl_1);
            metal::float3 spec = ((_e61 * _e60) * _e64) / metal::float3((4.0 * nv_2) * nl_1);
            metal::float3 _e72 = r_2.f;
            r_2.f = _e72 + (((1.0 - _e30.fCoat) * _e30.opaqueW) * spec);
            float _e81 = r_2.pdf;
            r_2.pdf = _e81 + (((_e30.wSpec * _e60) * nh_1) / (4.0 * vh));
        } else {
            metal::float3 _e89 = F;
            float _e90 = ggxD(a2_2, nh_1);
            float _e92 = smithG(a2_2, nv_2, nl_1);
            metal::float3 spec_1 = ((_e89 * _e90) * _e92) / metal::float3((4.0 * nv_2) * nl_1);
            metal::float3 _e100 = r_2.f;
            r_2.f = _e100 + (((1.0 - _e30.fCoat) * _e30.opaqueW) * spec_1);
            float _e109 = r_2.pdf;
            float _e111 = ggxD(a2_2, nh_1);
            r_2.pdf = _e109 + (((_e30.wSpec * _e111) * nh_1) / (4.0 * vh));
        }
    }
    if (_e30.wCoat > 0.0) {
        float ac = metal::max(m_43.coatRough * m_43.coatRough, 0.001);
        float ac2_ = ac * ac;
        float Fc = 0.04 + (0.96 * metal::pow(1.0 - vh, 5.0));
        metal::float3 _e136 = r_2.f;
        float _e139 = ggxD(ac2_, nh_1);
        float _e141 = smithG(ac2_, nv_2, nl_1);
        r_2.f = _e136 + metal::float3((((m_43.coat * Fc) * _e139) * _e141) / ((4.0 * nv_2) * nl_1));
        float _e150 = r_2.pdf;
        float _e152 = ggxD(ac2_, nh_1);
        r_2.pdf = _e150 + (((_e30.wCoat * _e152) * nh_1) / (4.0 * vh));
    }
    if (_e30.wDiff > 0.0) {
        fd = m_43.base * ((((1.0 - m_43.metallic) * (1.0 - m_43.trans)) * (1.0 - _e30.fCoat)) / 3.1415927);
        if (m_43.sss > 0.0) {
            float wnl = metal::clamp((nl_1 + m_43.sss) / (1.0 + m_43.sss), 0.0, 1.0);
            metal::float3 _e190 = fd;
            fd = _e190 * (wnl / metal::max(nl_1, 0.001));
        }
        if (m_43.sheen > 0.0) {
            float sr = metal::clamp(0.2 + (0.3 * m_43.rough), 0.2, 0.5);
            float sinh2_ = metal::max(1.0 - (nh_1 * nh_1), 0.0);
            float Dc = ((2.0 + (1.0 / sr)) * metal::pow(sinh2_, 0.5 / sr)) / 6.2831855;
            float Vc = 1.0 / metal::max(4.0 * ((nl_1 + nv_2) - (nl_1 * nv_2)), 0.001);
            metal::float3 _e230 = fd;
            fd = (_e230 * (1.0 - (0.15 * m_43.sheen))) + ((m_43.sheen * metal::sqrt(metal::max(m_43.base, metal::float3(0.0)))) * ((Dc * Vc) * (1.0 - m_43.metallic)));
        }
        metal::float3 _e252 = r_2.f;
        metal::float3 _e253 = fd;
        r_2.f = _e252 + _e253;
        float _e256 = r_2.pdf;
        r_2.pdf = _e256 + ((_e30.wDiff * nl_1) / 3.1415927);
    }
    FP _e262 = r_2;
    return _e262;
}

BS sampleBSDF(
    Mat m_44,
    metal::float3 n_18,
    bool leaving,
    float other_1,
    metal::float3 v_3,
    thread uint& s_8,
    constant U& u,
    thread bool& ldOn,
    thread uint& ldDim,
    thread uint& ldSample,
    thread uint& ldPix
) {
    BS bs = {};
    metal::float3 mfn = {};
    float ior = {};
    metal::float3 disp = metal::float3(1.0);
    bool local_132 = {};
    float ar = {};
    bool local_133 = {};
    metal::float3 h_5 = {};
    bs.ok = false;
    bs.delta = false;
    bs.tput = metal::float3(1.0);
    bs.glass = false;
    float nv_3 = metal::dot(n_18, v_3);
    if (nv_3 <= 0.0) {
        BS _e19 = bs;
        return _e19;
    }
    Lobes _e20 = lobes(m_44, nv_3);
    float _e21 = rnd(s_8, ldOn, ldDim, ldSample, ldPix);
    float a_22 = metal::max(m_44.rough * m_44.rough, 0.001);
    float a2_3 = a_22 * a_22;
    if (_e21 < _e20.wTrans) {
        bs.glass = true;
        if (other_1 <= 0.0) {
            bs.dir = -(v_3);
            bs.delta = true;
            bs.pdf = 0.0;
            bs.ok = true;
            metal::float3 _e43 = bs.tput;
            bs.tput = _e43 * _e20.tot;
            BS _e46 = bs;
            return _e46;
        }
        mfn = n_18;
        if (m_44.rough > 0.02) {
            metal::float3 _e51 = sampleGGXH(n_18, a_22, s_8, ldOn, ldDim, ldSample, ldPix);
            mfn = _e51;
            metal::float3 _e52 = mfn;
            if (metal::dot(_e52, v_3) <= 0.0) {
                mfn = n_18;
            }
        }
        ior = m_44.ior;
        if (m_44.dispersion > 0.0) {
            float _e66 = u.dispMode;
            if (_e66 > 0.5) {
                float _e69 = rnd(s_8, ldOn, ldDim, ldSample, ldPix);
                float lambda_3 = 380.0 + (_e69 * 400.0);
                float _e76 = cauchyIorAtLambda(m_44.ior, m_44.dispersion, lambda_3);
                ior = _e76;
                metal::float3 _e77 = wavelengthToRGBMask(lambda_3);
                disp = _e77;
            } else {
                float _e78 = rnd(s_8, ldOn, ldDim, ldSample, ldPix);
                int bin = metal::min(2, naga_f2i32(metal::floor(_e78 * 3.0)));
                ior = m_44.ior + (((static_cast<float>(bin) - 1.0) * m_44.dispersion) * 0.1);
                disp = (bin == 0) ? metal::float3(3.0, 0.0, 0.0) : ((bin == 1) ? metal::float3(0.0, 3.0, 0.0) : metal::float3(0.0, 0.0, 3.0));
            }
        }
        float _e112 = ior;
        float etaI_1 = leaving ? _e112 : other_1;
        float _e114 = ior;
        float etaT_1 = leaving ? other_1 : _e114;
        metal::float3 _e116 = mfn;
        float ci_1 = metal::abs(metal::dot(v_3, _e116));
        float _e119 = fresnelDiel(ci_1, etaI_1, etaT_1);
        float _e120 = rnd(s_8, ldOn, ldDim, ldSample, ldPix);
        if (_e120 < _e119) {
            metal::float3 _e124 = mfn;
            bs.dir = metal::reflect(-(v_3), _e124);
        } else {
            float eta = etaI_1 / etaT_1;
            metal::float3 _e128 = mfn;
            metal::float3 r_10 = metal::refract(-(v_3), _e128, eta);
            if (metal::dot(r_10, r_10) < 0.000000001) {
                metal::float3 _e135 = mfn;
                bs.dir = metal::reflect(-(v_3), _e135);
            } else {
                bs.dir = metal::normalize(r_10);
            }
        }
        bs.delta = true;
        bs.pdf = 0.0;
        bs.ok = true;
        metal::float3 _e146 = bs.tput;
        bs.tput = _e146 * _e20.tot;
        metal::float3 _e150 = bs.tput;
        metal::float3 _e151 = disp;
        bs.tput = _e150 * _e151;
        BS _e153 = bs;
        return _e153;
    }
    if (_e21 < (_e20.wTrans + _e20.wDiff)) {
        metal::float3 _e159 = cosHemi(n_18, s_8, ldOn, ldDim, ldSample, ldPix);
        bs.dir = _e159;
        metal::float3 _e161 = bs.dir;
        FP _e162 = evalBSDF(m_44, n_18, v_3, _e161);
        metal::float3 _e164 = bs.dir;
        float nl_2 = metal::max(metal::dot(n_18, _e164), 0.0);
        if (!((_e162.pdf <= 0.0))) {
            local_132 = nl_2 <= 0.0;
        } else {
            local_132 = true;
        }
        bool _e177 = local_132;
        if (_e177) {
            BS _e178 = bs;
            return _e178;
        }
        bs.tput = (_e162.f * nl_2) / metal::float3(_e162.pdf);
        bs.pdf = _e162.pdf;
        bs.ok = true;
        bs.delta = false;
        BS _e191 = bs;
        return _e191;
    }
    bool useCoat = _e21 >= ((_e20.wTrans + _e20.wDiff) + _e20.wSpec);
    ar = useCoat ? metal::max(m_44.coatRough * m_44.coatRough, 0.001) : a_22;
    if (m_44.aniso > 0.0) {
        local_133 = !(useCoat);
    } else {
        local_133 = false;
    }
    bool useAniso = local_133;
    if (useAniso) {
        metal::float3 _e214 = sampleGGXHAniso(m_44, n_18, a_22, s_8, ldOn, ldDim, ldSample, ldPix);
        h_5 = _e214;
    } else {
        float _e215 = ar;
        metal::float3 _e216 = sampleGGXH(n_18, _e215, s_8, ldOn, ldDim, ldSample, ldPix);
        h_5 = _e216;
    }
    metal::float3 _e219 = h_5;
    bs.dir = metal::reflect(-(v_3), _e219);
    metal::float3 _e222 = bs.dir;
    if (metal::dot(n_18, _e222) <= 0.0) {
        BS _e226 = bs;
        return _e226;
    }
    bool sharp_3 = (useCoat ? m_44.coatRough : m_44.rough) < RT_DELTA_ROUGH;
    metal::float3 _e233 = bs.dir;
    FP _e234 = evalBSDF(m_44, n_18, v_3, _e233);
    metal::float3 _e236 = bs.dir;
    float nl_3 = metal::dot(n_18, _e236);
    if (_e234.pdf <= 0.0) {
        BS _e241 = bs;
        return _e241;
    }
    bs.tput = (_e234.f * nl_3) / metal::float3(_e234.pdf);
    bs.pdf = _e234.pdf;
    bs.delta = sharp_3;
    bs.ok = true;
    BS _e253 = bs;
    return _e253;
}

metal::float3 octDecode(
    metal::float2 e
) {
    metal::float3 v_4 = {};
    v_4 = metal::float3(e.x, e.y, (1.0 - metal::abs(e.x)) - metal::abs(e.y));
    float _e13 = v_4.z;
    if (_e13 < 0.0) {
        metal::float3 _e20 = v_4;
        metal::float2 s_13 = metal::select(metal::float2(-1.0), metal::float2(1.0), _e20.xy >= metal::float2(0.0));
        metal::float3 _e26 = v_4;
        metal::float2 xy = (metal::float2(1.0) - metal::abs(_e26.yx)) * s_13;
        float _e36 = v_4.z;
        v_4 = metal::float3(xy.x, xy.y, _e36);
    }
    metal::float3 _e38 = v_4;
    return metal::normalize(_e38);
}

float fibHash(
    float x_7
) {
    return metal::fract(metal::sin((x_7 * 127.1) + 311.7) * 43758.547);
}

float fibH3_(
    metal::float3 p_9
) {
    metal::float3 q_1 = {};
    q_1 = metal::fract(p_9 * metal::float3(0.1031, 0.103, 0.0973));
    metal::float3 _e8 = q_1;
    metal::float3 _e9 = q_1;
    metal::float3 _e10 = q_1;
    q_1 = _e8 + metal::float3(metal::dot(_e9, _e10.yzx + metal::float3(33.33)));
    float _e19 = q_1.x;
    float _e21 = q_1.y;
    float _e24 = q_1.z;
    return metal::fract((_e19 + _e21) * _e24);
}

float fibNoise3_(
    metal::float3 p_10
) {
    metal::float3 i_18 = metal::floor(p_10);
    metal::float3 f_9 = p_10 - i_18;
    metal::float3 w_6 = (f_9 * f_9) * (metal::float3(3.0) - (2.0 * f_9));
    float _e10 = fibH3_(i_18);
    float _e16 = fibH3_(i_18 + metal::float3(1.0, 0.0, 0.0));
    float _e24 = fibH3_(i_18 + metal::float3(0.0, 1.0, 0.0));
    float _e30 = fibH3_(i_18 + metal::float3(1.0, 1.0, 0.0));
    float a_23 = metal::mix(metal::mix(_e10, _e16, w_6.x), metal::mix(_e24, _e30, w_6.x), w_6.y);
    float _e40 = fibH3_(i_18 + metal::float3(0.0, 0.0, 1.0));
    float _e46 = fibH3_(i_18 + metal::float3(1.0, 0.0, 1.0));
    float _e54 = fibH3_(i_18 + metal::float3(0.0, 1.0, 1.0));
    float _e58 = fibH3_(i_18 + metal::float3(1.0));
    float b_10 = metal::mix(metal::mix(_e40, _e46, w_6.x), metal::mix(_e54, _e58, w_6.x), w_6.y);
    return metal::mix(a_23, b_10, w_6.z);
}

float fibNoise(
    float x_8
) {
    float i_19 = metal::floor(x_8);
    float f_10 = x_8 - i_19;
    float s_14 = (f_10 * f_10) * (3.0 - (2.0 * f_10));
    float _e9 = fibHash(i_19);
    float _e12 = fibHash(i_19 + 1.0);
    return metal::mix(_e9, _e12, s_14);
}

metal::float3 meshFiber(
    Hit hh_4,
    constant U& u,
    LeanTris tris,
    LeanNorms norms,
    constant _mslBufferSizes& _buffer_sizes
) {
    bool local_134 = {};
    bool local_135 = {};
    uint _e4 = u.groundPart;
    if (!((hh_4.mp == _e4))) {
        local_134 = hh_4.triId == VOL_SHELL_TRI;
    } else {
        local_134 = true;
    }
    bool _e13 = local_134;
    if (!(_e13)) {
        float _e25 = norms[(hh_4.triId * 3u) + 1u].w;
        local_135 = _e25 < 0.5;
    } else {
        local_135 = true;
    }
    bool _e29 = local_135;
    if (_e29) {
        return metal::float3(0.0);
    }
    float _e38 = norms[hh_4.triId * 3u].w;
    metal::float2 t0_4 = float2(as_type<half2>(as_type<uint>(_e38)));
    float _e49 = tris[(hh_4.triId * 3u) + 1u].w;
    metal::float2 t1_6 = float2(as_type<half2>(as_type<uint>(_e49)));
    float _e60 = tris[(hh_4.triId * 3u) + 2u].w;
    metal::float2 t2_6 = float2(as_type<half2>(as_type<uint>(_e60)));
    metal::float3 _e63 = octDecode(t0_4);
    metal::float3 _e70 = octDecode(t1_6);
    metal::float3 _e74 = octDecode(t2_6);
    metal::float3 f_11 = ((_e63 * ((1.0 - hh_4.bu) - hh_4.bv)) + (_e70 * hh_4.bu)) + (_e74 * hh_4.bv);
    float l_6 = metal::length(f_11);
    return (l_6 > 0.0001) ? (f_11 / metal::float3(l_6)) : metal::float3(0.0);
}

Mat resolvePatterns(
    Mat m0_,
    Hit hh_5,
    metal::float3 hp_5,
    metal::float3 rd_14,
    bool primary_2,
    constant U& u,
    LeanTris tris,
    LeanNorms norms,
    metal::texture2d_array<float, metal::access::sample> matTex,
    metal::texture2d_array<float, metal::access::sample> matData,
    metal::sampler matSamp,
    constant _mslBufferSizes& _buffer_sizes
) {
    Mat m_45 = {};
    bool local_136 = {};
    bool local_137 = {};
    bool local_138 = {};
    bool local_139 = {};
    bool local_140 = {};
    bool local_141 = {};
    bool local_142 = {};
    bool local_143 = {};
    bool local_144 = {};
    bool local_145 = {};
    m_45 = m0_;
    float _e7 = m_45.kind;
    if (_e7 > 0.5) {
        float _e13 = m_45.kind;
        local_136 = _e13 < 1.5;
    } else {
        local_136 = false;
    }
    bool _e17 = local_136;
    if (_e17) {
        Mat _e18 = m_45;
        MarbleOut _e20 = marbleShade(_e18, hp_5, hh_5.n);
        m_45.base = _e20.col;
        m_45.rough = _e20.rough;
    } else {
        float _e26 = m_45.kind;
        if (_e26 > 1.5) {
            float _e32 = m_45.kind;
            local_137 = _e32 < 2.5;
        } else {
            local_137 = false;
        }
        bool _e36 = local_137;
        if (_e36) {
            if (primary_2) {
                float _e42 = u.tanFov;
                uint _e46 = u.h;
                float ft_1 = (((hh_5.t * 2.0) * _e42) / static_cast<float>(_e46)) / metal::max(metal::abs(metal::dot(hh_5.n, rd_14)), 0.25);
                Mat _e56 = m_45;
                float _e57 = wovenPitch(_e56);
                m_45.weaveFade = metal::smoothstep(0.35, 1.0, ft_1 * _e57);
            }
            Mat _e62 = m_45;
            metal::float3x3 _e63 = grainRot(_e62);
            Mat _e64 = m_45;
            Mat _e65 = m_45;
            metal::float3 _e66 = grainWP(_e65, _e63, hp_5);
            Mat _e67 = m_45;
            metal::float3 _e69 = grainN(_e67, _e63, hh_5.n);
            MarbleOut _e70 = wovenShade(_e64, _e66, _e69);
            m_45.base = _e70.col;
            m_45.rough = _e70.rough;
            float _e76 = m_45.structure;
            if (_e76 > 1.5) {
                float _e82 = m_45.structure;
                local_138 = _e82 < 2.5;
            } else {
                local_138 = false;
            }
            bool satin_1 = local_138;
            float _e88 = m_45.weaveFade;
            if (!((_e88 < 0.99))) {
                local_139 = satin_1;
            } else {
                local_139 = true;
            }
            bool _e95 = local_139;
            if (_e95) {
                Mat _e97 = m_45;
                float _e100 = m_45.weaveFade;
                metal::float3 _e101 = wovenFiber(_e97, hp_5, hh_5.n, _e100);
                m_45.fiberT = _e101;
                float _e103 = m_45.aniso;
                if (_e103 <= 0.0) {
                    float _e108 = m_45.weaveFade;
                    float _e114 = m_45.weaveFade;
                    m_45.aniso = satin_1 ? metal::mix(0.8, 0.5, _e114) : (0.45 * (1.0 - _e108));
                }
            }
        } else {
            float _e120 = m_45.kind;
            if (_e120 > 2.5) {
                float _e126 = m_45.kind;
                local_140 = _e126 < 3.5;
            } else {
                local_140 = false;
            }
            bool _e130 = local_140;
            if (_e130) {
                Mat _e131 = m_45;
                metal::float3x3 _e132 = grainRot(_e131);
                Mat _e133 = m_45;
                Mat _e134 = m_45;
                metal::float3 _e135 = grainWP(_e134, _e132, hp_5);
                Mat _e136 = m_45;
                metal::float3 _e138 = grainN(_e136, _e132, hh_5.n);
                MarbleOut _e139 = grainShade(_e133, _e135, _e138);
                m_45.base = _e139.col;
                m_45.rough = _e139.rough;
            } else {
                float _e145 = m_45.kind;
                if (_e145 > 3.5) {
                    float _e151 = m_45.kind;
                    local_141 = _e151 < 4.5;
                } else {
                    local_141 = false;
                }
                bool _e155 = local_141;
                if (_e155) {
                    Mat _e156 = m_45;
                    metal::float3x3 _e157 = grainRot(_e156);
                    Mat _e158 = m_45;
                    Mat _e159 = m_45;
                    metal::float3 _e160 = grainWP(_e159, _e157, hp_5);
                    Mat _e161 = m_45;
                    metal::float3 _e163 = grainN(_e161, _e157, hh_5.n);
                    MarbleOut _e164 = gridShade(_e158, _e160, _e163);
                    m_45.base = _e164.col;
                    m_45.rough = _e164.rough;
                } else {
                    float _e170 = m_45.kind;
                    if (_e170 > 4.5) {
                        float _e176 = m_45.kind;
                        local_142 = _e176 < 5.5;
                    } else {
                        local_142 = false;
                    }
                    bool _e180 = local_142;
                    if (_e180) {
                        Mat _e181 = m_45;
                        MarbleOut _e183 = mottleShade(_e181, hp_5, hh_5.n);
                        m_45.base = _e183.col;
                        m_45.rough = _e183.rough;
                    } else {
                        float _e189 = m_45.kind;
                        if (_e189 > 6.5) {
                            float _e195 = m_45.kind;
                            local_143 = _e195 < 7.5;
                        } else {
                            local_143 = false;
                        }
                        bool _e199 = local_143;
                        if (_e199) {
                            Mat _e200 = m_45;
                            MarbleOut _e202 = printShade(_e200, hp_5, hh_5.n);
                            m_45.base = _e202.col;
                            m_45.rough = _e202.rough;
                        }
                    }
                }
            }
        }
    }
    float _e208 = m_45.kind;
    if (_e208 < 0.5) {
        float _e214 = m_45.structure;
        local_144 = _e214 > 0.5;
    } else {
        local_144 = false;
    }
    bool _e218 = local_144;
    if (_e218) {
        float _e222 = m_45.structure;
        local_145 = _e222 < 1.5;
    } else {
        local_145 = false;
    }
    bool _e226 = local_145;
    if (_e226) {
        metal::float3 _e227 = meshFiber(hh_5, u, tris, norms, _buffer_sizes);
        m_45.fiberT = _e227;
        if (metal::dot(_e227, _e227) > 0.5) {
            metal::float3 np = hh_5.n - (_e227 * metal::dot(hh_5.n, _e227));
            float nl_4 = metal::length(np);
            if (nl_4 > 0.05) {
                metal::float3 c_18 = np / metal::float3(nl_4);
                float _e243 = m_45.veinScale;
                float sp_3 = metal::max(_e243, 0.00001);
                float _e247 = m_45.seed;
                float _e251 = m_45.seed;
                metal::float3 sd = metal::float3(_e247 * 17.0, _e251 * 5.0, 3.0);
                metal::float3 q_6 = hp_5 / metal::float3(sp_3 * 45.0);
                float _e264 = fibNoise3_(((c_18 * 4.2) + q_6) + sd);
                float _e276 = fibNoise3_((((c_18 * 9.5) + (q_6 * 1.7)) + (sd * 2.3)) + metal::float3(11.0));
                float _e282 = fibNoise3_((hp_5 / metal::float3(sp_3 * 90.0)) + sd);
                float v_6 = ((_e264 - 0.5) * 1.2) + ((_e276 - 0.5) * 1.6);
                metal::float3 _e294 = m_45.base;
                float _e296 = m_45.veinContrast;
                m_45.base = (_e294 * metal::max(0.25, 1.0 + ((_e296 * 2.0) * v_6))) * (0.88 + (0.24 * _e282));
                float _e312 = m_45.rough;
                m_45.rough = metal::clamp(_e312 * (1.0 - (0.35 * v_6)), 0.06, 1.0);
                float ang_4 = (_e276 - 0.5) * 0.5;
                m_45.fiberT = metal::normalize((_e227 * metal::cos(ang_4)) + (metal::cross(c_18, _e227) * metal::sin(ang_4)));
            }
        }
    }
    float _e334 = m_45.texLayer;
    if (_e334 > 0.5) {
        float _e342 = u.tanFov;
        uint _e346 = u.h;
        float foot_1 = primary_2 ? ((((hh_5.t * 2.0) * _e342) / static_cast<float>(_e346)) / metal::max(metal::abs(metal::dot(hh_5.n, rd_14)), 0.25)) : 0.0;
        metal::float3 _e359 = m_45.base;
        Mat _e360 = m_45;
        metal::float3 _e361 = imageShade(_e360, hh_5, hp_5, foot_1, u, tris, norms, matTex, matSamp, _buffer_sizes);
        m_45.base = _e359 * _e361;
    }
    if (m_45.texRough > 0.5) {
        float footR = primary_2 ? ((((hh_5.t * 2.0) * u.tanFov) / static_cast<float>(u.h)) / metal::max(metal::abs(metal::dot(hh_5.n, rd_14)), 0.25)) : 0.0;
        metal::float3 rm = rtMapSample(m_45, hh_5, hp_5, footR, naga_f2i32(m_45.texRough - 0.5), u, tris, norms, matData, matSamp, _buffer_sizes);
        m_45.rough = m_45.rough * rm.y;
        if (m_45.texMetal > 0.5) { m_45.metallic = m_45.metallic * rm.z; }
    }
    Mat _e363 = m_45;
    return _e363;
}

metal::float3 camAxis(
    constant U& u
) {
    metal::float3 axisF = {};
    metal::float3 _e2 = u.camFwd;
    axisF = _e2;
    metal::float3 _e4 = axisF;
    metal::float3 _e7 = u.camUp;
    float shUp = metal::dot(_e4, _e7);
    if (metal::abs(shUp) > 0.00001) {
        metal::float3 _e12 = axisF;
        metal::float3 _e15 = u.camUp;
        axisF = _e12 - (shUp * _e15);
    }
    metal::float3 _e18 = axisF;
    metal::float3 _e21 = u.camRight;
    float shRight = metal::dot(_e18, _e21);
    if (metal::abs(shRight) > 0.00001) {
        metal::float3 _e26 = axisF;
        metal::float3 _e29 = u.camRight;
        axisF = _e26 - (shRight * _e29);
    }
    metal::float3 _e32 = axisF;
    return metal::normalize(_e32);
}

uint naga_mod(uint lhs, uint rhs) {
    return lhs % metal::select(rhs, 1u, rhs == 0u);
}

metal::float3 whiteFloorShare(
    metal::float3 hp0_,
    thread uint& rng_2,
    constant U& u,
    LeanScene nodes,
    LeanTris tris,
    LeanNorms norms,
    device type_9 const& mats,
    device type_11 const& envAux,
    metal::texture2d<float, metal::access::sample> envTex,
    metal::sampler envSamp,
    device type_10 const& partMats,
    metal::texture3d<float, metal::access::sample> sdfTex,
    constant VolInfo& volInfo,
    thread bool& ldOn,
    thread uint& ldDim,
    thread uint& ldSample,
    thread uint& ldPix,
    constant _mslBufferSizes& _buffer_sizes
) {
    metal::float3 vis = metal::float3(0.0);
    float tot = 0.0;
    uint k_4 = 0u;
    bool local_146 = {};
    uint li_10 = 0u;
    bool local_147 = {};
    bool local_148 = {};
    uint2 loop_bound_24 = uint2(4294967295u);
    bool loop_init_20 = true;
    while(true) {
        if (metal::all(loop_bound_24 == uint2(0u))) { break; }
        loop_bound_24 -= uint2(loop_bound_24.y == 0u, 1u);
        if (!loop_init_20) {
            uint _e40 = k_4;
            k_4 = _e40 + 1u;
        }
        loop_init_20 = false;
        uint _e9 = k_4;
        if (_e9 < 4u) {
        } else {
            break;
        }
        {
            EnvS _e12 = envSample(rng_2, u, envAux, envTex, envSamp, ldOn, ldDim, ldSample, ldPix, _buffer_sizes);
            float cw_1 = _e12.dir.y;
            if (cw_1 > 0.0) {
                local_146 = _e12.pdf > 0.0;
            } else {
                local_146 = false;
            }
            bool _e23 = local_146;
            if (_e23) {
                float _e25 = rtLumT(_e12.rad);
                float w_7 = ((0.25 * _e25) * cw_1) / _e12.pdf;
                float _e31 = tot;
                tot = _e31 + w_7;
                metal::float3 _e33 = vis;
                metal::float3 _e36 = transmittanceTo(hp0_, _e12.dir, 1000000000000000000000000000000.0, u, nodes, tris, norms, mats, partMats, sdfTex, volInfo, _buffer_sizes);
                vis = _e33 + (w_7 * _e36);
            }
        }
    }
    float _e44 = u.numLights;
    uint nLw = metal::min(naga_f2u32(_e44), 16u);
    uint2 loop_bound_25 = uint2(4294967295u);
    bool loop_init_21 = true;
    while(true) {
        if (metal::all(loop_bound_25 == uint2(0u))) { break; }
        loop_bound_25 -= uint2(loop_bound_25.y == 0u, 1u);
        if (!loop_init_21) {
            uint _e116 = li_10;
            li_10 = _e116 + 1u;
        }
        loop_init_21 = false;
        uint _e50 = li_10;
        if (_e50 < nLw) {
        } else {
            break;
        }
        {
            uint _e52 = li_10;
            Light _e53 = getLight(_e52, u);
            uint _e56 = li_10;
            uint _e62 = li_10;
            float _e66 = u.lightK.inner[naga_div(_e56 & 7u, 4u)][naga_mod(_e62, 4u)];
            uint _e69 = li_10;
            uint _e75 = li_10;
            float _e79 = u.lightK2_.inner[naga_div(_e69 & 7u, 4u)][naga_mod(_e75, 4u)];
            uint _e80 = li_10;
            float kl = (_e80 >= 8u) ? _e79 : _e66;
            LS _e84 = sampleLight(_e53, hp0_, rng_2, ldOn, ldDim, ldSample, ldPix);
            float cw_2 = _e84.dir[1];
            if (kl > 0.0) {
                local_147 = _e84.pdf > 0.0;
            } else {
                local_147 = false;
            }
            bool _e95 = local_147;
            if (_e95) {
                local_148 = cw_2 > 0.0;
            } else {
                local_148 = false;
            }
            bool _e101 = local_148;
            if (_e101) {
                float _e105 = breakupFactor(_e53, hp0_);
                float w_8 = ((kl * cw_2) / _e84.pdf) * _e105;
                float _e107 = tot;
                tot = _e107 + w_8;
                metal::float3 _e109 = vis;
                float _e111 = lightShadowT(_e53, hp0_, _e84);
                metal::float3 _e112 = transmittanceTo(hp0_, _e84.dir, _e111, u, nodes, tris, norms, mats, partMats, sdfTex, volInfo, _buffer_sizes);
                vis = _e109 + (w_8 * _e112);
            }
        }
    }
    metal::float3 _e120 = vis;
    float _e121 = tot;
    float _e131 = tot;
    return (_e131 > 0.0) ? metal::clamp(_e120 / metal::float3(metal::max(_e121, 0.000000000001)), metal::float3(0.0), metal::float3(1.0)) : metal::float3(1.0);
}

metal::float3 phScene(
    metal::float3 disp_1,
    constant PhotoP& pl
) {
    metal::float3 c_9 = {};
    metal::float3 lo_4 = metal::float3(0.0);
    metal::float3 hi_3 = metal::float3(1.0);
    int i_13 = 0;
    float _e5 = pl.edge.inner[4].z;
    if (_e5 > 0.5) {
        c_9 = metal::select(metal::pow((disp_1 + metal::float3(0.055)) / metal::float3(1.055), metal::float3(2.4)), disp_1 / metal::float3(12.92), disp_1 <= metal::float3(0.04045));
        float _e26 = c_9.x;
        float _e28 = c_9.y;
        float _e30 = c_9.z;
        float p_20 = metal::max(_e26, metal::max(_e28, _e30));
        if (p_20 > 0.76) {
            float _e36 = c_9.x;
            float _e38 = c_9.y;
            float _e40 = c_9.z;
            float lo_8 = metal::min(_e36, metal::min(_e38, _e40));
            float peak = metal::max(p_20, metal::min((0.0576 / metal::max(1.0 - p_20, 0.001)) + 0.52, p_20 + (lo_8 / (0.15 * metal::max(p_20 - lo_8, 0.0001)))));
            float g_6 = 1.0 - (1.0 / ((0.15 * (peak - p_20)) + 1.0));
            metal::float3 _e69 = c_9;
            c_9 = metal::max((_e69 - metal::float3(p_20 * g_6)) / metal::float3(1.0 - g_6), metal::float3(0.0)) * (peak / p_20);
        }
        float _e83 = c_9.x;
        float _e85 = c_9.y;
        float _e87 = c_9.z;
        float m_48 = metal::min(_e83, metal::min(_e85, _e87));
        metal::float3 _e90 = c_9;
        return _e90 + metal::float3((m_48 < 0.04) ? ((0.4 * metal::sqrt(m_48)) - m_48) : 0.04);
    }
    metal::float3x3 M_2 = metal::float3x3(metal::float3(0.84247905, 0.042328242, 0.042375654), metal::float3(0.0784336, 0.87846863, 0.0784336), metal::float3(0.079223745, 0.07916613, 0.879143));
    metal::float3x3 Mi = metal::float3x3(metal::float3(1.196879, -0.052896854, -0.052971635), metal::float3(-0.09802088, 1.1519032, -0.09804345), metal::float3(-0.09902974, -0.098961174, 1.1510737));
    metal::float3 y_4 = M_2 * disp_1;
    uint2 loop_bound_26 = uint2(4294967295u);
    bool loop_init_22 = true;
    while(true) {
        if (metal::all(loop_bound_26 == uint2(0u))) { break; }
        loop_bound_26 -= uint2(loop_bound_26.y == 0u, 1u);
        if (!loop_init_22) {
            int _e151 = i_13;
            i_13 = as_type<int>(as_type<uint>(_e151) + as_type<uint>(1));
        }
        loop_init_22 = false;
        int _e136 = i_13;
        if (_e136 < 12) {
        } else {
            break;
        }
        {
            metal::float3 _e139 = lo_4;
            metal::float3 _e140 = hi_3;
            metal::float3 m_49 = (_e139 + _e140) * 0.5;
            metal::float3 _e144 = agxContrast(m_49);
            metal::bool3 up_1 = _e144 < y_4;
            metal::float3 _e146 = lo_4;
            lo_4 = metal::select(_e146, m_49, up_1);
            metal::float3 _e148 = hi_3;
            hi_3 = metal::select(m_49, _e148, up_1);
        }
    }
    metal::float3 _e153 = lo_4;
    metal::float3 _e154 = hi_3;
    return metal::max(Mi * metal::exp2((((_e153 + _e154) * 0.5) * 16.499998) - metal::float3(12.47393)), metal::float3(0.0));
}

metal::float4 phSpline(
    float t_5
) {
    float a_24 = 1.0 - t_5;
    float t2_7 = t_5 * t_5;
    float t3_ = t2_7 * t_5;
    return metal::float4((a_24 * a_24) * a_24, ((3.0 * t3_) - (6.0 * t2_7)) + 4.0, ((1.0 + (3.0 * t_5)) + (3.0 * t2_7)) - (3.0 * t3_), t3_) / metal::float4(6.0);
}

int naga_mod(int lhs, int rhs) {
    int divisor = metal::select(rhs, 1, (lhs == (-2147483647 - 1) & rhs == -1) | (rhs == 0));
    return lhs - (lhs / divisor) * divisor;
}

metal::float3 phFill(
    metal::float3 d_4,
    constant PhotoP& pl
) {
    metal::float3 c_10 = metal::float3(0.0);
    int j_3 = 0;
    int i_14 = {};
    metal::float2 g_7 = metal::float2(((metal::atan2(d_4.z, d_4.x) / 6.2831855) + 0.5) * 64.0, (metal::acos(metal::clamp(d_4.y, -1.0, 1.0)) / 3.1415927) * 32.0) - metal::float2(0.5);
    metal::float2 c0_1 = metal::floor(g_7);
    metal::float4 _e27 = phSpline(g_7.x - c0_1.x);
    metal::float4 _e31 = phSpline(g_7.y - c0_1.y);
    uint2 loop_bound_27 = uint2(4294967295u);
    bool loop_init_23 = true;
    while(true) {
        if (metal::all(loop_bound_27 == uint2(0u))) { break; }
        loop_bound_27 -= uint2(loop_bound_27.y == 0u, 1u);
        if (!loop_init_23) {
            int _e84 = j_3;
            j_3 = as_type<int>(as_type<uint>(_e84) + as_type<uint>(1));
        }
        loop_init_23 = false;
        int _e37 = j_3;
        if (_e37 < 4) {
        } else {
            break;
        }
        {
            int _e42 = j_3;
            int y_5 = metal::clamp(as_type<int>(as_type<uint>(as_type<int>(as_type<uint>(naga_f2i32(c0_1.y)) + as_type<uint>(_e42))) - as_type<uint>(1)), 0, 31);
            i_14 = 0;
            uint2 loop_bound_28 = uint2(4294967295u);
            bool loop_init_24 = true;
            while(true) {
                if (metal::all(loop_bound_28 == uint2(0u))) { break; }
                loop_bound_28 -= uint2(loop_bound_28.y == 0u, 1u);
                if (!loop_init_24) {
                    int _e81 = i_14;
                    i_14 = as_type<int>(as_type<uint>(_e81) + as_type<uint>(1));
                }
                loop_init_24 = false;
                int _e51 = i_14;
                if (_e51 < 4) {
                } else {
                    break;
                }
                {
                    metal::float3 _e54 = c_10;
                    int _e61 = i_14;
                    metal::float4 _e71 = pl.fill.inner[as_type<int>(as_type<uint>(as_type<int>(as_type<uint>(y_5) * as_type<uint>(64))) + as_type<uint>(naga_mod(as_type<int>(as_type<uint>(as_type<int>(as_type<uint>(as_type<int>(as_type<uint>(naga_f2i32(c0_1.x)) + as_type<uint>(_e61))) - as_type<uint>(1))) + as_type<uint>(64)), 64)))];
                    int _e73 = i_14;
                    int _e75 = j_3;
                    c_10 = _e54 + (_e71.xyz * (_e27[_e73] * _e31[_e75]));
                }
            }
        }
    }
    metal::float3 _e86 = c_10;
    return _e86;
}

metal::float2 phFold(
    metal::float2 p0_2,
    float y,
    uint which,
    constant PhotoP& pl
) {
    metal::float2 p_11 = {};
    int i_15 = 0;
    bool held = {};
    int k_5 = {};
    p_11 = p0_2;
    uint2 loop_bound_29 = uint2(4294967295u);
    bool loop_init_25 = true;
    while(true) {
        if (metal::all(loop_bound_29 == uint2(0u))) { break; }
        loop_bound_29 -= uint2(loop_bound_29.y == 0u, 1u);
        if (!loop_init_25) {
            int _e46 = i_15;
            i_15 = as_type<int>(as_type<uint>(_e46) + as_type<uint>(1));
        }
        loop_init_25 = false;
        int _e6 = i_15;
        if (_e6 < 6) {
        } else {
            break;
        }
        {
            held = true;
            k_5 = 0;
            uint2 loop_bound_30 = uint2(4294967295u);
            bool loop_init_26 = true;
            while(true) {
                if (metal::all(loop_bound_30 == uint2(0u))) { break; }
                loop_bound_30 -= uint2(loop_bound_30.y == 0u, 1u);
                if (!loop_init_26) {
                    int _e42 = k_5;
                    k_5 = as_type<int>(as_type<uint>(_e42) + as_type<uint>(1));
                }
                loop_init_26 = false;
                int _e13 = k_5;
                if (_e13 < 4) {
                } else {
                    break;
                }
                {
                    int _e18 = k_5;
                    metal::float4 e_2 = pl.edge.inner[_e18];
                    if ((naga_f2u32(e_2.w) & which) == 0u) {
                        continue;
                    }
                    metal::float2 _e27 = p_11;
                    float m_50 = metal::dot(e_2.xy, _e27) + (e_2.z * y);
                    if (m_50 < 0.0) {
                        metal::float2 _e34 = p_11;
                        p_11 = _e34 - ((2.0 * m_50) * e_2.xy);
                        held = false;
                    }
                }
            }
            bool _e44 = held;
            if (_e44) {
                break;
            }
        }
    }
    metal::float2 _e48 = p_11;
    return _e48;
}

metal::float2 phUv(
    metal::float3 r_3,
    constant U& u,
    constant PhotoP& pl
) {
    metal::float3 _e2 = camAxis(u);
    float z = metal::max(metal::dot(metal::normalize(r_3), _e2), 0.001) * metal::length(r_3);
    metal::float3 _e10 = u.camRight;
    metal::float3 _e14 = u.camUp;
    metal::float3 _e21 = u.camFwd;
    metal::float3 _e24 = u.camRight;
    metal::float3 _e28 = u.camFwd;
    metal::float3 _e31 = u.camUp;
    metal::float2 t_14 = (metal::float2(metal::dot(r_3, _e10), metal::dot(r_3, _e14)) / metal::float2(z)) - metal::float2(metal::dot(_e21, _e24), metal::dot(_e28, _e31));
    float _e38 = u.aspect;
    float _e41 = u.tanFov;
    float _e49 = u.tanFov;
    uint _e58 = u.w;
    uint _e62 = u.h;
    metal::float2 px_1 = (metal::float2((t_14.x / (_e38 * _e41)) + 1.0, 1.0 - (t_14.y / _e49)) * 0.5) * metal::float2(static_cast<float>(_e58), static_cast<float>(_e62));
    metal::float4 _e68 = pl.frame;
    float _e74 = pl.frame.z;
    metal::float2 q_7 = (px_1 - _e68.xy) * _e74;
    metal::float4 _e78 = pl.org;
    metal::float4 _e82 = pl.uv;
    metal::float4 _e87 = pl.uv;
    return _e78.xy + metal::float2(metal::dot(_e82.xy, q_7), metal::dot(_e87.zw, q_7));
}

float phOutside(
    metal::float3 d_5,
    constant U& u,
    constant PhotoP& pl
) {
    metal::float3 _e1 = camAxis(u);
    if (metal::dot(d_5, _e1) < 0.02) {
        return 1.0;
    }
    metal::float2 _e6 = phUv(d_5, u, pl);
    return metal::smoothstep(0.0, 0.3, metal::max(metal::max(-(_e6.x), _e6.x - 1.0), metal::max(-(_e6.y), _e6.y - 1.0)));
}

metal::float3 phRoomFrom(
    metal::float3 d0_1,
    bool floorHit,
    bool sharp,
    constant U& u,
    constant PhotoP& pl,
    metal::texture2d<float, metal::access::sample> roomTex,
    metal::sampler roomSamp
) {
    bool local_149 = {};
    metal::float2 uv_14 = {};
    metal::float3 d_18 = metal::normalize(d0_1);
    if (floorHit) {
        float _e10 = pl.edge.inner[4].y;
        local_149 = _e10 < 0.5;
    } else {
        local_149 = false;
    }
    bool _e14 = local_149;
    if (_e14) {
        metal::float3 _e15 = phFill(d_18, pl);
        return _e15;
    }
    float flat = metal::max(metal::length(d_18.xz), 0.00001);
    metal::float2 p0_3 = floorHit ? d_18.xz : (d_18.xz / metal::float2(flat));
    metal::float2 _e31 = phFold(p0_3, floorHit ? d_18.y : 0.0, floorHit ? 1u : 2u, pl);
    metal::float3 r_11 = metal::float3(_e31.x, floorHit ? d_18.y : (d_18.y / flat), _e31.y);
    float away = metal::smoothstep(0.0, 1.2, metal::length(_e31 - p0_3));
    metal::float2 _e44 = phUv(r_11, u, pl);
    uv_14 = _e44;
    float _e47 = uv_14.x;
    float _e50 = uv_14.x;
    float _e55 = uv_14.y;
    float _e58 = uv_14.y;
    float over = metal::max(metal::max(-(_e47), _e50 - 1.0), metal::max(-(_e55), _e58 - 1.0));
    float gone = metal::smoothstep(0.0, 0.5, over);
    if (gone >= 1.0) {
        metal::float3 _e68 = phFill(d_18, pl);
        return _e68;
    }
    float _e73 = pl.edge.inner[4].x;
    float band_2 = metal::max(_e73, 0.02);
    float back = band_2 * (1.0 - metal::exp(-(metal::max(over, 0.0)) / band_2));
    metal::float2 _e84 = uv_14;
    metal::float2 _e88 = uv_14;
    metal::float2 _e94 = uv_14;
    uv_14 = metal::select(metal::select(_e84, metal::float2(1.0 - back), _e88 > metal::float2(1.0)), metal::float2(back), _e94 < metal::float2(0.0));
    float soft_1 = metal::max(away, gone);
    float _e103 = pl.org.w;
    float _e110 = pl.org.z;
    float lod_2 = metal::max(sharp ? _e110 : (metal::abs(_e103) - 7.0), 0.0);
    metal::float2 _e116 = uv_14;
    float _e120 = pl.org.w;
    metal::float4 _e126 = roomTex.sample(roomSamp, _e116, metal::level(metal::mix(lod_2, metal::max(lod_2, metal::abs(_e120) - 5.5), soft_1)));
    metal::float3 _e128 = phScene(_e126.xyz, pl);
    metal::float3 c_19 = metal::min(_e128, metal::float3(metal::mix(sharp ? 16.0 : 8.0, 1.0, soft_1)));
    metal::float3 _e136 = phFill(d_18, pl);
    return metal::mix(c_19, _e136, gone);
}

metal::float3 phRoom(
    metal::float3 ro_13,
    metal::float3 rd_15,
    bool sharp_1,
    constant U& u,
    constant PhotoP& pl,
    metal::texture2d<float, metal::access::sample> roomTex,
    metal::sampler roomSamp
) {
    bool local_150 = {};
    if (rd_15.y < -0.0001) {
        float _e11 = u.groundY;
        local_150 = ro_13.y > _e11;
    } else {
        local_150 = false;
    }
    bool _e14 = local_150;
    if (_e14) {
        float _e17 = u.groundY;
        metal::float3 _e26 = u.camPos;
        metal::float3 _e29 = phRoomFrom((ro_13 + (rd_15 * ((_e17 - ro_13.y) / rd_15.y))) - _e26, true, sharp_1, u, pl, roomTex, roomSamp);
        return _e29;
    }
    metal::float3 _e31 = phRoomFrom(rd_15, false, sharp_1, u, pl, roomTex, roomSamp);
    return _e31;
}

metal::float3 phStudio(
    metal::float3 rd_16,
    constant U& u,
    metal::texture2d<float, metal::access::sample> envTex,
    metal::sampler envSamp,
    constant PhotoP& pl
) {
    metal::float3 _e1 = envEval(rd_16, u, envTex, envSamp);
    float _e5 = pl.sky.w;
    float _e11 = pl.sky.w;
    float _e14 = rtLumT(_e1);
    return _e1 * metal::smoothstep(0.5 * _e5, 1.5 * _e11, _e14);
}

metal::float3 photoFloorShare(
    metal::float3 hp0_1,
    uint n_19,
    bool seen,
    thread uint& rng_3,
    constant U& u,
    LeanScene nodes,
    LeanTris tris,
    LeanNorms norms,
    device type_9 const& mats,
    device type_11 const& envAux,
    metal::texture2d<float, metal::access::sample> envTex,
    metal::sampler envSamp,
    device type_10 const& partMats,
    metal::texture3d<float, metal::access::sample> sdfTex,
    constant VolInfo& volInfo,
    thread bool& ldOn,
    thread uint& ldDim,
    thread uint& ldSample,
    thread uint& ldPix,
    constant PhotoT& ph,
    constant PhotoP& pl,
    metal::texture2d<float, metal::access::sample> roomTex,
    metal::sampler roomSamp,
    constant _mslBufferSizes& _buffer_sizes
) {
    metal::float3 got = metal::float3(0.0);
    metal::float3 lost = metal::float3(0.0);
    metal::float3 tot_1 = {};
    uint k_6 = 0u;
    metal::float3 d_6 = {};
    float pe = {};
    bool local_151 = {};
    uint li_11 = 0u;
    bool local_152 = {};
    metal::float4 _e12 = pl.sky;
    tot_1 = _e12.xyz;
    uint2 loop_bound_31 = uint2(4294967295u);
    bool loop_init_27 = true;
    while(true) {
        if (metal::all(loop_bound_31 == uint2(0u))) { break; }
        loop_bound_31 -= uint2(loop_bound_31.y == 0u, 1u);
        if (!loop_init_27) {
            uint _e103 = k_6;
            k_6 = _e103 + 1u;
        }
        loop_init_27 = false;
        uint _e17 = k_6;
        if (_e17 < (2u * n_19)) {
        } else {
            break;
        }
        {
            d_6 = metal::float3 {};
            pe = 0.0;
            uint _e25 = k_6;
            if ((_e25 & 1u) == 0u) {
                EnvS _e30 = envSample(rng_3, u, envAux, envTex, envSamp, ldOn, ldDim, ldSample, ldPix, _buffer_sizes);
                if (_e30.pdf <= 0.0) {
                    continue;
                }
                d_6 = _e30.dir;
                pe = _e30.pdf;
            } else {
                float _e36 = rnd(rng_3, ldOn, ldDim, ldSample, ldPix);
                float _e37 = rnd(rng_3, ldOn, ldDim, ldSample, ldPix);
                float a_25 = 6.2831855 * _e37;
                d_6 = metal::float3(metal::sqrt(_e36) * metal::cos(a_25), metal::sqrt(1.0 - _e36), metal::sqrt(_e36) * metal::sin(a_25));
                metal::float3 _e50 = d_6;
                float _e51 = envPdfDir(_e50, u, envAux, _buffer_sizes);
                pe = _e51;
            }
            float _e53 = d_6.y;
            if (_e53 <= 0.0001) {
                continue;
            }
            metal::float3 _e56 = d_6;
            metal::float3 _e58 = transmittanceTo(hp0_1, _e56, 1000000000000000000000000000000.0, u, nodes, tris, norms, mats, partMats, sdfTex, volInfo, _buffer_sizes);
            if (!(seen)) {
                local_151 = metal::all(_e58 >= metal::float3(1.0));
            } else {
                local_151 = false;
            }
            bool _e67 = local_151;
            if (_e67) {
                continue;
            }
            metal::float3 _e68 = d_6;
            metal::float3 _e70 = phRoom(hp0_1, _e68, false, u, pl, roomTex, roomSamp);
            float _e73 = u.envInt;
            metal::float3 _e78 = d_6;
            metal::float3 _e79 = phStudio(_e78, u, envTex, envSamp, pl);
            float _e82 = d_6.y;
            float _e83 = pe;
            float _e85 = d_6.y;
            metal::float3 w_9 = ((_e70 * metal::clamp(_e73, 0.01, 1.0)) + _e79) * ((_e82 / (_e83 + (_e85 / 3.1415927))) / static_cast<float>(n_19));
            metal::float3 _e93 = got;
            got = _e93 + (w_9 * _e58);
            metal::float3 _e96 = lost;
            lost = _e96 + (w_9 * (metal::float3(1.0) - _e58));
        }
    }
    float _e107 = u.numLights;
    uint nLw_1 = metal::min(naga_f2u32(_e107), 16u);
    uint2 loop_bound_32 = uint2(4294967295u);
    bool loop_init_28 = true;
    while(true) {
        if (metal::all(loop_bound_32 == uint2(0u))) { break; }
        loop_bound_32 -= uint2(loop_bound_32.y == 0u, 1u);
        if (!loop_init_28) {
            uint _e158 = li_11;
            li_11 = _e158 + 1u;
        }
        loop_init_28 = false;
        uint _e113 = li_11;
        if (_e113 < nLw_1) {
        } else {
            break;
        }
        {
            uint _e115 = li_11;
            Light _e116 = getLight(_e115, u);
            LS _e117 = sampleLight(_e116, hp0_1, rng_3, ldOn, ldDim, ldSample, ldPix);
            if (_e117.pdf > 0.0) {
                local_152 = _e117.dir[1] > 0.0;
            } else {
                local_152 = false;
            }
            bool _e128 = local_152;
            if (_e128) {
                uint _e131 = li_11;
                metal::float4 _e133 = ph.light.inner[_e131];
                float _e141 = breakupFactor(_e116, hp0_1);
                metal::float3 w_10 = ((_e133.xyz * _e117.dir[1]) / metal::float3(_e117.pdf)) * _e141;
                float _e144 = lightShadowT(_e116, hp0_1, _e117);
                metal::float3 _e145 = transmittanceTo(hp0_1, _e117.dir, _e144, u, nodes, tris, norms, mats, partMats, sdfTex, volInfo, _buffer_sizes);
                metal::float3 _e146 = tot_1;
                tot_1 = _e146 + w_10;
                metal::float3 _e148 = got;
                got = _e148 + (w_10 * _e145);
                metal::float3 _e151 = lost;
                lost = _e151 + (w_10 * (metal::float3(1.0) - _e145));
            }
        }
    }
    metal::float3 _e160 = tot_1;
    tot_1 = metal::max(_e160, metal::float3(0.000000001));
    metal::float3 _e164 = lost;
    metal::float3 _e165 = tot_1;
    metal::float3 _e170 = got;
    metal::float3 _e171 = tot_1;
    return seen ? (_e170 / _e171) : (metal::float3(1.0) - (_e164 / _e165));
}

struct traceInput {
};
[[max_total_threads_per_threadgroup(64)]] kernel void trace(
  metal::uint3 gidIn [[thread_position_in_grid]]
, constant metal::uint4& regionBox [[buffer(21)]]
, constant U& u [[buffer(0)]]
, device type_9& accum [[buffer(1)]]
, device type_10& idBuf [[buffer(2)]]
, LEAN_AS nodes [[buffer(3)]]
, metal::raytracing::primitive_acceleration_structure sphAS [[buffer(24)]]
, device metal::float4 const* sphBuf [[buffer(25)]]
, device metal::packed_float3 const* leanPos [[buffer(4)]]
, device metal::packed_float3 const* leanNrm [[buffer(5)]]
, device uint const* leanIdx [[buffer(16)]]
, device uint const* leanUV [[buffer(18)]]
, device metal::uint4 const* leanParts [[buffer(19)]]
, device type_9 const& mats [[buffer(6)]]
, device type_11 const& envAux [[buffer(7)]]
, metal::texture2d<float, metal::access::sample> envTex [[texture(8)]]
, metal::sampler envSamp [[sampler(0)]]
, device type_10 const& partMats [[buffer(10)]]
, metal::texture2d<float, metal::access::sample> decalTex [[texture(11)]]
, metal::sampler decalSamp [[sampler(1)]]
, metal::texture2d_array<float, metal::access::sample> matTex [[texture(20)]]
, metal::texture2d_array<float, metal::access::sample> matData [[texture(22)]]
, metal::sampler matSamp [[sampler(2)]]
, constant Labels& decal [[buffer(13)]]
, device type_9 const& paintBuf [[buffer(14)]]
, metal::texture3d<float, metal::access::sample> sdfTex [[texture(16)]]
, constant VolInfo& volInfo [[buffer(17)]]
, device type_9& accumLights [[buffer(15)]]
, constant PhotoT& ph [[buffer(29)]]
, constant PhotoP& pl [[buffer(26)]]
, metal::texture2d<float, metal::access::sample> roomTex [[texture(27)]]
, metal::sampler roomSamp [[sampler(3)]]
, constant _mslBufferSizes& _buffer_sizes [[buffer(30)]]
) {
    LeanGeom leanG = {leanPos, leanNrm, leanIdx, leanUV, leanParts};
    LeanTris tris = {leanG};
    LeanNorms norms = {leanG};
    LeanScene scn = {nodes, sphAS, sphBuf, 4294967295u};
    metal::uint3 gid = gidIn + metal::uint3(regionBox.x, 0u, 0u);
    if (gid.x >= regionBox.y || gid.y + naga_f2u32(u.rowOff) >= regionBox.z) { return; }
    bool ldOn = {};
    uint ldDim = {};
    uint ldSample = {};
    uint ldPix = {};
    bool local = {};
    uint rng = {};
    metal::float3 ro = {};
    metal::float3 rd = {};
    metal::float3 L = metal::float3(0.0);
    metal::float3 T = metal::float3(1.0);
    uint firstId = 0u;
    float lastPdf = 1.0;
    bool lastDelta = true;
    bool lastNee = false;
    bool inMed = false;
    metal::float3 medAbsorb = metal::float3(0.0);
    uint medPartId = 4294967295u;
    float medIor = 1.0;
    uint outPartId = 4294967295u;
    metal::float3 outAbsorb = metal::float3(0.0);
    float outIor = 1.0;
    bool outScatter = false;
    bool outField = false;
    uint glassHits = 0u;
    bool wbFloor = false;
    metal::float3 wbL = metal::float3(0.0);
    metal::float3 phShare = metal::float3(0.0);
    float phCov = 1.0;
    bool phThru = true;
    float phMirror = 0.0;
    type_29 lightAcc = {};
    uint bStep = 1u;
    uint sphHits = 0u;
    float medRemain = 0.0;
    uint scatterEvents = 0u;
    uint medIters = 0u;
    bool isPrimary = true;
    bool medScatterOn = false;
    bool medField = false;
    metal::float3 medAlb = metal::float3(0.0);
    float medG = 0.0;
    uint medMaxSc = 8u;
    float medSigS = 1.0;
    bool volStart = false;
    bool local_1 = {};
    bool local_2 = {};
    uint b = 0u;
    Hit hh = {};
    bool local_3 = {};
    bool local_4 = {};
    bool local_5 = {};
    bool local_6 = {};
    bool local_7 = {};
    bool local_8 = {};
    uint phantomDepth = {};
    uint isolateSkips = {};
    uint medDepth = {};
    float medHitT = {};
    bool local_9 = {};
    bool local_10 = {};
    bool local_11 = {};
    bool local_12 = {};
    bool local_13 = {};
    bool local_14 = {};
    bool local_15 = {};
    bool local_16 = {};
    bool local_17 = {};
    bool local_18 = {};
    bool local_19 = {};
    bool local_20 = {};
    bool local_21 = {};
    bool local_22 = {};
    bool local_23 = {};
    bool local_24 = {};
    bool local_25 = {};
    bool local_26 = {};
    bool local_27 = {};
    bool local_28 = {};
    bool local_29 = {};
    bool local_30 = {};
    bool local_31 = {};
    bool local_32 = {};
    bool local_33 = {};
    EnvS es = {};
    uint li = {};
    bool local_34 = {};
    metal::float3 c = {};
    Mat m = {};
    metal::float3 lblDn = {};
    metal::float3 n = {};
    metal::float3 gn = {};
    bool local_35 = {};
    bool local_36 = {};
    bool local_37 = {};
    bool local_38 = {};
    EnvS es_1 = {};
    bool local_39 = {};
    uint li_1 = {};
    bool local_40 = {};
    bool local_41 = {};
    bool local_42 = {};
    float other = {};
    bool local_43 = {};
    bool local_44 = {};
    bool local_45 = {};
    bool local_46 = {};
    bool local_47 = {};
    bool local_48 = {};
    bool local_49 = {};
    bool local_50 = {};
    bool local_51 = {};
    bool local_52 = {};
    bool local_53 = {};
    uint li2_ = 0u;
    metal::float3 lv = {};
    float _e4 = u.rowOff;
    uint gy = gid.y + naga_f2u32(_e4);
    uint _e10 = u.w;
    if (!((gid.x >= _e10))) {
        uint _e17 = u.h;
        local = gy >= _e17;
    } else {
        local = true;
    }
    bool _e20 = local;
    if (_e20) {
        return;
    }
    uint _e23 = u.w;
    uint idx = (gy * _e23) + gid.x;
    uint _e31 = u.frame;
    rng = ((idx * 9781u) ^ (_e31 * 26699u)) ^ 2654435769u;
    ldOn = true;
    ldDim = 0u;
    ldPix = idx;
    float _e46 = u.spp;
    ldSample = naga_f2u32(metal::max(_e46, 0.0));
    float filiOut = ph.opt.y;
    scn.filiFrom = filiOut > 0.0 && metal::fract(float(ldHash(idx, 3857u) >> 8u) * 5.9604644775390625e-8 + float(ldSample) * 0.6180339887) < filiOut ? (uint(u.backdrop.y) >> 4u) : 4294967295u;
    uint filiCls = 0u;
    uint _e50 = rng;
    rng = (_e50 * 747796405u) + 2891336453u;
    float _e55 = rnd(rng, ldOn, ldDim, ldSample, ldPix);
    float jx = _e55 - 0.5;
    float _e58 = rnd(rng, ldOn, ldDim, ldSample, ldPix);
    float jy = _e58 - 0.5;
    uint _e68 = u.w;
    float _e77 = u.aspect;
    float _e81 = u.tanFov;
    float px_2 = ((((((static_cast<float>(gid.x) + 0.5) + jx) / static_cast<float>(_e68)) * 2.0) - 1.0) * _e77) * _e81;
    uint _e89 = u.h;
    float py_1 = (1.0 - (((static_cast<float>(gy) + 0.5) + jy) / static_cast<float>(_e89))) * 2.0;
    float _e100 = u.tanFov;
    float py2_ = (py_1 - 1.0) * _e100;
    metal::float3 _e104 = u.camPos;
    ro = _e104;
    metal::float3 _e108 = u.camFwd;
    metal::float3 _e111 = u.camRight;
    metal::float3 _e116 = u.camUp;
    rd = metal::normalize((_e108 + (px_2 * _e111)) + (py2_ * _e116));
    float _e123 = u.aperture;
    if (_e123 > 0.0) {
        metal::float3 _e126 = rd;
        metal::float3 _e127 = lean_view_axis(u.camFwd, u.camUp, u.camRight);
        float ct_3 = metal::max(metal::dot(_e126, _e127), 0.001);
        metal::float3 _e131 = ro;
        metal::float3 _e132 = rd;
        float _e135 = u.focusDist;
        metal::float3 focal = _e131 + (_e132 * (_e135 / ct_3));
        float _e139 = rnd(rng, ldOn, ldDim, ldSample, ldPix);
        float r2_2 = metal::sqrt(_e139);
        float _e141 = rnd(rng, ldOn, ldDim, ldSample, ldPix);
        float ang_5 = 6.2831855 * _e141;
        float _e148 = u.aperture;
        metal::float3 _e152 = u.camRight;
        float _e158 = u.aperture;
        metal::float3 _e162 = u.camUp;
        metal::float3 lens = (((metal::cos(ang_5) * r2_2) * _e148) * _e152) + (((metal::sin(ang_5) * r2_2) * _e158) * _e162);
        metal::float3 _e165 = ro;
        ro = _e165 + lens;
        metal::float3 _e167 = ro;
        rd = metal::normalize(focal - _e167);
    }
    float _e249 = volInfo.dims.w;
    if (_e249 >= 0.0) {
        metal::float4 _e254 = volInfo.origin;
        metal::float3 vlo = _e254.xyz;
        metal::float4 _e258 = volInfo.dims;
        float _e263 = volInfo.origin.w;
        metal::float3 vhi = vlo + (_e258.xyz * _e263);
        metal::float3 _e266 = ro;
        if (metal::all(_e266 >= vlo)) {
            metal::float3 _e271 = ro;
            local_1 = metal::all(_e271 <= vhi);
        } else {
            local_1 = false;
        }
        bool _e275 = local_1;
        volStart = _e275;
        bool _e276 = volStart;
        if (_e276) {
            float _e281 = volInfo.dims.w;
            uint _e284 = partMats[naga_f2u32(_e281)];
            Mat _e287 = getMat(_e284 & 2147483647u, mats, _buffer_sizes);
            bool _e288 = isMedium(_e287);
            if (_e288) {
                float _e294 = volInfo.dims.w;
                bool _e296 = medHasField(_e287, naga_f2u32(_e294), volInfo);
                local_2 = _e296;
            } else {
                local_2 = false;
            }
            bool _e298 = local_2;
            if (_e298) {
                inMed = true;
                float _e303 = volInfo.dims.w;
                medPartId = naga_f2u32(_e303);
                uint _e305 = medPartId;
                bool _e306 = medUsesTracking(_e287, _e305, volInfo);
                medScatterOn = _e306;
                medField = true;
                metal::float3 _e308 = medSigmaT(_e287);
                bool _e311 = medScatterOn;
                medAbsorb = _e311 ? metal::float3(0.0) : _e308;
                bool _e313 = medScatterOn;
                if (_e313) {
                    metal::float3 _e314 = medAlbedo(_e287);
                    medAlb = _e314;
                    float _e315 = medPhaseG(_e287);
                    medG = _e315;
                    uint _e316 = medMaxScatter(_e287);
                    medMaxSc = _e316;
                    float _e317 = medSigmaScalar(_e287);
                    medSigS = metal::max(_e317, 0.000001);
                    float _e320 = rnd(rng, ldOn, ldDim, ldSample, ldPix);
                    float _e327 = medSigS;
                    medRemain = -(metal::log(metal::max(1.0 - _e320, 0.000000001))) / _e327;
                }
            }
        }
    }
    uint2 loop_bound_33 = uint2(4294967295u);
    bool loop_init_29 = true;
    while(true) {
        if (metal::all(loop_bound_33 == uint2(0u))) { break; }
        loop_bound_33 -= uint2(loop_bound_33.y == 0u, 1u);
        if (!loop_init_29) {
            uint _e1845 = b;
            uint _e1846 = bStep;
            b = _e1845 + _e1846;
        }
        loop_init_29 = false;
        uint _e331 = b;
        uint _e334 = u.bounces;
        if (_e331 <= _e334) {
        } else {
            break;
        }
        {
            bStep = 1u;
            uint _e338 = medIters;
            medIters = _e338 + 1u;
            uint _e340 = medIters;
            if (_e340 > 512u) {
                break;
            }
            metal::float3 _e343 = ro;
            metal::float3 _e344 = rd;
            bool _e345 = isPrimary;
            Hit _e346 = intersect(_e343, _e344, _e345, u, scn, tris, norms, mats, partMats, volInfo, _buffer_sizes);
            hh = _e346;
            bool _e348 = isPrimary;
            if (_e348) {
                float _e352 = hh.t;
                local_3 = _e352 > 0.0;
            } else {
                local_3 = false;
            }
            bool _e356 = local_3;
            if (_e356) {
                uint _e360 = hh.triId;
                local_4 = _e360 != VOL_SHELL_TRI;
            } else {
                local_4 = false;
            }
            bool _e364 = local_4;
            if (_e364) {
                uint _e366 = hh.mp;
                firstId = _e366 + 1u;
            }
            if (false) {
                bool _e372 = isPrimary;
                local_5 = _e372;
            } else {
                local_5 = false;
            }
            bool _e374 = local_5;
            if (_e374) {
                float _e378 = hh.t;
                local_6 = _e378 > 0.0;
            } else {
                local_6 = false;
            }
            bool _e382 = local_6;
            if (_e382) {
                uint _e386 = hh.mp;
                uint _e389 = u.groundPart;
                local_7 = _e386 == _e389;
            } else {
                local_7 = false;
            }
            bool _e392 = local_7;
            if (_e392) {
                float _e398 = u.backdrop.x;
                local_8 = _e398 > 0.5;
            } else {
                local_8 = false;
            }
            bool _e402 = local_8;
            if (_e402) {
                bool _e403 = inMed;
                if (_e403) {
                    metal::float3 _e404 = T;
                    metal::float3 _e405 = medAbsorb;
                    float _e408 = hh.t;
                    T = _e404 * metal::exp(-(_e405) * _e408);
                }
                metal::float3 _e412 = T;
                metal::float3 _e413 = ro;
                metal::float3 _e414 = rd;
                float _e416 = hh.t;
                metal::float3 _e424 = whiteFloorShare((_e413 + (_e414 * _e416)) + metal::float3(0.0, 0.0002, 0.0), rng, u, scn, tris, norms, mats, envAux, envTex, envSamp, partMats, sdfTex, volInfo, ldOn, ldDim, ldSample, ldPix, _buffer_sizes);
                wbL = _e412 * _e424;
                wbFloor = true;
                break;
            }
            bool wasPrimary = isPrimary;
            isPrimary = false;
            phantomDepth = 0u;
            isolateSkips = 0u;
            medDepth = 0u;
            medHitT = -1.0;
            uint2 loop_bound_34 = uint2(4294967295u);
            while(true) {
                if (metal::all(loop_bound_34 == uint2(0u))) { break; }
                loop_bound_34 -= uint2(loop_bound_34.y == 0u, 1u);
                float _e438 = hh.t;
                if (_e438 <= 0.0) {
                    break;
                }
                if (wasPrimary) {
                    uint _e443 = firstId;
                    local_9 = _e443 == 0u;
                } else {
                    local_9 = false;
                }
                bool _e447 = local_9;
                if (_e447) {
                    uint _e451 = hh.triId;
                    local_10 = _e451 != VOL_SHELL_TRI;
                } else {
                    local_10 = false;
                }
                bool _e455 = local_10;
                if (_e455) {
                    uint _e457 = hh.mp;
                    firstId = _e457 + 1u;
                }
                uint _e462 = hh.mp;
                uint _e464 = partMats[_e462];
                Mat _e467 = getMat(_e464 & 2147483647u, mats, _buffer_sizes);
                bool _e468 = inMed;
                if (_e468) {
                    local_11 = _e467.isolate > 0.5;
                } else {
                    local_11 = false;
                }
                bool _e475 = local_11;
                if (_e475) {
                    uint _e479 = hh.mp;
                    uint _e480 = medPartId;
                    local_12 = _e479 != _e480;
                } else {
                    local_12 = false;
                }
                bool _e483 = local_12;
                if (_e483) {
                    uint _e485 = isolateSkips;
                    isolateSkips = _e485 + 1u;
                    uint _e487 = isolateSkips;
                    if (_e487 > 8u) {
                        break;
                    }
                    bool _e490 = inMed;
                    if (_e490) {
                        bool _e493 = medScatterOn;
                        local_13 = _e493;
                    } else {
                        local_13 = false;
                    }
                    bool _e495 = local_13;
                    if (_e495) {
                        float _e498 = medRemain;
                        float _e500 = hh.t;
                        local_14 = _e498 < _e500;
                    } else {
                        local_14 = false;
                    }
                    bool _e503 = local_14;
                    if (_e503) {
                        float _e504 = medRemain;
                        medHitT = _e504;
                        break;
                    }
                    bool _e505 = inMed;
                    if (_e505) {
                        metal::float3 _e506 = T;
                        metal::float3 _e507 = medAbsorb;
                        float _e510 = hh.t;
                        T = _e506 * metal::exp(-(_e507) * _e510);
                        float _e514 = medRemain;
                        float _e516 = hh.t;
                        medRemain = _e514 - _e516;
                    }
                    metal::float3 _e518 = ro;
                    metal::float3 _e519 = rd;
                    float _e521 = hh.t;
                    ro = _e518 + (_e519 * (_e521 + 0.0002));
                    metal::float3 _e526 = ro;
                    metal::float3 _e527 = rd;
                    Hit _e528 = intersect(_e526, _e527, wasPrimary, u, scn, tris, norms, mats, partMats, volInfo, _buffer_sizes);
                    hh = _e528;
                    continue;
                }
                bool _e529 = isMedium(_e467);
                if (_e529) {
                    uint _e531 = medDepth;
                    medDepth = _e531 + 1u;
                    uint _e533 = medDepth;
                    if (_e533 > 64u) {
                        hh.t = -1.0;
                        break;
                    }
                    uint _e539 = hh.triId;
                    if (_e539 != VOL_SHELL_TRI) {
                        uint _e545 = hh.mp;
                        bool _e546 = medHasField(_e467, _e545, volInfo);
                        local_15 = _e546;
                    } else {
                        local_15 = false;
                    }
                    bool passThrough_1 = local_15;
                    bool _e549 = inMed;
                    if (_e549) {
                        bool _e552 = medScatterOn;
                        local_16 = _e552;
                    } else {
                        local_16 = false;
                    }
                    bool _e554 = local_16;
                    if (_e554) {
                        float _e557 = medRemain;
                        float _e559 = hh.t;
                        local_17 = _e557 < _e559;
                    } else {
                        local_17 = false;
                    }
                    bool _e562 = local_17;
                    if (_e562) {
                        float _e563 = medRemain;
                        medHitT = _e563;
                        break;
                    }
                    bool _e564 = inMed;
                    if (_e564) {
                        metal::float3 _e565 = T;
                        metal::float3 _e566 = medAbsorb;
                        float _e569 = hh.t;
                        T = _e565 * metal::exp(-(_e566) * _e569);
                        float _e573 = medRemain;
                        float _e575 = hh.t;
                        medRemain = _e573 - _e575;
                    }
                    if (!(passThrough_1)) {
                        uint _e578 = outPartId;
                        uint _e580 = hh.mp;
                        bool isOuter = _e578 == _e580;
                        if (isOuter) {
                            outPartId = 4294967295u;
                        } else {
                            bool _e583 = inMed;
                            if (_e583) {
                                uint _e586 = medPartId;
                                uint _e588 = hh.mp;
                                local_18 = _e586 == _e588;
                            } else {
                                local_18 = false;
                            }
                            bool _e591 = local_18;
                            if (!(_e591)) {
                                bool _e593 = inMed;
                                if (_e593) {
                                    uint _e594 = medPartId;
                                    outPartId = _e594;
                                    metal::float3 _e595 = medAbsorb;
                                    outAbsorb = _e595;
                                    float _e596 = medIor;
                                    outIor = _e596;
                                    bool _e597 = medScatterOn;
                                    outScatter = _e597;
                                    bool _e598 = medField;
                                    outField = _e598;
                                }
                                inMed = true;
                                uint _e601 = hh.mp;
                                medPartId = _e601;
                                medIor = 1.0;
                                uint _e604 = hh.mp;
                                bool _e605 = medUsesTracking(_e467, _e604, volInfo);
                                medScatterOn = _e605;
                                uint _e607 = hh.mp;
                                bool _e608 = medHasField(_e467, _e607, volInfo);
                                medField = _e608;
                                metal::float3 _e609 = medSigmaT(_e467);
                                bool _e612 = medScatterOn;
                                medAbsorb = _e612 ? metal::float3(0.0) : _e609;
                                bool _e614 = medScatterOn;
                                if (_e614) {
                                    metal::float3 _e615 = medAlbedo(_e467);
                                    medAlb = _e615;
                                    float _e616 = medPhaseG(_e467);
                                    medG = _e616;
                                    uint _e617 = medMaxScatter(_e467);
                                    medMaxSc = _e617;
                                    float _e618 = medSigmaScalar(_e467);
                                    medSigS = metal::max(_e618, 0.000001);
                                    float _e621 = rnd(rng, ldOn, ldDim, ldSample, ldPix);
                                    float _e628 = medSigS;
                                    medRemain = -(metal::log(metal::max(1.0 - _e621, 0.000000001))) / _e628;
                                }
                            } else {
                                uint _e630 = outPartId;
                                inMed = _e630 != 4294967295u;
                                uint _e633 = outPartId;
                                medPartId = _e633;
                                outPartId = 4294967295u;
                                bool _e635 = inMed;
                                if (_e635) {
                                    bool _e638 = outScatter;
                                    local_19 = _e638;
                                } else {
                                    local_19 = false;
                                }
                                bool _e640 = local_19;
                                medScatterOn = _e640;
                                bool _e641 = inMed;
                                if (_e641) {
                                    bool _e644 = outField;
                                    local_20 = _e644;
                                } else {
                                    local_20 = false;
                                }
                                bool _e646 = local_20;
                                medField = _e646;
                                metal::float3 _e649 = outAbsorb;
                                bool _e650 = inMed;
                                medAbsorb = _e650 ? _e649 : metal::float3(0.0);
                                float _e652 = outIor;
                                bool _e653 = inMed;
                                medIor = _e653 ? _e652 : 1.0;
                            }
                        }
                    }
                    metal::float3 _e656 = ro;
                    metal::float3 _e657 = rd;
                    float _e659 = hh.t;
                    ro = _e656 + (_e657 * (_e659 + 0.0002));
                    metal::float3 _e664 = ro;
                    metal::float3 _e665 = rd;
                    Hit _e666 = intersect(_e664, _e665, wasPrimary, u, scn, tris, norms, mats, partMats, volInfo, _buffer_sizes);
                    hh = _e666;
                    continue;
                }
                if (_e467.phantom < 0.5) {
                    break;
                }
                metal::float3 _e671 = hh.n;
                metal::float3 _e674 = hh.n;
                metal::float3 _e676 = hh.gn;
                metal::float3 _e677 = rd;
                metal::float3 pn_1 = (metal::dot(_e676, _e677) <= 0.0) ? _e674 : -(_e671);
                metal::float3 _e682 = rd;
                float pf = metal::abs(metal::dot(pn_1, -(_e682)));
                float pop = metal::mix(_e467.frontOp, _e467.edgeOp, metal::pow(1.0 - pf, _e467.falloff));
                float _e693 = rnd(rng, ldOn, ldDim, ldSample, ldPix);
                if (_e693 >= pop) {
                    uint _e696 = phantomDepth;
                    phantomDepth = _e696 + 1u;
                    uint _e698 = phantomDepth;
                    if (_e698 > 16u) {
                        hh.t = -1.0;
                        break;
                    }
                    bool _e703 = inMed;
                    if (_e703) {
                        bool _e706 = medScatterOn;
                        local_21 = _e706;
                    } else {
                        local_21 = false;
                    }
                    bool _e708 = local_21;
                    if (_e708) {
                        float _e711 = medRemain;
                        float _e713 = hh.t;
                        local_22 = _e711 < _e713;
                    } else {
                        local_22 = false;
                    }
                    bool _e716 = local_22;
                    if (_e716) {
                        float _e717 = medRemain;
                        medHitT = _e717;
                        break;
                    }
                    bool _e718 = inMed;
                    if (_e718) {
                        metal::float3 _e719 = T;
                        metal::float3 _e720 = medAbsorb;
                        float _e723 = hh.t;
                        T = _e719 * metal::exp(-(_e720) * _e723);
                        float _e727 = medRemain;
                        float _e729 = hh.t;
                        medRemain = _e727 - _e729;
                    }
                    metal::float3 _e731 = ro;
                    metal::float3 _e732 = rd;
                    float _e734 = hh.t;
                    ro = _e731 + (_e732 * (_e734 + 0.0002));
                    metal::float3 _e739 = ro;
                    metal::float3 _e740 = rd;
                    Hit _e741 = intersect(_e739, _e740, wasPrimary, u, scn, tris, norms, mats, partMats, volInfo, _buffer_sizes);
                    hh = _e741;
                    continue;
                }
                break;
            }
            float _e742 = medHitT;
            if (_e742 < 0.0) {
                bool _e747 = inMed;
                local_23 = _e747;
            } else {
                local_23 = false;
            }
            bool _e749 = local_23;
            if (_e749) {
                bool _e752 = medScatterOn;
                local_24 = _e752;
            } else {
                local_24 = false;
            }
            bool _e754 = local_24;
            if (_e754) {
                float _e756 = hh.t;
                float _e758 = hh.t;
                float legT = (_e758 <= 0.0) ? 1000000000000000000000000000000.0 : _e756;
                float _e763 = medRemain;
                if (_e763 < legT) {
                    float _e765 = medRemain;
                    medHitT = _e765;
                } else {
                    float _e766 = medRemain;
                    medRemain = _e766 - legT;
                }
            }
            float _e768 = medHitT;
            if (_e768 < 0.0) {
                float _e772 = hh.t;
                if (!((_e772 <= 0.0))) {
                    uint _e779 = hh.mp;
                    uint _e782 = u.groundPart;
                    local_25 = _e779 == _e782;
                } else {
                    local_25 = true;
                }
                bool past = local_25;
                float _e786 = phMirror;
                if (_e786 > 0.0) {
                    if (past) {
                        break;
                    }
                    float _e789 = phMirror;
                    phCov = _e789;
                    metal::float3 _e790 = phShare;
                    float _e791 = phMirror;
                    phShare = _e790 * (1.0 - _e791);
                    phMirror = 0.0;
                } else {
                    if (past) {
                        local_26 = !(wasPrimary);
                    } else {
                        local_26 = false;
                    }
                    bool _e800 = local_26;
                    if (_e800) {
                        float _e804 = hh.t;
                        local_27 = _e804 > 0.0;
                    } else {
                        local_27 = false;
                    }
                    bool _e808 = local_27;
                    if (_e808) {
                        bool _e809 = inMed;
                        if (_e809) {
                            metal::float3 _e810 = T;
                            metal::float3 _e811 = medAbsorb;
                            float _e814 = hh.t;
                            T = _e810 * metal::exp(-(_e811) * _e814);
                        }
                        metal::float3 _e818 = L;
                        metal::float3 _e819 = T;
                        metal::float3 _e820 = ro;
                        metal::float3 _e821 = rd;
                        bool _e822 = lastDelta;
                        metal::float3 _e823 = phRoom(_e820, _e821, _e822, u, pl, roomTex, roomSamp);
                        metal::float3 _e825 = ro;
                        metal::float3 _e826 = rd;
                        float _e828 = hh.t;
                        metal::float3 _e838 = photoFloorShare((_e825 + (_e826 * _e828)) + metal::float3(0.0, 0.0002, 0.0), 1u, true, rng, u, scn, tris, norms, mats, envAux, envTex, envSamp, partMats, sdfTex, volInfo, ldOn, ldDim, ldSample, ldPix, ph, pl, roomTex, roomSamp, _buffer_sizes);
                        L = _e818 + ((_e819 * _e823) * _e838);
                        break;
                    } else {
                        if (past) {
                            local_28 = wasPrimary;
                        } else {
                            local_28 = false;
                        }
                        bool _e844 = local_28;
                        if (_e844) {
                            phCov = 0.0;
                            float _e847 = hh.t;
                            if (_e847 <= 0.0) {
                                metal::float3 _e850 = T;
                                phShare = _e850;
                                break;
                            }
                            bool _e851 = inMed;
                            if (_e851) {
                                metal::float3 _e852 = T;
                                metal::float3 _e853 = medAbsorb;
                                float _e856 = hh.t;
                                T = _e852 * metal::exp(-(_e853) * _e856);
                            }
                            metal::float3 _e860 = ro;
                            metal::float3 _e861 = rd;
                            float _e863 = hh.t;
                            metal::float3 fp_1 = (_e860 + (_e861 * _e863)) + metal::float3(0.0, 0.0002, 0.0);
                            metal::float3 _e871 = T;
                            metal::float3 _e874 = photoFloorShare(fp_1, 2u, false, rng, u, scn, tris, norms, mats, envAux, envTex, envSamp, partMats, sdfTex, volInfo, ldOn, ldDim, ldSample, ldPix, ph, pl, roomTex, roomSamp, _buffer_sizes);
                            phShare = _e871 * _e874;
                            float _e879 = ph.opt.x;
                            if (_e879 <= 0.0) {
                                break;
                            }
                            float _e885 = ph.opt.x;
                            float _e887 = rd.y;
                            float _e903 = ph.opt.x;
                            float fr = _e885 * metal::mix(0.04 + (0.96 * metal::pow(1.0 - metal::clamp(metal::abs(_e887), 0.0, 1.0), 5.0)), 1.0, _e903);
                            float _e910 = ph.opt.x;
                            float _e915 = rnd(rng, ldOn, ldDim, ldSample, ldPix);
                            float _e916 = rnd(rng, ldOn, ldDim, ldSample, ldPix);
                            float _e917 = rnd(rng, ldOn, ldDim, ldSample, ldPix);
                            metal::float3 soft_2 = (0.12 * (1.0 - _e910)) * (metal::float3(_e915, _e916, _e917) - metal::float3(0.5));
                            metal::float3 _e923 = T;
                            T = _e923 * fr;
                            phMirror = fr;
                            phThru = false;
                            inMed = false;
                            medScatterOn = false;
                            ro = fp_1;
                            float _e929 = rd.x;
                            float _e931 = rd.y;
                            float _e934 = rd.z;
                            rd = metal::normalize(metal::float3(_e929, metal::abs(_e931), _e934) + soft_2);
                            float _e940 = rd.y;
                            rd.y = metal::max(_e940, 0.0001);
                            lastDelta = true;
                            lastNee = false;
                            continue;
                        }
                    }
                }
            }
            if (wasPrimary) {
                float _e947 = medHitT;
                local_29 = _e947 < 0.0;
            } else {
                local_29 = false;
            }
            bool _e951 = local_29;
            if (_e951) {
                float _e955 = hh.t;
                local_30 = _e955 > 0.0;
            } else {
                local_30 = false;
            }
            bool _e959 = local_30;
            if (_e959) {
                uint _e963 = hh.mp;
                uint _e966 = u.groundPart;
                local_31 = _e963 == _e966;
            } else {
                local_31 = false;
            }
            bool _e969 = local_31;
            if (_e969) {
                float _e975 = u.backdrop.x;
                local_32 = _e975 > 0.5;
            } else {
                local_32 = false;
            }
            bool _e979 = local_32;
            if (_e979) {
                bool _e980 = inMed;
                if (_e980) {
                    metal::float3 _e981 = T;
                    metal::float3 _e982 = medAbsorb;
                    float _e985 = hh.t;
                    T = _e981 * metal::exp(-(_e982) * _e985);
                }
                metal::float3 _e989 = T;
                metal::float3 _e990 = ro;
                metal::float3 _e991 = rd;
                float _e993 = hh.t;
                metal::float3 _e1001 = whiteFloorShare((_e990 + (_e991 * _e993)) + metal::float3(0.0, 0.0002, 0.0), rng, u, scn, tris, norms, mats, envAux, envTex, envSamp, partMats, sdfTex, volInfo, ldOn, ldDim, ldSample, ldPix, _buffer_sizes);
                wbL = _e989 * _e1001;
                wbFloor = true;
                break;
            }
            float _e1004 = medHitT;
            if (_e1004 >= 0.0) {
                metal::float3 _e1007 = ro;
                metal::float3 _e1008 = rd;
                float _e1009 = medHitT;
                metal::float3 sp_4 = _e1007 + (_e1008 * _e1009);
                bool _e1012 = medField;
                if (_e1012) {
                    float _e1013 = medFieldDensity(sp_4, sdfTex, volInfo);
                    float _e1014 = rnd(rng, ldOn, ldDim, ldSample, ldPix);
                    if (_e1014 >= _e1013) {
                        ro = sp_4;
                        float _e1016 = rnd(rng, ldOn, ldDim, ldSample, ldPix);
                        float _e1023 = medSigS;
                        medRemain = -(metal::log(metal::max(1.0 - _e1016, 0.000000001))) / _e1023;
                        bStep = 0u;
                        isPrimary = wasPrimary;
                        continue;
                    }
                }
                uint _e1027 = scatterEvents;
                scatterEvents = _e1027 + 1u;
                uint _e1029 = scatterEvents;
                uint _e1030 = medMaxSc;
                if (_e1029 > _e1030) {
                    break;
                }
                float _e1033 = medAlb.x;
                float _e1035 = medAlb.y;
                float _e1037 = medAlb.z;
                float pSurv = metal::clamp(metal::max(_e1033, metal::max(_e1035, _e1037)), 0.0, 1.0);
                if (!((pSurv <= 0.0))) {
                    float _e1048 = rnd(rng, ldOn, ldDim, ldSample, ldPix);
                    local_33 = _e1048 >= pSurv;
                } else {
                    local_33 = true;
                }
                bool _e1051 = local_33;
                if (_e1051) {
                    break;
                }
                metal::float3 _e1052 = T;
                metal::float3 _e1053 = medAlb;
                T = _e1052 * (_e1053 / metal::float3(pSurv));
                float _e1057 = medSigS;
                metal::float3 medSig = metal::float3(_e1057);
                {
                    EnvS _e1059 = envSample(rng, u, envAux, envTex, envSamp, ldOn, ldDim, ldSample, ldPix, _buffer_sizes);
                    es = _e1059;
                    float _e1062 = es.pdf;
                    if (_e1062 > 0.0) {
                        metal::float3 _e1067 = es.dir;
                        metal::float3 _e1069 = phRoom(sp_4, _e1067, false, u, pl, roomTex, roomSamp);
                        metal::float3 _e1071 = es.dir;
                        metal::float3 _e1072 = phStudio(_e1071, u, envTex, envSamp, pl);
                        es.rad = _e1069 + _e1072;
                        metal::float3 _e1075 = es.dir;
                        bool _e1077 = medField;
                        metal::float3 _e1078 = transmittance(sp_4, _e1075, true, medSig, _e1077, u, scn, tris, norms, mats, partMats, sdfTex, volInfo, _buffer_sizes);
                        if (metal::any(_e1078 > metal::float3(0.0))) {
                            float _e1083 = medG;
                            metal::float3 _e1084 = rd;
                            metal::float3 _e1086 = es.dir;
                            float _e1088 = hgPhase(_e1083, metal::dot(_e1084, _e1086));
                            float _e1090 = es.pdf;
                            float _e1092 = es.pdf;
                            float w_11 = _e1090 / (_e1092 + _e1088);
                            metal::float3 _e1095 = L;
                            metal::float3 _e1096 = T;
                            metal::float3 _e1100 = es.rad;
                            float _e1103 = es.pdf;
                            L = _e1095 + ((((_e1096 * _e1078) * _e1088) * _e1100) * (w_11 / _e1103));
                        }
                    }
                    float _e1109 = u.numLights;
                    uint nL_1 = metal::min(naga_f2u32(_e1109), 16u);
                    li = 0u;
                    uint2 loop_bound_35 = uint2(4294967295u);
                    bool loop_init_30 = true;
                    while(true) {
                        if (metal::all(loop_bound_35 == uint2(0u))) { break; }
                        loop_bound_35 -= uint2(loop_bound_35.y == 0u, 1u);
                        if (!loop_init_30) {
                            uint _e1156 = li;
                            li = _e1156 + 1u;
                        }
                        loop_init_30 = false;
                        uint _e1115 = li;
                        if (_e1115 < nL_1) {
                        } else {
                            break;
                        }
                        {
                            uint _e1117 = li;
                            Light _e1118 = getLight(_e1117, u);
                            LS _e1119 = sampleLight(_e1118, sp_4, rng, ldOn, ldDim, ldSample, ldPix);
                            if (_e1119.pdf > 0.0) {
                                float _e1124 = lightShadowT(_e1118, sp_4, _e1119);
                                bool _e1126 = medField;
                                metal::float3 _e1127 = transmittanceFrom(sp_4, _e1119.dir, _e1124, true, medSig, _e1126, u, scn, tris, norms, mats, partMats, sdfTex, volInfo, _buffer_sizes);
                                if (metal::any(_e1127 > metal::float3(0.0))) {
                                    float _e1132 = medG;
                                    metal::float3 _e1133 = rd;
                                    float _e1136 = hgPhase(_e1132, metal::dot(_e1133, _e1119.dir));
                                    float _e1138 = emitNeeWeight(_e1119.pdf, _e1136, u);
                                    bool _e1139 = lightIsEmitter(_e1118);
                                    float wmv = _e1139 ? _e1138 : 1.0;
                                    uint _e1142 = li;
                                    metal::float3 _e1144 = lightAcc.inner[_e1142];
                                    metal::float3 _e1145 = T;
                                    float _e1151 = breakupFactor(_e1118, sp_4);
                                    lightAcc.inner[_e1142] = _e1144 + (((((_e1145 * _e1127) * _e1136) / metal::float3(_e1119.pdf)) * _e1151) * wmv);
                                }
                            }
                        }
                    }
                }
                float _e1158 = medG;
                metal::float3 _e1159 = rd;
                metal::float3 _e1160 = hgSample(_e1158, _e1159, rng, ldOn, ldDim, ldSample, ldPix);
                float _e1161 = medG;
                metal::float3 _e1162 = rd;
                float _e1164 = hgPhase(_e1161, metal::dot(_e1162, _e1160));
                lastPdf = _e1164;
                lastDelta = false;
                lastNee = true;
                ro = sp_4;
                rd = _e1160;
                float _e1167 = rnd(rng, ldOn, ldDim, ldSample, ldPix);
                float _e1174 = medSigS;
                medRemain = -(metal::log(metal::max(1.0 - _e1167, 0.000000001))) / _e1174;
                bStep = 0u;
                continue;
            }
            float _e1178 = hh.t;
            if (_e1178 <= 0.0) {
                if (wasPrimary) {
                    metal::float3 _e1181 = L;
                    metal::float3 _e1182 = T;
                    metal::float3 _e1185 = u.bgColor;
                    L = _e1181 + (_e1182 * _e1185);
                    break;
                }
                metal::float3 _e1188 = ro;
                metal::float3 _e1189 = rd;
                bool _e1190 = lastDelta;
                metal::float3 _e1191 = phRoom(_e1188, _e1189, _e1190, u, pl, roomTex, roomSamp);
                metal::float3 _e1192 = rd;
                metal::float3 _e1193 = phStudio(_e1192, u, envTex, envSamp, pl);
                metal::float3 _e1194 = rd;
                float _e1195 = phOutside(_e1194, u, pl);
                bool _e1196 = phThru;
                if (_e1196) {
                    bool _e1199 = lastDelta;
                    local_34 = _e1199;
                } else {
                    local_34 = false;
                }
                bool _e1201 = local_34;
                c = _e1191 + (_e1193 * (_e1201 ? _e1195 : 1.0));
                bool _e1207 = lastDelta;
                if (!(_e1207)) {
                    metal::float3 _e1209 = c;
                    float _e1210 = lastPdf;
                    float _e1211 = lastPdf;
                    metal::float3 _e1212 = rd;
                    float _e1213 = envPdfDir(_e1212, u, envAux, _buffer_sizes);
                    c = _e1209 * (_e1210 / (_e1211 + _e1213));
                }
                metal::float3 _e1217 = L;
                metal::float3 _e1218 = T;
                metal::float3 _e1219 = c;
                L = _e1217 + (_e1218 * _e1219);
                break;
            }
            metal::float3 _e1222 = ro;
            metal::float3 _e1223 = rd;
            float _e1225 = hh.t;
            metal::float3 hp_7 = _e1222 + (_e1223 * _e1225);
            bool _e1228 = inMed;
            if (_e1228) {
                metal::float3 _e1229 = T;
                metal::float3 _e1230 = medAbsorb;
                float _e1233 = hh.t;
                T = _e1229 * metal::exp(-(_e1230) * _e1233);
            }
            uint _e1239 = hh.mp;
            uint _e1241 = partMats[_e1239];
            Mat _e1244 = getMat(_e1241 & 2147483647u, mats, _buffer_sizes);
            Hit _e1245 = hh;
            metal::float3 _e1246 = rd;
            Mat _e1247 = resolvePatterns(_e1244, _e1245, hp_7, _e1246, wasPrimary, u, tris, norms, matTex, matData, matSamp, _buffer_sizes);
            m = _e1247;
            metal::float3 emisMat = m.emis;
            lblDn = metal::float3(0.0);
            float _e1257 = decal.hdr.x;
            if (_e1257 > 0.5) {
                Hit _e1260 = hh;
                metal::float3 _e1261 = applyLabels(m, _e1260, hp_7, u, tris, norms, decalTex, decalSamp, decal, _buffer_sizes);
                lblDn = _e1261;
            }
            uint _e1263 = hh.triId;
            if (_e1263 != 4294967295u && (uint(u.backdrop.y) & 4u) != 0u) {
                uint _e1268 = hh.triId;
                metal::float4 pc0_ = paintBuf[_e1268 * 3u];
                uint _e1275 = hh.triId;
                metal::float4 pc1_ = paintBuf[(_e1275 * 3u) + 1u];
                uint _e1284 = hh.triId;
                metal::float4 pc2_ = paintBuf[(_e1284 * 3u) + 2u];
                float _e1292 = hh.bu;
                float _e1296 = hh.bv;
                float pw0_ = (1.0 - _e1292) - _e1296;
                float _e1302 = hh.bu;
                float _e1307 = hh.bv;
                float pcov = metal::clamp(((pc0_.w * pw0_) + (pc1_.w * _e1302)) + (pc2_.w * _e1307), 0.0, 1.0);
                if (pcov > 0.002) {
                    float _e1319 = hh.bu;
                    float _e1324 = hh.bv;
                    float psum = metal::max(((pc0_.w * pw0_) + (pc1_.w * _e1319)) + (pc2_.w * _e1324), 0.0001);
                    float _e1337 = hh.bu;
                    float _e1344 = hh.bv;
                    metal::float3 pcol = ((((pc0_.xyz * pc0_.w) * pw0_) + ((pc1_.xyz * pc1_.w) * _e1337)) + ((pc2_.xyz * pc2_.w) * _e1344)) / metal::float3(psum);
                    metal::float3 _e1351 = m.base;
                    m.base = metal::mix(_e1351, pcol, pcov);
                }
            }
            metal::float3 _e1354 = hh.n;
            n = _e1354;
            metal::float3 _e1357 = hh.gn;
            gn = _e1357;
            metal::float3 _e1359 = gn;
            metal::float3 _e1360 = rd;
            if (metal::dot(_e1359, _e1360) > 0.0) {
                metal::float3 _e1364 = n;
                n = -(_e1364);
                metal::float3 _e1366 = gn;
                gn = -(_e1366);
            }
            bool carved = hh.carved;
            float _e1371 = m.bump;
            if (_e1371 > 0.0) {
                local_35 = !(carved);
            } else {
                local_35 = false;
            }
            bool _e1378 = local_35;
            if (_e1378) {
                Mat _e1379 = m;
                metal::float3 _e1380 = n;
                metal::float3 _e1381 = applyBump(_e1379, hp_7, _e1380);
                n = _e1381;
                metal::float3 _e1382 = n;
                metal::float3 _e1383 = rd;
                float fv_1 = metal::dot(_e1382, -(_e1383));
                if (fv_1 < 0.05) {
                    metal::float3 _e1388 = n;
                    metal::float3 _e1389 = gn;
                    metal::float3 _e1392 = gn;
                    metal::float3 _e1393 = rd;
                    n = metal::normalize(_e1388 + (_e1389 * ((0.05 - fv_1) / metal::max(metal::dot(_e1392, -(_e1393)), 0.05))));
                }
            }
            if (m.texNormal > 0.5 && !(carved)) { n = rtNormalMap(m, hh, n, u, tris, norms, matData, matSamp); }
            metal::float3 _e1402 = lblDn;
            if (metal::any(_e1402 != metal::float3(0.0))) {
                metal::float3 _e1407 = lblDn;
                metal::float3 _e1409 = hh.gn;
                metal::float3 _e1410 = rd;
                metal::float3 ld = _e1407 * ((metal::dot(_e1409, _e1410) > 0.0) ? -1.0 : 1.0);
                metal::float3 _e1418 = n;
                metal::float3 _e1419 = n;
                metal::float3 _e1420 = n;
                n = metal::normalize(_e1418 - (ld - (_e1419 * metal::dot(ld, _e1420))));
            }
            bool _e1426 = lastNee;
            if (_e1426) {
                float _e1432 = u.stage.z;
                local_36 = _e1432 > 0.5;
            } else {
                local_36 = false;
            }
            bool _e1436 = local_36;
            if (_e1436) {
                local_37 = metal::any(emisMat > metal::float3(0.0));
            } else {
                local_37 = false;
            }
            bool _e1444 = local_37;
            if (_e1444) {
                metal::float3 _e1445 = L;
                metal::float3 _e1446 = T;
                metal::float3 _e1447 = rd;
                float _e1449 = hh.t;
                uint _e1451 = hh.mp;
                float _e1452 = lastPdf;
                float _e1453 = emitMisWeight(hp_7, _e1447, _e1449, _e1451, _e1452, u);
                metal::float3 _e1456 = m.emis;
                L = _e1445 + (_e1446 * ((emisMat * _e1453) + (_e1456 - emisMat)));
            } else {
                metal::float3 _e1461 = L;
                metal::float3 _e1462 = T;
                metal::float3 _e1464 = m.emis;
                L = _e1461 + (_e1462 * _e1464);
            }
            metal::float3 _e1467 = rd;
            metal::float3 v_7 = -(_e1467);
            float _e1470 = m.trans;
            if (!((_e1470 < 0.5))) {
                float _e1477 = m.rough;
                local_38 = _e1477 >= RT_DELTA_ROUGH;
            } else {
                local_38 = true;
            }
            bool _e1481 = local_38;
            if (_e1481) {
                EnvS _e1482 = envSample(rng, u, envAux, envTex, envSamp, ldOn, ldDim, ldSample, ldPix, _buffer_sizes);
                es_1 = _e1482;
                metal::float3 _e1484 = n;
                metal::float3 _e1486 = es_1.dir;
                float nl_5 = metal::dot(_e1484, _e1486);
                float _e1489 = es_1.pdf;
                if (_e1489 > 0.0) {
                    local_39 = nl_5 > 0.0;
                } else {
                    local_39 = false;
                }
                bool _e1497 = local_39;
                if (_e1497) {
                    metal::float3 _e1500 = es_1.dir;
                    metal::float3 _e1502 = phRoom(hp_7, _e1500, false, u, pl, roomTex, roomSamp);
                    metal::float3 _e1504 = es_1.dir;
                    metal::float3 _e1505 = phStudio(_e1504, u, envTex, envSamp, pl);
                    es_1.rad = _e1502 + _e1505;
                    metal::float3 _e1507 = gn;
                    metal::float3 _e1512 = es_1.dir;
                    bool _e1513 = inMed;
                    metal::float3 _e1514 = medAbsorb;
                    float _e1515 = medSigS;
                    bool _e1516 = medScatterOn;
                    metal::float3 _e1517 = medSpanSigma(_e1514, _e1515, _e1516);
                    bool _e1518 = medField;
                    metal::float3 _e1519 = transmittance(hp_7 + (_e1507 * 0.0002), _e1512, _e1513, _e1517, _e1518, u, scn, tris, norms, mats, partMats, sdfTex, volInfo, _buffer_sizes);
                    if (metal::any(_e1519 > metal::float3(0.0))) {
                        Mat _e1524 = m;
                        metal::float3 _e1525 = n;
                        metal::float3 _e1527 = es_1.dir;
                        FP _e1528 = evalBSDF(_e1524, _e1525, v_7, _e1527);
                        if (_e1528.pdf > 0.0) {
                            float _e1533 = es_1.pdf;
                            float _e1535 = es_1.pdf;
                            float w_12 = _e1533 / (_e1535 + _e1528.pdf);
                            metal::float3 _e1539 = L;
                            metal::float3 _e1540 = T;
                            metal::float3 _e1546 = es_1.rad;
                            float _e1549 = es_1.pdf;
                            L = _e1539 + (((((_e1540 * _e1519) * _e1528.f) * nl_5) * _e1546) * (w_12 / _e1549));
                        }
                    }
                }
                float _e1555 = u.numLights;
                uint nLights = metal::min(naga_f2u32(_e1555), 16u);
                li_1 = 0u;
                uint2 loop_bound_36 = uint2(4294967295u);
                bool loop_init_31 = true;
                while(true) {
                    if (metal::all(loop_bound_36 == uint2(0u))) { break; }
                    loop_bound_36 -= uint2(loop_bound_36.y == 0u, 1u);
                    if (!loop_init_31) {
                        uint _e1628 = li_1;
                        li_1 = _e1628 + 1u;
                    }
                    loop_init_31 = false;
                    uint _e1561 = li_1;
                    if (_e1561 < nLights) {
                    } else {
                        break;
                    }
                    {
                        uint _e1563 = li_1;
                        Light _e1564 = getLight(_e1563, u);
                        LS _e1565 = sampleLight(_e1564, hp_7, rng, ldOn, ldDim, ldSample, ldPix);
                        metal::float3 _e1566 = n;
                        float nl2_ = metal::dot(_e1566, _e1565.dir);
                        if (_e1565.pdf > 0.0) {
                            local_40 = nl2_ > 0.0;
                        } else {
                            local_40 = false;
                        }
                        bool _e1577 = local_40;
                        if (_e1577) {
                            metal::float3 _e1578 = gn;
                            metal::float3 _e1583 = gn;
                            float _e1587 = lightShadowT(_e1564, hp_7 + (_e1583 * 0.0002), _e1565);
                            bool _e1588 = inMed;
                            metal::float3 _e1589 = medAbsorb;
                            float _e1590 = medSigS;
                            bool _e1591 = medScatterOn;
                            metal::float3 _e1592 = medSpanSigma(_e1589, _e1590, _e1591);
                            bool _e1593 = medField;
                            metal::float3 _e1594 = transmittanceFrom(hp_7 + (_e1578 * 0.0002), _e1565.dir, _e1587, _e1588, _e1592, _e1593, u, scn, tris, norms, mats, partMats, sdfTex, volInfo, _buffer_sizes);
                            if (metal::any(_e1594 > metal::float3(0.0))) {
                                Mat _e1599 = m;
                                metal::float3 _e1600 = n;
                                FP _e1602 = evalBSDF(_e1599, _e1600, v_7, _e1565.dir);
                                if (_e1602.pdf > 0.0) {
                                    float _e1606 = breakupFactor(_e1564, hp_7);
                                    float _e1609 = emitNeeWeight(_e1565.pdf, _e1602.pdf, u);
                                    bool _e1610 = lightIsEmitter(_e1564);
                                    float wm = _e1610 ? _e1609 : 1.0;
                                    uint _e1613 = li_1;
                                    metal::float3 _e1615 = lightAcc.inner[_e1613];
                                    metal::float3 _e1616 = T;
                                    lightAcc.inner[_e1613] = _e1615 + ((((((_e1616 * _e1594) * _e1602.f) * nl2_) / metal::float3(_e1565.pdf)) * _e1606) * wm);
                                }
                            }
                        }
                    }
                }
            }
            bool _e1630 = inMed;
            if (_e1630) {
                uint _e1633 = medPartId;
                uint _e1635 = hh.mp;
                local_41 = _e1633 == _e1635;
            } else {
                local_41 = false;
            }
            bool atInner = local_41;
            if (!(atInner)) {
                uint _e1642 = outPartId;
                uint _e1644 = hh.mp;
                local_42 = _e1642 == _e1644;
            } else {
                local_42 = false;
            }
            bool atOuter = local_42;
            float _e1648 = medIor;
            bool _e1649 = inMed;
            other = _e1649 ? _e1648 : 1.0;
            if (atInner) {
                float _e1653 = outIor;
                uint _e1654 = outPartId;
                other = (_e1654 != 4294967295u) ? _e1653 : 1.0;
            } else {
                if (atOuter) {
                    float _e1659 = medIor;
                    other = (_e1659 > 1.0) ? 0.0 : 1.0;
                }
            }
            Mat _e1665 = m;
            metal::float3 _e1666 = n;
            if (!(atInner)) {
                local_43 = atOuter;
            } else {
                local_43 = true;
            }
            bool _e1671 = local_43;
            float _e1672 = other;
            BS _e1673 = sampleBSDF(_e1665, _e1666, _e1671, _e1672, v_7, rng, u, ldOn, ldDim, ldSample, ldPix);
            if (!(_e1673.ok)) {
                break;
            }
            metal::float3 _e1676 = T;
            T = _e1676 * _e1673.tput;
            lastPdf = _e1673.pdf;
            lastDelta = _e1673.delta;
            if (_e1673.delta && sphHits < 12u && rtIsSphere(hh.triId, u, scn)) { bStep = 0u; sphHits = sphHits + 1u; }
            if (!(_e1673.delta)) {
                float _e1686 = m.trans;
                if (!((_e1686 < 0.5))) {
                    float _e1693 = m.rough;
                    local_45 = _e1693 >= RT_DELTA_ROUGH;
                } else {
                    local_45 = true;
                }
                bool _e1697 = local_45;
                local_44 = _e1697;
            } else {
                local_44 = false;
            }
            bool _e1699 = local_44;
            if (_e1699) {
                metal::float3 _e1703 = n;
                local_46 = metal::dot(_e1673.dir, _e1703) > 0.0;
            } else {
                local_46 = false;
            }
            bool _e1708 = local_46;
            lastNee = _e1708;
            bool _e1709 = phThru;
            if (_e1709) {
                local_47 = _e1673.glass;
            } else {
                local_47 = false;
            }
            bool _e1714 = local_47;
            if (_e1714) {
                if (!(atInner)) {
                    metal::float3 _e1721 = gn;
                    local_49 = metal::dot(_e1673.dir, _e1721) < 0.0;
                } else {
                    local_49 = true;
                }
                bool _e1726 = local_49;
                local_48 = _e1726;
            } else {
                local_48 = false;
            }
            bool _e1728 = local_48;
            phThru = _e1728;
            if (_e1673.glass) {
                uint _e1732 = glassHits;
                local_50 = _e1732 < 12u;
            } else {
                local_50 = false;
            }
            bool _e1736 = local_50;
            if (_e1736) {
                bStep = 0u;
                uint _e1739 = glassHits;
                glassHits = _e1739 + 1u;
            }
            metal::float3 _e1742 = gn;
            if (metal::dot(_e1673.dir, _e1742) < 0.0) {
                float _e1749 = m.trans;
                float _e1751 = m.metallic;
                local_51 = (_e1749 * (1.0 - _e1751)) > 0.0;
            } else {
                local_51 = false;
            }
            bool _e1758 = local_51;
            if (_e1758) {
                if (atOuter) {
                    outPartId = 4294967295u;
                } else {
                    if (atInner) {
                        uint _e1760 = outPartId;
                        inMed = _e1760 != 4294967295u;
                        uint _e1763 = outPartId;
                        medPartId = _e1763;
                        outPartId = 4294967295u;
                        bool _e1765 = inMed;
                        if (_e1765) {
                            bool _e1768 = outScatter;
                            local_52 = _e1768;
                        } else {
                            local_52 = false;
                        }
                        bool _e1770 = local_52;
                        medScatterOn = _e1770;
                        bool _e1771 = inMed;
                        if (_e1771) {
                            bool _e1774 = outField;
                            local_53 = _e1774;
                        } else {
                            local_53 = false;
                        }
                        bool _e1776 = local_53;
                        medField = _e1776;
                        metal::float3 _e1779 = outAbsorb;
                        bool _e1780 = inMed;
                        medAbsorb = _e1780 ? _e1779 : metal::float3(0.0);
                        float _e1782 = outIor;
                        bool _e1783 = inMed;
                        medIor = _e1783 ? _e1782 : 1.0;
                    } else {
                        bool _e1786 = inMed;
                        if (_e1786) {
                            uint _e1787 = medPartId;
                            outPartId = _e1787;
                            metal::float3 _e1788 = medAbsorb;
                            outAbsorb = _e1788;
                            float _e1789 = medIor;
                            outIor = _e1789;
                            bool _e1790 = medScatterOn;
                            outScatter = _e1790;
                            bool _e1791 = medField;
                            outField = _e1791;
                        }
                        inMed = true;
                        uint _e1794 = hh.mp;
                        medPartId = _e1794;
                        float _e1796 = m.ior;
                        medIor = metal::max(_e1796, 1.0);
                        medScatterOn = false;
                        medField = false;
                        metal::float3 _e1802 = m.base;
                        float _e1811 = m.absorb;
                        medAbsorb = -(metal::log(metal::clamp(_e1802, metal::float3(0.001), metal::float3(1.0)))) * _e1811;
                    }
                }
            }
            metal::float3 _e1813 = gn;
            metal::float3 _e1814 = gn;
            metal::float3 _e1817 = gn;
            metal::float3 off = (metal::dot(_e1673.dir, _e1817) < 0.0) ? -(_e1814) : _e1813;
            ro = hp_7 + (off * 0.0002);
            rd = _e1673.dir;
            uint _e1826 = b;
            if (_e1826 > 2u) {
                float _e1830 = T.x;
                float _e1832 = T.y;
                float _e1834 = T.z;
                float q_8 = metal::clamp(metal::max(_e1830, metal::max(_e1832, _e1834)), 0.02, 0.95);
                float _e1840 = rnd(rng, ldOn, ldDim, ldSample, ldPix);
                if (_e1840 > q_8) {
                    break;
                }
                metal::float3 _e1842 = T;
                T = _e1842 / metal::float3(q_8);
            }
        }
    }
    metal::float3 _e1848 = L;
    metal::float3 _e1849 = L;
    if (metal::any(_e1848 != _e1849)) {
        L = metal::float3(0.0);
    }
    metal::float3 _e1854 = L;
    L = metal::clamp(_e1854, metal::float3(0.0), metal::float3(60.0));
    bool _e1860 = wbFloor;
    if (_e1860) {
        metal::float3 _e1861 = wbL;
        metal::float3 _e1864 = wbL;
        metal::float3 _e1865 = wbL;
        L = metal::any(_e1864 != _e1865) ? metal::float3(1.0) : _e1861;
    }
    float _e1871 = u.spp;
    if (_e1871 < 0.5) {
        metal::float3 _e1876 = L;
        accum[idx + filiCls] = metal::float4(_e1876, 1.0);
        if (u.backdrop.z > 0.0) { accum[(idx + u.w * u.h) - filiCls] = metal::float4(0.0); }
        uint _e1881 = firstId;
        idBuf[idx + filiCls] = _e1881;
    } else {
        if (u.backdrop.z > 0.0 && accum[idx + filiCls].w < 0.5) { idBuf[idx + filiCls] = firstId; }
        metal::float4 _e1884 = accum[idx + filiCls];
        metal::float3 _e1885 = L;
        accum[idx + filiCls] = _e1884 + metal::float4(_e1885, 1.0);
    }
    uint _e1891 = u.w;
    uint _e1894 = u.h;
    uint WHph = _e1891 * _e1894;
    metal::float3 _e1896 = phShare;
    metal::float3 _e1899 = phShare;
    metal::float3 _e1900 = phShare;
    float _e1908 = phCov;
    metal::float4 phS = metal::float4(metal::clamp(metal::select(_e1896, metal::float3(0.0), _e1899 != _e1900), metal::float3(-60.0), metal::float3(4.0)), _e1908);
    float _e1912 = u.spp;
    if (_e1912 < 0.5) {
        accum[idx + WHph] = phS;
    } else {
        metal::float4 _e1921 = accum[idx + WHph];
        accum[idx + WHph] = _e1921 + phS;
    }
    float _e1925 = u.numLights;
    uint nLights2_ = metal::min(naga_f2u32(_e1925), 16u);
    uint _e1931 = u.w;
    uint _e1934 = u.h;
    uint WH = _e1931 * _e1934;
    uint2 loop_bound_37 = uint2(4294967295u);
    bool loop_init_32 = true;
    while(true) {
        if (metal::all(loop_bound_37 == uint2(0u))) { break; }
        loop_bound_37 -= uint2(loop_bound_37.y == 0u, 1u);
        if (!loop_init_32) {
            uint _e1977 = li2_;
            li2_ = _e1977 + 1u;
        }
        loop_init_32 = false;
        uint _e1938 = li2_;
        if (_e1938 < nLights2_) {
        } else {
            break;
        }
        {
            uint _e1940 = li2_;
            metal::float3 _e1942 = lightAcc.inner[_e1940];
            lv = _e1942;
            metal::float3 _e1944 = lv;
            metal::float3 _e1945 = lv;
            if (metal::any(_e1944 != _e1945)) {
                lv = metal::float3(0.0);
            }
            metal::float3 _e1950 = lv;
            lv = metal::clamp(_e1950, metal::float3(0.0), metal::float3(60.0));
            uint _e1956 = li2_;
            uint li2idx = (_e1956 * WH) + idx;
            float _e1961 = u.spp;
            if (_e1961 < 0.5) {
                metal::float3 _e1966 = lv;
                accumLights[li2idx] = metal::float4(_e1966, 1.0);
                if (u.backdrop.z > 0.0) { accumLights[scn.filiFrom != 4294967295u ? li2idx - nLights2_ * WH : li2idx + nLights2_ * WH] = metal::float4(0.0); }
            } else {
                metal::float4 _e1971 = accumLights[li2idx];
                metal::float3 _e1972 = lv;
                accumLights[li2idx] = _e1971 + metal::float4(_e1972, 1.0);
            }
        }
    }
    return;
}


struct aovMainInput {
};
[[max_total_threads_per_threadgroup(64)]] kernel void aovMain(
  metal::uint3 gid_1 [[thread_position_in_grid]]
, constant U& u [[buffer(0)]]
, LEAN_AS nodes [[buffer(3)]]
, metal::raytracing::primitive_acceleration_structure sphAS [[buffer(24)]]
, device metal::float4 const* sphBuf [[buffer(25)]]
, device metal::packed_float3 const* leanPos [[buffer(4)]]
, device metal::packed_float3 const* leanNrm [[buffer(5)]]
, device uint const* leanIdx [[buffer(16)]]
, device uint const* leanUV [[buffer(18)]]
, device metal::uint4 const* leanParts [[buffer(19)]]
, device type_9 const& mats [[buffer(6)]]
, device type_10 const& partMats [[buffer(10)]]
, metal::texture2d_array<float, metal::access::sample> matTex [[texture(20)]]
, metal::texture2d_array<float, metal::access::sample> matData [[texture(22)]]
, metal::sampler matSamp [[sampler(2)]]
, constant VolInfo& volInfo [[buffer(17)]]
, device type_9& aovAlb [[buffer(22)]]
, device type_9& aovNrm [[buffer(23)]]
, constant _mslBufferSizes& _buffer_sizes [[buffer(30)]]
) {
    LeanGeom leanG = {leanPos, leanNrm, leanIdx, leanUV, leanParts};
    LeanTris tris = {leanG};
    LeanNorms norms = {leanG};
    LeanScene scn = {nodes, sphAS, sphBuf, 4294967295u};
    bool ldOn = {};
    uint ldDim = {};
    uint ldSample = {};
    uint ldPix = {};
    bool local_54 = {};
    uint rng_1 = {};
    metal::float3 alb = metal::float3(0.0);
    metal::float3 nrm = metal::float3(0.0);
    uint k = 0u;
    metal::float3 ro_1 = {};
    metal::float3 rd_1 = {};
    bool local_55 = {};
    float _e4 = u.rowOff;
    uint gy_1 = gid_1.y + naga_f2u32(_e4);
    uint _e10 = u.w;
    if (!((gid_1.x >= _e10))) {
        uint _e17 = u.h;
        local_54 = gy_1 >= _e17;
    } else {
        local_54 = true;
    }
    bool _e20 = local_54;
    if (_e20) {
        return;
    }
    uint _e23 = u.w;
    uint idx_1 = (gy_1 * _e23) + gid_1.x;
    float aovDepthSum = 0.0, aovDepthN = 0.0;
    rng_1 = (idx_1 * 9781u) ^ 5369127u;
    uint2 loop_bound_38 = uint2(4294967295u);
    bool loop_init_33 = true;
    while(true) {
        if (metal::all(loop_bound_38 == uint2(0u))) { break; }
        loop_bound_38 -= uint2(loop_bound_38.y == 0u, 1u);
        if (!loop_init_33) {
            uint _e248 = k;
            k = _e248 + 1u;
        }
        loop_init_33 = false;
        uint _e40 = k;
        if (_e40 < 8u) {
        } else {
            break;
        }
        {
            ldOn = true;
            ldDim = 0u;
            ldPix = idx_1;
            uint _e49 = k;
            ldSample = _e49;
            scn.filiFrom = rtFiliFrom(u, idx_1, _e49);
            if (u.backdrop.w > 1.5) { scn.filiFrom = u.backdrop.w > 2.5 ? (uint(u.backdrop.y) >> 4u) : 4294967295u; }
            float _e50 = rnd(rng_1, ldOn, ldDim, ldSample, ldPix);
            float jx_1 = _e50 - 0.5;
            float _e53 = rnd(rng_1, ldOn, ldDim, ldSample, ldPix);
            float jy_1 = _e53 - 0.5;
            uint _e63 = u.w;
            float _e72 = u.aspect;
            float _e76 = u.tanFov;
            float px_3 = ((((((static_cast<float>(gid_1.x) + 0.5) + jx_1) / static_cast<float>(_e63)) * 2.0) - 1.0) * _e72) * _e76;
            uint _e84 = u.h;
            float _e95 = u.tanFov;
            float py2_1 = (((1.0 - (((static_cast<float>(gy_1) + 0.5) + jy_1) / static_cast<float>(_e84))) * 2.0) - 1.0) * _e95;
            metal::float3 _e99 = u.camPos;
            ro_1 = _e99;
            metal::float3 _e103 = u.camFwd;
            metal::float3 _e106 = u.camRight;
            metal::float3 _e111 = u.camUp;
            rd_1 = metal::normalize((_e103 + (px_3 * _e106)) + (py2_1 * _e111));
            float _e118 = u.aperture;
            if (_e118 > 0.0) {
                metal::float3 _e121 = rd_1;
                metal::float3 _e122 = lean_view_axis(u.camFwd, u.camUp, u.camRight);
                float ct_4 = metal::max(metal::dot(_e121, _e122), 0.001);
                metal::float3 _e126 = ro_1;
                metal::float3 _e127 = rd_1;
                float _e130 = u.focusDist;
                metal::float3 focal_1 = _e126 + (_e127 * (_e130 / ct_4));
                float _e134 = rnd(rng_1, ldOn, ldDim, ldSample, ldPix);
                float r2_3 = metal::sqrt(_e134);
                float _e136 = rnd(rng_1, ldOn, ldDim, ldSample, ldPix);
                float ang_6 = 6.2831855 * _e136;
                metal::float3 _e139 = ro_1;
                float _e144 = u.aperture;
                metal::float3 _e148 = u.camRight;
                float _e155 = u.aperture;
                metal::float3 _e159 = u.camUp;
                ro_1 = (_e139 + (((metal::cos(ang_6) * r2_3) * _e144) * _e148)) + (((metal::sin(ang_6) * r2_3) * _e155) * _e159);
                metal::float3 _e162 = ro_1;
                rd_1 = metal::normalize(focal_1 - _e162);
            }
            metal::float3 _e165 = ro_1;
            metal::float3 _e166 = rd_1;
            Hit _e168 = intersect(_e165, _e166, true, u, scn, tris, norms, mats, partMats, volInfo, _buffer_sizes);
            if (_e168.t > 0.0) { aovDepthSum += _e168.t * metal::dot(_e166, lean_view_axis(u.camFwd, u.camUp, u.camRight)); aovDepthN += 1.0; }
            if (_e168.t <= 0.0) {
                metal::float3 _e172 = alb;
                metal::float3 _e175 = u.bgColor;
                alb = _e172 + _e175;
                continue;
            }
            uint _e180 = u.groundPart;
            if (_e168.mp == _e180) {
                float _e187 = u.backdrop.x;
                local_55 = _e187 > 0.5;
            } else {
                local_55 = false;
            }
            bool _e191 = local_55;
            if (_e191) {
                metal::float3 _e192 = alb;
                alb = _e192 + metal::float3(1.0);
                metal::float3 _e196 = nrm;
                nrm = _e196 + metal::float3(0.0, 1.0, 0.0);
                continue;
            }
            metal::float3 _e202 = ro_1;
            metal::float3 _e203 = rd_1;
            metal::float3 hp_8 = _e202 + (_e203 * _e168.t);
            uint _e210 = partMats[_e168.mp];
            Mat _e213 = getMat(_e210 & 2147483647u, mats, _buffer_sizes);
            metal::float3 _e214 = rd_1;
            Mat _e216 = resolvePatterns(_e213, _e168, hp_8, _e214, true, u, tris, norms, matTex, matData, matSamp, _buffer_sizes);
            metal::float3 _e217 = alb;
            alb = _e217 + metal::mix(metal::clamp(_e216.base, metal::float3(0.0), metal::float3(1.0)), metal::float3(1.0), metal::clamp(_e216.trans, 0.0, 1.0) * (1.0 - _e216.metallic));
            metal::float3 _e236 = nrm;
            metal::float3 _e241 = rd_1;
            nrm = _e236 + ((metal::dot(_e168.n, _e241) > 0.0) ? -(_e168.n) : _e168.n);
        }
    }
    metal::float3 _e252 = alb;
    aovAlb[idx_1] = metal::float4(_e252 * 0.125, aovDepthN > 0.0 ? aovDepthSum / aovDepthN : 0.0);
    metal::float3 _e257 = nrm;
    float nl_6 = metal::length(_e257);
    metal::float3 _e263 = nrm;
    aovNrm[idx_1] = metal::float4((((nl_6 > 0.000001) ? (_e263 / metal::float3(nl_6)) : metal::float3(0.0)) * 0.5) + metal::float3(0.5), 1.0);
    return;
}
