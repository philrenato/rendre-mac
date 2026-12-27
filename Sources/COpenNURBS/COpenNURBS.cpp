#include "opennurbs_public.h"
#include "COpenNURBS.h"

#include <cmath>
#include <cstdio>
#include <cstring>
#include <memory>
#include <set>
#include <string>
#include <unordered_map>
#include <vector>

namespace {

struct Part {
    std::string name;
    std::string layer;
    std::string srcName;
    cn_source src{};
    std::vector<float> pos;
    std::vector<uint32_t> idx;
    std::vector<float> nrm;   /* 9 per triangle */
    std::string mirror;       /* the Brep form as centina/exact_entry.mjs reads it; empty without one */
    std::string rid;          /* cn_part_id */
    std::string layerPath;    /* cn_part_layer_path */
};

struct Key {
    int64_t x, y, z;
    bool operator==(const Key &o) const { return x == o.x && y == o.y && z == o.z; }
};
struct KeyHash {
    size_t operator()(const Key &k) const {
        uint64_t h = (uint64_t)k.x * 0x9E3779B97F4A7C15ull;
        h ^= (uint64_t)k.y + 0x7F4A7C159E3779B9ull + (h << 6) + (h >> 2);
        h ^= (uint64_t)k.z + 0x94D049BB133111EBull + (h << 6) + (h >> 2);
        return (size_t)h;
    }
};

std::string utf8(const ON_wString &w) {
    ON_String s(w);
    return std::string(s.Array() ? s.Array() : "", (size_t)s.Length());
}

/* Appends the cached render meshes of one geometry object. `meshable` = a Brep, Extrusion or
   SubD, which is counted as unmeshed when nothing is appended. */
enum class Kind { mesh, meshable, other };

Kind collect(const ON_Geometry *g, std::vector<const ON_Mesh *> &out) {
    if (auto m = ON_Mesh::Cast(g)) { out.push_back(m); return Kind::mesh; }
    if (auto b = ON_Brep::Cast(g)) {
        ON_SimpleArray<const ON_Mesh *> ms;
        b->GetMesh(ON::render_mesh, ms);
        for (int i = 0; i < ms.Count(); i++) if (ms[i]) out.push_back(ms[i]);
        return Kind::meshable;
    }
    if (auto e = ON_Extrusion::Cast(g)) {
        const ON_Mesh *m = e->m_mesh_cache.Mesh(ON::render_mesh);
        if (!m) m = e->m_mesh_cache.Mesh(ON_MeshCache::AnyMeshId);
        if (m) out.push_back(m);
        return Kind::meshable;
    }
    /* Public openNURBS has no SubD limit-surface evaluator (ON_SubDMesh::ToMesh is not in the
       library) and a .3dm stores no SubD render mesh, so a SubD counts as unmeshed. */
    if (ON_SubD::Cast(g)) return Kind::meshable;
    return Kind::other;
}

/* `xf` places the mesh (a block instance's composed transform); a mirroring one reverses the winding. */
bool weld(const std::vector<const ON_Mesh *> &ms, Part &p, const ON_Xform &xf = ON_Xform::IdentityTransformation) {
    const bool flip = xf.Determinant() < 0;
    double lo[3] = {1e30, 1e30, 1e30}, hi[3] = {-1e30, -1e30, -1e30};
    for (auto m : ms)
        for (int v = 0; v < m->VertexCount(); v++) {
            ON_3dPoint q = xf * ON_3dPoint(m->Vertex(v));
            for (int a = 0; a < 3; a++) { lo[a] = std::fmin(lo[a], q[a]); hi[a] = std::fmax(hi[a], q[a]); }
        }
    double diag = std::sqrt((hi[0] - lo[0]) * (hi[0] - lo[0]) + (hi[1] - lo[1]) * (hi[1] - lo[1]) +
                            (hi[2] - lo[2]) * (hi[2] - lo[2]));
    if (!(diag > 0)) diag = 1;
    const double eps = std::fmax(diag * 1e-6, 1e-7);
    std::unordered_map<Key, uint32_t, KeyHash> map;
    std::vector<uint32_t> remap;
    for (auto m : ms) {
        const int nv = m->VertexCount();
        remap.assign((size_t)nv, 0);
        for (int v = 0; v < nv; v++) {
            ON_3dPoint q = xf * ON_3dPoint(m->Vertex(v));
            Key k{(int64_t)std::floor(q.x / eps + 0.5), (int64_t)std::floor(q.y / eps + 0.5),
                  (int64_t)std::floor(q.z / eps + 0.5)};
            auto it = map.find(k);
            uint32_t gi;
            if (it == map.end()) {
                gi = (uint32_t)(p.pos.size() / 3);
                p.pos.push_back((float)q.x); p.pos.push_back((float)q.z); p.pos.push_back((float)-q.y);
                map.emplace(k, gi);
            } else gi = it->second;
            remap[(size_t)v] = gi;
        }
        for (int f = 0; f < m->FaceCount(); f++) {
            const int *vi = m->m_F[f].vi;
            if (vi[0] < 0 || vi[1] < 0 || vi[2] < 0 || vi[3] < 0 ||
                vi[0] >= nv || vi[1] >= nv || vi[2] >= nv || vi[3] >= nv) continue;
            auto tri = [&](int a, int b, int c) {
                p.idx.push_back(remap[vi[a]]); p.idx.push_back(remap[vi[flip ? c : b]]); p.idx.push_back(remap[vi[flip ? b : c]]);
            };
            tri(0, 1, 2);
            if (vi[2] != vi[3]) tri(0, 2, 3);
        }
    }
    return !p.idx.empty();
}

/* The web's smartNormals over the welded mesh: per corner, the mean of the unit face normals around
   the vertex that lie within 42 degrees of this face's. A zero-area face has a zero normal, agrees
   with no face, and gets zero corner normals, as the web's does. Computed on the Y-up positions:
   the axis swap is a rotation, which the construction commutes with. */
void smartNormals(Part &p) {
    const size_t nF = p.idx.size() / 3, nV = p.pos.size() / 3;
    std::vector<float> fn(nF * 3);
    std::vector<uint32_t> start(nV + 1, 0), adj(nF * 3);
    for (size_t i = 0; i < nF; i++) {
        const float *A = &p.pos[p.idx[i * 3] * 3], *B = &p.pos[p.idx[i * 3 + 1] * 3], *C = &p.pos[p.idx[i * 3 + 2] * 3];
        double ux = B[0] - A[0], uy = B[1] - A[1], uz = B[2] - A[2], vx = C[0] - A[0], vy = C[1] - A[1], vz = C[2] - A[2];
        double nx = uy * vz - uz * vy, ny = uz * vx - ux * vz, nz = ux * vy - uy * vx;
        double l = std::sqrt(nx * nx + ny * ny + nz * nz);
        if (!(l > 0)) l = 1;
        fn[i * 3] = (float)(nx / l); fn[i * 3 + 1] = (float)(ny / l); fn[i * 3 + 2] = (float)(nz / l);
        for (int v = 0; v < 3; v++) start[p.idx[i * 3 + v] + 1]++;
    }
    for (size_t v = 0; v < nV; v++) start[v + 1] += start[v];
    std::vector<uint32_t> fill(start.begin(), start.end() - 1);
    for (size_t i = 0; i < nF; i++) for (int v = 0; v < 3; v++) adj[fill[p.idx[i * 3 + v]]++] = (uint32_t)i;
    const double COS = std::cos(42.0 * M_PI / 180.0);
    p.nrm.assign(nF * 9, 0.f);
    for (size_t i = 0; i < nF; i++) {
        const double fx = fn[i * 3], fy = fn[i * 3 + 1], fz = fn[i * 3 + 2];
        for (int v = 0; v < 3; v++) {
            const uint32_t vi = p.idx[i * 3 + v];
            double nx = 0, ny = 0, nz = 0;
            for (uint32_t k = start[vi]; k < start[vi + 1]; k++) {
                const float *g = &fn[adj[k] * 3];
                if (fx * g[0] + fy * g[1] + fz * g[2] >= COS) { nx += g[0]; ny += g[1]; nz += g[2]; }
            }
            double l = std::sqrt(nx * nx + ny * ny + nz * nz);
            if (!(l > 0)) l = 1;
            float *o = &p.nrm[i * 9 + v * 3];
            o[0] = (float)(nx / l); o[1] = (float)(ny / l); o[2] = (float)(nz / l);
        }
    }
}

/* centina/exact_entry.mjs's Brep mirror: what rhino3dm exposes of an ON_Brep, through the same
   openNURBS calls its bindings make (vertex points; ON_Curve::NurbsCurve of each edge; GetNurbForm
   of each face's SurfaceOf; m_bRev; the face's loops and their trims in m_li / m_ti order with
   m_ei, m_bRev3d and m_vi; IsValid with its log), so the cutter makes the same exchange body from
   either edition's reader. Doubles print round-trip (%.17g); a non-finite one is null. */
void jnum(std::string &o, double d) {
    if (!std::isfinite(d)) { o += "null"; return; }
    char b[32];
    std::snprintf(b, sizeof b, "%.17g", d);
    o += b;
}
void jstr(std::string &o, const std::string &s) {
    o += '"';
    for (unsigned char c : s) {
        if (c == '"' || c == '\\') { o += '\\'; o += (char)c; }
        else if (c < 0x20) { char b[8]; std::snprintf(b, sizeof b, "\\u%04x", c); o += b; }
        else o += (char)c;
    }
    o += '"';
}
void jcv(std::string &o, const ON_4dPoint &p) {
    jnum(o, p.x); o += ','; jnum(o, p.y); o += ','; jnum(o, p.z); o += ','; jnum(o, p.w);
}

std::string mirrorOf(const ON_Brep &b, double tol) {
    std::string o;
    o.reserve(4096);
    ON_wString logText;
    ON_TextLog log(logText);
    const bool valid = b.IsValid(&log);
    std::string first;
    if (!valid) {
        std::string all = utf8(logText);
        size_t i = 0;
        while (i < all.size()) {
            size_t j = all.find('\n', i);
            if (j == std::string::npos) j = all.size();
            size_t a = all.find_first_not_of(" \t\r", i);
            if (a != std::string::npos && a < j) {
                size_t z = all.find_last_not_of(" \t\r", j - 1);
                first = all.substr(a, z - a + 1);
                break;
            }
            i = j + 1;
        }
    }
    o += "{\"tol\":"; jnum(o, tol);
    o += ",\"valid\":"; o += valid ? "true" : "false";
    o += ",\"log\":"; jstr(o, first);
    o += ",\"V\":[";
    for (int i = 0; i < b.m_V.Count(); i++) {
        if (i) o += ',';
        const ON_3dPoint &p = b.m_V[i].point;
        o += '['; jnum(o, p.x); o += ','; jnum(o, p.y); o += ','; jnum(o, p.z); o += ']';
    }
    o += "],\"E\":[";
    for (int i = 0; i < b.m_E.Count(); i++) {
        if (i) o += ',';
        ON_NurbsCurve *nc = b.m_E[i].NurbsCurve();
        if (!nc) { o += "null"; continue; }
        o += "{\"deg\":" + std::to_string(nc->Degree()) + ",\"k\":[";
        for (int k = 0; k < nc->KnotCount(); k++) { if (k) o += ','; jnum(o, nc->Knot(k)); }
        o += "],\"cv\":[";
        for (int k = 0; k < nc->CVCount(); k++) { if (k) o += ','; ON_4dPoint p; nc->GetCV(k, p); jcv(o, p); }
        o += "]}";
        delete nc;
    }
    o += "],\"F\":[";
    for (int fi = 0; fi < b.m_F.Count(); fi++) {
        const ON_BrepFace &f = b.m_F[fi];
        if (fi) o += ',';
        o += "{\"rev\":"; o += f.m_bRev ? "true" : "false";
        o += ",\"s\":";
        const ON_Surface *srf = f.SurfaceOf();
        ON_NurbsSurface ns;
        if (srf && srf->GetNurbForm(ns, 0.0)) {
            o += "{\"ou\":" + std::to_string(ns.Order(0)) + ",\"ov\":" + std::to_string(ns.Order(1)) + ",\"ku\":[";
            for (int k = 0; k < ns.KnotCount(0); k++) { if (k) o += ','; jnum(o, ns.Knot(0, k)); }
            o += "],\"kv\":[";
            for (int k = 0; k < ns.KnotCount(1); k++) { if (k) o += ','; jnum(o, ns.Knot(1, k)); }
            o += "],\"nu\":" + std::to_string(ns.CVCount(0)) + ",\"nv\":" + std::to_string(ns.CVCount(1)) + ",\"cv\":[";
            bool comma = false;
            for (int i = 0; i < ns.CVCount(0); i++) for (int j = 0; j < ns.CVCount(1); j++) {
                if (comma) o += ',';
                comma = true;
                ON_4dPoint p; ns.GetCV(i, j, p); jcv(o, p);
            }
            o += "]}";
        } else o += "null";
        o += ",\"L\":[";
        bool lc = false;
        for (int li = 0; li < f.m_li.Count(); li++) {
            const ON_BrepLoop *l = b.Loop(f.m_li[li]);
            if (lc) o += ',';
            lc = true;
            if (!l) { o += "null"; continue; }
            static const char *types[] = {"unknown", "outer", "inner", "slit", "curveonsurface", "pointonsurface"};
            const int ty = (int)l->m_type;
            o += "{\"type\":\""; o += (ty >= 0 && ty <= 5) ? types[ty] : "unknown"; o += "\",\"T\":[";
            bool tc = false;
            for (int ti = 0; ti < l->m_ti.Count(); ti++) {
                const ON_BrepTrim *t = b.Trim(l->m_ti[ti]);
                if (tc) o += ',';
                tc = true;
                if (!t) { o += "null"; continue; }
                o += "{\"e\":" + std::to_string(t->m_ei) + ",\"r\":" + (t->m_bRev3d ? "true" : "false") +
                     ",\"a\":" + std::to_string(t->m_vi[0]) + ",\"b\":" + std::to_string(t->m_vi[1]) + "}";
            }
            o += "]}";
        }
        o += "]}";
    }
    o += "]}";
    return o;
}

/* The Brep form the exact path cuts, as rhino3dm's read3dm takes it: a Brep as is, an Extrusion's
   BrepForm, a surface's one-face Brep (ON_Brep::Create, as Brep.createFromSurface). Owned when made. */
const ON_Brep *brepForm(const ON_Geometry *g, std::unique_ptr<ON_Brep> &own) {
    if (auto b = ON_Brep::Cast(g)) return b;
    if (auto e = ON_Extrusion::Cast(g)) { own.reset(e->BrepForm()); return own.get(); }
    if (auto s = ON_Surface::Cast(g)) {
        ON_Surface *dup = s->DuplicateSurface();
        auto *b = ON_Brep::New();
        if (!dup || !b->Create(dup)) { delete dup; delete b; return nullptr; }
        own.reset(b);
        return b;
    }
    return nullptr;
}

/* The attributes' material source, then their color source (cn_source). "By layer" means matL and L: the piece's own layer,
   or the holding block's when the piece is drawn by parent. */
void readSource(const ONX_Model &model, const ON_3dmObjectAttributes *at, const ON_Layer *matL, const ON_Layer *L, Part &p) {
    if (!at) return;
    const bool own = at->MaterialSource() == ON::material_from_object;
    const int mi = own ? at->m_material_index : (matL ? matL->RenderMaterialIndex() : -1);
    const ON_Material *m = mi >= 0 ? ON_Material::FromModelComponentRef(model.MaterialFromIndex(mi), nullptr) : nullptr;
    if (m && m->Index() >= 0) {
        p.src.from = own ? 4 : 3;
        p.srcName = utf8(m->Name());
        if (m->IsPhysicallyBased()) {
            auto pb = m->PhysicallyBased();
            ON_4fColor c = pb->BaseColor();
            p.src.linear = 1;
            p.src.base[0] = c.Red(); p.src.base[1] = c.Green(); p.src.base[2] = c.Blue();
            p.src.metallic = (float)pb->Metallic(); p.src.rough = (float)pb->Roughness(); p.src.trans = (float)(1 - pb->Opacity());
        } else {
            ON_Color c = m->Diffuse();
            p.src.base[0] = c.Red() / 255.f; p.src.base[1] = c.Green() / 255.f; p.src.base[2] = c.Blue() / 255.f;
            double r = 1 - m->Shine() / ON_Material::MaxShine;
            p.src.metallic = 0; p.src.rough = (float)std::fmin(1.0, std::fmax(0.02, r)); p.src.trans = (float)m->Transparency();
        }
        return;
    }
    ON_Color c;
    if (at->ColorSource() == ON::color_from_object) { c = at->m_color; p.src.from = 2; }
    else if (L) {
        c = L->Color();
        if (c.Red() == 0 && c.Green() == 0 && c.Blue() == 0) return;
        p.src.from = 1; p.srcName = utf8(L->Name());
    } else return;
    p.src.color_only = 1;
    p.src.base[0] = c.Red() / 255.f; p.src.base[1] = c.Green() / 255.f; p.src.base[2] = c.Blue() / 255.f;
    p.src.metallic = 0; p.src.rough = 0.5f; p.src.trans = 0;
}

/* cn_part_id: the user text "rendre.rid" trimmed of ASCII whitespace when it holds 1..64 bytes, else the object's id;
   "" for a nil id. ASCII lower case. */
std::string partId(const ON_3dmObjectAttributes *at) {
    if (!at) return std::string();
    std::string id;
    ON_wString text;
    if (at->GetUserString(L"rendre.rid", text)) {
        std::string t = utf8(text);
        size_t a = 0, b = t.size();
        auto ws = [](char c) { return c == ' ' || c == '\t' || c == '\n' || c == '\r' || c == '\f' || c == '\v'; };
        while (a < b && ws(t[a])) a++;
        while (b > a && ws(t[b - 1])) b--;
        if (b > a && b - a <= 64) id = t.substr(a, b - a);
    }
    if (id.empty() && !(at->m_uuid == ON_nil_uuid)) {
        char buf[37] = {0};
        ON_UuidToString(at->m_uuid, buf);
        id = buf;
    }
    for (auto &c : id) if (c >= 'A' && c <= 'Z') c = (char)(c - 'A' + 'a');
    return id;
}

/* cn_part_layer_path: the layer's full path, "Parent::Child", walked up its parents (a cycle or more than 64 levels
   stops the walk where it is). */
std::string layerPath(const ONX_Model &model, const ON_Layer *L) {
    if (!L) return std::string();
    std::string path = utf8(L->Name());
    ON_UUID up = L->ParentLayerId();
    std::vector<ON_UUID> seen{L->Id()};
    for (int depth = 0; depth < 64 && !(up == ON_nil_uuid); depth++) {
        bool loop = false;
        for (auto &u : seen) if (u == up) loop = true;
        if (loop) break;
        const ON_Layer *P = ON_Layer::FromModelComponentRef(model.LayerFromId(up), nullptr);
        if (!P) break;
        path = utf8(P->Name()) + "::" + path;
        seen.push_back(up);
        up = P->ParentLayerId();
    }
    return path;
}

double unitMM(ON::LengthUnitSystem u) {
    switch (u) {
        case ON::LengthUnitSystem::Microns: return 0.001;
        case ON::LengthUnitSystem::Millimeters: return 1;
        case ON::LengthUnitSystem::Centimeters: return 10;
        case ON::LengthUnitSystem::Meters: return 1000;
        case ON::LengthUnitSystem::Inches: return 25.4;
        case ON::LengthUnitSystem::Feet: return 304.8;
        default: return 0;
    }
}

} // namespace

