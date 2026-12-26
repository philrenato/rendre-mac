#!/usr/bin/env python3
"""kernels/msl/trace.metal -> kernels/native/trace_rt.metal.

The web BVH walks in intersect() and nearestShadowHit() become calls into Metal's intersector on a
primitive acceleration structure bound at the old `nodes` slot (buffer 3). Every function that passed
`nodes` along now passes the acceleration structure under the same name, so call sites are unchanged.
boxT keeps its buffer parameter and is no longer called. Every other line is copied unchanged.

Roughness and normal maps (MAPS) are spliced in by maps(); a label's glow by glow(), its screen look (pixels, stripes) by pixels().

Run after re-translating trace.metal: python3 scripts/make_trace_rt.py
"""
import pathlib, re, sys

root = pathlib.Path(__file__).resolve().parent.parent
PHOTO = "--photo" in sys.argv[1:]   # the photo form (scripts/make_photo.py)
src = (root / f"kernels/msl/trace{'_photo' if PHOTO else ''}.metal").read_text()
AS = "metal::raytracing::primitive_acceleration_structure"

HELPERS_HIT = r'''
// ---- Metal intersector in place of the web BVH (kernels/native only) ----
// u.backdrop.y carries filter bits written by the native render path; the web writes 0 there and
// the shader reads only backdrop.x. bit 0: some part is hidden (partMats bit 31). bit 1: some part
// is phantom or a field medium (the shadow walk skips both). With no bit set and the section cut
// off every triangle is an unconditional opaque hit, so the traversal never returns to the shader;
// otherwise triangles are forced non-opaque and each candidate is filtered by triHit's rules.
// primitive_id is the index into tris/norms/paintBuf: the structure is built from `tris` in order.
// Triangles are two-sided in both (triHit tests |det|, Metal culls nothing by default).
bool rtTriAdmits(
    uint ti,
    float t,
    metal::float3 ro,
    metal::float3 rd,
    constant U& u,
    device type_9 const& tris,
    device type_10 const& partMats
) {
    uint mp = as_type<uint>(tris[ti * 3u].w);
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
    device type_9 const& tris,
    device type_9 const& norms
) {
    metal::float4 a = tris[ti * 3u];
    metal::float4 b = tris[(ti * 3u) + 1u];
    metal::float4 c = tris[(ti * 3u) + 2u];
    float uu = bc.x;
    float vv = bc.y;
    metal::float3 e1_ = b.xyz - a.xyz;
    metal::float3 e2_ = c.xyz - a.xyz;
    metal::float4 n0_ = norms[ti * 3u];
    metal::float4 n1_ = norms[(ti * 3u) + 1u];
    metal::float4 n2_ = norms[(ti * 3u) + 2u];
    metal::float3 sn = metal::normalize(((n0_.xyz * ((1.0 - uu) - vv)) + (n1_.xyz * uu)) + (n2_.xyz * vv));
    metal::float3 gn = metal::normalize(metal::cross(e1_, e2_));
    if (metal::dot(gn, sn) < 0.0) {
        gn = -(gn);
    }
    h.t = t;
    h.n = sn;
    h.gn = gn;
    h.mp = as_type<uint>(a.w);
    h.triId = ti;
    h.bu = uu;
    h.bv = vv;
    h.carved = false;
}

// intersect()'s triangle pass: nearest admitted triangle with 1e-4 <= t <= tBest (tBest already
// holds the ground / volume-shell hit). Lowers tBest and rewrites h only on a triangle hit.
void rtClosestHit(
    metal::float3 ro,
    metal::float3 rd,
    thread float& tBest,
    thread Hit& h,
    constant U& u,
    ''' + AS + r''' nodes,
    device type_9 const& tris,
    device type_9 const& norms,
    device type_10 const& partMats
) {
    metal::raytracing::ray r(ro, rd, 0.0001, tBest);
    uint bits = uint(u.backdrop.y);
    if ((bits & 1u) == 0u && u.cutAxis < 0.0) {
        metal::raytracing::intersector<metal::raytracing::triangle_data> is;
        is.assume_geometry_type(metal::raytracing::geometry_type::triangle);
        is.accept_any_intersection(false);
        auto res = is.intersect(r, nodes);
        if (res.type == metal::raytracing::intersection_type::triangle) {
            tBest = res.distance;
            rtHitRecord(res.primitive_id, res.distance, res.triangle_barycentric_coord, h, tris, norms);
        }
        return;
    }
    metal::raytracing::intersection_params p;
    p.assume_geometry_type(metal::raytracing::geometry_type::triangle);
    p.force_opacity(metal::raytracing::forced_opacity::non_opaque);
    p.accept_any_intersection(false);
    metal::raytracing::intersection_query<metal::raytracing::triangle_data> q(r, nodes, p);
    while (q.next()) {
        uint ci = q.get_candidate_primitive_id();
        if (rtTriAdmits(ci, q.get_candidate_triangle_distance(), ro, rd, u, tris, partMats)) {
            q.commit_triangle_intersection();
        }
    }
    if (q.get_committed_intersection_type() == metal::raytracing::intersection_type::triangle) {
        float t = q.get_committed_distance();
        tBest = t;
        rtHitRecord(q.get_committed_primitive_id(), t, q.get_committed_triangle_barycentric_coord(), h, tris, norms);
    }
}

'''

