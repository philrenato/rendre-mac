// rendre_occt_exact: a STEP or IGES file read through OpenCascade (XCAF: names, colors, the assembly tree) into
// Rendre's exact parts. Each distinct body (a solid, a shell, or for loose IGES surfaces a sewn shell) is healed
// (ShapeFix_Shape), converted to NURBS (BRepBuilderAPI_NurbsConvert) and written once as a PROTOTYPE in
// centina/exact_entry.mjs's Brep mirror, the JSON COpenNURBS writes for an ON_Brep: vertex points, each edge's
// NURBS form over its range, each face's NURBS surface, its orientation, and its loops with their trims by edge
// index, direction and end vertices (a degenerate edge is a singular trim, e = -1), each with its pcurve.
// Points are homogeneous (w·x, w·y, w·z, w), knots Rhino's reduced vector (the full vector less its first and
// last entries). Every occurrence of a prototype in the tree is a PART: a name, a color, and its placement
// (column-major 3×4, file units, Z-up). Units are millimeters. Each prototype also carries a fallback mesh
// (BRepMesh) for a cut the cutter refuses.
//
// One file, built twice: the Mac's `rendre-occt` helper (main below, run as a subprocess so a hostile file
// cannot take the app down) and the web's lazy wasm (RENDRE_OCCT_WASM: rendre_occt_read).
//
// Output (UTF-8 JSON):
//   { v: 1, occt, format: "step" | "iges", unit_mm: 1,
//     protos: [{ name, faces, naked, mirror, mesh: { p: [x, y, z, ...], i: [a, b, c, ...] } | null }],
//     parts: [{ name, path, proto, xf: [12], color: [r, g, b] (sRGB 0-1) | null }],
//     sewn: { faces, shells, free } (IGES), notes: [string] }
#include <BRepBuilderAPI_NurbsConvert.hxx>
#include <BRepBuilderAPI_Sewing.hxx>
#include <BRepCheck.hxx>
#include <BRepCheck_Analyzer.hxx>
#include <BRepCheck_ListOfStatus.hxx>
#include <BRepCheck_Result.hxx>
#include <BRepLib.hxx>
#include <BRepMesh_IncrementalMesh.hxx>
#include <BRepBndLib.hxx>
#include <BRepTools.hxx>
#include <BRepTools_WireExplorer.hxx>
#include <BRep_Tool.hxx>
#include <Bnd_Box.hxx>
#include <GeomConvert.hxx>
#include <Geom2dConvert.hxx>
#include <Geom2d_BSplineCurve.hxx>
#include <Geom2d_TrimmedCurve.hxx>
#include <Geom_BSplineCurve.hxx>
#include <Geom_BSplineSurface.hxx>
#include <Geom_TrimmedCurve.hxx>
#include <IGESCAFControl_Reader.hxx>
#include <IGESControl_Controller.hxx>
#include <Interface_Static.hxx>
#include <Message.hxx>
#include <Message_Messenger.hxx>
#include <Poly_Triangulation.hxx>
#include <Quantity_Color.hxx>
#include <STEPCAFControl_Controller.hxx>
#include <STEPCAFControl_Reader.hxx>
#include <ShapeAnalysis_ShapeTolerance.hxx>
#include <ShapeFix_Shape.hxx>
#include <Standard_Version.hxx>
#include <TDF_ChildIterator.hxx>
#include <TDF_LabelSequence.hxx>
#include <TDF_Tool.hxx>
#include <TopTools_IndexedDataMapOfShapeListOfShape.hxx>
#include <TDataStd_Name.hxx>
#include <TDocStd_Document.hxx>
#include <TopExp.hxx>
#include <TopExp_Explorer.hxx>
#include <TopLoc_Location.hxx>
#include <TopTools_IndexedMapOfShape.hxx>
#include <TopoDS.hxx>
#include <TopoDS_Iterator.hxx>
#include <UnitsMethods.hxx>
#include <XCAFApp_Application.hxx>
#include <XCAFDoc_ColorTool.hxx>
#include <XCAFDoc_DocumentTool.hxx>
#include <XCAFDoc_ShapeTool.hxx>
#include <gp_Trsf.hxx>

#include <cmath>
#include <cstdio>
#include <chrono>
#include <cstdlib>
#include <map>
#include <thread>
#ifndef RENDRE_OCCT_WASM
#include <csignal>
#include <sys/wait.h>
#include <unistd.h>
#endif
#include <string>
#include <vector>

