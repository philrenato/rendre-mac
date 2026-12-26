// wgsl2msl binding map (source: present_photo.wgsl)
//   @binding(0) u -> [[buffer(0)]]
//   @binding(1) accum -> [[buffer(1)]]
//   @binding(2) idBuf -> [[buffer(2)]]
//   @binding(3) accumLights -> [[buffer(3)]]
//   @binding(4) lightMix -> [[buffer(4)]]
//   @binding(6) photoTex -> [[texture(6)]]
//   @binding(7) photoSamp -> [[sampler(0)]]
//   @binding(8) pp -> [[buffer(8)]]
//   @binding(9) rawAcc -> [[buffer(9)]]
//   @binding(5) st -> [[buffer(5)]]
//   _mslBufferSizes.size1 = byte size of accum ([[buffer(30)]])
//   _mslBufferSizes.size2 = byte size of idBuf ([[buffer(30)]])
//   _mslBufferSizes.size3 = byte size of accumLights ([[buffer(30)]])
//   _mslBufferSizes.size4 = byte size of lightMix ([[buffer(30)]])
//   _mslBufferSizes.size8 = byte size of rawAcc ([[buffer(30)]])
// language: metal3.0
#include <metal_stdlib>
#include <simd/simd.h>

using metal::uint;

struct _mslBufferSizes {
    uint size1;
    uint size2;
    uint size3;
    uint size4;
    uint size8;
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
struct type_12 {
    metal::float2 inner[3];
};
struct RtPx {
    metal::float3 c;
    metal::float3 share;
};
struct type_14 {
    metal::float4 inner[5];
};
struct type_15 {
    metal::float4 inner[2048];
};
struct PhotoP {
    metal::float4 frame;
    metal::float4 uv;
    metal::float4 org;
    metal::float4 sky;
    type_14 edge;
    type_15 fill;
};
struct Style {
    float wb;
    float contrast;
    float saturation;
    float vignette;
    float sharpen;
    float rowOff;
    float fullH;
    float on;
};
struct RtFin {
    metal::packed_float3 c;
    float op;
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

float rtLum(
    metal::float3 c_2
) {
    return metal::dot(c_2, metal::float3(0.2126, 0.7152, 0.0722));
}

metal::float3 rtBloomThreshold(
    metal::float3 col,
    float threshold
) {
    float knee = metal::max(threshold * 0.5, 0.0001);
    float br = metal::max(col.x, metal::max(col.y, col.z));
    float soft = metal::clamp((br - threshold) + knee, 0.0, 2.0 * knee);
    float soft2_ = (soft * soft) / (4.0 * knee);
    float contrib = metal::max(soft2_, br - threshold);
    return col * (contrib / metal::max(br, 0.00001));
}

metal::float3 rtIdColor(
    metal::float3 c_3,
    uint id,
    metal::float3 floorC,
    constant U& u
) {
    bool local_1 = {};
    if (id == 0u) {
        metal::float3 _e7 = u.bgColor;
        return _e7;
    }
    uint _e10 = u.groundPart;
    if (id == (_e10 + 1u)) {
        float _e19 = u.backdrop.x;
        local_1 = _e19 > 0.5;
    } else {
        local_1 = false;
    }
    bool _e23 = local_1;
    if (_e23) {
        return floorC;
    }
    return c_3;
}

float rtCover(
    uint idx,
    float op,
    constant U& u,
    device type_10 const& idBuf,
    constant _mslBufferSizes& _buffer_sizes
) {
    float _e5 = u.backdrop.z;
    if (_e5 > 0.0) {
        uint _e11 = u.w;
        uint _e14 = u.h;
        uint _e18 = idBuf[(_e11 * _e14) + idx];
        uint _e26 = idBuf[idx];
        return metal::mix((_e18 != 0u) ? 1.0 : 0.0, (_e26 != 0u) ? 1.0 : 0.0, op);
    }
    uint _e35 = idBuf[idx];
    return (_e35 != 0u) ? 1.0 : 0.0;
}

float rtMatte(
    uint idx_1,
    float op_1,
    uint m,
    constant U& u,
    device type_10 const& idBuf,
    constant _mslBufferSizes& _buffer_sizes
) {
    float _e6 = u.backdrop.z;
    if (_e6 > 0.0) {
        uint _e12 = u.w;
        uint _e15 = u.h;
        uint _e19 = idBuf[(_e12 * _e15) + idx_1];
        uint _e26 = idBuf[idx_1];
        return metal::mix((_e19 == m) ? 1.0 : 0.0, (_e26 == m) ? 1.0 : 0.0, op_1);
    }
    uint _e34 = idBuf[idx_1];
    return (_e34 == m) ? 1.0 : 0.0;
}

metal::float3 rtAcc(
    uint i,
    uint base,
    float invS,
    constant U& u,
    device type_9 const& accum,
    constant _mslBufferSizes& _buffer_sizes
) {
    float _e6 = u.backdrop.z;
    if (_e6 > 0.0) {
        metal::float4 a = accum[base + i];
        return a.xyz / metal::float3(metal::max(a.w, 1.0));
    }
    metal::float4 _e21 = accum[i];
    return _e21.xyz * invS;
}

metal::float3 rtAccLight(
    uint i_1,
    uint base_1,
    float invS_1,
    constant U& u,
    device type_9 const& accumLights,
    constant _mslBufferSizes& _buffer_sizes
) {
    float _e6 = u.backdrop.z;
    if (_e6 > 0.0) {
        metal::float4 a_1 = accumLights[base_1 + i_1];
        return a_1.xyz / metal::float3(metal::max(a_1.w, 1.0));
    }
    metal::float4 _e21 = accumLights[i_1];
    return _e21.xyz * invS_1;
}

metal::float3 rtLinAt(
    uint px,
    uint py,
    uint base_2,
    uint lbase,
    float invS_2,
    constant U& u,
    device type_9 const& accum,
    device type_9 const& accumLights,
    device type_9 const& lightMix,
    constant _mslBufferSizes& _buffer_sizes
) {
    metal::float3 c_4 = {};
    uint l = 0u;
    uint _e7 = u.w;
    uint i_5 = (py * _e7) + px;
    metal::float3 _e10 = rtAcc(i_5, base_2, invS_2, u, accum, _buffer_sizes);
    c_4 = _e10;
    float _e14 = u.numLights;
    uint nL = metal::min(naga_f2u32(_e14), 16u);
    uint _e20 = u.w;
    uint _e23 = u.h;
    uint WHq = _e20 * _e23;
    uint2 loop_bound = uint2(4294967295u);
    bool loop_init = true;
    while(true) {
        if (metal::all(loop_bound == uint2(0u))) { break; }
        loop_bound -= uint2(loop_bound.y == 0u, 1u);
        if (!loop_init) {
            uint _e42 = l;
            l = _e42 + 1u;
        }
        loop_init = false;
        uint _e27 = l;
        if (_e27 < nL) {
        } else {
            break;
        }
        {
            metal::float3 _e29 = c_4;
            uint _e30 = l;
            metal::float3 _e33 = rtAccLight((_e30 * WHq) + i_5, lbase, invS_2, u, accumLights, _buffer_sizes);
            uint _e35 = l;
            metal::float4 _e37 = lightMix[_e35];
            c_4 = _e29 + (_e33 * _e37.xyz);
        }
    }
    metal::float3 _e44 = c_4;
    return _e44;
}

metal::float3 rtLinBil(
    metal::float2 p,
    uint base_3,
    uint lbase_1,
    float invS_3,
    constant U& u,
    device type_9 const& accum,
    device type_9 const& accumLights,
    device type_9 const& lightMix,
    constant _mslBufferSizes& _buffer_sizes
) {
    uint _e8 = u.w;
    uint _e14 = u.h;
    metal::float2 q_1 = metal::clamp(p, metal::float2(0.0), metal::float2(static_cast<float>(_e8 - 1u), static_cast<float>(_e14 - 1u)));
    metal::float2 f_1 = metal::floor(q_1);
    metal::float2 t_1 = q_1 - f_1;
    uint x0_ = naga_f2u32(f_1.x);
    uint y0_ = naga_f2u32(f_1.y);
    uint _e30 = u.w;
    uint x1_ = metal::min(x0_ + 1u, _e30 - 1u);
    uint _e38 = u.h;
    uint y1_ = metal::min(y0_ + 1u, _e38 - 1u);
    metal::float3 _e42 = rtLinAt(x0_, y0_, base_3, lbase_1, invS_3, u, accum, accumLights, lightMix, _buffer_sizes);
    metal::float3 _e43 = rtLinAt(x1_, y0_, base_3, lbase_1, invS_3, u, accum, accumLights, lightMix, _buffer_sizes);
    metal::float3 a_2 = metal::mix(_e42, _e43, t_1.x);
    metal::float3 _e46 = rtLinAt(x0_, y1_, base_3, lbase_1, invS_3, u, accum, accumLights, lightMix, _buffer_sizes);
    metal::float3 _e47 = rtLinAt(x1_, y1_, base_3, lbase_1, invS_3, u, accum, accumLights, lightMix, _buffer_sizes);
    metal::float3 b = metal::mix(_e46, _e47, t_1.x);
    return metal::mix(a_2, b, t_1.y);
}

float phCov(
    uint i_2,
    constant U& u,
    device type_9 const& rawAcc,
    constant _mslBufferSizes& _buffer_sizes
) {
    uint _e4 = u.w;
    uint _e7 = u.h;
    float _e12 = rawAcc[(_e4 * _e7) + i_2].w;
    float _e16 = rawAcc[i_2].w;
    return metal::clamp(_e12 / metal::max(_e16, 1.0), 0.0, 1.0);
}

metal::float3 phLin(
    metal::float3 c_5
) {
    return metal::pow(metal::max(c_5, metal::float3(0.0)), metal::float3(2.2));
}

metal::float3 phTexel(
    metal::float2 q,
    float lod,
    metal::texture2d<float, metal::access::sample> photoTex,
    metal::sampler photoSamp,
    constant PhotoP& pp
) {
    metal::float4 _e6 = pp.org;
    metal::float4 _e10 = pp.uv;
    metal::float4 _e15 = pp.uv;
    metal::float4 _e20 = photoTex.sample(photoSamp, _e6.xy + metal::float2(metal::dot(_e10.xy, q), metal::dot(_e15.zw, q)), metal::level(lod));
    metal::float3 _e22 = phLin(_e20.xyz);
    return _e22;
}

float phBlur(
    uint x_1,
    uint y,
    constant U& u,
    constant PhotoP& pp
) {
    bool local_2 = {};
    float _e5 = pp.org.w;
    if (!((_e5 >= 0.0))) {
        float _e14 = pp.frame.w;
        local_2 = _e14 <= 0.0;
    } else {
        local_2 = true;
    }
    bool _e18 = local_2;
    if (_e18) {
        float _e22 = pp.frame.w;
        return _e22;
    }
    metal::float3 _e25 = u.camFwd;
    uint _e31 = u.w;
    float _e40 = u.aspect;
    float _e44 = u.tanFov;
    metal::float3 _e48 = u.camRight;
    uint _e56 = u.h;
    float _e65 = u.tanFov;
    metal::float3 _e69 = u.camUp;
    metal::float3 d = (_e25 + (((((((static_cast<float>(x_1) + 0.5) / static_cast<float>(_e31)) * 2.0) - 1.0) * _e40) * _e44) * _e48)) + (((1.0 - (((static_cast<float>(y) + 0.5) / static_cast<float>(_e56)) * 2.0)) * _e65) * _e69);
    float _e79 = u.camPos[1];
    float _e82 = u.groundY;
    float k = metal::max(-(d.y), 0.0) / metal::max(_e79 - _e82, 0.0001);
    float _e90 = pp.frame.w;
    float _e93 = u.focusDist;
    return _e90 * metal::min(metal::abs(1.0 - (_e93 * k)), 3.0);
}

metal::float3 phPhoto(
    uint x_2,
    uint y_1,
    constant U& u,
    metal::texture2d<float, metal::access::sample> photoTex,
    metal::sampler photoSamp,
    constant PhotoP& pp
) {
    metal::float3 c_6 = metal::float3(0.0);
    int i_3 = 0;
    metal::float4 _e10 = pp.frame;
    float _e16 = pp.frame.z;
    metal::float2 q_2 = ((metal::float2(static_cast<float>(x_2), static_cast<float>(y_1)) + metal::float2(0.5)) - _e10.xy) * _e16;
    float _e18 = phBlur(x_2, y_1, u, pp);
    metal::float4 _e21 = pp.org;
    metal::float4 _e25 = pp.uv;
    metal::float4 _e30 = pp.uv;
    metal::float2 uv = _e21.xy + metal::float2(metal::dot(_e25.xy, q_2), metal::dot(_e30.zw, q_2));
    metal::float4 _e41 = pp.uv;
    metal::float4 _e46 = pp.uv;
    float _e53 = pp.frame.z;
    metal::float2 e = metal::min(uv, metal::float2(1.0) - uv) / (metal::float2(metal::length(_e41.xy), metal::length(_e46.zw)) * _e53);
    if (_e18 < 0.5) {
        float _e64 = pp.org.z;
        metal::float3 _e65 = phTexel(q_2, _e64, photoTex, photoSamp, pp);
        c_6 = _e65;
    } else {
        float _e69 = pp.org.z;
        float lod_1 = _e69 + metal::log2(metal::max(_e18 * 0.3, 1.0));
        uint2 loop_bound_1 = uint2(4294967295u);
        bool loop_init_1 = true;
        while(true) {
            if (metal::all(loop_bound_1 == uint2(0u))) { break; }
            loop_bound_1 -= uint2(loop_bound_1.y == 0u, 1u);
            if (!loop_init_1) {
                int _e105 = i_3;
                i_3 = as_type<int>(as_type<uint>(_e105) + as_type<uint>(1));
            }
            loop_init_1 = false;
            int _e78 = i_3;
            if (_e78 < 48) {
            } else {
                break;
            }
            {
                int _e81 = i_3;
                float fi = static_cast<float>(_e81) + 0.5;
                float t_2 = fi * 2.399963;
                metal::float3 _e87 = c_6;
                float _e98 = pp.frame.z;
                metal::float3 _e102 = phTexel(q_2 + (metal::float2(metal::cos(t_2), metal::sin(t_2)) * ((metal::sqrt(fi / 48.0) * _e18) * _e98)), lod_1, photoTex, photoSamp, pp);
                c_6 = _e87 + _e102;
            }
        }
        metal::float3 _e107 = c_6;
        c_6 = _e107 / metal::float3(48.0);
    }
    metal::float3 _e113 = u.bgColor;
    metal::float3 _e114 = phLin(_e113);
    metal::float3 _e115 = c_6;
    return metal::mix(_e114, _e115, metal::clamp((metal::min(e.x, e.y) + 0.5) + _e18, 0.0, 1.0));
}

metal::float3 phShareAt(
    uint x_3,
    uint y_2,
    float cov,
    constant U& u,
    device type_9 const& accum,
    device type_9 const& rawAcc,
    constant _mslBufferSizes& _buffer_sizes
) {
    bool local_3 = {};
    metal::float3 sum = metal::float3(0.0);
    float wsum = 0.0;
    int dy = -2;
    int dx = {};
    uint _e5 = u.w;
    uint _e8 = u.h;
    uint WH = _e5 * _e8;
    uint _e12 = u.w;
    uint idx_2 = (y_2 * _e12) + x_3;
    float _e17 = u.spp;
    float invS_4 = 1.0 / metal::max(_e17 + 1.0, 1.0);
    metal::float4 _e27 = accum[WH + idx_2];
    metal::float3 s_1 = _e27.xyz * invS_4;
    float _e32 = u.denoise;
    float _e35 = u.spp;
    float st_1 = _e32 * metal::clamp(1.0 - (_e35 / 256.0), 0.0, 1.0);
    if (!((st_1 <= 0.01))) {
        local_3 = cov > 0.5;
    } else {
        local_3 = true;
    }
    bool _e52 = local_3;
    if (_e52) {
        return s_1;
    }
    float open = 1.0 - cov;
    float _e55 = rtLum(s_1);
    float ls = _e55 / open;
    uint2 loop_bound_2 = uint2(4294967295u);
    bool loop_init_2 = true;
    while(true) {
        if (metal::all(loop_bound_2 == uint2(0u))) { break; }
        loop_bound_2 -= uint2(loop_bound_2.y == 0u, 1u);
        if (!loop_init_2) {
            int _e141 = dy;
            dy = as_type<int>(as_type<uint>(_e141) + as_type<uint>(1));
        }
        loop_init_2 = false;
        int _e64 = dy;
        if (_e64 <= 2) {
        } else {
            break;
        }
        {
            dx = -2;
            uint2 loop_bound_3 = uint2(4294967295u);
            bool loop_init_3 = true;
            while(true) {
                if (metal::all(loop_bound_3 == uint2(0u))) { break; }
                loop_bound_3 -= uint2(loop_bound_3.y == 0u, 1u);
                if (!loop_init_3) {
                    int _e138 = dx;
                    dx = as_type<int>(as_type<uint>(_e138) + as_type<uint>(1));
                }
                loop_init_3 = false;
                int _e69 = dx;
                if (_e69 <= 2) {
                } else {
                    break;
                }
                {
                    int _e73 = dy;
                    uint _e77 = u.h;
                    uint _e86 = u.w;
                    int _e89 = dx;
                    uint _e93 = u.w;
                    uint n_1 = (static_cast<uint>(metal::clamp(as_type<int>(as_type<uint>(static_cast<int>(y_2)) + as_type<uint>(_e73)), 0, as_type<int>(as_type<uint>(static_cast<int>(_e77)) - as_type<uint>(1)))) * _e86) + static_cast<uint>(metal::clamp(as_type<int>(as_type<uint>(static_cast<int>(x_3)) + as_type<uint>(_e89)), 0, as_type<int>(as_type<uint>(static_cast<int>(_e93)) - as_type<uint>(1))));
                    float _e101 = phCov(n_1, u, rawAcc, _buffer_sizes);
                    float on = 1.0 - _e101;
                    if (on < 0.5) {
                        continue;
                    }
                    metal::float4 _e109 = accum[WH + n_1];
                    metal::float3 c_13 = _e109.xyz * invS_4;
                    float _e112 = rtLum(c_13);
                    int _e119 = dx;
                    int _e120 = dx;
                    int _e122 = dy;
                    int _e123 = dy;
                    float w = metal::exp((-(metal::abs((_e112 / on) - ls)) * 3.0) - (static_cast<float>(as_type<int>(as_type<uint>(as_type<int>(as_type<uint>(_e119) * as_type<uint>(_e120))) + as_type<uint>(as_type<int>(as_type<uint>(_e122) * as_type<uint>(_e123))))) * 0.22));
                    metal::float3 _e131 = sum;
                    sum = _e131 + (c_13 * w);
                    float _e134 = wsum;
                    wsum = _e134 + (on * w);
                }
            }
        }
    }
    metal::float3 _e143 = sum;
    float _e144 = wsum;
    return metal::mix(s_1, (_e143 / metal::float3(metal::max(_e144, 0.0001))) * open, st_1);
}

metal::float3 pbrNeutral(
    metal::float3 cIn_1
) {
    metal::float3 c_7 = {};
    c_7 = metal::max(cIn_1, metal::float3(0.0));
    float _e8 = c_7.x;
    float _e10 = c_7.y;
    float _e12 = c_7.z;
    float x_10 = metal::min(_e8, metal::min(_e10, _e12));
    metal::float3 _e15 = c_7;
    c_7 = _e15 - metal::float3((x_10 < 0.08) ? (x_10 - ((6.25 * x_10) * x_10)) : 0.04);
    float _e27 = c_7.x;
    float _e29 = c_7.y;
    float _e31 = c_7.z;
    float peak = metal::max(_e27, metal::max(_e29, _e31));
    if (peak >= 0.76) {
        float d_1 = 1.0 - 0.76;
        float newPeak = 1.0 - ((d_1 * d_1) / ((peak + d_1) - 0.76));
        metal::float3 _e43 = c_7;
        c_7 = metal::mix(_e43 * (newPeak / peak), metal::float3(newPeak), 1.0 - (1.0 / ((0.15 * (peak - newPeak)) + 1.0)));
    }
    metal::float3 _e56 = c_7;
    c_7 = metal::clamp(_e56, metal::float3(0.0), metal::float3(1.0));
    metal::float3 _e62 = c_7;
    metal::float3 _e74 = c_7;
    metal::float3 _e77 = c_7;
    return metal::select((1.055 * metal::pow(metal::max(_e62, metal::float3(0.000001)), metal::float3(0.41666666))) - metal::float3(0.055), _e74 * 12.92, _e77 <= metal::float3(0.0031308));
}

metal::float3 toneMap(
    metal::float3 c_8,
    constant Style& st
) {
    float _e3 = st.on;
    if (_e3 > 1.5) {
        metal::float3 _e6 = pbrNeutral(c_8);
        return _e6;
    }
    metal::float3 _e7 = agx(c_8);
    return _e7;
}

int naga_f2i32(float value) {
    return static_cast<int>(metal::clamp(value, -2147483600.0, 2147483500.0));
}

RtPx rtShade(
    uint x_4,
    uint y_3,
    uint base_4,
    uint lbase_2,
    constant U& u,
    device type_9 const& accum,
    device type_10 const& idBuf,
    device type_9 const& accumLights,
    device type_9 const& lightMix,
    device type_9 const& rawAcc,
    thread metal::float3& phBloom,
    constant Style& st,
    constant _mslBufferSizes& _buffer_sizes
) {
    metal::float3 c_9 = {};
    bool local_4 = {};
    metal::float3 sum_1 = {};
    float wsum_1 = {};
    int dy_1 = -2;
    int dx_1 = {};
    bool local_5 = {};
    uint lip = 0u;
    metal::float3 bloomAdd = metal::float3(0.0);
    metal::float3 sum_2 = metal::float3(0.0);
    int i_4 = 0;
    bool local_6 = {};
    uint _e6 = u.w;
    uint idx_3 = (y_3 * _e6) + x_4;
    float _e11 = u.spp;
    float invS_5 = 1.0 / metal::max(_e11 + 1.0, 1.0);
    float _e18 = phCov(idx_3, u, rawAcc, _buffer_sizes);
    float phK = metal::max(_e18, 0.0001);
    metal::float3 _e21 = rtAcc(idx_3, base_4, invS_5, u, accum, _buffer_sizes);
    c_9 = _e21 / metal::float3(phK);
    float _e27 = u.denoise;
    if (_e27 > 0.0) {
        float _e34 = u.spp;
        local_4 = _e34 < 256.0;
    } else {
        local_4 = false;
    }
    bool _e38 = local_4;
    if (_e38) {
        float _e41 = u.denoise;
        float _e44 = u.spp;
        float st_2 = _e41 * metal::clamp(1.0 - (_e44 / 256.0), 0.0, 1.0);
        if (st_2 > 0.01) {
            uint meId = idBuf[base_4 + idx_3];
            metal::float3 _e59 = c_9;
            float _e60 = rtLum(_e59);
            metal::float3 _e61 = c_9;
            sum_1 = _e61 * phK;
            wsum_1 = 1.0 * phK;
            uint2 loop_bound_4 = uint2(4294967295u);
            bool loop_init_4 = true;
            while(true) {
                if (metal::all(loop_bound_4 == uint2(0u))) { break; }
                loop_bound_4 -= uint2(loop_bound_4.y == 0u, 1u);
                if (!loop_init_4) {
                    int _e161 = dy_1;
                    dy_1 = as_type<int>(as_type<uint>(_e161) + as_type<uint>(1));
                }
                loop_init_4 = false;
                int _e69 = dy_1;
                if (_e69 <= 2) {
                } else {
                    break;
                }
                {
                    dx_1 = -2;
                    uint2 loop_bound_5 = uint2(4294967295u);
                    bool loop_init_5 = true;
                    while(true) {
                        if (metal::all(loop_bound_5 == uint2(0u))) { break; }
                        loop_bound_5 -= uint2(loop_bound_5.y == 0u, 1u);
                        if (!loop_init_5) {
                            int _e158 = dx_1;
                            dx_1 = as_type<int>(as_type<uint>(_e158) + as_type<uint>(1));
                        }
                        loop_init_5 = false;
                        int _e74 = dx_1;
                        if (_e74 <= 2) {
                        } else {
                            break;
                        }
                        {
                            int _e77 = dx_1;
                            if (_e77 == 0) {
                                int _e82 = dy_1;
                                local_5 = _e82 == 0;
                            } else {
                                local_5 = false;
                            }
                            bool _e86 = local_5;
                            if (_e86) {
                                continue;
                            }
                            int _e88 = dx_1;
                            uint _e92 = u.w;
                            uint nx = static_cast<uint>(metal::clamp(as_type<int>(as_type<uint>(static_cast<int>(x_4)) + as_type<uint>(_e88)), 0, as_type<int>(as_type<uint>(static_cast<int>(_e92)) - as_type<uint>(1))));
                            int _e100 = dy_1;
                            uint _e104 = u.h;
                            uint ny = static_cast<uint>(metal::clamp(as_type<int>(as_type<uint>(static_cast<int>(y_3)) + as_type<uint>(_e100)), 0, as_type<int>(as_type<uint>(static_cast<int>(_e104)) - as_type<uint>(1))));
                            uint _e113 = u.w;
                            uint nidx = (ny * _e113) + nx;
                            float _e116 = phCov(nidx, u, rawAcc, _buffer_sizes);
                            if (_e116 < 0.001) {
                                continue;
                            }
                            metal::float3 _e119 = rtAcc(nidx, base_4, invS_5, u, accum, _buffer_sizes);
                            metal::float3 nc = _e119 / metal::float3(_e116);
                            uint _e125 = idBuf[base_4 + nidx];
                            float wId = (_e125 == meId) ? 1.0 : 0.15;
                            float _e130 = rtLum(nc);
                            float wL = metal::exp(-(metal::abs(_e130 - _e60)) * 7.0);
                            int _e137 = dx_1;
                            int _e138 = dx_1;
                            int _e140 = dy_1;
                            int _e141 = dy_1;
                            float wS = metal::exp(-(static_cast<float>(as_type<int>(as_type<uint>(as_type<int>(as_type<uint>(_e137) * as_type<uint>(_e138))) + as_type<uint>(as_type<int>(as_type<uint>(_e140) * as_type<uint>(_e141)))))) * 0.22);
                            float w_1 = ((wId * wL) * wS) * _e116;
                            metal::float3 _e152 = sum_1;
                            sum_1 = _e152 + (nc * w_1);
                            float _e155 = wsum_1;
                            wsum_1 = _e155 + w_1;
                        }
                    }
                }
            }
            metal::float3 _e163 = c_9;
            metal::float3 _e164 = sum_1;
            float _e165 = wsum_1;
            c_9 = metal::mix(_e163, _e164 / metal::float3(_e165), st_2);
        }
    }
    float _e171 = u.numLights;
    uint nLightsP = metal::min(naga_f2u32(_e171), 16u);
    uint _e177 = u.w;
    uint _e180 = u.h;
    uint WHp = _e177 * _e180;
    metal::float3 _e182 = c_9;
    metal::float3 floorShare = metal::clamp(_e182, metal::float3(0.0), metal::float3(1.0));
    uint2 loop_bound_6 = uint2(4294967295u);
    bool loop_init_6 = true;
    while(true) {
        if (metal::all(loop_bound_6 == uint2(0u))) { break; }
        loop_bound_6 -= uint2(loop_bound_6.y == 0u, 1u);
        if (!loop_init_6) {
            uint _e207 = lip;
            lip = _e207 + 1u;
        }
        loop_init_6 = false;
        uint _e190 = lip;
        if (_e190 < nLightsP) {
        } else {
            break;
        }
        {
            metal::float3 _e192 = c_9;
            uint _e193 = lip;
            metal::float3 _e196 = rtAccLight((_e193 * WHp) + idx_3, lbase_2, invS_5, u, accumLights, _buffer_sizes);
            uint _e198 = lip;
            metal::float4 _e200 = lightMix[_e198];
            c_9 = _e192 + ((_e196 * _e200.xyz) / metal::float3(phK));
        }
    }
    float _e214 = u.bloomIntensity;
    if (_e214 > 0.0) {
        float _e219 = u.bloomSpread;
        uint _e228 = u.w;
        float radiusPx = metal::mix(3.0, 46.0, metal::clamp(_e219, 0.0, 1.0)) * (static_cast<float>(_e228) / 1200.0);
        uint2 loop_bound_7 = uint2(4294967295u);
        bool loop_init_7 = true;
        while(true) {
            if (metal::all(loop_bound_7 == uint2(0u))) { break; }
            loop_bound_7 -= uint2(loop_bound_7.y == 0u, 1u);
            if (!loop_init_7) {
                int _e294 = i_4;
                i_4 = as_type<int>(as_type<uint>(_e294) + as_type<uint>(1));
            }
            loop_init_7 = false;
            int _e238 = i_4;
            if (_e238 < 24) {
            } else {
                break;
            }
            {
                int _e241 = i_4;
                float fi_1 = static_cast<float>(_e241) + 0.5;
                float r = metal::sqrt(fi_1 / 24.0) * radiusPx;
                float theta = fi_1 * 2.399963;
                metal::float2 o = metal::float2(metal::cos(theta), metal::sin(theta)) * r;
                uint _e261 = u.w;
                uint nx_1 = static_cast<uint>(metal::clamp(as_type<int>(as_type<uint>(static_cast<int>(x_4)) + as_type<uint>(naga_f2i32(o.x))), 0, as_type<int>(as_type<uint>(static_cast<int>(_e261)) - as_type<uint>(1))));
                uint _e274 = u.h;
                uint ny_1 = static_cast<uint>(metal::clamp(as_type<int>(as_type<uint>(static_cast<int>(y_3)) + as_type<uint>(naga_f2i32(o.y))), 0, as_type<int>(as_type<uint>(static_cast<int>(_e274)) - as_type<uint>(1))));
                metal::float3 _e281 = sum_2;
                uint _e284 = u.w;
                metal::float3 _e287 = rtAcc((ny_1 * _e284) + nx_1, base_4, invS_5, u, accum, _buffer_sizes);
                float _e290 = u.bloomThreshold;
                metal::float3 _e291 = rtBloomThreshold(_e287, _e290);
                sum_2 = _e281 + _e291;
            }
        }
        metal::float3 _e296 = sum_2;
        float _e302 = u.bloomIntensity;
        bloomAdd = ((_e296 / metal::float3(24.0)) * _e302) * 3.0;
    }
    metal::float3 _e307 = bloomAdd;
    phBloom = _e307;
    bloomAdd = metal::float3(0.0);
    metal::float3 _e310 = c_9;
    metal::float3 _e311 = bloomAdd;
    c_9 = _e310 + _e311;
    metal::float3 _e313 = c_9;
    float _e316 = u.exposure;
    metal::float3 _e318 = toneMap(_e313 * _e316, st);
    c_9 = _e318;
    if (false) {
        float _e324 = u.caAmount;
        local_6 = _e324 > 0.0;
    } else {
        local_6 = false;
    }
    bool _e328 = local_6;
    if (_e328) {
        uint _e334 = u.w;
        float ndcX = (((static_cast<float>(x_4) + 0.5) / static_cast<float>(_e334)) * 2.0) - 1.0;
        uint _e346 = u.h;
        float ndcY = (((static_cast<float>(y_3) + 0.5) / static_cast<float>(_e346)) * 2.0) - 1.0;
        float r2_ = metal::clamp((ndcX * ndcX) + (ndcY * ndcY), 0.0, 1.0);
        float _e361 = u.caFalloff;
        float grow = metal::pow(r2_, metal::max(_e361, 0.1) * 0.5);
        float _e370 = u.caAmount;
        uint _e377 = u.w;
        uint _e381 = u.h;
        metal::float2 off = (metal::float2(ndcX, ndcY) * ((_e370 * 0.015) * grow)) * metal::float2(static_cast<float>(_e377), static_cast<float>(_e381));
        metal::float3 _e385 = rtLinAt(x_4, y_3, base_4, lbase_2, invS_5, u, accum, accumLights, lightMix, _buffer_sizes);
        metal::float3 _e386 = bloomAdd;
        float _e390 = u.exposure;
        metal::float3 _e392 = toneMap((_e385 + _e386) * _e390, st);
        metal::float3 _e397 = rtLinBil(metal::float2(static_cast<float>(x_4), static_cast<float>(y_3)) + off, base_4, lbase_2, invS_5, u, accum, accumLights, lightMix, _buffer_sizes);
        metal::float3 _e398 = bloomAdd;
        float _e402 = u.exposure;
        metal::float3 _e404 = toneMap((_e397 + _e398) * _e402, st);
        metal::float3 _e409 = rtLinBil(metal::float2(static_cast<float>(x_4), static_cast<float>(y_3)) - off, base_4, lbase_2, invS_5, u, accum, accumLights, lightMix, _buffer_sizes);
        metal::float3 _e410 = bloomAdd;
        float _e414 = u.exposure;
        metal::float3 _e416 = toneMap((_e409 + _e410) * _e414, st);
        float _e418 = c_9.x;
        float _e426 = c_9.y;
        float _e428 = c_9.z;
        c_9 = metal::float3(metal::max((_e418 + _e404.x) - _e392.x, 0.0), _e426, metal::max((_e428 + _e416.z) - _e392.z, 0.0));
    }
    metal::float3 _e436 = c_9;
    return RtPx {_e436, floorShare};
}

metal::float3 phComp(
    uint x_5,
    uint y_4,
    constant U& u,
    device type_9 const& accum,
    device type_10 const& idBuf,
    device type_9 const& accumLights,
    device type_9 const& lightMix,
    metal::texture2d<float, metal::access::sample> photoTex,
    metal::sampler photoSamp,
    constant PhotoP& pp,
    device type_9 const& rawAcc,
    thread metal::float3& phBloom,
    constant Style& st,
    constant _mslBufferSizes& _buffer_sizes
) {
    metal::float3 s = {};
    uint _e4 = u.w;
    float _e7 = phCov((y_4 * _e4) + x_5, u, rawAcc, _buffer_sizes);
    RtPx _e10 = rtShade(x_5, y_4, 0u, 0u, u, accum, idBuf, accumLights, lightMix, rawAcc, phBloom, st, _buffer_sizes);
    metal::float3 m_1 = _e10.c;
    metal::float3 _e12 = phShareAt(x_5, y_4, _e7, u, accum, rawAcc, _buffer_sizes);
    s = metal::max(_e12, metal::float3(0.0));
    metal::float3 _e17 = s;
    metal::float3 _e18 = s;
    float _e25 = u.stage.y;
    s = metal::max(_e17, metal::mix(_e18, metal::float3(1.0 - _e7), _e25));
    metal::float3 _e28 = phLin(m_1);
    metal::float3 _e31 = phBloom;
    float _e34 = u.exposure;
    metal::float3 _e36 = toneMap(_e31 * _e34, st);
    metal::float3 _e37 = phLin(_e36);
    metal::float3 _e39 = phPhoto(x_5, y_4, u, photoTex, photoSamp, pp);
    metal::float3 _e40 = s;
    metal::float3 c_14 = ((_e7 * _e28) + _e37) + (_e39 * _e40);
    return metal::pow(metal::clamp(c_14, metal::float3(0.0), metal::float3(1.0)), metal::float3(0.45454547));
}

metal::int2 naga_f2i32(metal::float2 value) {
    return static_cast<metal::int2>(metal::clamp(value, -2147483600.0, 2147483500.0));
}

metal::float3 phFrame(
    uint x_6,
    uint y_5,
    constant U& u,
    device type_9 const& accum,
    device type_10 const& idBuf,
    device type_9 const& accumLights,
    device type_9 const& lightMix,
    metal::texture2d<float, metal::access::sample> photoTex,
    metal::sampler photoSamp,
    constant PhotoP& pp,
    device type_9 const& rawAcc,
    thread metal::float3& phBloom,
    constant Style& st,
    constant _mslBufferSizes& _buffer_sizes
) {
    metal::float3 c_10 = {};
    metal::float3 _e2 = phComp(x_6, y_5, u, accum, idBuf, accumLights, lightMix, photoTex, photoSamp, pp, rawAcc, phBloom, st, _buffer_sizes);
    c_10 = _e2;
    float _e6 = u.caAmount;
    if (_e6 > 0.0) {
        uint _e11 = u.h;
        float _e15 = st.fullH;
        float _e18 = st.fullH;
        float H = (_e18 > 0.0) ? _e15 : static_cast<float>(_e11);
        uint _e27 = u.w;
        float _e33 = st.rowOff;
        metal::float2 n_2 = (metal::float2((static_cast<float>(x_6) + 0.5) / static_cast<float>(_e27), ((static_cast<float>(y_5) + _e33) + 0.5) / H) * 2.0) - metal::float2(1.0);
        float _e46 = u.caAmount;
        float _e55 = u.caFalloff;
        uint _e65 = u.w;
        metal::float2 off_1 = (n_2 * ((_e46 * 0.015) * metal::pow(metal::clamp(metal::dot(n_2, n_2), 0.0, 1.0), metal::max(_e55, 0.1) * 0.5))) * metal::float2(static_cast<float>(_e65), H);
        metal::int2 o_1 = naga_f2i32(off_1);
        uint _e72 = u.w;
        uint _e78 = u.h;
        metal::int2 hi = metal::int2(as_type<int>(as_type<uint>(static_cast<int>(_e72)) - as_type<uint>(1)), as_type<int>(as_type<uint>(static_cast<int>(_e78)) - as_type<uint>(1)));
        metal::int2 p_1 = metal::int2(static_cast<int>(x_6), static_cast<int>(y_5));
        metal::uint2 a_3 = static_cast<metal::uint2>(metal::clamp(as_type<metal::int2>(as_type<metal::uint2>(p_1) + as_type<metal::uint2>(o_1)), metal::int2(0), hi));
        metal::uint2 b_1 = static_cast<metal::uint2>(metal::clamp(as_type<metal::int2>(as_type<metal::uint2>(p_1) - as_type<metal::uint2>(o_1)), metal::int2(0), hi));
        metal::float3 _e98 = phComp(a_3.x, a_3.y, u, accum, idBuf, accumLights, lightMix, photoTex, photoSamp, pp, rawAcc, phBloom, st, _buffer_sizes);
        float _e101 = c_10.y;
        metal::float3 _e104 = phComp(b_1.x, b_1.y, u, accum, idBuf, accumLights, lightMix, photoTex, photoSamp, pp, rawAcc, phBloom, st, _buffer_sizes);
        c_10 = metal::float3(_e98.x, _e101, _e104.z);
    }
    metal::float3 _e107 = c_10;
    return _e107;
}

metal::float3 rtPlanck(
    float T
) {
    float x_7 = {};
    float y_6 = {};
    float t_3 = metal::clamp(T, 1667.0, 25000.0);
    float i1_1 = 1000.0 / t_3;
    float i2_ = i1_1 * i1_1;
    float i3_ = i2_ * i1_1;
    x_7 = (((-3.025847 * i3_) + (2.1070378 * i2_)) + (0.2226347 * i1_1)) + 0.24039;
    if (t_3 <= 4000.0) {
        x_7 = (((-0.2661239 * i3_) - (0.2343589 * i2_)) + (0.8776956 * i1_1)) + 0.17991;
    }
    float _e31 = x_7;
    float _e32 = x_7;
    float x2_1 = _e31 * _e32;
    float _e34 = x_7;
    float x3_ = x2_1 * _e34;
    float _e41 = x_7;
    y_6 = (((3.081758 * x3_) - (5.873387 * x2_1)) + (3.7511299 * _e41)) - 0.37001482;
    if (t_3 <= 2222.0) {
        float _e55 = x_7;
        y_6 = (((-1.1063814 * x3_) - (1.3481102 * x2_1)) + (2.1855583 * _e55)) - 0.20219684;
    } else {
        if (t_3 <= 4000.0) {
            float _e68 = x_7;
            y_6 = (((-0.9549476 * x3_) - (1.3741859 * x2_1)) + (2.09137 * _e68)) - 0.16748866;
        }
    }
    float _e74 = x_7;
    float _e75 = y_6;
    float X = _e74 / _e75;
    float _e77 = x_7;
    float _e80 = y_6;
    float _e82 = y_6;
    float Z = ((1.0 - _e77) - _e80) / _e82;
    return metal::max(metal::float3(((3.2404542 * X) - 1.5371385) - (0.4985314 * Z), ((-0.969266 * X) + 1.8760108) + (0.041556 * Z), ((0.0556434 * X) - 0.2040259) + (1.0572252 * Z)), metal::float3(0.0001));
}

metal::float3 rtGrade(
    metal::float3 cIn_2,
    uint x_8,
    uint y_7,
    constant U& u,
    constant Style& st
) {
    metal::float3 c_11 = {};
    metal::float3 g = {};
    c_11 = metal::clamp(cIn_2, metal::float3(0.0), metal::float3(1.0));
    float _e11 = st.wb;
    if (_e11 != 6500.0) {
        metal::float3 _e15 = rtPlanck(6500.0);
        float _e18 = st.wb;
        metal::float3 _e19 = rtPlanck(_e18);
        g = _e15 / _e19;
        metal::float3 _e22 = g;
        metal::float3 _e23 = g;
        float _e24 = rtLum(_e23);
        g = _e22 / metal::float3(_e24);
        metal::float3 _e27 = c_11;
        metal::float3 _e31 = g;
        c_11 = metal::pow(metal::min(metal::pow(_e27, metal::float3(2.2)) * _e31, metal::float3(1.0)), metal::float3(0.45454547));
    }
    float _e41 = st.contrast;
    if (_e41 != 1.0) {
        float _e46 = st.contrast;
        float k_1 = metal::max(_e46, 0.05);
        metal::float3 _e49 = c_11;
        metal::float3 lo = 0.5 * metal::pow(metal::max(2.0 * _e49, metal::float3(0.000001)), metal::float3(k_1));
        metal::float3 _e59 = c_11;
        metal::float3 hi_1 = metal::float3(1.0) - (0.5 * metal::pow(metal::max(2.0 * (metal::float3(1.0) - _e59), metal::float3(0.000001)), metal::float3(k_1)));
        metal::float3 _e75 = c_11;
        c_11 = metal::select(hi_1, lo, _e75 < metal::float3(0.5));
    }
    float _e82 = st.saturation;
    if (_e82 != 1.0) {
        metal::float3 _e85 = c_11;
        float _e86 = rtLum(_e85);
        metal::float3 _e88 = c_11;
        float _e93 = st.saturation;
        c_11 = metal::clamp(metal::float3(_e86) + ((_e88 - metal::float3(_e86)) * _e93), metal::float3(0.0), metal::float3(1.0));
    }
    float _e103 = st.vignette;
    if (_e103 > 0.0) {
        uint _e108 = u.h;
        float _e112 = st.fullH;
        float _e115 = st.fullH;
        float H_1 = (_e115 > 0.0) ? _e112 : static_cast<float>(_e108);
        uint _e124 = u.w;
        float nx_2 = (((static_cast<float>(x_8) + 0.5) / static_cast<float>(_e124)) * 2.0) - 1.0;
        float _e134 = st.rowOff;
        float ny_2 = ((((static_cast<float>(y_7) + _e134) + 0.5) / H_1) * 2.0) - 1.0;
        metal::float3 _e143 = c_11;
        float _e146 = st.vignette;
        c_11 = _e143 * (1.0 - (_e146 * metal::smoothstep(0.35, 1.0, metal::length(metal::float2(nx_2, ny_2)) * 0.70710677)));
    }
    metal::float3 _e158 = c_11;
    return _e158;
}

RtFin rtFrame(
    uint x_9,
    uint y_8,
    constant U& u,
    device type_9 const& accum,
    device type_10 const& idBuf,
    device type_9 const& accumLights,
    device type_9 const& lightMix,
    metal::texture2d<float, metal::access::sample> photoTex,
    metal::sampler photoSamp,
    constant PhotoP& pp,
    device type_9 const& rawAcc,
    thread metal::float3& phBloom,
    constant Style& st,
    constant _mslBufferSizes& _buffer_sizes
) {
    metal::float3 c_12 = {};
    float op_2 = 1.0;
    metal::float3 floorC_1 = {};
    bool local_7 = {};
    bool local_8 = {};
    float n = 0.0;
    int dy_2 = -1;
    int dx_2 = {};
    bool local_9 = {};
    bool local_10 = {};
    uint _e4 = u.w;
    uint idx_4 = (y_8 * _e4) + x_9;
    metal::float3 _e7 = phFrame(x_9, y_8, u, accum, idBuf, accumLights, lightMix, photoTex, photoSamp, pp, rawAcc, phBloom, st, _buffer_sizes);
    c_12 = _e7;
    metal::float3 _e9 = c_12;
    metal::float3 _e10 = c_12;
    RtPx pa = RtPx {_e9, _e10};
    metal::float3 _e16 = u.bgColor;
    float _e23 = u.stage.y;
    floorC_1 = _e16 * metal::pow(metal::mix(pa.share, metal::float3(1.0), _e23), metal::float3(0.45454547));
    float _e33 = u.backdrop.z;
    if (_e33 > 0.0) {
        uint _e38 = u.w;
        uint _e41 = u.h;
        uint WH_1 = _e38 * _e41;
        float _e45 = u.numLights;
        RtPx _e50 = rtShade(x_9, y_8, WH_1, metal::min(naga_f2u32(_e45), 16u) * WH_1, u, accum, idBuf, accumLights, lightMix, rawAcc, phBloom, st, _buffer_sizes);
        float _e54 = u.backdrop.z;
        op_2 = 1.0 - _e54;
        float _e60 = u.backdrop.w;
        if (_e60 < 0.5) {
            float _e63 = op_2;
            float _e68 = accum[WH_1 + idx_4].w;
            float _e76 = accum[idx_4].w;
            op_2 = (_e76 < 0.5) ? 0.0 : ((_e68 < 0.5) ? 1.0 : _e63);
        }
        uint _e85 = idBuf[WH_1 + idx_4];
        metal::float3 _e88 = u.bgColor;
        float _e95 = u.stage.y;
        metal::float3 _e101 = rtIdColor(_e50.c, _e85, _e88 * metal::pow(metal::mix(_e50.share, metal::float3(1.0), _e95), metal::float3(0.45454547)), u);
        metal::float3 _e102 = c_12;
        uint _e105 = idBuf[idx_4];
        metal::float3 _e106 = floorC_1;
        metal::float3 _e107 = rtIdColor(_e102, _e105, _e106, u);
        float _e108 = op_2;
        c_12 = metal::mix(_e101, _e107, _e108);
    }
    int _e112 = u.selPart;
    if (_e112 >= 0) {
        int _e119 = u.selPart;
        uint _e123 = u.groundPart;
        local_7 = static_cast<uint>(_e119) != _e123;
    } else {
        local_7 = false;
    }
    bool _e126 = local_7;
    if (_e126) {
        int _e129 = u.selPart;
        uint sel = static_cast<uint>(_e129) + 1u;
        uint _e136 = u.w;
        uint _e139 = u.h;
        float _e144 = u.backdrop.z;
        if (_e144 > 0.0) {
            float _e149 = op_2;
            local_8 = _e149 < 0.5;
        } else {
            local_8 = false;
        }
        bool _e153 = local_8;
        uint ib = _e153 ? (_e136 * _e139) : 0u;
        uint2 loop_bound_8 = uint2(4294967295u);
        bool loop_init_8 = true;
        while(true) {
            if (metal::all(loop_bound_8 == uint2(0u))) { break; }
            loop_bound_8 -= uint2(loop_bound_8.y == 0u, 1u);
            if (!loop_init_8) {
                int _e210 = dy_2;
                dy_2 = as_type<int>(as_type<uint>(_e210) + as_type<uint>(1));
            }
            loop_init_8 = false;
            int _e159 = dy_2;
            if (_e159 <= 1) {
            } else {
                break;
            }
            {
                dx_2 = -1;
                uint2 loop_bound_9 = uint2(4294967295u);
                bool loop_init_9 = true;
                while(true) {
                    if (metal::all(loop_bound_9 == uint2(0u))) { break; }
                    loop_bound_9 -= uint2(loop_bound_9.y == 0u, 1u);
                    if (!loop_init_9) {
                        int _e207 = dx_2;
                        dx_2 = as_type<int>(as_type<uint>(_e207) + as_type<uint>(1));
                    }
                    loop_init_9 = false;
                    int _e164 = dx_2;
                    if (_e164 <= 1) {
                    } else {
                        break;
                    }
                    {
                        int _e168 = dx_2;
                        uint _e172 = u.w;
                        uint xx = static_cast<uint>(metal::clamp(as_type<int>(as_type<uint>(static_cast<int>(x_9)) + as_type<uint>(_e168)), 0, as_type<int>(as_type<uint>(static_cast<int>(_e172)) - as_type<uint>(1))));
                        int _e180 = dy_2;
                        uint _e184 = u.h;
                        uint yy = static_cast<uint>(metal::clamp(as_type<int>(as_type<uint>(static_cast<int>(y_8)) + as_type<uint>(_e180)), 0, as_type<int>(as_type<uint>(static_cast<int>(_e184)) - as_type<uint>(1))));
                        float _e191 = n;
                        uint _e195 = u.w;
                        uint _e200 = idBuf[(ib + (yy * _e195)) + xx];
                        n = _e191 + ((_e200 == sel) ? 1.0 : 0.0);
                    }
                }
            }
        }
        float _e212 = n;
        float edge = metal::smoothstep(0.0, 0.67, 1.0 - metal::abs(((2.0 * _e212) / 9.0) - 1.0));
        if (edge > 0.0) {
            metal::float3 _e227 = c_12;
            c_12 = metal::mix(_e227, metal::float3(0.5, 0.72, 1.0), 0.85 * edge);
        }
    }
    if (false) {
        float _e241 = u.backdrop.z;
        local_9 = _e241 <= 0.0;
    } else {
        local_9 = false;
    }
    bool _e245 = local_9;
    if (_e245) {
        uint _e248 = idBuf[idx_4];
        if (_e248 == 0u) {
            metal::float3 _e253 = u.bgColor;
            c_12 = _e253;
        } else {
            uint _e256 = idBuf[idx_4];
            uint _e259 = u.groundPart;
            if (_e256 == (_e259 + 1u)) {
                float _e268 = u.backdrop.x;
                local_10 = _e268 > 0.5;
            } else {
                local_10 = false;
            }
            bool _e272 = local_10;
            if (_e272) {
                metal::float3 _e273 = floorC_1;
                c_12 = _e273;
            }
        }
    }
    metal::float3 _e274 = c_12;
    float _e275 = op_2;
    return RtFin {_e274, _e275};
}

struct vsMainInput {
};
struct vsMainOutput {
    metal::float4 member [[position]];
};
vertex vsMainOutput vsMain(
  uint vi [[vertex_id]]
) {
    type_12 p_2 = type_12 {{metal::float2(-1.0, -3.0), metal::float2(-1.0, 1.0), metal::float2(3.0, 1.0)}};
    return vsMainOutput { metal::float4(p_2.inner[vi], 0.0, 1.0) };
}


struct fsMainInput {
};
struct fsMainOutput {
    metal::float4 member_1 [[color(0)]];
};
fragment fsMainOutput fsMain(
  metal::float4 fc [[position]]
, constant U& u [[buffer(0)]]
, device type_9 const& accum [[buffer(1)]]
, device type_10 const& idBuf [[buffer(2)]]
, device type_9 const& accumLights [[buffer(3)]]
, device type_9 const& lightMix [[buffer(4)]]
, metal::texture2d<float, metal::access::sample> photoTex [[texture(6)]]
, metal::sampler photoSamp [[sampler(0)]]
, constant PhotoP& pp [[buffer(8)]]
, device type_9 const& rawAcc [[buffer(9)]]
, constant Style& st [[buffer(5)]]
, constant _mslBufferSizes& _buffer_sizes [[buffer(30)]]
) {
    metal::float3 phBloom = {};
    metal::float3 c = {};
    bool local = {};
    uint _e5 = u.w;
    uint x_11 = metal::min(naga_f2u32(fc.x), _e5 - 1u);
    uint _e13 = u.h;
    uint y_9 = metal::min(naga_f2u32(fc.y), _e13 - 1u);
    uint _e19 = u.w;
    uint idx_5 = (y_9 * _e19) + x_11;
    RtFin _e22 = rtFrame(x_11, y_9, u, accum, idBuf, accumLights, lightMix, photoTex, photoSamp, pp, rawAcc, phBloom, st, _buffer_sizes);
    c = _e22.c;
    float op_3 = _e22.op;
    float _e28 = st.on;
    if (!((_e28 == 1.0))) {
        float _e36 = st.on;
        local = _e36 == 3.0;
    } else {
        local = true;
    }
    bool _e40 = local;
    if (_e40) {
        float _e43 = st.sharpen;
        if (_e43 > 0.0) {
            RtFin _e50 = rtFrame(metal::max(x_11, 1u) - 1u, y_9, u, accum, idBuf, accumLights, lightMix, photoTex, photoSamp, pp, rawAcc, phBloom, st, _buffer_sizes);
            uint _e56 = u.w;
            RtFin _e60 = rtFrame(metal::min(x_11 + 1u, _e56 - 1u), y_9, u, accum, idBuf, accumLights, lightMix, photoTex, photoSamp, pp, rawAcc, phBloom, st, _buffer_sizes);
            RtFin _e67 = rtFrame(x_11, metal::max(y_9, 1u) - 1u, u, accum, idBuf, accumLights, lightMix, photoTex, photoSamp, pp, rawAcc, phBloom, st, _buffer_sizes);
            uint _e74 = u.h;
            RtFin _e78 = rtFrame(x_11, metal::min(y_9 + 1u, _e74 - 1u), u, accum, idBuf, accumLights, lightMix, photoTex, photoSamp, pp, rawAcc, phBloom, st, _buffer_sizes);
            metal::float3 n_3 = (((_e50.c + _e60.c) + _e67.c) + _e78.c) * 0.25;
            metal::float3 _e83 = c;
            metal::float3 _e84 = c;
            float _e88 = st.sharpen;
            c = metal::clamp(_e83 + ((_e84 - n_3) * (_e88 * 1.5)), metal::float3(0.0), metal::float3(1.0));
        }
        metal::float3 _e98 = c;
        metal::float3 _e99 = rtGrade(_e98, x_11, y_9, u, st);
        c = _e99;
    }
    metal::float3 _e100 = c;
    return fsMainOutput { metal::float4(_e100, 1.0) };
}