struct cn_file {
    std::vector<Part> parts;
    cn_counts counts{};
};

namespace {

std::string idKey(const ON_UUID &u) {
    char buf[37] = {0};
    ON_UuidToString(u, buf);
    return buf;
}

/* A block instance's attributes as its member inherits them: a member drawn "by parent" takes the instance's
   color and material source, and with them the layer that "by layer" means. */
struct Look {
    ON_3dmObjectAttributes at;
    int colorLayer = -1, matLayer = -1;
};
Look inherit(const ON_3dmObjectAttributes *member, const Look *parent) {
    Look k;
    if (member) { k.at = *member; k.colorLayer = k.matLayer = member->m_layer_index; }
    if (!parent) return k;
    if (!member || member->ColorSource() == ON::color_from_parent) {
        k.at.SetColorSource(parent->at.ColorSource());
        k.at.m_color = parent->at.m_color;
        k.colorLayer = parent->colorLayer;
    }
    if (!member || member->MaterialSource() == ON::material_from_parent) {
        k.at.SetMaterialSource(parent->at.MaterialSource());
        k.at.m_material_index = parent->at.m_material_index;
        k.matLayer = parent->matLayer;
    }
    return k;
}

/* The top-level instance a part came from: its id, and the running part number within it. */
struct Occurrence {
    std::string topId;
    int seq = 0;
};

struct Reader {
    const ONX_Model &model;
    cn_file *f;
    int32_t flags;
    double tolerance;
    std::set<std::string> members;
    std::unordered_map<std::string, int> layerUsed;
    std::unordered_map<std::string, int> blockUsed;