namespace {

#ifndef RENDRE_OCCT_WASM
// The forked workers, so a helper stopped by its caller (a time limit) stops them too.
pid_t g_kids[64];
volatile int g_nkids = 0;
void stopKids(int sig) {
    for (int i = 0; i < g_nkids; i++) kill(g_kids[i], SIGKILL);
    _exit(128 + sig);
}
#endif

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
void jcv(std::string &o, const gp_Pnt &p, double w) {
    jnum(o, p.X() * w); o += ','; jnum(o, p.Y() * w); o += ','; jnum(o, p.Z() * w); o += ','; jnum(o, w);
}

// The full knot vector less its first and last entries (Rhino's convention).
template <class K, class M>
void jknots(std::string &o, const K &knots, const M &mults) {
    std::vector<double> flat;
    for (int i = knots.Lower(); i <= knots.Upper(); i++)
        for (int m = 0; m < mults(i); m++) flat.push_back(knots(i));
    for (size_t i = 1; i + 1 < flat.size(); i++) { if (i > 1) o += ','; jnum(o, flat[i]); }
}

Handle(Geom_BSplineCurve) edgeNurbs(const TopoDS_Edge &e) {
    double f = 0, l = 0;
    Handle(Geom_Curve) c = BRep_Tool::Curve(e, f, l);
    if (c.IsNull() || !(l > f)) return nullptr;
    Handle(Geom_BSplineCurve) b;
    try {
        b = GeomConvert::CurveToBSplineCurve(new Geom_TrimmedCurve(c, f, l));
        if (b.IsNull()) return nullptr;
        if (b->IsPeriodic()) b->SetNotPeriodic();
    } catch (...) { return nullptr; }
    return b;
}

Handle(Geom_BSplineSurface) faceNurbs(const TopoDS_Face &f) {
    Handle(Geom_Surface) s = BRep_Tool::Surface(f);
    if (s.IsNull()) return nullptr;
    Handle(Geom_BSplineSurface) b;
    try {
        b = GeomConvert::SurfaceToBSplineSurface(s);
        if (b.IsNull()) return nullptr;
        // A periodic direction is segmented to the face's own range first (a margin of 1e-4 of the period each
        // side, or exactly one period from the face's start), so the face's loops and pcurves lie inside the
        // domain SetNotPeriodic leaves rather than across its seam or a period away.
        if (b->IsUPeriodic() || b->IsVPeriodic()) {
            double u0, u1, v0, v1, U0, U1, V0, V1;
            BRepTools::UVBounds(f, u0, u1, v0, v1);
            b->Bounds(U0, U1, V0, V1);
            auto range = [](bool per, double a, double z, double A, double Z, double &lo, double &hi) {
                const double period = Z - A, m = 1e-4 * period;
                if (!per) { lo = A; hi = Z; return; }
                lo = a - m; hi = z + m;
                if (hi - lo > period) { lo = a; hi = a + period; }
            };
            double a0, a1, b0, b1;
            range(b->IsUPeriodic(), u0, u1, U0, U1, a0, a1);
            range(b->IsVPeriodic(), v0, v1, V0, V1, b0, b1);
            try { b->Segment(a0, a1, b0, b1); } catch (...) {}
        }
        if (b->IsUPeriodic()) b->SetUNotPeriodic();
        if (b->IsVPeriodic()) b->SetVNotPeriodic();
    } catch (...) { return nullptr; }
    return b;
}

// BRepCheck's first finding, by its status name.
std::string statusList(const Handle(BRepCheck_Result) &r) {
    std::string o;
    if (r.IsNull()) return o;
    for (BRepCheck_ListOfStatus::Iterator it(r->Status()); it.More(); it.Next()) {
        if (it.Value() == BRepCheck_NoError) continue;
        Standard_SStream ss;
        BRepCheck::Print(it.Value(), ss);
        std::string t = ss.str();
        while (!t.empty() && (t.back() == '\n' || t.back() == ' ')) t.pop_back();
        if (!o.empty()) o += ", ";
        o += t;
    }
    return o;
}
std::string firstProblem(const TopoDS_Shape &s) {
    BRepCheck_Analyzer a(s);
    if (a.IsValid()) return "";
    int fi = 0;
    for (TopExp_Explorer x(s, TopAbs_FACE); x.More(); x.Next(), fi++) {
        if (BRepCheck_Analyzer(x.Current()).IsValid()) continue;
        std::string st = statusList(a.Result(x.Current()));
        for (TopExp_Explorer w(x.Current(), TopAbs_WIRE); w.More() && st.empty(); w.Next()) st = statusList(a.Result(w.Current()));
        return "face " + std::to_string(fi) + " fails BRepCheck" + (st.empty() ? "" : ": " + st);
    }
    for (TopExp_Explorer x(s, TopAbs_EDGE); x.More(); x.Next())
        if (!BRepCheck_Analyzer(x.Current()).IsValid()) return "an edge fails BRepCheck: " + statusList(a.Result(x.Current()));
    return "the shell fails BRepCheck";
}

// The trim's pcurve in the cutter's exchange form, running in the trim's direction ("pc": { degree, knots (full),
// ctrlPts: [[u, v, 0, w]] }, "pd": its domain, "sp": true when the edge is SameParameter, so the cutter reads the
// pcurve at the edge's parameter). A reversed trim's pcurve is reversed over the same domain.
bool pcurvesDropped = false;   // a gate's red (RENDRE_GATE_MUTATION=pcurvesDropped): trims carry no pcurve

void pcurve(std::string &o, const TopoDS_Edge &e, const TopoDS_Face &ff) {
    if (pcurvesDropped) return;
    double f = 0, l = 0;
    Handle(Geom2d_Curve) c;
    try { c = BRep_Tool::CurveOnSurface(e, ff, f, l); } catch (...) { return; }
    if (c.IsNull() || !(l > f)) return;
    Handle(Geom2d_BSplineCurve) b;
    try {
        b = Geom2dConvert::CurveToBSplineCurve(new Geom2d_TrimmedCurve(c, f, l));
        if (b.IsNull()) return;
        if (b->IsPeriodic()) b->SetNotPeriodic();
        if (e.Orientation() == TopAbs_REVERSED) b->Reverse();
    } catch (...) { return; }
    o += ",\"pc\":{\"degree\":" + std::to_string(b->Degree()) + ",\"knots\":[";
    bool comma = false;
    for (int i = 1; i <= b->NbKnots(); i++)
        for (int m = 0; m < b->Multiplicity(i); m++) { if (comma) o += ','; comma = true; jnum(o, b->Knot(i)); }
    o += "],\"ctrlPts\":[";
    for (int k = 1; k <= b->NbPoles(); k++) {
        if (k > 1) o += ',';
        const gp_Pnt2d q = b->Pole(k);
        o += '['; jnum(o, q.X()); o += ','; jnum(o, q.Y()); o += ",0,"; jnum(o, b->Weight(k)); o += ']';
    }
    o += "]},\"pd\":["; jnum(o, b->FirstParameter()); o += ','; jnum(o, b->LastParameter()); o += ']';
    if (BRep_Tool::SameParameter(e)) o += ",\"sp\":true";
}

// The mirror of a NURBS-converted shape, in its own coordinates.
std::string mirrorOf(const TopoDS_Shape &s, double tol, int &faces) {
    std::string o;
    o.reserve(8192);
    const std::string problem = std::getenv("RENDRE_OCCT_CHECK") ? firstProblem(s) : std::string();
    TopTools_IndexedMapOfShape vmap, emap;
    TopExp::MapShapes(s, TopAbs_VERTEX, vmap);
    std::vector<int> edgeIndex;   // emap index (1-based) -> mirror index, -1 for a degenerate edge
    TopExp::MapShapes(s, TopAbs_EDGE, emap);
    // valid unless geometry is missing (a face with no surface, an edge with no curve): BRepCheck's findings (an
    // orientation, an open shell) leave a body the cutter can still judge; RENDRE_OCCT_CHECK writes the first in log.
    bool missing = false;
    o += ",\"V\":[";
    for (int i = 1; i <= vmap.Extent(); i++) {
        if (i > 1) o += ',';
        gp_Pnt p = BRep_Tool::Pnt(TopoDS::Vertex(vmap(i)));
        o += '['; jnum(o, p.X()); o += ','; jnum(o, p.Y()); o += ','; jnum(o, p.Z()); o += ']';
    }
    o += "],\"E\":[";
    edgeIndex.assign(emap.Extent() + 1, -1);
    int ne = 0;
    for (int i = 1; i <= emap.Extent(); i++) {
        TopoDS_Edge e = TopoDS::Edge(emap(i).Oriented(TopAbs_FORWARD));
        if (BRep_Tool::Degenerated(e)) continue;
        if (ne) o += ',';
        edgeIndex[i] = ne++;
        Handle(Geom_BSplineCurve) b = edgeNurbs(e);
        if (b.IsNull()) { o += "null"; missing = true; continue; }
        o += "{\"deg\":" + std::to_string(b->Degree()) + ",\"k\":[";
        jknots(o, b->Knots(), b->Multiplicities());
        o += "],\"cv\":[";
        for (int k = 1; k <= b->NbPoles(); k++) { if (k > 1) o += ','; jcv(o, b->Pole(k), b->Weight(k)); }
        o += "]}";
    }
    o += "],\"F\":[";
    faces = 0;
    for (TopExp_Explorer fx(s, TopAbs_FACE); fx.More(); fx.Next()) {
        const TopoDS_Face face = TopoDS::Face(fx.Current());
        const TopoDS_Face ff = TopoDS::Face(face.Oriented(TopAbs_FORWARD));
        if (faces++) o += ',';
        o += "{\"rev\":"; o += face.Orientation() == TopAbs_REVERSED ? "true" : "false";
        o += ",\"s\":";
        Handle(Geom_BSplineSurface) b = faceNurbs(ff);
        if (!b.IsNull()) {
            o += "{\"ou\":" + std::to_string(b->UDegree() + 1) + ",\"ov\":" + std::to_string(b->VDegree() + 1) + ",\"ku\":[";
            jknots(o, b->UKnots(), b->UMultiplicities());
            o += "],\"kv\":[";
            jknots(o, b->VKnots(), b->VMultiplicities());
            o += "],\"nu\":" + std::to_string(b->NbUPoles()) + ",\"nv\":" + std::to_string(b->NbVPoles()) + ",\"cv\":[";
            bool comma = false;
            for (int i = 1; i <= b->NbUPoles(); i++) for (int j = 1; j <= b->NbVPoles(); j++) {
                if (comma) o += ',';
                comma = true;
                jcv(o, b->Pole(i, j), b->Weight(i, j));
            }
            o += "]}";
        } else { o += "null"; missing = true; }
        o += ",\"L\":[";
        const TopoDS_Wire outer = BRepTools::OuterWire(ff);
        bool lc = false;
        for (TopoDS_Iterator wi(ff); wi.More(); wi.Next()) {
            if (wi.Value().ShapeType() != TopAbs_WIRE) continue;
            const TopoDS_Wire w = TopoDS::Wire(wi.Value());
            if (lc) o += ',';
            lc = true;
            o += "{\"type\":\""; o += w.IsSame(outer) ? "outer" : "inner"; o += "\",\"T\":[";
            bool tc = false;
            for (BRepTools_WireExplorer we(w, ff); we.More(); we.Next()) {
                // Current() carries the edge's orientation in the wire; Orientation() differs for a closed edge on a seam
                const TopoDS_Edge e = TopoDS::Edge(we.Current());
                const int ei = emap.FindIndex(e);
                const int a = vmap.FindIndex(TopExp::FirstVertex(e, Standard_True)) - 1;
                const int z = vmap.FindIndex(TopExp::LastVertex(e, Standard_True)) - 1;
                if (tc) o += ',';
                tc = true;
                const int mi = ei > 0 ? edgeIndex[ei] : -1;
                o += "{\"e\":" + std::to_string(mi) + ",\"r\":" + (e.Orientation() == TopAbs_REVERSED ? "true" : "false") +
                     ",\"a\":" + std::to_string(a) + ",\"b\":" + std::to_string(z);
                pcurve(o, e, ff);
                o += "}";
            }
            o += "]}";
        }
        o += "]}";
    }
    o += "]}";
    std::string head = "{\"tol\":";
    jnum(head, tol);
    head += ",\"valid\":"; head += missing ? "false" : "true";
    head += ",\"log\":"; jstr(head, missing ? "a face or edge has no NURBS form" : problem);
    head += ",\"checker\":\"OCCT\"";
    return head + o;
}

// A fallback mesh of the healed shape, in its own coordinates: positions and indices, faces welded per face.
std::string meshOf(const TopoDS_Shape &s, double diag) {
    try {
        BRepMesh_IncrementalMesh m(s, std::max(diag * 1e-3, 1e-6), Standard_False, 0.35, Standard_True);
    } catch (...) { return "null"; }
    std::string p, ix;
    int base = 0;
    for (TopExp_Explorer fx(s, TopAbs_FACE); fx.More(); fx.Next()) {
        const TopoDS_Face f = TopoDS::Face(fx.Current());
        TopLoc_Location loc;
        Handle(Poly_Triangulation) t = BRep_Tool::Triangulation(f, loc);
        if (t.IsNull()) continue;
        const gp_Trsf tr = loc.Transformation();
        for (int i = 1; i <= t->NbNodes(); i++) {
            gp_Pnt q = t->Node(i).Transformed(tr);
            if (!p.empty()) p += ',';
            jnum(p, q.X()); p += ','; jnum(p, q.Y()); p += ','; jnum(p, q.Z());
        }
        const bool rev = f.Orientation() == TopAbs_REVERSED;
        for (int i = 1; i <= t->NbTriangles(); i++) {
            int a, b, c;
            t->Triangle(i).Get(a, b, c);
            if (rev) std::swap(b, c);
            if (!ix.empty()) ix += ',';
            ix += std::to_string(base + a - 1) + ',' + std::to_string(base + b - 1) + ',' + std::to_string(base + c - 1);
        }
        base += t->NbNodes();
    }
    if (ix.empty()) return "null";
    return "{\"p\":[" + p + "],\"i\":[" + ix + "]}";
}

double diagonal(const TopoDS_Shape &s) {
    Bnd_Box b;
    BRepBndLib::Add(s, b);
    if (b.IsVoid()) return 0;
    return std::sqrt(b.SquareExtent());
}

struct Proto { std::string name; std::string json; };
struct Part { std::string name, path; int proto; gp_Trsf xf; bool hasColor; double rgb[3]; };

struct Reader {
    Handle(XCAFDoc_ShapeTool) shapes;
    Handle(XCAFDoc_ColorTool) colors;
    bool iges = false;
    bool withMesh = true;      // RENDRE_OCCT_NOMESH: no fallback meshes
    std::vector<Proto> protos;
    std::vector<Part> parts;
    std::map<std::string, std::vector<int>> protoOf;   // label entry -> its bodies' prototypes
    std::map<std::string, int> nameUse;
    std::vector<std::string> notes;
    int sewFaces = 0, sewShells = 0, sewFree = 0;