HELPERS_SHADOW = r'''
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
    ''' + AS + r''' nodes,
    device type_9 const& tris,
    device type_9 const& mats,
    device type_10 const& partMats,
    constant VolInfo& volInfo,
    constant _mslBufferSizes& _buffer_sizes
) {
    metal::raytracing::ray r(ro, rd, 0.0001, maxT);
    uint bits = uint(u.backdrop.y);
    if (bits == 0u && u.cutAxis < 0.0) {
        metal::raytracing::intersector<metal::raytracing::triangle_data> is;
        is.assume_geometry_type(metal::raytracing::geometry_type::triangle);
        is.accept_any_intersection(false);
        auto res = is.intersect(r, nodes);
        if (res.type == metal::raytracing::intersection_type::triangle) {
            out.hit = true;
            out.t = res.distance;
            out.mp = as_type<uint>(tris[res.primitive_id * 3u].w);
        }
        return;
    }
    metal::raytracing::intersection_params p;
    p.assume_geometry_type(metal::raytracing::geometry_type::triangle);
    p.force_opacity(metal::raytracing::forced_opacity::non_opaque);
    p.accept_any_intersection(false);
    metal::raytracing::intersection_query<metal::raytracing::triangle_data> q(r, nodes, p);
    uint phantomSkips = 0u;
    uint fieldSkips = 0u;
    while (q.next()) {
        uint ci = q.get_candidate_primitive_id();
        if (!rtTriAdmits(ci, q.get_candidate_triangle_distance(), ro, rd, u, tris, partMats)) {
            continue;
        }
        uint mp = as_type<uint>(tris[ci * 3u].w);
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
        out.mp = as_type<uint>(tris[q.get_committed_primitive_id() * 3u].w);
    }
}

'''

MAPS = r"""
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
    device type_9 const& tris,
    device type_9 const& norms,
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
"""