    /* One geometry object placed by `xf`. `blockName` is the instance's or definition's name, which names a member that has none. */
    const ON_Layer *layerAt(int i) const {
        return i >= 0 ? ON_Layer::FromModelComponentRef(model.LayerFromIndex(i), nullptr) : nullptr;
    }
    void emit(const ON_Geometry *g, const ON_3dmObjectAttributes *at, const ON_Xform &xf, const std::string &blockName,
              int index, Occurrence *occ, const Look *look = nullptr) {
        f->counts.objects++;
        std::string name = at ? utf8(at->Name()) : std::string();
        const ON_Layer *L = layerAt(at ? at->m_layer_index : -1);
        if (occ) {
            const std::string base = name.empty() ? blockName : name;
            if (!base.empty()) {
                int n = ++blockUsed[base];
                name = n > 1 ? base + " " + std::to_string(n) : base;
            }
        }
        if (name.empty() && L) {
            std::string ln = utf8(L->Name());
            if (!ln.empty()) {
                int n = ++layerUsed[ln];
                name = n > 1 ? ln + " " + std::to_string(n) : ln;
            }
        }
        if (name.empty()) name = "object " + std::to_string(index + 1);

        std::string mirror;
        if (flags & CN_EXACT) {
            std::unique_ptr<ON_Brep> own;
            if (const ON_Brep *b = brepForm(g, own)) {
                if (occ) {
                    std::unique_ptr<ON_Brep> moved(own ? own.release() : b->Duplicate());
                    if (moved && moved->Transform(xf)) {
                        if (xf.Determinant() < 0) moved->Flip();
                        mirror = mirrorOf(*moved, tolerance);
                    }
                } else mirror = mirrorOf(*b, tolerance);
            }
        }
        std::vector<const ON_Mesh *> ms;
        Kind k = collect(g, ms);
        if (k == Kind::other && mirror.empty()) { f->counts.skipped++; return; }
        if (ms.empty() && mirror.empty()) { f->counts.unmeshed++; return; }
        Part p;
        p.name = name;
        p.mirror = std::move(mirror);
        p.rid = occ ? occurrenceId(*occ) : partId(at);
        if (L) { p.layer = utf8(L->Name()); p.layerPath = layerPath(model, L); }
        readSource(model, at, look ? layerAt(look->matLayer) : L, look ? layerAt(look->colorLayer) : L, p);
        if (!ms.empty() && weld(ms, p, xf)) {
            smartNormals(p);
            f->counts.triangles += (int64_t)(p.idx.size() / 3);
            f->parts.push_back(std::move(p));
        } else if (!p.mirror.empty()) {
            p.pos.clear(); p.idx.clear();
            f->parts.push_back(std::move(p));
        } else if (k == Kind::meshable) f->counts.unmeshed++;
    }