    static std::string nameOf(const TDF_Label &l) {
        Handle(TDataStd_Name) n;
        if (!l.FindAttribute(TDataStd_Name::GetID(), n)) return "";
        TCollection_ExtendedString e = n->Get();
        std::string out;
        for (int i = 1; i <= e.Length(); i++) {
            unsigned c = e.Value(i);
            if (c < 0x80) out += (char)c;
            else if (c < 0x800) { out += (char)(0xC0 | (c >> 6)); out += (char)(0x80 | (c & 0x3F)); }
            else { out += (char)(0xE0 | (c >> 12)); out += (char)(0x80 | ((c >> 6) & 0x3F)); out += (char)(0x80 | (c & 0x3F)); }
        }
        // exporters pad names ("tool.f3d "): the part is named without the padding
        const size_t a = out.find_first_not_of(" \t\r\n"), z = out.find_last_not_of(" \t\r\n");
        return a == std::string::npos ? std::string() : out.substr(a, z - a + 1);
    }

    bool colorOf(const TDF_Label &l, double rgb[3]) {
        Quantity_Color c;
        if (colors->GetColor(l, XCAFDoc_ColorSurf, c) || colors->GetColor(l, XCAFDoc_ColorGen, c)) {
            c.Values(rgb[0], rgb[1], rgb[2], Quantity_TOC_sRGB);
            return true;
        }
        return false;
    }
    bool shapeColor(const TopoDS_Shape &s, double rgb[3]) {
        Quantity_Color c;
        if (colors->GetColor(s, XCAFDoc_ColorSurf, c) || colors->GetColor(s, XCAFDoc_ColorGen, c)) {
            c.Values(rgb[0], rgb[1], rgb[2], Quantity_TOC_sRGB);
            return true;
        }
        return false;
    }
    // A body's color: its own, then the label's, then the first colored sub-shape label's (a face style).
    bool bodyColor(const TDF_Label &l, const TopoDS_Shape &body, double rgb[3]) {
        if (shapeColor(body, rgb) || colorOf(l, rgb)) return true;
        TDF_LabelSequence subs;
        shapes->GetSubShapes(l, subs);
        for (int i = 1; i <= subs.Length(); i++) if (colorOf(subs(i), rgb)) return true;
        for (TopExp_Explorer fx(body, TopAbs_FACE); fx.More(); fx.Next()) if (shapeColor(fx.Current(), rgb)) return true;
        return false;
    }

