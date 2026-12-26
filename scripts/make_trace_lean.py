#!/usr/bin/env python3
"""kernels/native/trace_rt.metal -> kernels/native/trace_lean.metal.

Geometry: indexed. `tris` and `norms` become value types whose operator[] rebuilds the web's
48 B/tri records (see the kernels' header) from shared vertex buffers, so every line that reads them is
unchanged. Bindings: leanPos b4 (packed float3 / vertex), leanNrm b5 (packed float3
per stored-normal vertex and per flat triangle), leanIdx b16 (uint / corner, triangles in their
original order), leanUV b18 (the web's half2 uv bits / vertex), leanParts b19 (uint4 / part range).
primitive_id, triId and the paintBuf index are the triangle's original index.

Paint: the paint blend runs only when u.backdrop.y bit 2 is set; the native route sets it only when
a paint buffer covering every triangle is bound, and otherwise binds a 16 B buffer the kernel never
reads. The intersector helpers mask backdrop.y to its filter bits (0 and 1).

Structure: one primitive structure over every triangle, or, with LEAN_INSTANCED defined ahead of
the source by the host, an instance structure over primitive structures of contiguous triangle
ranges; the triangle's original index is then the instance's user id (its first triangle) +
primitive_id. The LEAN_* macros carry both, so one generated file serves both builds.

Run after make_trace_rt.py: python3 scripts/make_trace_lean.py
"""
import pathlib, re, sys

root = pathlib.Path(__file__).resolve().parent.parent
PHOTO = "--photo" in sys.argv[1:]   # the photo form (scripts/make_photo.py)
src = (root / f"kernels/native/trace{'_photo' if PHOTO else ''}_rt.metal").read_text()
lines = src.split("\n")

def fail(msg):
    sys.exit(f"anchor moved: {msg}")

DEFS = r'''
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
'''

HIT_RECORD = r'''void rtHitRecord(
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
}'''

# filter bits: the rt helpers read the whole of backdrop.y
n = 0
for i, ln in enumerate(lines):
    if ln == "    uint bits = uint(u.backdrop.y);":
        lines[i] = "    uint bits = uint(u.backdrop.y) & 3u;"; n += 1
if n != 2:
    fail(f"{n} filter-bit reads, expected 2")

# paint gate: the `triId != 0xffffffff` test that guards the first paintBuf read
reads = [i for i, ln in enumerate(lines) if "paintBuf[" in ln]
if len(reads) != 3:
    fail(f"{len(reads)} paintBuf reads, expected 3")
j = reads[0]
while j > reads[0] - 6 and not re.fullmatch(r"\s*if \((_e\d+) != 4294967295u\) \{", lines[j]):
    j -= 1
m = re.fullmatch(r"(\s*)if \((_e\d+) != 4294967295u\) \{", lines[j])
if not m:
    fail("no triId guard above the paint read")
lines[j] = f"{m.group(1)}if ({m.group(2)} != 4294967295u && (uint(u.backdrop.y) & 4u) != 0u) {{"

# structure type, intersector tags and triangle ids through the LEAN_* macros
SUBS = [
    ("metal::raytracing::primitive_acceleration_structure", "LEAN_AS", 9),
    ("intersector<metal::raytracing::triangle_data>", "intersector<LEAN_TAGS>", 2),
    ("intersection_query<metal::raytracing::triangle_data>", "intersection_query<LEAN_TAGS>", 2),
    ("res.primitive_id", "LEAN_HIT_ID(res)", 2),
    ("q.get_candidate_primitive_id()", "LEAN_CAND_ID(q)", 2),
    ("q.get_committed_primitive_id()", "LEAN_COMMIT_ID(q)", 2),
]
for old, new, want in SUBS:
    got = sum(ln.count(old) for ln in lines)
    if got < want:
        fail(f"{got} of '{old}', expected at least {want}")
    lines = [ln.replace(old, new) for ln in lines]
n_id = 0
for i in range(len(lines) - 1, -1, -1):
    m = re.fullmatch(r"(\s*)(is|p)\.assume_geometry_type\(metal::raytracing::geometry_type::triangle\);", lines[i])
    if m:
        lines.insert(i + 1, f"{m.group(1)}LEAN_IDENTITY({m.group(2)});"); n_id += 1