    /* The id of the nth part of a top-level instance: its own id, then "<id>.<n>" (kept within 64 bytes). */
    static std::string occurrenceId(Occurrence &o) {
        const int n = o.seq++;
        if (o.topId.empty() || n == 0) return o.topId;
        std::string s = o.topId + "." + std::to_string(n);
        return s.size() <= 64 ? s : std::string();
    }

    /* The renderer's own limits (glTF import has the same two), and a ceiling on members visited, drawn or not. */
    static constexpr size_t kMaxParts = 1u << 20;
    static constexpr int64_t kMaxTriangles = INT32_MAX / 48, kMaxPlaced = 1 << 22;
    int64_t placed = 0;
    bool tooMany = false;

    /* A block instance: each member of its definition placed by `outer` * the instance's transform, nested instances composed. */
    void expand(const ON_InstanceRef &ref, const ON_Xform &outer, const ON_3dmObjectAttributes *instAt,
                const Look &inherited, Occurrence &occ, int depth) {
        if (depth > 32) { f->counts.skipped++; return; }
        if (tooMany) return;
        const ON_InstanceDefinition *def = ON_InstanceDefinition::Cast(
            model.ComponentFromId(ON_ModelComponent::Type::InstanceDefinition, ref.m_instance_definition_uuid).ModelComponent());
        if (!def) { f->counts.skipped++; return; }
        const ON_Xform total = outer * ref.m_xform;
        std::string block = instAt ? utf8(instAt->Name()) : std::string();
        if (block.empty()) block = utf8(def->Name());
        const ON_SimpleArray<ON_UUID> &ids = def->InstanceGeometryIdList();
        for (int i = 0; i < ids.Count(); i++) {
            // definitions that hold each other twice double at every level: a small file could ask for billions of parts
            if (++placed > kMaxPlaced || f->parts.size() > kMaxParts || f->counts.triangles > kMaxTriangles) tooMany = true;
            if (tooMany) return;
            auto mgc = ON_ModelGeometryComponent::Cast(model.ModelGeometryFromId(ids[i]).ModelComponent());
            const ON_Geometry *g = mgc ? mgc->Geometry(nullptr) : nullptr;
            if (!g) continue;
            const ON_3dmObjectAttributes *mat = mgc->Attributes(nullptr);
            const Look eff = inherit(mat, &inherited);
            if (auto nested = ON_InstanceRef::Cast(g)) {
                expand(*nested, total, mat, eff, occ, depth + 1);
            } else {
                emit(g, &eff.at, total, block, i, &occ, &eff);
            }
        }
    }
};

struct Init {
    Init() { ON::Begin(); }
};

} // namespace