    std::string unique(const std::string &n) {
        int &k = nameUse[n];
        k++;
        return k == 1 ? n : n + " " + std::to_string(k);
    }

    // The bodies a simple shape holds: its solids, else its shells, else its faces sewn into shells.
    std::vector<TopoDS_Shape> bodies(const TopoDS_Shape &s) {
        std::vector<TopoDS_Shape> out;
        for (TopExp_Explorer x(s, TopAbs_SOLID); x.More(); x.Next()) out.push_back(x.Current());
        for (TopExp_Explorer x(s, TopAbs_SHELL, TopAbs_SOLID); x.More(); x.Next()) out.push_back(x.Current());
        std::vector<TopoDS_Shape> loose;
        for (TopExp_Explorer x(s, TopAbs_FACE, TopAbs_SHELL); x.More(); x.Next()) loose.push_back(x.Current());
        if (!loose.empty()) {
            double d = diagonal(s);
            BRepBuilderAPI_Sewing sew(std::max(d * 1e-5, 1e-4));
            for (auto &f : loose) sew.Add(f);
            sew.Perform();
            sewFaces += (int)loose.size();
            sewFree += sew.NbFreeEdges();
            const TopoDS_Shape r = sew.SewedShape();
            int shells = 0;
            for (TopExp_Explorer x(r, TopAbs_SHELL); x.More(); x.Next()) { out.push_back(x.Current()); shells++; }
            for (TopExp_Explorer x(r, TopAbs_FACE, TopAbs_SHELL); x.More(); x.Next()) { out.push_back(x.Current()); shells++; }
            sewShells += shells;
        }
        return out;
    }

