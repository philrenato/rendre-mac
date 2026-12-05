// GENERATED from the web edition (rendre.html) — do not edit.
// source lines: template 27553-27570 (rtAovPipeline mix pass)
// entry points: main

struct P { w: u32, h: u32, nl: u32, cls: u32, inv: f32, split: f32, p2: f32, p3: f32 };
@group(0) @binding(0) var<uniform> p: P;
@group(0) @binding(1) var<storage, read> acc: array<vec4f>;
@group(0) @binding(2) var<storage, read> accL: array<vec4f>;
@group(0) @binding(3) var<storage, read> mixL: array<vec4f>;
@group(0) @binding(4) var<storage, read_write> outC: array<vec4f>;
@compute @workgroup_size(64) fn main(@builtin(global_invocation_id) g: vec3u) {
  let n = p.w * p.h; let i = g.x; if (i >= n) { return; }
  // split: one class of a Filigrana-opacity render (see rtShade), each pixel over its own sample count
  // a class with no sample at this pixel takes the other's, as the present does
  var k = p.cls;
  if (p.split > 0.5 && acc[k * n + i].w < 0.5) { k = 1u - k; }
  let a = acc[k * n + i];
  var c = a.rgb * select(p.inv, 1.0 / max(a.w, 1.0), p.split > 0.5);
  for (var l = 0u; l < p.nl; l++) { let q = accL[(k * p.nl + l) * n + i]; c += q.rgb * select(p.inv, 1.0 / max(q.w, 1.0), p.split > 0.5) * mixL[l].rgb; }
  outC[i] = vec4f(max(c, vec3f(0.0)), 1.0);
}