extern "C" cn_file *cn_open(const char *path, char *err, int32_t err_len) { return cn_open_ex(path, 0, err, err_len); }

extern "C" cn_file *cn_open_ex(const char *path, int32_t flags, char *err, int32_t err_len) {
    static Init once;
    auto fail = [&](const char *msg) -> cn_file * {
        if (err && err_len > 0) { std::strncpy(err, msg, (size_t)err_len - 1); err[err_len - 1] = 0; }
        return nullptr;
    };
    if (!path) return fail("no path");
    ONX_Model model;
    if (!model.Read(path, nullptr)) return fail("not a readable 3DM");

    auto *f = new cn_file();
    f->counts.unit_mm = unitMM(model.m_settings.m_ModelUnitsAndTolerances.m_unit_system.UnitSystem());
    const double tolerance = model.m_settings.m_ModelUnitsAndTolerances.m_absolute_tolerance;

    Reader rd{model, f, flags, tolerance};
    {
        ONX_ModelComponentIterator di(model, ON_ModelComponent::Type::InstanceDefinition);
        for (const ON_ModelComponent *c = di.FirstComponent(); c; c = di.NextComponent())
            if (auto d = ON_InstanceDefinition::Cast(c))
                for (int i = 0; i < d->InstanceGeometryIdList().Count(); i++) rd.members.insert(idKey(d->InstanceGeometryIdList()[i]));
    }
    ONX_ModelComponentIterator it(model, ON_ModelComponent::Type::ModelGeometry);
    int index = 0;
    for (const ON_ModelComponent *c = it.FirstComponent(); c; c = it.NextComponent(), index++) {
        auto mgc = ON_ModelGeometryComponent::Cast(c);
        const ON_Geometry *g = mgc ? mgc->Geometry(nullptr) : nullptr;
        if (!g) continue;
        /* a definition's geometry is drawn through its instances, never at the origin */
        if (!(flags & CN_NO_BLOCKS) && rd.members.count(idKey(c->Id()))) continue;
        const ON_3dmObjectAttributes *at = mgc->Attributes(nullptr);
        if (auto ref = ON_InstanceRef::Cast(g); ref && !(flags & CN_NO_BLOCKS)) {
            Occurrence occ;
            occ.topId = partId(at);
            rd.expand(*ref, ON_Xform::IdentityTransformation, at, inherit(at, nullptr), occ, 0);
            if (rd.tooMany) { delete f; return fail("its blocks place more parts than Rendre can draw"); }
        } else {
            rd.emit(g, at, ON_Xform::IdentityTransformation, std::string(), index, nullptr);
        }
    }
    f->counts.parts = (int32_t)f->parts.size();
    return f;
}

