// wgsl2msl binding map (source: cmf_test.wgsl)
//   @binding(0) out -> [[buffer(0)]]
//   _mslBufferSizes.size0 = byte size of out ([[buffer(30)]])
// language: metal3.0
#include <metal_stdlib>
#include <simd/simd.h>

using metal::uint;

struct _mslBufferSizes {
    uint size0;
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
struct type_11 {
    float inner[8];
};
constant float RT_DELTA_ROUGH = 0.07;
constant type_8 CIE_CMF = type_8 {{metal::float3(0.001368, 0.000039, 0.00645), metal::float3(0.002236, 0.000064, 0.01055), metal::float3(0.004243, 0.00012, 0.02005), metal::float3(0.00765, 0.000217, 0.03621), metal::float3(0.01431, 0.000396, 0.06785), metal::float3(0.02319, 0.00064, 0.1102), metal::float3(0.04351, 0.00121, 0.2074), metal::float3(0.07763, 0.00218, 0.3713), metal::float3(0.13438, 0.004, 0.6456), metal::float3(0.21477, 0.0073, 1.03905), metal::float3(0.2839, 0.0116, 1.3856), metal::float3(0.3285, 0.01684, 1.62296), metal::float3(0.34828, 0.023, 1.74706), metal::float3(0.34806, 0.0298, 1.7826), metal::float3(0.3362, 0.038, 1.77211), metal::float3(0.3187, 0.048, 1.7441), metal::float3(0.2908, 0.06, 1.6692), metal::float3(0.2511, 0.0739, 1.5281), metal::float3(0.19536, 0.09098, 1.28764), metal::float3(0.1421, 0.1126, 1.0419), metal::float3(0.09564, 0.13902, 0.81295), metal::float3(0.05795, 0.1693, 0.6162), metal::float3(0.03201, 0.20802, 0.46518), metal::float3(0.0147, 0.2586, 0.3533), metal::float3(0.0049, 0.323, 0.272), metal::float3(0.0024, 0.4073, 0.2123), metal::float3(0.0093, 0.503, 0.1582), metal::float3(0.0291, 0.6082, 0.1117), metal::float3(0.06327, 0.71, 0.07825), metal::float3(0.1096, 0.7932, 0.05725), metal::float3(0.1655, 0.862, 0.04216), metal::float3(0.22575, 0.91485, 0.02984), metal::float3(0.2904, 0.954, 0.0203), metal::float3(0.3597, 0.9803, 0.0134), metal::float3(0.43345, 0.99495, 0.00875), metal::float3(0.51205, 1.0, 0.00575), metal::float3(0.5945, 0.995, 0.0039), metal::float3(0.6784, 0.9786, 0.00275), metal::float3(0.7621, 0.952, 0.0021), metal::float3(0.8425, 0.9154, 0.0018), metal::float3(0.9163, 0.87, 0.00165), metal::float3(0.9786, 0.8163, 0.0014), metal::float3(1.0263, 0.757, 0.0011), metal::float3(1.0567, 0.6949, 0.001), metal::float3(1.0622, 0.631, 0.0008), metal::float3(1.0456, 0.5668, 0.0006), metal::float3(1.0026, 0.503, 0.00034), metal::float3(0.9384, 0.4412, 0.00024), metal::float3(0.85445, 0.381, 0.00019), metal::float3(0.7514, 0.321, 0.0001), metal::float3(0.6424, 0.265, 0.00005), metal::float3(0.5419, 0.217, 0.00003), metal::float3(0.4479, 0.175, 0.00002), metal::float3(0.3608, 0.1382, 0.00001), metal::float3(0.2835, 0.107, -0.0), metal::float3(0.2187, 0.0816, 0.0), metal::float3(0.1649, 0.061, 0.0), metal::float3(0.1212, 0.04458, 0.0), metal::float3(0.0874, 0.032, 0.0), metal::float3(0.0636, 0.0232, 0.0), metal::float3(0.04677, 0.017, 0.0), metal::float3(0.0329, 0.01192, 0.0), metal::float3(0.0227, 0.00821, 0.0), metal::float3(0.01584, 0.005723, 0.0), metal::float3(0.011359, 0.004102, 0.0), metal::float3(0.008111, 0.002929, 0.0), metal::float3(0.00579, 0.002091, 0.0), metal::float3(0.004109, 0.001484, 0.0), metal::float3(0.002899, 0.001047, 0.0), metal::float3(0.002049, 0.00074, 0.0), metal::float3(0.00144, 0.00052, 0.0), metal::float3(0.001, 0.000361, 0.0), metal::float3(0.00069, 0.000249, 0.0), metal::float3(0.000476, 0.000172, 0.0), metal::float3(0.000332, 0.00012, 0.0), metal::float3(0.000235, 0.000085, 0.0), metal::float3(0.000166, 0.00006, 0.0), metal::float3(0.000117, 0.000042, 0.0), metal::float3(0.000083, 0.00003, 0.0), metal::float3(0.000059, 0.000021, 0.0), metal::float3(0.000042, 0.000015, 0.0)}};
constant metal::float3 RT_SPEC_NORM = metal::float3(3.1070287, 3.9469368, 4.120118);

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
    metal::float3 c = {};
    metal::float3x3 M = metal::float3x3(metal::float3(0.84247905, 0.042328242, 0.042375654), metal::float3(0.0784336, 0.87846863, 0.0784336), metal::float3(0.079223745, 0.07916613, 0.879143));
    metal::float3x3 Minv = metal::float3x3(metal::float3(1.196879, -0.052896854, -0.052971635), metal::float3(-0.09802088, 1.1519032, -0.09804345), metal::float3(-0.09902974, -0.098961174, 1.1510737));
    c = M * metal::max(cIn, metal::float3(0.0000000001));
    metal::float3 _e34 = c;
    c = metal::clamp(metal::log2(_e34), metal::float3(-12.47393), metal::float3(4.026069));
    metal::float3 _e39 = c;
    c = (_e39 - metal::float3(-12.47393)) / metal::float3(4.026069 - -12.47393);
    metal::float3 _e45 = c;
    metal::float3 _e46 = agxContrast(_e45);
    c = _e46;
    metal::float3 _e47 = c;
    return metal::clamp(Minv * _e47, metal::float3(0.0), metal::float3(1.0));
}

uint naga_f2u32(float value) {
    return static_cast<uint>(metal::clamp(value, 0.0, 4294967000.0));
}

metal::float3 wavelengthToXYZ(
    float lambda
) {
    float t = metal::clamp((lambda - 380.0) / 5.0, 0.0, 80.0);
    uint i0_ = naga_f2u32(metal::floor(t));
    uint i1_ = metal::min(i0_ + 1u, 80u);
    float f = t - metal::floor(t);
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

struct cmfTestInput {
};
[[max_total_threads_per_threadgroup(1)]] kernel void cmfTest(
  metal::uint3 gid [[thread_position_in_grid]]
, device type_9& out [[buffer(0)]]
, constant _mslBufferSizes& _buffer_sizes [[buffer(30)]]
) {
    type_11 lambdas = type_11 {{380.0, 555.0, 600.0, 700.0, 780.0, 500.0, 450.0, 650.0}};
    float lam = lambdas.inner[gid.x];
    metal::float3 _e14 = wavelengthToXYZ(lam);
    metal::float3 _e15 = xyzToLinearSRGB(_e14);
    out[gid.x] = metal::float4(_e14, 0.0);
    out[gid.x + 8u] = metal::float4(_e15, 0.0);
    return;
}
