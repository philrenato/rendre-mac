// wgsl2msl binding map (source: present_alpha.wgsl)
//   @binding(0) u -> [[buffer(0)]]
//   @binding(1) accum -> [[buffer(1)]]
//   @binding(2) idBuf -> [[buffer(2)]]
//   @binding(3) accumLights -> [[buffer(3)]]
//   @binding(4) lightMix -> [[buffer(4)]]
//   @binding(5) st -> [[buffer(5)]]
//   _mslBufferSizes.size1 = byte size of accum ([[buffer(30)]])
//   _mslBufferSizes.size2 = byte size of idBuf ([[buffer(30)]])
//   _mslBufferSizes.size3 = byte size of accumLights ([[buffer(30)]])
//   _mslBufferSizes.size4 = byte size of lightMix ([[buffer(30)]])
// language: metal3.0
#include <metal_stdlib>
#include <simd/simd.h>

using metal::uint;

struct _mslBufferSizes {
    uint size1;
    uint size2;
    uint size3;
    uint size4;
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
    uint i_3 = (py * _e7) + px;
    metal::float3 _e10 = rtAcc(i_3, base_2, invS_2, u, accum, _buffer_sizes);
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
            metal::float3 _e33 = rtAccLight((_e30 * WHq) + i_3, lbase, invS_2, u, accumLights, _buffer_sizes);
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
    metal::float2 q = metal::clamp(p, metal::float2(0.0), metal::float2(static_cast<float>(_e8 - 1u), static_cast<float>(_e14 - 1u)));
    metal::float2 f_1 = metal::floor(q);
    metal::float2 t_1 = q - f_1;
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

metal::float3 pbrNeutral(
    metal::float3 cIn_1
) {
    metal::float3 c_5 = {};
    c_5 = metal::max(cIn_1, metal::float3(0.0));
    float _e8 = c_5.x;
    float _e10 = c_5.y;
    float _e12 = c_5.z;
    float x_5 = metal::min(_e8, metal::min(_e10, _e12));
    metal::float3 _e15 = c_5;
    c_5 = _e15 - metal::float3((x_5 < 0.08) ? (x_5 - ((6.25 * x_5) * x_5)) : 0.04);
    float _e27 = c_5.x;
    float _e29 = c_5.y;
    float _e31 = c_5.z;
    float peak = metal::max(_e27, metal::max(_e29, _e31));
    if (peak >= 0.76) {
        float d = 1.0 - 0.76;
        float newPeak = 1.0 - ((d * d) / ((peak + d) - 0.76));
        metal::float3 _e43 = c_5;
        c_5 = metal::mix(_e43 * (newPeak / peak), metal::float3(newPeak), 1.0 - (1.0 / ((0.15 * (peak - newPeak)) + 1.0)));
    }
    metal::float3 _e56 = c_5;
    c_5 = metal::clamp(_e56, metal::float3(0.0), metal::float3(1.0));
    metal::float3 _e62 = c_5;
    metal::float3 _e74 = c_5;
    metal::float3 _e77 = c_5;
    return metal::select((1.055 * metal::pow(metal::max(_e62, metal::float3(0.000001)), metal::float3(0.41666666))) - metal::float3(0.055), _e74 * 12.92, _e77 <= metal::float3(0.0031308));
}

metal::float3 toneMap(
    metal::float3 c_6,
    constant Style& st
) {
    float _e3 = st.on;
    if (_e3 > 1.5) {
        metal::float3 _e6 = pbrNeutral(c_6);
        return _e6;
    }
    metal::float3 _e7 = agx(c_6);
    return _e7;
}

int naga_f2i32(float value) {
    return static_cast<int>(metal::clamp(value, -2147483600.0, 2147483500.0));
}

RtPx rtShade(
    uint x_1,
    uint y,
    uint base_4,
    uint lbase_2,
    constant U& u,
    device type_9 const& accum,
    device type_10 const& idBuf,
    device type_9 const& accumLights,
    device type_9 const& lightMix,
    constant Style& st,
    constant _mslBufferSizes& _buffer_sizes
) {
    metal::float3 c_7 = {};
    bool local_2 = {};
    metal::float3 sum = {};
    float wsum = 1.0;
    int dy = -2;
    int dx = {};
    bool local_3 = {};
    uint lip = 0u;
    metal::float3 bloomAdd = metal::float3(0.0);
    metal::float3 sum_1 = metal::float3(0.0);
    int i_2 = 0;
    uint _e6 = u.w;
    uint idx_2 = (y * _e6) + x_1;
    float _e11 = u.spp;
    float invS_4 = 1.0 / metal::max(_e11 + 1.0, 1.0);
    metal::float3 _e18 = rtAcc(idx_2, base_4, invS_4, u, accum, _buffer_sizes);
    c_7 = _e18;
    float _e22 = u.denoise;
    if (_e22 > 0.0) {
        float _e29 = u.spp;
        local_2 = _e29 < 256.0;
    } else {
        local_2 = false;
    }
    bool _e33 = local_2;
    if (_e33) {
        float _e36 = u.denoise;
        float _e39 = u.spp;
        float st_1 = _e36 * metal::clamp(1.0 - (_e39 / 256.0), 0.0, 1.0);
        if (st_1 > 0.01) {
            uint meId = idBuf[base_4 + idx_2];
            metal::float3 _e54 = c_7;
            float _e55 = rtLum(_e54);
            metal::float3 _e56 = c_7;
            sum = _e56;
            uint2 loop_bound_1 = uint2(4294967295u);
            bool loop_init_1 = true;
            while(true) {
                if (metal::all(loop_bound_1 == uint2(0u))) { break; }
                loop_bound_1 -= uint2(loop_bound_1.y == 0u, 1u);
                if (!loop_init_1) {
                    int _e148 = dy;
                    dy = as_type<int>(as_type<uint>(_e148) + as_type<uint>(1));
                }
                loop_init_1 = false;
                int _e62 = dy;
                if (_e62 <= 2) {
                } else {
                    break;
                }
                {
                    dx = -2;
                    uint2 loop_bound_2 = uint2(4294967295u);
                    bool loop_init_2 = true;
                    while(true) {
                        if (metal::all(loop_bound_2 == uint2(0u))) { break; }
                        loop_bound_2 -= uint2(loop_bound_2.y == 0u, 1u);
                        if (!loop_init_2) {
                            int _e145 = dx;
                            dx = as_type<int>(as_type<uint>(_e145) + as_type<uint>(1));
                        }
                        loop_init_2 = false;
                        int _e67 = dx;
                        if (_e67 <= 2) {
                        } else {
                            break;
                        }
                        {
                            int _e70 = dx;
                            if (_e70 == 0) {
                                int _e75 = dy;
                                local_3 = _e75 == 0;
                            } else {
                                local_3 = false;
                            }
                            bool _e79 = local_3;
                            if (_e79) {
                                continue;
                            }
                            int _e81 = dx;
                            uint _e85 = u.w;
                            uint nx = static_cast<uint>(metal::clamp(as_type<int>(as_type<uint>(static_cast<int>(x_1)) + as_type<uint>(_e81)), 0, as_type<int>(as_type<uint>(static_cast<int>(_e85)) - as_type<uint>(1))));
                            int _e93 = dy;
                            uint _e97 = u.h;
                            uint ny = static_cast<uint>(metal::clamp(as_type<int>(as_type<uint>(static_cast<int>(y)) + as_type<uint>(_e93)), 0, as_type<int>(as_type<uint>(static_cast<int>(_e97)) - as_type<uint>(1))));
                            uint _e106 = u.w;
                            uint nidx = (ny * _e106) + nx;
                            metal::float3 _e109 = rtAcc(nidx, base_4, invS_4, u, accum, _buffer_sizes);
                            uint _e113 = idBuf[base_4 + nidx];
                            float wId = (_e113 == meId) ? 1.0 : 0.15;
                            float _e118 = rtLum(_e109);
                            float wL = metal::exp(-(metal::abs(_e118 - _e55)) * 7.0);
                            int _e125 = dx;
                            int _e126 = dx;
                            int _e128 = dy;
                            int _e129 = dy;
                            float wS = metal::exp(-(static_cast<float>(as_type<int>(as_type<uint>(as_type<int>(as_type<uint>(_e125) * as_type<uint>(_e126))) + as_type<uint>(as_type<int>(as_type<uint>(_e128) * as_type<uint>(_e129)))))) * 0.22);
                            float w = (wId * wL) * wS;
                            metal::float3 _e139 = sum;
                            sum = _e139 + (_e109 * w);
                            float _e142 = wsum;
                            wsum = _e142 + w;
                        }
                    }
                }
            }
            metal::float3 _e150 = c_7;
            metal::float3 _e151 = sum;
            float _e152 = wsum;
            c_7 = metal::mix(_e150, _e151 / metal::float3(_e152), st_1);
        }
    }
    float _e158 = u.numLights;
    uint nLightsP = metal::min(naga_f2u32(_e158), 16u);
    uint _e164 = u.w;
    uint _e167 = u.h;
    uint WHp = _e164 * _e167;
    metal::float3 _e169 = c_7;
    metal::float3 floorShare = metal::clamp(_e169, metal::float3(0.0), metal::float3(1.0));
    uint2 loop_bound_3 = uint2(4294967295u);
    bool loop_init_3 = true;
    while(true) {
        if (metal::all(loop_bound_3 == uint2(0u))) { break; }
        loop_bound_3 -= uint2(loop_bound_3.y == 0u, 1u);
        if (!loop_init_3) {
            uint _e192 = lip;
            lip = _e192 + 1u;
        }
        loop_init_3 = false;
        uint _e177 = lip;
        if (_e177 < nLightsP) {
        } else {
            break;
        }
        {
            metal::float3 _e179 = c_7;
            uint _e180 = lip;
            metal::float3 _e183 = rtAccLight((_e180 * WHp) + idx_2, lbase_2, invS_4, u, accumLights, _buffer_sizes);
            uint _e185 = lip;
            metal::float4 _e187 = lightMix[_e185];
            c_7 = _e179 + (_e183 * _e187.xyz);
        }
    }
    float _e199 = u.bloomIntensity;
    if (_e199 > 0.0) {
        float _e204 = u.bloomSpread;
        uint _e213 = u.w;
        float radiusPx = metal::mix(3.0, 46.0, metal::clamp(_e204, 0.0, 1.0)) * (static_cast<float>(_e213) / 1200.0);
        uint2 loop_bound_4 = uint2(4294967295u);
        bool loop_init_4 = true;
        while(true) {
            if (metal::all(loop_bound_4 == uint2(0u))) { break; }
            loop_bound_4 -= uint2(loop_bound_4.y == 0u, 1u);
            if (!loop_init_4) {
                int _e279 = i_2;
                i_2 = as_type<int>(as_type<uint>(_e279) + as_type<uint>(1));
            }
            loop_init_4 = false;
            int _e223 = i_2;
            if (_e223 < 24) {
            } else {
                break;
            }
            {
                int _e226 = i_2;
                float fi = static_cast<float>(_e226) + 0.5;
                float r = metal::sqrt(fi / 24.0) * radiusPx;
                float theta = fi * 2.399963;
                metal::float2 o = metal::float2(metal::cos(theta), metal::sin(theta)) * r;
                uint _e246 = u.w;
                uint nx_1 = static_cast<uint>(metal::clamp(as_type<int>(as_type<uint>(static_cast<int>(x_1)) + as_type<uint>(naga_f2i32(o.x))), 0, as_type<int>(as_type<uint>(static_cast<int>(_e246)) - as_type<uint>(1))));
                uint _e259 = u.h;
                uint ny_1 = static_cast<uint>(metal::clamp(as_type<int>(as_type<uint>(static_cast<int>(y)) + as_type<uint>(naga_f2i32(o.y))), 0, as_type<int>(as_type<uint>(static_cast<int>(_e259)) - as_type<uint>(1))));
                metal::float3 _e266 = sum_1;
                uint _e269 = u.w;
                metal::float3 _e272 = rtAcc((ny_1 * _e269) + nx_1, base_4, invS_4, u, accum, _buffer_sizes);
                float _e275 = u.bloomThreshold;
                metal::float3 _e276 = rtBloomThreshold(_e272, _e275);
                sum_1 = _e266 + _e276;
            }
        }
        metal::float3 _e281 = sum_1;
        float _e287 = u.bloomIntensity;
        bloomAdd = ((_e281 / metal::float3(24.0)) * _e287) * 3.0;
    }
    metal::float3 _e291 = c_7;
    metal::float3 _e292 = bloomAdd;
    c_7 = _e291 + _e292;
    metal::float3 _e294 = c_7;
    float _e297 = u.exposure;
    metal::float3 _e299 = toneMap(_e294 * _e297, st);
    c_7 = _e299;
    float _e302 = u.caAmount;
    if (_e302 > 0.0) {
        uint _e310 = u.w;
        float ndcX = (((static_cast<float>(x_1) + 0.5) / static_cast<float>(_e310)) * 2.0) - 1.0;
        uint _e322 = u.h;
        float ndcY = (((static_cast<float>(y) + 0.5) / static_cast<float>(_e322)) * 2.0) - 1.0;
        float r2_ = metal::clamp((ndcX * ndcX) + (ndcY * ndcY), 0.0, 1.0);
        float _e337 = u.caFalloff;
        float grow = metal::pow(r2_, metal::max(_e337, 0.1) * 0.5);
        float _e346 = u.caAmount;
        uint _e353 = u.w;
        uint _e357 = u.h;
        metal::float2 off = (metal::float2(ndcX, ndcY) * ((_e346 * 0.015) * grow)) * metal::float2(static_cast<float>(_e353), static_cast<float>(_e357));
        metal::float3 _e361 = rtLinAt(x_1, y, base_4, lbase_2, invS_4, u, accum, accumLights, lightMix, _buffer_sizes);
        metal::float3 _e362 = bloomAdd;
        float _e366 = u.exposure;
        metal::float3 _e368 = toneMap((_e361 + _e362) * _e366, st);
        metal::float3 _e373 = rtLinBil(metal::float2(static_cast<float>(x_1), static_cast<float>(y)) + off, base_4, lbase_2, invS_4, u, accum, accumLights, lightMix, _buffer_sizes);
        metal::float3 _e374 = bloomAdd;
        float _e378 = u.exposure;
        metal::float3 _e380 = toneMap((_e373 + _e374) * _e378, st);
        metal::float3 _e385 = rtLinBil(metal::float2(static_cast<float>(x_1), static_cast<float>(y)) - off, base_4, lbase_2, invS_4, u, accum, accumLights, lightMix, _buffer_sizes);
        metal::float3 _e386 = bloomAdd;
        float _e390 = u.exposure;
        metal::float3 _e392 = toneMap((_e385 + _e386) * _e390, st);
        float _e394 = c_7.x;
        float _e402 = c_7.y;
        float _e404 = c_7.z;
        c_7 = metal::float3(metal::max((_e394 + _e380.x) - _e368.x, 0.0), _e402, metal::max((_e404 + _e392.z) - _e368.z, 0.0));
    }
    metal::float3 _e412 = c_7;
    return RtPx {_e412, floorShare};
}

metal::float3 rtPlanck(
    float T
) {
    float x_2 = {};
    float y_1 = {};
    float t_2 = metal::clamp(T, 1667.0, 25000.0);
    float i1_1 = 1000.0 / t_2;
    float i2_ = i1_1 * i1_1;
    float i3_ = i2_ * i1_1;
    x_2 = (((-3.025847 * i3_) + (2.1070378 * i2_)) + (0.2226347 * i1_1)) + 0.24039;
    if (t_2 <= 4000.0) {
        x_2 = (((-0.2661239 * i3_) - (0.2343589 * i2_)) + (0.8776956 * i1_1)) + 0.17991;
    }
    float _e31 = x_2;
    float _e32 = x_2;
    float x2_1 = _e31 * _e32;
    float _e34 = x_2;
    float x3_ = x2_1 * _e34;
    float _e41 = x_2;
    y_1 = (((3.081758 * x3_) - (5.873387 * x2_1)) + (3.7511299 * _e41)) - 0.37001482;
    if (t_2 <= 2222.0) {
        float _e55 = x_2;
        y_1 = (((-1.1063814 * x3_) - (1.3481102 * x2_1)) + (2.1855583 * _e55)) - 0.20219684;
    } else {
        if (t_2 <= 4000.0) {
            float _e68 = x_2;
            y_1 = (((-0.9549476 * x3_) - (1.3741859 * x2_1)) + (2.09137 * _e68)) - 0.16748866;
        }
    }
    float _e74 = x_2;
    float _e75 = y_1;
    float X = _e74 / _e75;
    float _e77 = x_2;
    float _e80 = y_1;
    float _e82 = y_1;
    float Z = ((1.0 - _e77) - _e80) / _e82;
    return metal::max(metal::float3(((3.2404542 * X) - 1.5371385) - (0.4985314 * Z), ((-0.969266 * X) + 1.8760108) + (0.041556 * Z), ((0.0556434 * X) - 0.2040259) + (1.0572252 * Z)), metal::float3(0.0001));
}

metal::float3 rtGrade(
    metal::float3 cIn_2,
    uint x_3,
    uint y_2,
    constant U& u,
    constant Style& st
) {
    metal::float3 c_8 = {};
    metal::float3 g = {};
    c_8 = metal::clamp(cIn_2, metal::float3(0.0), metal::float3(1.0));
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
        metal::float3 _e27 = c_8;
        metal::float3 _e31 = g;
        c_8 = metal::pow(metal::min(metal::pow(_e27, metal::float3(2.2)) * _e31, metal::float3(1.0)), metal::float3(0.45454547));
    }
    float _e41 = st.contrast;
    if (_e41 != 1.0) {
        float _e46 = st.contrast;
        float k = metal::max(_e46, 0.05);
        metal::float3 _e49 = c_8;
        metal::float3 lo = 0.5 * metal::pow(metal::max(2.0 * _e49, metal::float3(0.000001)), metal::float3(k));
        metal::float3 _e59 = c_8;
        metal::float3 hi = metal::float3(1.0) - (0.5 * metal::pow(metal::max(2.0 * (metal::float3(1.0) - _e59), metal::float3(0.000001)), metal::float3(k)));
        metal::float3 _e75 = c_8;
        c_8 = metal::select(hi, lo, _e75 < metal::float3(0.5));
    }
    float _e82 = st.saturation;
    if (_e82 != 1.0) {
        metal::float3 _e85 = c_8;
        float _e86 = rtLum(_e85);
        metal::float3 _e88 = c_8;
        float _e93 = st.saturation;
        c_8 = metal::clamp(metal::float3(_e86) + ((_e88 - metal::float3(_e86)) * _e93), metal::float3(0.0), metal::float3(1.0));
    }
    float _e103 = st.vignette;
    if (_e103 > 0.0) {
        uint _e108 = u.h;
        float _e112 = st.fullH;
        float _e115 = st.fullH;
        float H = (_e115 > 0.0) ? _e112 : static_cast<float>(_e108);
        uint _e124 = u.w;
        float nx_2 = (((static_cast<float>(x_3) + 0.5) / static_cast<float>(_e124)) * 2.0) - 1.0;
        float _e134 = st.rowOff;
        float ny_2 = ((((static_cast<float>(y_2) + _e134) + 0.5) / H) * 2.0) - 1.0;
        metal::float3 _e143 = c_8;
        float _e146 = st.vignette;
        c_8 = _e143 * (1.0 - (_e146 * metal::smoothstep(0.35, 1.0, metal::length(metal::float2(nx_2, ny_2)) * 0.70710677)));
    }
    metal::float3 _e158 = c_8;
    return _e158;
}