def maps(src):
    # naga numbers its locals across the module, so the names these anchors use move whenever the WGSL grows: read
    # them from the source rather than writing them in
    def find(rx, what):
        m = re.search(rx, src)
        if not m: sys.exit(f"anchor moved (maps): {what}")
        return m.groups()
    nm = {}
    nm["GM"], = find(r"    (m_\d+)\.texMode = x6_\.w;\n", "getMat's texMode")
    nm["IM"], = find(r"int layer = naga_f2i32\((m_\d+)\.texLayer - 0\.5\);", "imageShade's material")
    nm["IP"], = find(r"metal::float2\((p_\d+)\.z, -\(p_\d+\.y\)\)", "imageShade's box point")
    nm["RM"], nm["EA"], nm["EB"] = find(r"        (m_\d+)\.base = (_e\d+) \* (_e\d+);\n    }\n", "resolvePatterns' image multiply")
    nm["HH"], nm["HP"], nm["RD"], nm["PR"] = find(r"Mat resolvePatterns\(\n    Mat m0_,\n    Hit (hh_\d+),\n    metal::float3 (hp_\d+),\n    metal::float3 (rd_\d+),\n    bool (primary_\d+),", "resolvePatterns' parameters")
    def N(t):
        for k_, v_ in nm.items(): t = t.replace("{" + k_ + "}", v_)
        return t
    def one(old, new):
        nonlocal src
        old, new = N(old), N(new)
        if src.count(old) != 1:
            sys.exit(f"anchor moved (maps): {old[:60]!r} x{src.count(old)}")
        src = src.replace(old, new)
    one("    float texMode;\n", "    float texMode;\n    float texRough;\n    float texNormal;\n    float texMetal;\n    float texAspect;\n")
    one("    {GM}.texMode = x6_.w;\n",
        "    float mapsF = metal::floor(x6_.w / 524288.0);\n"
        "    float mapsW = x6_.w - mapsF * 524288.0;\n"
        "    {GM}.texAspect = 1.0;\n"
        "    if (mapsF > 0.5) {\n"
        "        float aspS = metal::floor(x6_.z / 2048.0);\n"
        "        {GM}.texScale = aspS / 100.0;\n"
        "        {GM}.texAspect = metal::exp2((x6_.z - aspS * 2048.0 - 1024.0) / 128.0);\n"
        "    }\n"
        "    float mapsQ = metal::floor(mapsW / 8.0);\n"
        "    float mapsR = mapsW - mapsQ * 8.0;\n"
        "    {GM}.texMetal = metal::floor(mapsR / 4.0);\n"
        "    {GM}.texMode = mapsR - {GM}.texMetal * 4.0;\n"
        "    {GM}.texNormal = metal::floor(mapsQ / 256.0);\n"
        "    {GM}.texRough = mapsQ - {GM}.texNormal * 256.0;\n")
    for a, b in [("metal::float2({IP}.z, -({IP}.y))", "metal::float2({IP}.z / {IM}.texAspect, -({IP}.y))"),
                 ("metal::float2({IP}.x, {IP}.z)", "metal::float2({IP}.x / {IM}.texAspect, {IP}.z)"),
                 ("metal::float2({IP}.x, -({IP}.y))", "metal::float2({IP}.x / {IM}.texAspect, -({IP}.y))")]:
        one(a, b)
    # rtMapSample: imageShade on a given layer, after imageShade
    k = src.index("metal::float3 imageShade(\n")
    e = src.index("\n}\n", k) + 3
    body = src[k:e]
    clone = body.replace("metal::float3 imageShade(\n", "metal::float3 rtMapSample(\n", 1) \
                .replace("    float foot,\n", "    float foot,\n    int mapLayer,\n", 1) \
                .replace(N("    int layer = naga_f2i32({IM}.texLayer - 0.5);\n"), "    int layer = mapLayer;\n", 1)
    if clone.count("rtMapSample") != 1 or "mapLayer;" not in clone or "int mapLayer," not in clone:
        sys.exit("anchor moved (maps): imageShade clone")
    src = src[:e] + MAPS + "\n" + clone + src[e:]
    one("        {RM}.base = {EA} * {EB};\n    }\n",
        "        {RM}.base = {EA} * {EB};\n    }\n"
        "    if ({RM}.texRough > 0.5) {\n"
        "        float footR = {PR} ? (((({HH}.t * 2.0) * u.tanFov) / static_cast<float>(u.h)) / metal::max(metal::abs(metal::dot({HH}.n, {RD})), 0.25)) : 0.0;\n"
        "        metal::float3 rm = rtMapSample({RM}, {HH}, {HP}, footR, naga_f2i32({RM}.texRough - 0.5), u, tris, norms, matData, matSamp, _buffer_sizes);\n"
        "        {RM}.rough = {RM}.rough * rm.y;\n"
        "        if ({RM}.texMetal > 0.5) { {RM}.metallic = {RM}.metallic * rm.z; }\n"
        "    }\n")
    one("0.05))));\n                }\n            }\n",
        "0.05))));\n                }\n            }\n"
        "            if (m.texNormal > 0.5 && !(carved)) { n = rtNormalMap(m, hh, n, u, tris, norms, matData, matSamp); }\n")
    # matData through resolvePatterns (its signature and both calls) and both entry points (texture 22)
    k = src.index("Mat resolvePatterns(\n")
    tp = "    metal::texture2d_array<float, metal::access::sample> matTex,\n"
    j = src.index(tp, k)
    src = src[:j + len(tp)] + "    metal::texture2d_array<float, metal::access::sample> matData,\n" + src[j + len(tp):]
    n0 = src.count("resolvePatterns(")
    src, n = re.subn(r"(resolvePatterns\([^;]*?)matTex, matSamp", r"\1matTex, matData, matSamp", src)
    if n != 2: sys.exit(f"anchor moved (maps): resolvePatterns calls x{n}")
    entry = ", metal::texture2d_array<float, metal::access::sample> matTex [[texture(20)]]\n"
    if src.count(entry) != 2: sys.exit(f"anchor moved (maps): matTex entries x{src.count(entry)}")
    src = src.replace(entry, entry + ", metal::texture2d_array<float, metal::access::sample> matData [[texture(22)]]\n")
    return src