if n_id != 4:
    fail(f"{n_id} assume_geometry_type lines, expected 4")
old_c = "// primitive_id is the index into tris/norms/paintBuf: the structure is built from `tris` in order."
if old_c not in lines:
    fail("no primitive_id comment")
lines[lines.index(old_c)] = "// The original triangle index (LEAN_HIT_ID) is the index into tris/norms/paintBuf."

# rtHitRecord, whole function
s = lines.index("void rtHitRecord(") if "void rtHitRecord(" in lines else fail("no rtHitRecord")
e = s
while lines[e] != "}":
    e += 1
lines[s:e + 1] = HIT_RECORD.split("\n")

# depth of field: the focal plane is square to the view axis, camFwd with its camUp component removed (and its camRight
# component once that is not ~0). A band of a tiled still shifts u.camFwd along camUp (an off-axis frustum), a camera
# shift along camUp and camRight, the lens along both; the live unshifted view's camFwd is already square to both.
# The source's camAxis() guards the camUp term too; here it is always removed, as every lean render before the shift.
n_ct = 0
entry_from = next(i for i, ln in enumerate(lines) if "kernel void " in ln)   # the photo's helpers keep camAxis as written
for i, ln in enumerate(lines[entry_from:], entry_from):
    m = re.fullmatch(r"(\s*metal::float3 _e\d+ = )camAxis\(u\);", ln)
    if m:
        lines[i] = f"{m.group(1)}lean_view_axis(u.camFwd, u.camUp, u.camRight);"; n_ct += 1
if n_ct != 2:
    fail(f"{n_ct} focal-plane lines, expected 2")
DEFS += r'''
// The view axis of a frustum whose forward vector was shifted along `up` (a tiled still's band) and `right`.
inline metal::float3 lean_view_axis(metal::float3 fwd, metal::float3 up, metal::float3 right) {
    metal::float3 f = fwd - metal::dot(fwd, up) * up;
    float a = metal::dot(f, right);
    if (metal::abs(a) > 0.00001) { f = f - a * right; }
    return metal::normalize(f);
}
'''

out = []
counts = {"params": 0, "entries": 0, "bodies": 0, "part": 0, "region": 0, "depth": 0}
traceEntry = False
aovEntry = False
part_re = re.compile(r"as_type<uint>\(tris\[(.+?) \* 3u\]\.w\)")
entry = False
for ln in lines:
    if ln == "struct _mslBufferSizes {":
        out.extend(DEFS.strip("\n").split("\n") + [""])
    # the part of a triangle the intersector reported
    ln, k = part_re.subn(r"(tris.g.range(\1).y & 1073741823u)", ln)
    counts["part"] += k
    mm = re.fullmatch(r"    device type_9 const& (tris|norms)(,?)", ln)
    if mm:
        out.append(f"    {'LeanTris' if mm.group(1) == 'tris' else 'LeanNorms'} {mm.group(1)}{mm.group(2)}")
        counts["params"] += 1
        continue
    if "kernel void " in ln:
        entry = True
        traceEntry = "kernel void trace(" in ln
        aovEntry = "kernel void aovMain(" in ln
    # Region render (Mac only): the trace entry offsets its column by regionBox.x and skips pixels past
    # regionBox.y (column end) or regionBox.z (row end). (0, ~0, ~0) traces every pixel, as before.
    if entry and traceEntry and ln == "  metal::uint3 gid [[thread_position_in_grid]]":
        out.append("  metal::uint3 gidIn [[thread_position_in_grid]]")
        out.append(", constant metal::uint4& regionBox [[buffer(21)]]"); counts["region"] += 1; continue
    if ln == ", device type_9 const& tris [[buffer(4)]]":
        out.append(", device metal::packed_float3 const* leanPos [[buffer(4)]]"); counts["entries"] += 1; continue
    if ln == ", device type_9 const& norms [[buffer(5)]]":
        out.extend([", device metal::packed_float3 const* leanNrm [[buffer(5)]]",
                    ", device uint const* leanIdx [[buffer(16)]]",
                    ", device uint const* leanUV [[buffer(18)]]",
                    ", device metal::uint4 const* leanParts [[buffer(19)]]"])
        counts["entries"] += 1; continue
    # Render passes (Mac only): aovMain carries the mean planar depth of its jittered first hits in the albedo
    # guide's w (0 when none hit); OIDN reads the guide's xyz only.
    mh = re.fullmatch(r"            Hit (_e\d+) = intersect\((_e\d+), (_e\d+), true, u, nodes, tris, norms, mats, partMats, volInfo, _buffer_sizes\);", ln)
    if mh and aovEntry and counts["depth"] == 1:
        out.append(ln)
        out.append(f"            if ({mh.group(1)}.t > 0.0) {{ aovDepthSum += {mh.group(1)}.t * metal::dot({mh.group(3)}, lean_view_axis(u.camFwd, u.camUp, u.camRight)); aovDepthN += 1.0; }}")
        counts["depth"] += 1; continue
    ma = re.fullmatch(r"    aovAlb\[idx_1\] = metal::float4\((_e\d+) \* 0\.125, 1\.0\);", ln)
    if ma:
        out.append(f"    aovAlb[idx_1] = metal::float4({ma.group(1)} * 0.125, aovDepthN > 0.0 ? aovDepthSum / aovDepthN : 0.0);")
        counts["depth"] += 1; continue
    if ln == "    uint idx_1 = (gy_1 * _e23) + gid_1.x;":
        out.append(ln)
        out.append("    float aovDepthSum = 0.0, aovDepthN = 0.0;")
        counts["depth"] += 1; continue
    out.append(ln)
    if entry and ln == ") {":
        out.append("    LeanGeom leanG = {leanPos, leanNrm, leanIdx, leanUV, leanParts};")
        out.append("    LeanTris tris = {leanG};")
        out.append("    LeanNorms norms = {leanG};")
        if traceEntry:
            out.append("    metal::uint3 gid = gidIn + metal::uint3(regionBox.x, 0u, 0u);")
            out.append("    if (gid.x >= regionBox.y || gid.y + naga_f2u32(u.rowOff) >= regionBox.z) { return; }")
            counts["region"] += 1
        counts["bodies"] += 1
        entry = False