extern "C" void cn_close(cn_file *f) { delete f; }
extern "C" cn_counts cn_get_counts(const cn_file *f) { return f ? f->counts : cn_counts{}; }

static const Part *part(const cn_file *f, int32_t i) {
    return (f && i >= 0 && (size_t)i < f->parts.size()) ? &f->parts[(size_t)i] : nullptr;
}
extern "C" const char *cn_part_name(const cn_file *f, int32_t i) { auto p = part(f, i); return p ? p->name.c_str() : ""; }
extern "C" int32_t cn_part_vertex_count(const cn_file *f, int32_t i) { auto p = part(f, i); return p ? (int32_t)(p->pos.size() / 3) : 0; }
extern "C" int32_t cn_part_triangle_count(const cn_file *f, int32_t i) { auto p = part(f, i); return p ? (int32_t)(p->idx.size() / 3) : 0; }
extern "C" const float *cn_part_positions(const cn_file *f, int32_t i) { auto p = part(f, i); return p ? p->pos.data() : nullptr; }
extern "C" const uint32_t *cn_part_indices(const cn_file *f, int32_t i) { auto p = part(f, i); return p ? p->idx.data() : nullptr; }
extern "C" const float *cn_part_normals(const cn_file *f, int32_t i) { auto p = part(f, i); return p && !p->nrm.empty() ? p->nrm.data() : nullptr; }
extern "C" cn_source cn_part_source(const cn_file *f, int32_t i) { auto p = part(f, i); return p ? p->src : cn_source{}; }
extern "C" const char *cn_part_source_name(const cn_file *f, int32_t i) { auto p = part(f, i); return p ? p->srcName.c_str() : ""; }
extern "C" const char *cn_part_layer(const cn_file *f, int32_t i) { auto p = part(f, i); return p ? p->layer.c_str() : ""; }
extern "C" const char *cn_part_id(const cn_file *f, int32_t i) { auto p = part(f, i); return p ? p->rid.c_str() : ""; }
extern "C" const char *cn_part_layer_path(const cn_file *f, int32_t i) { auto p = part(f, i); return p ? p->layerPath.c_str() : ""; }
extern "C" const char *cn_part_mirror(const cn_file *f, int32_t i) { auto p = part(f, i); return p ? p->mirror.c_str() : ""; }