def glow(src):
    # a label's glow (the sixth record's last float, 0 in every file before it): the picture's color, scaled by that and the
    # label's coverage, is emitted by the surface it lies on
    rx = re.compile(r"(thread Mat& (m_\d+),.*?metal::float4 (r5_\d*) = decal\.rec\.inner\[[^\n]*\n.*?"
                    r"metal::float4 (_e\d+) = labelTexel\(r4_, uu_\d+, vv_\d+, decalTex, decalSamp\);\n\s*float (a_\d+) = _e\d+\.w \* r0_\.z;\n)", re.S)
    k = src.index("metal::float3 applyLabels(\n")
    m = rx.search(src, k)
    if not m: sys.exit("anchor moved (glow): applyLabels' picture sample")
    M, R5, TX, A = m.group(2), m.group(3), m.group(4), m.group(5)
    line = f"            if ({R5}.w > 0.0) {{ {M}.emis = {M}.emis + {TX}.xyz * ({A} * {R5}.w); }}\n"
    return src[:m.end()] + line + src[m.end():]

def pixels(src):
    # a label drawn as a screen: `r0.z` carries opacity + 2 * N (N texels across, 0 = smooth) and `r0.w` finish + 4 * stripe
    # tenths (both 0 in every file before them, so every old label reads back bit for bit). N snaps the picture to its texel
    # centers (nearest); the stripe is an RGB vertical-subpixel mask with a thin black matrix, scaled to nothing as a
    # texel shrinks under about a pixel on screen.
    k = src.index("metal::float3 applyLabels(\n")
    m = re.compile(r"(metal::float4 r0_ = decal\.rec\.inner\[[^\n]*\n)").search(src, k)
    if not m: sys.exit("anchor moved (pixels): r0 load")
    dec = ("            float lblN = metal::floor(r0_.z * 0.5);\n            r0_.z = r0_.z - 2.0 * lblN;\n"
           "            float lblS = metal::floor(r0_.w * 0.25);\n            r0_.w = r0_.w - 4.0 * lblS;\n")
    src = src[:m.end()] + dec + src[m.end():]
    t = re.compile(r"            metal::float4 (_e\d+) = labelTexel\(r4_, (uu_\d+), (vv_\d+), decalTex, decalSamp\);\n", re.S).search(src, k)
    if not t: sys.exit("anchor moved (pixels): picture sample")
    E, U, V = t.groups()
    body = (f"            float cellsV = lblN * r2_.w / metal::max(r1_.w, 1e-9);\n"
            f"            float texPx = 1.0e9;\n"
            f"            if (lblN > 0.5) {{ texPx = (r1_.w / lblN) / metal::max(hh_3.t * 2.0 * u.tanFov / static_cast<float>(u.h), 1e-9); }}\n"
            f"            float uuS = {U}, vvS = {V};\n"
            f"            if (lblN > 0.5) {{ uuS = (metal::floor({U} * lblN) + 0.5) / lblN; vvS = (metal::floor({V} * cellsV) + 0.5) / metal::max(cellsV, 1.0); }}\n"
            f"            metal::float4 {E} = labelTexel(r4_, uuS, vvS, decalTex, decalSamp);\n"
            f"            if (lblN > 0.5) {{ {E} = metal::mix(labelTexel(r4_, {U}, {V}, decalTex, decalSamp), {E}, metal::smoothstep(1.0, 2.5, texPx)); }}\n"
            f"            if (lblS > 0.5 && lblN > 0.5) {{\n"
            f"                float vis = (lblS * 0.1) * metal::smoothstep(1.5, 4.0, texPx);\n"
            f"                if (vis > 0.0) {{\n"
            f"                    float fx = {U} * lblN, fy = {V} * cellsV;\n"
            f"                    fx = fx - metal::floor(fx); fy = fy - metal::floor(fy);\n"
            f"                    float cx = fx * 3.0; float ci = metal::floor(cx); float lx = cx - ci;\n"
            f"                    float gx = metal::smoothstep(0.0, 0.14, lx) * (1.0 - metal::smoothstep(0.86, 1.0, lx));\n"
            f"                    float gy = metal::smoothstep(0.0, 0.1, fy) * (1.0 - metal::smoothstep(0.9, 1.0, fy));\n"
            f"                    metal::float3 sel = metal::float3(ci < 0.5 ? 1.0 : 0.0, (ci > 0.5 && ci < 1.5) ? 1.0 : 0.0, ci > 1.5 ? 1.0 : 0.0);\n"
            f"                    {E}.xyz = metal::mix(metal::float3(1.0), sel * (gx * gy * 3.4), vis) * {E}.xyz;\n"
            f"                }}\n"
            f"            }}\n")
    return src[:t.start()] + body + src[t.end():]