    // A body to make into a prototype once the tree is walked: the walk only numbers them, so they are made
    // apart (each touches only its own shape).
    struct Pending { TopoDS_Shape body; std::string name; };
    std::vector<Pending> pending;

    int makeProto(const TopoDS_Shape &body, const std::string &name) {
        pending.push_back({body, name});
        protos.push_back({name, ""});
        return (int)protos.size() - 1;
    }

    std::string protoJSON(const Pending &pd, std::vector<std::string> &note) const {
        TopoDS_Shape s = pd.body;
        s.Location(TopLoc_Location());
        try {
            Handle(ShapeFix_Shape) fix = new ShapeFix_Shape(s);
            fix->Perform();
            s = fix->Shape();
        } catch (...) { note.push_back(pd.name + ": ShapeFix failed"); }
        try {
            BRepBuilderAPI_NurbsConvert nc(s, Standard_True);
            if (nc.IsDone()) s = nc.Shape();
        } catch (...) { note.push_back(pd.name + ": NURBS conversion failed"); }
        try { BRepLib::BuildCurves3d(s); } catch (...) {}
        ShapeAnalysis_ShapeTolerance st;
        const double tol = std::max(st.Tolerance(s, 1), 1e-7);
        int faces = 0;
        std::string mirror;
        try { mirror = mirrorOf(s, tol, faces); } catch (...) { note.push_back(pd.name + ": unreadable topology"); mirror = "null"; }
        int naked = 0;
        {
            TopTools_IndexedDataMapOfShapeListOfShape ef;
            TopExp::MapShapesAndAncestors(s, TopAbs_EDGE, TopAbs_FACE, ef);
            for (int i = 1; i <= ef.Extent(); i++)
                if (!BRep_Tool::Degenerated(TopoDS::Edge(ef.FindKey(i))) && ef(i).Extent() == 1) naked++;
        }
        std::string j = "{\"name\":";
        jstr(j, pd.name);
        j += ",\"faces\":" + std::to_string(faces) + ",\"naked\":" + std::to_string(naked) + ",\"mirror\":" + mirror;
        j += ",\"mesh\":" + (withMesh ? meshOf(s, diagonal(s)) : std::string("null")) + "}";
        return j;
    }

    // The web's share of the bodies: every shareN-th from shareW; the rest are written null for another worker.
    unsigned shareW = 0, shareN = 1;

    void makePending() {
#ifdef RENDRE_OCCT_WASM
        for (size_t i = 0; i < pending.size(); i++) protos[i].json = i % shareN == shareW ? protoOrEmpty(i, notes) : std::string("null");
#else
        // Every OpenCascade try block registers with Standard_ErrorHandler under one global mutex, so threads
        // serialize; forked workers (the read is done, nothing else runs) each make every n-th body into a file.
        const unsigned n = std::max(1u, std::min(12u, std::thread::hardware_concurrency()));
        if (pending.size() < 8 || n == 1) {
            for (size_t i = 0; i < pending.size(); i++) protos[i].json = protoOrEmpty(i, notes);
        } else {
            char dirT[] = "/tmp/rendre-occt-XXXXXX";
            const char *dir = mkdtemp(dirT);
            std::vector<pid_t> kids;
            const pid_t parent = getpid();
            for (unsigned w = 0; dir && w < n; w++) {
                pid_t pid = fork();
                if (pid == 0) {
                    signal(SIGTERM, SIG_DFL);
                    std::vector<std::string> nt;
                    std::string out;
                    for (size_t i = w; i < pending.size(); i += n) {
                        if (getppid() != parent) _exit(1);
                        std::string j = protoOrEmpty(i, nt);
                        out += std::to_string(i) + ' ' + std::to_string(j.size()) + '\n' + j;
                    }
                    for (auto &x : nt) out += "-1 " + std::to_string(x.size()) + '\n' + x;
                    std::string path = std::string(dir) + "/" + std::to_string(w);
                    if (FILE *f = std::fopen(path.c_str(), "wb")) { std::fwrite(out.data(), 1, out.size(), f); std::fclose(f); }
                    _exit(0);
                }
                if (pid > 0) { kids.push_back(pid); if (g_nkids < 64) g_kids[g_nkids++] = pid; }
            }
            for (pid_t k : kids) { int st = 0; waitpid(k, &st, 0); }
            g_nkids = 0;
            for (unsigned w = 0; dir && w < n; w++) {
                std::string path = std::string(dir) + "/" + std::to_string(w);
                FILE *f = std::fopen(path.c_str(), "rb");
                if (!f) continue;
                std::string all;
                char buf[1 << 16];
                for (size_t k; (k = std::fread(buf, 1, sizeof buf, f)) > 0;) all.append(buf, k);
                std::fclose(f);
                std::remove(path.c_str());
                size_t at = 0;
                while (at < all.size()) {
                    size_t nl = all.find('\n', at);
                    if (nl == std::string::npos) break;
                    long idx = 0; size_t len = 0;
                    std::sscanf(all.c_str() + at, "%ld %zu", &idx, &len);
                    std::string j = all.substr(nl + 1, len);
                    if (idx < 0) notes.push_back(j);
                    else if ((size_t)idx < protos.size()) protos[idx].json = std::move(j);
                    at = nl + 1 + len;
                }
            }
            if (dir) rmdir(dir);
            // a worker that died leaves its bodies empty: make them here
            for (size_t i = 0; i < pending.size(); i++) if (protos[i].json.empty()) protos[i].json = protoOrEmpty(i, notes);
        }
#endif
        pending.clear();
    }

