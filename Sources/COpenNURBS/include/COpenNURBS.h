#ifndef COPENNURBS_H
#define COPENNURBS_H

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/* A .3dm read into render parts. One part per model object with a mesh: an ON_Mesh as is,
   a Brep's per-face render meshes or an Extrusion's cached render mesh, merged and welded (eps = max(bbox diagonal * 1e-6, 1e-7)) into one indexed mesh.
   Quads split (0,1,2)+(0,2,3). Positions are Y-up: Rhino (x,y,z) -> (x,z,-y). File units.
   A block instance is read as the parts of its definition, each placed by the instance's transform (nested
   instances compose; a mirroring transform reverses the winding). Geometry that belongs to a definition is
   read only through its instances. A part of an instance is named by its own name, else the instance's, else
   the definition's (repeats numbered "Name 2"); its id is the instance's id, then "<id>.<n>" for the nth part. */
typedef struct cn_file cn_file;

typedef struct cn_counts {
    int32_t objects;        /* model geometry components read */
    int32_t parts;          /* objects that produced triangles */
    int32_t unmeshed;       /* Breps/Extrusions with no cached render mesh; every SubD */
    int32_t skipped;        /* other geometry (curves, points, ...); a block instance whose definition is missing */
    int64_t triangles;      /* sum over parts */
    double  unit_mm;        /* millimeters per file unit; 0 when the unit is not one we map */
} cn_counts;

/* NULL on failure; err (may be NULL) receives a short UTF-8 message. */
cn_file *cn_open(const char *path, char *err, int32_t err_len);
/* CN_EXACT: every Brep, Extrusion and surface also carries its Brep mirror (cn_part_mirror), and one with
   no render mesh is a part with no triangles, so the exact path can cut it. Names are as cn_open's. */
enum { CN_EXACT = 1, CN_NO_BLOCKS = 2 };
/* CN_NO_BLOCKS: block instances are not placed; a definition's geometry is read where it is stored and instances are skipped. */
cn_file *cn_open_ex(const char *path, int32_t flags, char *err, int32_t err_len);
void cn_close(cn_file *f);

cn_counts cn_get_counts(const cn_file *f);

/* Part name: the object's name, else its layer's (numbered "Layer 2", "Layer 3" on reuse),
   else "object <i+1>" with i the object's index. UTF-8, owned by f. */
const char *cn_part_name(const cn_file *f, int32_t part);
int32_t cn_part_vertex_count(const cn_file *f, int32_t part);
int32_t cn_part_triangle_count(const cn_file *f, int32_t part);
/* 3 floats per vertex, owned by f. */
const float *cn_part_positions(const cn_file *f, int32_t part);
/* 3 indices per triangle, owned by f. */
const uint32_t *cn_part_indices(const cn_file *f, int32_t part);
/* 9 floats per triangle (one unit normal per corner, triangle order of cn_part_indices), Y-up, owned
   by f: the web's parse3DMParts normals (smartNormals, 42 degrees, over the welded mesh). Rhino's
   stored render-mesh normals are not read; the web does not read them either. NULL when the part
   has no triangles. */
const float *cn_part_normals(const cn_file *f, int32_t part);

/* What the part's object asks to be drawn with. from: 0 nothing, 1 its layer's color, 2 its own color, 3 its layer's
   render material, 4 its own render material (the attributes' material source, then color source). A layer color of
   exact black (Rhino's default) counts as nothing. base: linear when `linear` (a PBR material), else sRGB 0-1.
   A color carries no metal, roughness or transparency (color_only). */
typedef struct cn_source {
    int32_t from;
    int32_t linear;
    int32_t color_only;
    float base[3];
    float metallic, rough, trans;
} cn_source;
cn_source cn_part_source(const cn_file *f, int32_t part);
/* The material's name (from 3, 4) or the layer's (from 1); "" otherwise. UTF-8, owned by f. */
const char *cn_part_source_name(const cn_file *f, int32_t part);
/* The object's layer name, "" without one. UTF-8, owned by f. */
const char *cn_part_layer(const cn_file *f, int32_t part);
/* The part's Rhino id: the object's user text "rendre.rid" trimmed of ASCII whitespace when it holds 1 to 64 bytes,
   else the object's id (attributes m_uuid); "" for a nil id. ASCII lower case. UTF-8, owned by f. Update matches
   parts by it first. */
const char *cn_part_id(const cn_file *f, int32_t part);
/* The object's layer as its full path, "Parent::Child" ("::" between levels, a cycle or more than 64 levels ends the
   walk); "" without one. cn_part_layer is the last level alone. UTF-8, owned by f. */
const char *cn_part_layer_path(const cn_file *f, int32_t part);
/* Under CN_EXACT: the part's Brep form as centina/exact_entry.mjs's mirror (JSON, doubles round-trip, a
   non-finite one null); "" for a mesh object. UTF-8, owned by f. */
const char *cn_part_mirror(const cn_file *f, int32_t part);

#ifdef __cplusplus
}
#endif

#endif