# ---- analytic spheres (the Filigrana stones; RendreScene/Geometry/Filigrana.swift, LeanPack.spheres) ----
# The triangle structure and a bounding-box structure over the spheres travel together as `LeanScene nodes`; the
# entries keep binding the triangle structure as `nodes` (buffer 3) and add sphAS (24) and sphBuf (25). Every sphere
# test runs only with u.backdrop.y bit 3 set, which the host sets only when the scene holds a sphere.
SPH_DEFS = r'''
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
'''
SPH_FUNCS = r'''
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
'''
sc = {"defs": 0, "funcs": 0, "param": 0, "use": 0, "entry": 0, "hit": 0, "shadow": 0, "hits": 0, "bounce": 0}
o2 = []
inEntry = False
for ln in out:
    if ln == "struct _mslBufferSizes {":
        o2.extend(SPH_DEFS.strip("\n").split("\n") + [""]); sc["defs"] += 1
    if ln == "void rtClosestHit(":
        o2.extend(SPH_FUNCS.strip("\n").split("\n") + [""]); sc["funcs"] += 1
    if ln == "    LEAN_AS nodes,":
        o2.append("    LeanScene nodes,"); sc["param"] += 1; continue
    if "is.intersect(r, nodes)" in ln or "(r, nodes, p);" in ln:
        ln = ln.replace("is.intersect(r, nodes)", "is.intersect(r, nodes.tri)").replace("(r, nodes, p);", "(r, nodes.tri, p);"); sc["use"] += 1
    if ln == ", LEAN_AS nodes [[buffer(3)]]":
        o2.append(ln)
        o2.append(", metal::raytracing::primitive_acceleration_structure sphAS [[buffer(24)]]")
        o2.append(", device metal::float4 const* sphBuf [[buffer(25)]]"); sc["entry"] += 1; continue
    if "kernel void " in ln:
        inEntry = True
    elif inEntry and ln == "}":
        inEntry = False
    elif inEntry and ln == "    LeanNorms norms = {leanG};":
        o2.append(ln); o2.append("    LeanScene scn = {nodes, sphAS, sphBuf, 4294967295u};"); continue
    elif inEntry and re.search(r"\bnodes\b", ln) and "[[buffer(" not in ln:
        ln = re.sub(r"\bnodes\b", "scn", ln)
    m = re.fullmatch(r"(\s*)rtClosestHit\((\w+), (\w+), (\w+), (\w+), u, nodes, tris, norms, partMats\);", ln)
    if m:
        o2.append(ln)
        o2.append(f"{m.group(1)}rtSphereHit({m.group(2)}, {m.group(3)}, {m.group(4)}, {m.group(5)}, u, nodes, tris, partMats);"); sc["hit"] += 1; continue
    m = re.fullmatch(r"(\s*)rtShadowHit\((\w+), (\w+), maxT, out, u, nodes, tris, mats, partMats, volInfo, _buffer_sizes\);", ln)
    if m:
        o2.append(ln)
        o2.append(f"{m.group(1)}rtSphereShadow({m.group(2)}, {m.group(3)}, out, u, nodes, tris, partMats);"); sc["shadow"] += 1; continue
    if inEntry and ln == "    uint bStep = 1u;":
        o2.append(ln); o2.append("    uint sphHits = 0u;"); sc["hits"] += 1; continue
    m = re.fullmatch(r"(\s*)lastDelta = (_e\d+)\.delta;", ln)
    if m and inEntry:
        # a delta event on a sphere (a cage stone) spends no surface bounce, at most 12 per path (rendre.html trace)
        o2.append(ln)
        o2.append(f"{m.group(1)}if ({m.group(2)}.delta && sphHits < 12u && rtIsSphere(hh.triId, u, scn)) {{ bStep = 0u; sphHits = sphHits + 1u; }}")
        sc["bounce"] += 1; continue
    o2.append(ln)