    std::string protoOrEmpty(size_t i, std::vector<std::string> &note) const {
        std::string j;
        try { j = protoJSON(pending[i], note); } catch (...) { note.push_back(pending[i].name + ": failed"); }
        if (j.empty()) {
            j = "{\"name\":"; jstr(j, pending[i].name);
            j += ",\"faces\":0,\"naked\":0,\"mirror\":null,\"mesh\":null}";
        }
        return j;
    }

    void addPart(const std::string &name, const std::string &path, int proto, const gp_Trsf &xf, const double *rgb) {
        Part p;
        p.name = unique(name.empty() ? "part" : name);
        p.path = path;
        p.proto = proto;
        p.xf = xf;
        p.hasColor = rgb != nullptr;
        if (rgb) for (int k = 0; k < 3; k++) p.rgb[k] = rgb[k];
        parts.push_back(p);
    }

    // One label of the tree under `loc`: an assembly's components, or a simple shape's bodies.
    void walk(const TDF_Label &label, const TopLoc_Location &loc, const std::string &path, const double *inherited, int depth) {
        if (depth > 64) { notes.push_back("assembly deeper than 64 levels: cut there"); return; }
        TDF_Label l = label;
        if (XCAFDoc_ShapeTool::IsReference(l)) XCAFDoc_ShapeTool::GetReferredShape(l, l);
        // A shape held directly by a product is labeled by its type ("SOLID", "SHELL") or "NONE": it takes the
        // product's name.
        std::string here = nameOf(l);
        static const char *generic[] = {"", "NONE", "SOLID", "SHELL", "COMPOUND", "COMPSOLID", "FACE", "WIRE", "EDGE"};
        const size_t cut = path.find_last_of('/');
        const std::string parent = cut == std::string::npos ? path : path.substr(cut + 1);
        for (const char *g : generic) if (here == g && !parent.empty()) { here = parent; break; }
        const std::string at = path.empty() ? here : path + "/" + here;
        if (std::getenv("RENDRE_OCCT_TREE")) {
            TCollection_AsciiString en; TDF_Tool::Entry(l, en);
            std::fprintf(stderr, "%*s%s '%s' asm %d ref-name '%s'\n", depth * 2, "", en.ToCString(), here.c_str(),
                         (int)XCAFDoc_ShapeTool::IsAssembly(l), nameOf(label).c_str());
        }
        double own[3];
        const double *col = colorOf(l, own) ? own : inherited;
        if (XCAFDoc_ShapeTool::IsAssembly(l)) {
            TDF_LabelSequence comps;
            XCAFDoc_ShapeTool::GetComponents(l, comps);
            for (int i = 1; i <= comps.Length(); i++) {
                const TDF_Label c = comps(i);
                double ic[3];
                const double *cc = colorOf(c, ic) ? ic : col;
                TDF_Label ref;
                if (!XCAFDoc_ShapeTool::GetReferredShape(c, ref)) continue;
                walk(ref, loc * XCAFDoc_ShapeTool::GetLocation(c), at, cc, depth + 1);
            }
            return;
        }
        const TopoDS_Shape s = XCAFDoc_ShapeTool::GetShape(l);
        if (s.IsNull()) return;
        TCollection_AsciiString entry;
        TDF_Tool::Entry(l, entry);
        const std::string key = entry.ToCString();
        auto it = protoOf.find(key);
        std::vector<TopoDS_Shape> bs = bodies(s);
        if (it == protoOf.end()) {
            std::vector<int> ids;
            for (size_t b = 0; b < bs.size(); b++) ids.push_back(makeProto(bs[b], here.empty() ? "part" : here));
            it = protoOf.emplace(key, ids).first;
        }
        for (size_t b = 0; b < bs.size() && b < it->second.size(); b++) {
            const gp_Trsf xf = (loc * bs[b].Location()).Transformation();
            double bc[3];
            const double *c = bodyColor(l, bs[b], bc) ? bc : col;
            addPart(here, at, it->second[b], xf, c);
        }
    }

    // RENDRE_OCCT_TIMES: each phase's seconds on stderr
    std::chrono::steady_clock::time_point lapT = std::chrono::steady_clock::now();
    void lap(const char *what) {
        if (!std::getenv("RENDRE_OCCT_TIMES")) return;
        const auto t = std::chrono::steady_clock::now();
        std::fprintf(stderr, "occt %s %.2f s\n", what, std::chrono::duration<double>(t - lapT).count());
        lapT = t;
    }