src = maps(src)
src = glow(src)
src = pixels(src)

lines = src.split("\n")
out = []
func = None
i = 0
replaced = {"intersect": False, "shadow": False, "params": 0, "entries": 0}
while i < len(lines):
    ln = lines[i]
    m = re.match(r"^[A-Za-z_][\w:<>, ]*\s+([A-Za-z_]\w*)\($", ln)
    if m:
        func = m.group(1)
        if func == "intersect":
            out.extend(HELPERS_HIT.strip("\n").split("\n") + [""])
        if func == "nearestShadowHit":
            out.extend(HELPERS_SHADOW.strip("\n").split("\n") + [""])
    if ln.startswith("kernel void "):
        func = ln.split()[2].split("(")[0]
    if ln == "#include <simd/simd.h>":
        out.append(ln); out.append("#include <metal_raytracing>"); i += 1; continue
    if ln == "    device type_9 const& nodes," and func != "boxT":
        out.append(f"    {AS} nodes,"); replaced["params"] += 1; i += 1; continue
    if ln == ", device type_9 const& nodes [[buffer(3)]]":
        out.append(f", {AS} nodes [[buffer(3)]]"); replaced["entries"] += 1; i += 1; continue
    if func == "intersect" and ln == "    if ((1 + (_buffer_sizes.size3 - 0 - 16) / 16) < 2u) {":
        # through the end of the BVH loop, which closes just before the h.t fix-up
        j = i
        while lines[j] != "    float _e116 = h_3.t;":
            j += 1
        out.append("    rtClosestHit(ro_8, rd_7, tBest_4, h_3, u, nodes, tris, norms, partMats);")
        replaced["intersect"] = True
        i = j; continue
    if func == "nearestShadowHit" and ln == "    metal::float3 inv_4 = metal::float3(1.0) / rd_8;":
        j = i
        while lines[j] != "    float _e208 = shellT;":
            j += 1
        out.append("    rtShadowHit(ro_9, rd_8, maxT, out, u, nodes, tris, mats, partMats, volInfo, _buffer_sizes);")
        replaced["shadow"] = True
        i = j; continue
    out.append(ln)
    i += 1

if not (replaced["intersect"] and replaced["shadow"] and replaced["entries"] == 2):
    sys.exit(f"anchor moved: {replaced}")
dst = root / f"kernels/native/trace{'_photo' if PHOTO else ''}_rt.metal"
dst.write_text("\n".join(out))
print(f"wrote {dst.relative_to(root)}: {replaced}")
