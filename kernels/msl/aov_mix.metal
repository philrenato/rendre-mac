// wgsl2msl binding map (source: aov_mix.wgsl)
//   @binding(0) p -> [[buffer(0)]]
//   @binding(1) acc -> [[buffer(1)]]
//   @binding(2) accL -> [[buffer(2)]]
//   @binding(3) mixL -> [[buffer(3)]]
//   @binding(4) outC -> [[buffer(4)]]
//   _mslBufferSizes.size1 = byte size of acc ([[buffer(30)]])
//   _mslBufferSizes.size2 = byte size of accL ([[buffer(30)]])
//   _mslBufferSizes.size3 = byte size of mixL ([[buffer(30)]])
//   _mslBufferSizes.size4 = byte size of outC ([[buffer(30)]])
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

struct P {
    uint w;
    uint h;
    uint nl;
    uint cls;
    float inv;
    float split;
    float p2_;
    float p3_;
};
typedef metal::float4 type_3[1];

struct main_Input {
};
[[max_total_threads_per_threadgroup(64)]] kernel void main_(
  metal::uint3 g [[thread_position_in_grid]]
, constant P& p [[buffer(0)]]
, device type_3 const& acc [[buffer(1)]]
, device type_3 const& accL [[buffer(2)]]
, device type_3 const& mixL [[buffer(3)]]
, device type_3& outC [[buffer(4)]]
, constant _mslBufferSizes& _buffer_sizes [[buffer(30)]]
) {
    uint k = {};
    bool local = {};
    metal::float3 c = {};
    uint l = 0u;
    uint _e3 = p.w;
    uint _e6 = p.h;
    uint n = _e3 * _e6;
    uint i = g.x;
    if (i >= n) {
        return;
    }
    uint _e12 = p.cls;
    k = _e12;
    float _e16 = p.split;
    if (_e16 > 0.5) {
        uint _e22 = k;
        float _e27 = acc[(_e22 * n) + i].w;
        local = _e27 < 0.5;
    } else {
        local = false;
    }
    bool _e31 = local;
    if (_e31) {
        uint _e33 = k;
        k = 1u - _e33;
    }
    uint _e36 = k;
    metal::float4 a = acc[(_e36 * n) + i];
    float _e44 = p.inv;
    float _e52 = p.split;
    c = a.xyz * ((_e52 > 0.5) ? (1.0 / metal::max(a.w, 1.0)) : _e44);
    uint2 loop_bound = uint2(4294967295u);
    bool loop_init = true;
    while(true) {
        if (metal::all(loop_bound == uint2(0u))) { break; }
        loop_bound -= uint2(loop_bound.y == 0u, 1u);
        if (!loop_init) {
            uint _e102 = l;
            l = _e102 + 1u;
        }
        loop_init = false;
        uint _e60 = l;
        uint _e63 = p.nl;
        if (_e60 < _e63) {
        } else {
            break;
        }
        {
            uint _e66 = k;
            uint _e69 = p.nl;
            uint _e71 = l;
            metal::float4 q = accL[(((_e66 * _e69) + _e71) * n) + i];
            metal::float3 _e77 = c;
            float _e81 = p.inv;
            float _e89 = p.split;
            uint _e95 = l;
            metal::float4 _e97 = mixL[_e95];
            c = _e77 + ((q.xyz * ((_e89 > 0.5) ? (1.0 / metal::max(q.w, 1.0)) : _e81)) * _e97.xyz);
        }
    }
    metal::float3 _e106 = c;
    outC[i] = metal::float4(metal::max(_e106, metal::float3(0.0)), 1.0);
    return;
}