    std::string read(const std::string &file, bool igesFile, std::string &err) {
        iges = igesFile;
        Handle(XCAFApp_Application) app = XCAFApp_Application::GetApplication();
        Handle(TDocStd_Document) doc;
        app->NewDocument("BinXCAF", doc);
        XCAFDoc_DocumentTool::SetLengthUnit(doc, 1.0, UnitsMethods_LengthUnit_Millimeter);
        try {
            if (iges) {
                IGESControl_Controller::Init();
                IGESCAFControl_Reader r;
                r.SetColorMode(true); r.SetNameMode(true); r.SetLayerMode(false);
                if (r.ReadFile(file.c_str()) != IFSelect_RetDone) { err = "not a readable IGES file"; return ""; }
                if (!r.Transfer(doc)) { err = "the IGES file holds nothing OpenCascade can read"; return ""; }
            } else {
                STEPCAFControl_Controller::Init();
                STEPCAFControl_Reader r;
                r.SetColorMode(true); r.SetNameMode(true); r.SetLayerMode(false); r.SetPropsMode(false);
                if (r.ReadFile(file.c_str()) != IFSelect_RetDone) { err = "not a readable STEP file"; return ""; }
                lap("parse");
                if (!r.Transfer(doc)) { err = "the STEP file holds nothing OpenCascade can read"; return ""; }
            }
        } catch (Standard_Failure &f) {
            err = std::string("OpenCascade failed reading: ") + (f.GetMessageString() ? f.GetMessageString() : "");
            return "";
        } catch (...) { err = "OpenCascade failed reading"; return ""; }
        lap("transfer");
        shapes = XCAFDoc_DocumentTool::ShapeTool(doc->Main());
        colors = XCAFDoc_DocumentTool::ColorTool(doc->Main());
        TDF_LabelSequence roots;
        shapes->GetFreeShapes(roots);
        for (int i = 1; i <= roots.Length(); i++) {
            try { walk(roots(i), TopLoc_Location(), "", nullptr, 0); }
            catch (Standard_Failure &f) { notes.push_back(std::string("a root failed: ") + (f.GetMessageString() ? f.GetMessageString() : "")); }
        }
        if (parts.empty()) { err = "the file holds no surfaces"; return ""; }
        lap("walk");
        makePending();
        lap("bodies");
        std::string o = "{\"v\":1,\"occt\":\"" OCC_VERSION_COMPLETE "\",\"format\":\"";
        o += iges ? "iges" : "step";
        o += "\",\"unit_mm\":1,\"protos\":[";
        for (size_t i = 0; i < protos.size(); i++) { if (i) o += ','; o += protos[i].json; }
        o += "],\"parts\":[";
        for (size_t i = 0; i < parts.size(); i++) {
            const Part &p = parts[i];
            if (i) o += ',';
            o += "{\"name\":"; jstr(o, p.name);
            o += ",\"path\":"; jstr(o, p.path);
            o += ",\"proto\":" + std::to_string(p.proto) + ",\"xf\":[";
            for (int c = 1; c <= 4; c++) for (int r = 1; r <= 3; r++) {
                if (c > 1 || r > 1) o += ',';
                jnum(o, c < 4 ? p.xf.Value(r, c) : p.xf.Value(r, 4));
            }
            o += "],\"color\":";
            if (p.hasColor) { o += '['; jnum(o, p.rgb[0]); o += ','; jnum(o, p.rgb[1]); o += ','; jnum(o, p.rgb[2]); o += ']'; }
            else o += "null";
            o += '}';
        }
        o += "],\"sewn\":{\"faces\":" + std::to_string(sewFaces) + ",\"shells\":" + std::to_string(sewShells) +
             ",\"free\":" + std::to_string(sewFree) + "},\"notes\":[";
        for (size_t i = 0; i < notes.size(); i++) { if (i) o += ','; jstr(o, notes[i]); }
        o += "]}";
        return o;
    }
};

bool isIges(const std::string &path) {
    auto dot = path.find_last_of('.');
    std::string ext = dot == std::string::npos ? "" : path.substr(dot + 1);
    for (auto &c : ext) c = (char)std::tolower((unsigned char)c);
    return ext == "igs" || ext == "iges";
}

// Files OpenCascade's readers do not survive, refused before they see them: a crash can only be reported as a crash.
//  - STEP: lists nested past kMaxNest (its parser recurses per level and runs out of stack near 100,000 on an 8 MB
//    stack, far sooner on a 1 MB one). Real files nest a few levels deep.
//  - IGES: a directory entry pointing past the parameter section, or, in a file with no Terminate line (cut short),
//    one whose parameter lines run past the end; the entity readers build arrays from the missing lines and read
//    through null handles. A complete file's line counts are left to OpenCascade, which reads to each entity's ';'.
// "" when the file passes, or when its layout is not one this can judge (OpenCascade then decides).
constexpr int kMaxNest = 100;

std::string precheck(const std::string &path, bool igesFile) {
    FILE *f = std::fopen(path.c_str(), "rb");
    if (!f) return "";
    std::vector<char> buf(1 << 20);
    std::string why;
    if (!igesFile) {
        int depth = 0, deepest = 0;
        bool str = false, comment = false;
        char prev = 0;
        for (size_t k; why.empty() && (k = std::fread(buf.data(), 1, buf.size(), f)) > 0;) {
            for (size_t i = 0; i < k; i++) {
                const char c = buf[i];
                if (comment) { if (prev == '*' && c == '/') { comment = false; prev = 0; continue; } }
                else if (str) { if (c == '\'') str = false; }   // '' inside a string closes and reopens it
                else if (c == '\'') str = true;
                else if (prev == '/' && c == '*') { comment = true; prev = 0; continue; }
                else if (c == '(') { if (++depth > deepest) deepest = depth; }
                else if (c == ')') { if (depth > 0) depth--; }
                else if (c == ';') depth = 0;   // an entity ends: a stray ')' or '(' never carries past it
                prev = c;
                if (deepest > kMaxNest) {
                    why = "the STEP file nests its lists more than " + std::to_string(kMaxNest) +
                          " deep, deeper than any model and deeper than the reader can follow";
                    break;
                }
            }
        }
        std::fclose(f);
        return why;
    }
    // IGES: 80-column lines, the section letter in column 73. Directory entries are two lines each: the first's
    // field 2 (columns 9-16) is the first parameter line, the second's field 4 (columns 25-32) how many there are.
    std::vector<std::pair<long, long>> entries;
    long pLines = 0, shortLines = 0, dLines = 0;
    bool terminated = false;
    long pendingPtr = 0;
    std::string line;
    auto field = [](const std::string &l, size_t at) {
        char t[9] = {0};
        for (size_t i = 0; i < 8 && at + i < l.size(); i++) t[i] = l[at + i];
        char *end = nullptr;
        const long v = std::strtol(t, &end, 10);
        return end == t ? 0L : v;
    };
    auto take = [&](std::string &l) {
        if (!l.empty() && l.back() == '\r') l.pop_back();
        if (l.empty()) return;
        if (l.size() < 73) { shortLines++; return; }
        const char s = l[72];
        if (s == 'P') pLines++;
        else if (s == 'T') terminated = true;
        else if (s == 'D') {
            if (dLines++ % 2 == 0) pendingPtr = field(l, 8);
            else entries.emplace_back(pendingPtr, field(l, 24));
        }
    };
    for (size_t k; (k = std::fread(buf.data(), 1, buf.size(), f)) > 0;) {
        for (size_t i = 0; i < k; i++) {
            if (buf[i] == '\n') { take(line); line.clear(); }
            else if (line.size() < 4096) line += buf[i];
        }
    }
    take(line);
    std::fclose(f);
    // a file of unbroken records, or one whose lines are not 80 columns: not judged here (a cut leaves one short line)
    if (shortLines > 1 || dLines == 0) return "";
    long bad = dLines % 2;   // a directory entry cut in half
    for (auto &e : entries)
        if (e.first < 1 || e.first > pLines || (!terminated && e.second > 0 && e.first + e.second - 1 > pLines)) bad++;
    if (bad == 0) return "";
    const std::string of = std::to_string(bad) + " of " + std::to_string((dLines + 1) / 2) + " entities";
    return terminated ? "the IGES file is damaged: " + of + " point past its parameter data"
                      : "the IGES file is cut short: " + of + " lost their parameter data";
}

}  // namespace