if sc != {"defs": 1, "funcs": 1, "param": sc["param"], "use": 4, "entry": 2, "hit": 1, "shadow": 1, "hits": 1, "bounce": 1} or sc["param"] < 5:
    fail(f"spheres: {sc}")
out = o2

# ---- Filigrana opacity (spec 115 §3.2; rendre.html r420) ----
# Each path decides once (trace: per sample; aovMain: per jittered sample) whether it leaves the cage out (scn.filiFrom).
# Such a path's triangle candidates of a cage part are rejected (the opaque fast paths are skipped for it) and it sees no
# stone. Under u.backdrop.z > 0 its sample accumulates in the second block of accum (offset w·h) and of accumLights
# (offset nLights·w·h); each block counts its own samples in w, and a reset (spp 0) zeroes the other block's slot.
# idBuf likewise holds one block per class: each class writes the id of its own first sample (at spp 0 the class drawn,
# later whichever class's block still counts no sample). aovMain under u.backdrop.w 2 traces every path with the cage,
# under 3 every path without it (a split still's guides, one class at a time); below 1.5 each path decides as the trace.
oc = {"decide": 0, "aov": 0, "fast": 0, "admit": 0, "acc": 0, "clear": 0, "lidx": 0, "lclear": 0, "id": 0, "idLate": 0}
o3 = []
where = None
for ln in out:
    if "kernel void " in ln:
        where = "trace" if "kernel void trace(" in ln else ("aov" if "kernel void aovMain(" in ln else None)
    m = re.fullmatch(r"(\s*)if \(\(bits & 1u\) == 0u && u\.cutAxis < 0\.0\) \{", ln) or re.fullmatch(r"(\s*)if \(bits == 0u && u\.cutAxis < 0\.0\) \{", ln)
    if m:
        o3.append(ln[:-3] + " && nodes.filiFrom == 4294967295u) {"); oc["fast"] += 1; continue
    if "if (rtTriAdmits(ci, q.get_candidate_triangle_distance(), ro, rd, u, tris, partMats)) {" in ln:
        o3.append(ln.replace("partMats)) {", "partMats) && rtFiliKeeps(ci, nodes, tris)) {")); oc["admit"] += 1; continue
    if "if (!rtTriAdmits(ci, q.get_candidate_triangle_distance(), ro, rd, u, tris, partMats)) {" in ln:
        o3.append(ln.replace("partMats)) {", "partMats) || !rtFiliKeeps(ci, nodes, tris)) {")); oc["admit"] += 1; continue
    if where == "trace":
        if re.fullmatch(r"    ldSample = naga_f2u32\(metal::max\(_e\d+, 0\.0\)\);", ln):
            o3.append(ln)
            if PHOTO:   # accum's second block is the photo's share: the paths without the cage (ph.opt.y) stay in the first
                o3.append("    float filiOut = ph.opt.y;")
                o3.append("    scn.filiFrom = filiOut > 0.0 && metal::fract(float(ldHash(idx, 3857u) >> 8u) * 5.9604644775390625e-8 + float(ldSample) * 0.6180339887) < filiOut ? (uint(u.backdrop.y) >> 4u) : 4294967295u;")
                o3.append("    uint filiCls = 0u;")
            else:
                o3.append("    scn.filiFrom = rtFiliFrom(u, idx, ldSample);")
                o3.append("    uint filiCls = scn.filiFrom != 4294967295u ? u.w * u.h : 0u;")
            oc["decide"] += 1; continue
        m = re.fullmatch(r"(\s*)accum\[idx\] = metal::float4\((_e\d+), 1\.0\);", ln)
        if m:
            o3.append(f"{m.group(1)}accum[idx + filiCls] = metal::float4({m.group(2)}, 1.0);")
            o3.append(f"{m.group(1)}if (u.backdrop.z > 0.0) {{ accum[(idx + u.w * u.h) - filiCls] = metal::float4(0.0); }}"); oc["clear"] += 1; continue
        m = re.fullmatch(r"(\s*)idBuf\[idx\] = (_e\d+);", ln)
        if m:
            o3.append(f"{m.group(1)}idBuf[idx + filiCls] = {m.group(2)};"); oc["id"] += 1; continue
        m = re.fullmatch(r"(\s*)metal::float4 (_e\d+) = accum\[idx\];", ln)
        if m:
            o3.append(f"{m.group(1)}if (u.backdrop.z > 0.0 && accum[idx + filiCls].w < 0.5) {{ idBuf[idx + filiCls] = firstId; }}"); oc["idLate"] += 1
        if "accum[idx]" in ln:
            o3.append(ln.replace("accum[idx]", "accum[idx + filiCls]")); oc["acc"] += 1; continue
        m = re.fullmatch(r"(\s*)uint li2idx = \((_e\d+) \* WH\) \+ idx;", ln)
        if m and PHOTO:   # one block of light layers
            o3.append(ln); oc["lidx"] += 1; continue
        if m:
            o3.append(f"{m.group(1)}uint li2idx = (({m.group(2)} * WH) + idx) + (scn.filiFrom != 4294967295u ? nLights2_ * WH : 0u);"); oc["lidx"] += 1; continue
        m = re.fullmatch(r"(\s*)accumLights\[li2idx\] = metal::float4\((_e\d+), 1\.0\);", ln)
        if m:
            o3.append(ln)
            o3.append(f"{m.group(1)}if (u.backdrop.z > 0.0) {{ accumLights[scn.filiFrom != 4294967295u ? li2idx - nLights2_ * WH : li2idx + nLights2_ * WH] = metal::float4(0.0); }}")
            oc["lclear"] += 1; continue
    if where == "aov":
        m = re.fullmatch(r"(\s*)ldSample = (_e\d+);", ln)
        if m:
            o3.append(ln); o3.append(f"{m.group(1)}scn.filiFrom = rtFiliFrom(u, idx_1, {m.group(2)});")
            o3.append(f"{m.group(1)}if (u.backdrop.w > 1.5) {{ scn.filiFrom = u.backdrop.w > 2.5 ? (uint(u.backdrop.y) >> 4u) : 4294967295u; }}"); oc["aov"] += 1; continue
    o3.append(ln)
if oc != {"decide": 1, "aov": 1, "fast": 2, "admit": 2, "acc": 2, "clear": 1, "lidx": 1, "lclear": 1, "id": 1, "idLate": 1}:
    fail(f"opacity: {oc}")
out = o3

if counts["depth"] != 3 or counts["region"] != 2 or counts["entries"] != 4 or counts["bodies"] != 2 or counts["part"] != 4 or counts["params"] < 20:
    fail(counts)
if any(re.search(r"device type_9 const& (tris|norms)\b", ln) for ln in out):
    fail("a tris/norms buffer parameter is left")
dst = root / f"kernels/native/trace{'_photo' if PHOTO else ''}_lean.metal"
dst.write_text("\n".join(out))
print(f"wrote {dst.relative_to(root)}: {counts}")