RtFin rtFrame(
    uint x_4,
    uint y_3,
    constant U& u,
    device type_9 const& accum,
    device type_10 const& idBuf,
    device type_9 const& accumLights,
    device type_9 const& lightMix,
    constant Style& st,
    constant _mslBufferSizes& _buffer_sizes
) {
    metal::float3 c_9 = {};
    float op_2 = 1.0;
    metal::float3 floorC_1 = {};
    bool local_4 = {};
    bool local_5 = {};
    float n = 0.0;
    int dy_1 = -1;
    int dx_1 = {};
    bool local_6 = {};
    uint _e4 = u.w;
    uint idx_3 = (y_3 * _e4) + x_4;
    RtPx _e9 = rtShade(x_4, y_3, 0u, 0u, u, accum, idBuf, accumLights, lightMix, st, _buffer_sizes);
    c_9 = _e9.c;
    metal::float3 _e16 = u.bgColor;
    float _e23 = u.stage.y;
    floorC_1 = _e16 * metal::pow(metal::mix(_e9.share, metal::float3(1.0), _e23), metal::float3(0.45454547));
    float _e33 = u.backdrop.z;
    if (_e33 > 0.0) {
        uint _e38 = u.w;
        uint _e41 = u.h;
        uint WH = _e38 * _e41;
        float _e45 = u.numLights;
        RtPx _e50 = rtShade(x_4, y_3, WH, metal::min(naga_f2u32(_e45), 16u) * WH, u, accum, idBuf, accumLights, lightMix, st, _buffer_sizes);
        float _e54 = u.backdrop.z;
        op_2 = 1.0 - _e54;
        float _e60 = u.backdrop.w;
        if (_e60 < 0.5) {
            float _e63 = op_2;
            float _e68 = accum[WH + idx_3].w;
            float _e76 = accum[idx_3].w;
            op_2 = (_e76 < 0.5) ? 0.0 : ((_e68 < 0.5) ? 1.0 : _e63);
        }
        uint _e85 = idBuf[WH + idx_3];
        metal::float3 _e88 = u.bgColor;
        float _e95 = u.stage.y;
        metal::float3 _e101 = rtIdColor(_e50.c, _e85, _e88 * metal::pow(metal::mix(_e50.share, metal::float3(1.0), _e95), metal::float3(0.45454547)), u);
        metal::float3 _e102 = c_9;
        uint _e105 = idBuf[idx_3];
        metal::float3 _e106 = floorC_1;
        metal::float3 _e107 = rtIdColor(_e102, _e105, _e106, u);
        float _e108 = op_2;
        c_9 = metal::mix(_e101, _e107, _e108);
    }
    int _e112 = u.selPart;
    if (_e112 >= 0) {
        int _e119 = u.selPart;
        uint _e123 = u.groundPart;
        local_4 = static_cast<uint>(_e119) != _e123;
    } else {
        local_4 = false;
    }
    bool _e126 = local_4;
    if (_e126) {
        int _e129 = u.selPart;
        uint sel = static_cast<uint>(_e129) + 1u;
        uint _e136 = u.w;
        uint _e139 = u.h;
        float _e144 = u.backdrop.z;
        if (_e144 > 0.0) {
            float _e149 = op_2;
            local_5 = _e149 < 0.5;
        } else {
            local_5 = false;
        }
        bool _e153 = local_5;
        uint ib = _e153 ? (_e136 * _e139) : 0u;
        uint2 loop_bound_5 = uint2(4294967295u);
        bool loop_init_5 = true;
        while(true) {
            if (metal::all(loop_bound_5 == uint2(0u))) { break; }
            loop_bound_5 -= uint2(loop_bound_5.y == 0u, 1u);
            if (!loop_init_5) {
                int _e210 = dy_1;
                dy_1 = as_type<int>(as_type<uint>(_e210) + as_type<uint>(1));
            }
            loop_init_5 = false;
            int _e159 = dy_1;
            if (_e159 <= 1) {
            } else {
                break;
            }
            {
                dx_1 = -1;
                uint2 loop_bound_6 = uint2(4294967295u);
                bool loop_init_6 = true;
                while(true) {
                    if (metal::all(loop_bound_6 == uint2(0u))) { break; }
                    loop_bound_6 -= uint2(loop_bound_6.y == 0u, 1u);
                    if (!loop_init_6) {
                        int _e207 = dx_1;
                        dx_1 = as_type<int>(as_type<uint>(_e207) + as_type<uint>(1));
                    }
                    loop_init_6 = false;
                    int _e164 = dx_1;
                    if (_e164 <= 1) {
                    } else {
                        break;
                    }
                    {
                        int _e168 = dx_1;
                        uint _e172 = u.w;
                        uint xx = static_cast<uint>(metal::clamp(as_type<int>(as_type<uint>(static_cast<int>(x_4)) + as_type<uint>(_e168)), 0, as_type<int>(as_type<uint>(static_cast<int>(_e172)) - as_type<uint>(1))));
                        int _e180 = dy_1;
                        uint _e184 = u.h;
                        uint yy = static_cast<uint>(metal::clamp(as_type<int>(as_type<uint>(static_cast<int>(y_3)) + as_type<uint>(_e180)), 0, as_type<int>(as_type<uint>(static_cast<int>(_e184)) - as_type<uint>(1))));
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
            metal::float3 _e227 = c_9;
            c_9 = metal::mix(_e227, metal::float3(0.5, 0.72, 1.0), 0.85 * edge);
        }
    }
    float _e238 = u.backdrop.z;
    if (_e238 <= 0.0) {
        uint _e243 = idBuf[idx_3];
        if (_e243 == 0u) {
            metal::float3 _e248 = u.bgColor;
            c_9 = _e248;
        } else {
            uint _e251 = idBuf[idx_3];
            uint _e254 = u.groundPart;
            if (_e251 == (_e254 + 1u)) {
                float _e263 = u.backdrop.x;
                local_6 = _e263 > 0.5;
            } else {
                local_6 = false;
            }
            bool _e267 = local_6;
            if (_e267) {
                metal::float3 _e268 = floorC_1;
                c_9 = _e268;
            }
        }
    }
    metal::float3 _e269 = c_9;
    float _e270 = op_2;
    return RtFin {_e269, _e270};
}

struct vsMainInput {
};
struct vsMainOutput {
    metal::float4 member [[position]];
};
vertex vsMainOutput vsMain(
  uint vi [[vertex_id]]
) {
    type_12 p_1 = type_12 {{metal::float2(-1.0, -3.0), metal::float2(-1.0, 1.0), metal::float2(3.0, 1.0)}};
    return vsMainOutput { metal::float4(p_1.inner[vi], 0.0, 1.0) };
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
, constant Style& st [[buffer(5)]]
, constant _mslBufferSizes& _buffer_sizes [[buffer(30)]]
) {
    metal::float3 c = {};
    bool local = {};
    uint _e5 = u.w;
    uint x_6 = metal::min(naga_f2u32(fc.x), _e5 - 1u);
    uint _e13 = u.h;
    uint y_4 = metal::min(naga_f2u32(fc.y), _e13 - 1u);
    uint _e19 = u.w;
    uint idx_4 = (y_4 * _e19) + x_6;
    RtFin _e22 = rtFrame(x_6, y_4, u, accum, idBuf, accumLights, lightMix, st, _buffer_sizes);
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
            RtFin _e50 = rtFrame(metal::max(x_6, 1u) - 1u, y_4, u, accum, idBuf, accumLights, lightMix, st, _buffer_sizes);
            uint _e56 = u.w;
            RtFin _e60 = rtFrame(metal::min(x_6 + 1u, _e56 - 1u), y_4, u, accum, idBuf, accumLights, lightMix, st, _buffer_sizes);
            RtFin _e67 = rtFrame(x_6, metal::max(y_4, 1u) - 1u, u, accum, idBuf, accumLights, lightMix, st, _buffer_sizes);
            uint _e74 = u.h;
            RtFin _e78 = rtFrame(x_6, metal::min(y_4 + 1u, _e74 - 1u), u, accum, idBuf, accumLights, lightMix, st, _buffer_sizes);
            metal::float3 n_1 = (((_e50.c + _e60.c) + _e67.c) + _e78.c) * 0.25;
            metal::float3 _e83 = c;
            metal::float3 _e84 = c;
            float _e88 = st.sharpen;
            c = metal::clamp(_e83 + ((_e84 - n_1) * (_e88 * 1.5)), metal::float3(0.0), metal::float3(1.0));
        }
        metal::float3 _e98 = c;
        metal::float3 _e99 = rtGrade(_e98, x_6, y_4, u, st);
        c = _e99;
    }
    metal::float3 _e100 = c;
    float _e101 = rtCover(idx_4, op_3, u, idBuf, _buffer_sizes);
    return fsMainOutput { metal::float4(_e100, _e101) };
}