// The whole read as JSON, or "" with err set.
std::string rendre_occt_read_json(const std::string &path, std::string &err, unsigned w = 0, unsigned n = 1) {
    Message::DefaultMessenger()->RemovePrinters(STANDARD_TYPE(Message_Printer));
    Reader r;
    r.shareN = std::max(1u, n);
    r.shareW = w % r.shareN;
    const char *mut = std::getenv("RENDRE_GATE_MUTATION");
    r.withMesh = !std::getenv("RENDRE_OCCT_NOMESH");
    pcurvesDropped = mut && std::string(mut).find("pcurvesDropped") != std::string::npos;
    // a gate's red (cadPrecheckOff): the hostile files reach OpenCascade and take the helper down
    if (!(mut && std::string(mut).find("cadPrecheckOff") != std::string::npos)) {
        err = precheck(path, isIges(path));
        if (!err.empty()) return "";
    }
    return r.read(path, isIges(path), err);
}

#ifdef RENDRE_OCCT_WASM
#include <emscripten/bind.h>
// The web: the dropped file is written to MEMFS first; returns the JSON, or {"error": "..."}.
std::string rendre_occt_read(std::string path) {
    std::string err;
    std::string j = rendre_occt_read_json(path, err);
    if (j.empty()) { std::string o = "{\"error\":"; jstr(o, err); return o + "}"; }
    return j;
}
// Worker w of n: the same JSON with only bodies i % n == w made, the others null.
std::string rendre_occt_read_share(std::string path, unsigned w, unsigned n) {
    std::string err;
    std::string j = rendre_occt_read_json(path, err, w, n);
    if (j.empty()) { std::string o = "{\"error\":"; jstr(o, err); return o + "}"; }
    return j;
}
EMSCRIPTEN_BINDINGS(rendre_occt) {
    emscripten::function("read", &rendre_occt_read);
    emscripten::function("readShare", &rendre_occt_read_share);
}
#else
// The Mac helper: rendre-occt <in.step|in.iges> <out.json>. Exit 0 with the JSON written; 2 with a reason on stderr.
int main(int argc, char **argv) {
    signal(SIGTERM, stopKids);
    if (argc < 3) { std::fprintf(stderr, "usage: rendre-occt <file> <out.json>\n"); return 64; }
    std::string err;
    const std::string j = rendre_occt_read_json(argv[1], err);
    if (j.empty()) { std::fprintf(stderr, "%s\n", err.c_str()); return 2; }
    FILE *f = std::fopen(argv[2], "wb");
    if (!f) { std::fprintf(stderr, "cannot write %s\n", argv[2]); return 3; }
    std::fwrite(j.data(), 1, j.size(), f);
    std::fclose(f);
    return 0;
}
#endif
