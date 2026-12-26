// GENERATED from the web edition (rendre.html) — do not edit.
// source lines: #wgsl-common 3112-3235 + #wgsl-trace 3236-5781 (RT_TRACE; rtMakePipelines, rtAovPipeline)
// entry points: trace, aovMain

struct U {
  camPos: vec3f, tanFov: f32,
  camRight: vec3f, aspect: f32,
  camUp: vec3f, frame: u32,
  camFwd: vec3f, bounces: u32,
  w: u32, h: u32, envRot: f32, envInt: f32,
  envVis: u32, cdfW: u32, cdfH: u32, groundY: f32,
  bgColor: vec3f, selPart: i32,   // THE BACKGROUND. Was declared as backdrop, written as avgIrr, and read by no line of this shader.
  spp: f32, exposure: f32, condOff: u32, pdfOff: u32,
  groundPart: u32, envH: f32, aperture: f32, focusDist: f32,
  denoise: f32, rowOff: f32, bloomIntensity: f32, bloomSpread: f32,   // denoise strength (0=off), fades to 0 as spp converges.
                                                          // rowOff (ported from glisten ): real-row Y offset for this
                                                          // submit — TDR-safe row-band chunking (see rendreTick)
  bloomThreshold: f32, caAmount: f32, caFalloff: f32, numLights: f32,   // POST — bloom/CA operate on the RESOLVED image only, in the present pass; never touch the tracer or rtReset. numLights (was uPad3, unused) — LIGHT RIG: how many lights trace()'s NEE loop samples + present composites this pass
  dispMode: f32, cutAxis: f32, cutPos: f32, cutSign: f32,   // DISPERSION ADVANCED — dispMode>0.5 = continuous hero-wavelength Cauchy dispersion in sampleBSDF's transmission branch, else the original 3-bin R/G/B approximation. 0 = byte-identical to every render before this field existed. cutAxis/cutPos/cutSign (were dispPad0/1/2, unused) — SECTION CUT (view-only): cutAxis<0 = off (byte-identical to every render before Section existed); else 0/1/2 selects x/y/z, triHit() rejects any candidate hit past the plane so the ray sees through to the interior.
  lights: array<vec4f, 32>,   // LIGHT RIG geometry + BREAKUP — 8 lights max, 4 vec4 each (pos.xyz+radius, normal.xyz+kind, scaleU/scaleV/rot/contrast, softness/phaseU/phaseV/seed — see getLight()). Lives in the UNIFORM buffer, not a storage buffer: the compute stage was already at 9 storage buffers (the observed real-adapter cap in headless Chrome is 10/stage — paintBuf's own addition already needed the elevated-limit request just to fit), and a fixed max-8 light rig is cheap enough to just ride the uniform buffer instead of costing a whole new storage-buffer slot. lightMix (color*intensity) stays a real storage buffer — it's present-only, a different stage's quota entirely, no pressure there. Grew 2->4 vec4/light for Breakup (BREAKUP_SPEC_v00000-001) — a uniform buffer has kilobytes to spare (8x4 vec4 = 512 bytes total), no new storage-buffer slot needed.
  backdrop: vec4f,   // x > 0.5: the floor is painted as the white background, darkened only where the model shadows it
  lightK: array<vec4f, 2>,   // each light's luminance × intensity (0 when off): its weight in the white floor's lit share
  stage: vec4f,   // x: the cove's smallest radius, a multiple of the product's bounding radius (rtCoveMin); y: the white floor's shadow lifted, 0 full (Floor shadow 1 - y); z: emitter lights in the rig (0 = none: the kernel skips emitMisWeight); w: gate switch for the emitter weights, 0 in every real render
  lights2: array<vec4f, 32>,   // lights 8-15, same four vec4 each (RT_MAX_LIGHTS = 16); appended after the first block so every earlier offset stays where it was
  lightK2: array<vec4f, 2>,   // lightK for lights 8-15
}
const PI = 3.14159265358979;
/* Below this roughness a sampled lobe is treated as a DELTA: its pdf is not comparable with the
   environment's, so MIS is skipped and NEE would contribute nothing. Every place that decides "is this
   lobe a delta" must read THIS, or the integrator ends up weighting for an estimator that never ran. */
const RT_DELTA_ROUGH: f32 = 0.07;
/* AgX display transform (Troy Sobotka) — minimal polynomial fit after B. Wrensch */
fn agxContrast(x: vec3f) -> vec3f {
  let x2 = x*x; let x4 = x2*x2;
  return 15.5*x4*x2 - 40.14*x4*x + 31.96*x4 - 6.868*x2*x + 0.4298*x2 + 0.1191*x - vec3f(0.00232);
}
fn agx(cIn: vec3f) -> vec3f {
  let M = mat3x3f(vec3f(0.842479062253094, 0.0423282422610123, 0.0423756549057051),
                  vec3f(0.0784335999999992, 0.878468636469772, 0.0784336),
                  vec3f(0.0792237451477643, 0.0791661274605434, 0.879142973793104));
  /* ⚠ THESE ARE COLUMNS. WGSL's mat3x3f takes COLUMN vectors, and this matrix was written out as the
     inverse's ROWS — so it was TRANSPOSED, and M * Minv was not the identity. A neutral gray came back
     as (1.091, 0.956, 0.953): red up 9%, green and blue down ~4.5%. That is a warm-pink cast on every
     pixel the renderer has ever produced, and because it is multiplicative, brightening a surface made
     it worse rather than whiter — which is exactly why a white backdrop could not be made to look
     white. M above is correct as written; only this one was flipped. */
  let Minv = mat3x3f(vec3f(1.196879005120174, -0.052896851757456, -0.052971635514444),
                     vec3f(-0.098020881140137, 1.151903129904173, -0.098043450117124),
                     vec3f(-0.099029744079720, -0.098961176844843, 1.151073672641161));
  let minEv = -12.47393; let maxEv = 4.026069;
  var c = M * max(cIn, vec3f(1e-10));
  c = clamp(log2(c), vec3f(minEv), vec3f(maxEv));
  c = (c - minEv) / (maxEv - minEv);
  c = agxContrast(c);
  return clamp(Minv * c, vec3f(0.0), vec3f(1.0));   // display-encoded out (sRGB-ish)
}
/* DISPERSION ADVANCED (Phase 7 continued) — CIE 1931 2-degree standard observer color-matching
   functions, 380-780nm at 5nm steps (81 samples), extracted from the color-science Python package
   (a verified/authoritative source, not hand-transcribed) and confirmed against the well-known
   landmark that y-bar peaks at exactly 1.0 at 555nm (index 35 below). Lives as inline shader
   const data on purpose — the compute stage's storage-buffer bindings have no free slot to spare,
   and this is ~2KB of extra shader source with zero binding-slot cost. Shared by every WGSL stage
   via RT_COMMON so both the tracer and a future present-pass XYZ->sRGB step can read it. */
const CIE_CMF: array<vec3f, 81> = array<vec3f, 81>(
vec3f(0.001368,0.000039,0.006450),vec3f(0.002236,0.000064,0.010550),vec3f(0.004243,0.000120,0.020050),vec3f(0.007650,0.000217,0.036210),
vec3f(0.014310,0.000396,0.067850),vec3f(0.023190,0.000640,0.110200),vec3f(0.043510,0.001210,0.207400),vec3f(0.077630,0.002180,0.371300),
vec3f(0.134380,0.004000,0.645600),vec3f(0.214770,0.007300,1.039050),vec3f(0.283900,0.011600,1.385600),vec3f(0.328500,0.016840,1.622960),
vec3f(0.348280,0.023000,1.747060),vec3f(0.348060,0.029800,1.782600),vec3f(0.336200,0.038000,1.772110),vec3f(0.318700,0.048000,1.744100),
vec3f(0.290800,0.060000,1.669200),vec3f(0.251100,0.073900,1.528100),vec3f(0.195360,0.090980,1.287640),vec3f(0.142100,0.112600,1.041900),
vec3f(0.095640,0.139020,0.812950),vec3f(0.057950,0.169300,0.616200),vec3f(0.032010,0.208020,0.465180),vec3f(0.014700,0.258600,0.353300),
vec3f(0.004900,0.323000,0.272000),vec3f(0.002400,0.407300,0.212300),vec3f(0.009300,0.503000,0.158200),vec3f(0.029100,0.608200,0.111700),
vec3f(0.063270,0.710000,0.078250),vec3f(0.109600,0.793200,0.057250),vec3f(0.165500,0.862000,0.042160),vec3f(0.225750,0.914850,0.029840),
vec3f(0.290400,0.954000,0.020300),vec3f(0.359700,0.980300,0.013400),vec3f(0.433450,0.994950,0.008750),vec3f(0.512050,1.000000,0.005750),
vec3f(0.594500,0.995000,0.003900),vec3f(0.678400,0.978600,0.002750),vec3f(0.762100,0.952000,0.002100),vec3f(0.842500,0.915400,0.001800),
vec3f(0.916300,0.870000,0.001650),vec3f(0.978600,0.816300,0.001400),vec3f(1.026300,0.757000,0.001100),vec3f(1.056700,0.694900,0.001000),
vec3f(1.062200,0.631000,0.000800),vec3f(1.045600,0.566800,0.000600),vec3f(1.002600,0.503000,0.000340),vec3f(0.938400,0.441200,0.000240),
vec3f(0.854450,0.381000,0.000190),vec3f(0.751400,0.321000,0.000100),vec3f(0.642400,0.265000,0.000050),vec3f(0.541900,0.217000,0.000030),
vec3f(0.447900,0.175000,0.000020),vec3f(0.360800,0.138200,0.000010),vec3f(0.283500,0.107000,-0.000000),vec3f(0.218700,0.081600,0.000000),
vec3f(0.164900,0.061000,0.000000),vec3f(0.121200,0.044580,0.000000),vec3f(0.087400,0.032000,0.000000),vec3f(0.063600,0.023200,0.000000),
vec3f(0.046770,0.017000,0.000000),vec3f(0.032900,0.011920,0.000000),vec3f(0.022700,0.008210,0.000000),vec3f(0.015840,0.005723,0.000000),
vec3f(0.011359,0.004102,0.000000),vec3f(0.008111,0.002929,0.000000),vec3f(0.005790,0.002091,0.000000),vec3f(0.004109,0.001484,0.000000),
vec3f(0.002899,0.001047,0.000000),vec3f(0.002049,0.000740,0.000000),vec3f(0.001440,0.000520,0.000000),vec3f(0.001000,0.000361,0.000000),
vec3f(0.000690,0.000249,0.000000),vec3f(0.000476,0.000172,0.000000),vec3f(0.000332,0.000120,0.000000),vec3f(0.000235,0.000085,0.000000),
vec3f(0.000166,0.000060,0.000000),vec3f(0.000117,0.000042,0.000000),vec3f(0.000083,0.000030,0.000000),vec3f(0.000059,0.000021,0.000000),
vec3f(0.000042,0.000015,0.000000)
);
/* linear interpolation between bracketing 5nm samples; lambda outside [380,780] clamps to the endpoint. */
fn wavelengthToXYZ(lambda: f32) -> vec3f {
  let t = clamp((lambda - 380.0) / 5.0, 0.0, 80.0);
  let i0 = u32(floor(t));
  let i1 = min(i0 + 1u, 80u);
  let f = t - floor(t);
  return mix(CIE_CMF[i0], CIE_CMF[i1], f);
}
/* CIE XYZ (D65) -> linear sRGB, verified against color-science's sRGB colorspace matrix — the D65
   white point (0.95046,1.0,1.08906) maps through this to ~(1,1,1), confirmed in the Python session
   that generated this table. WGSL mat3x3f columns are (X-coeffs, Y-coeffs, Z-coeffs) per component. */
fn xyzToLinearSRGB(xyz: vec3f) -> vec3f {
  let M = mat3x3f(vec3f(3.2406, -0.9689, 0.0557),
                   vec3f(-1.5372, 1.8758, -0.2040),
                   vec3f(-0.4986, 0.0415, 1.0570));
  return M * xyz;
}
/* DISPERSION ADVANCED — a self-consistent white-preserving spectral-to-RGB reconstruction weight.
   RT_SPEC_NORM = 400 / (linear-sRGB of a flat/white spectrum integrated 380-780nm through CIE_CMF,
   via our OWN table + xyzToLinearSRGB above) — computed once by the same offline script that
   verified the CMF table, confirmed to reconstruct exactly (1,1,1) when a hero wavelength is drawn
   uniformly over the 400nm range and averaged (the 400x cancels the 1/400 uniform-sampling pdf,
   same "×3 for a 1-of-3 discrete pick" idea sampleBSDF's basic dispersion mode already used, just
   continuous instead of 3-valued). Any single lambda's mask is highly saturated (that's the point —
   it's ONE wavelength's color) but the population average over many samples is neutral. */
const RT_SPEC_NORM: vec3f = vec3f(3.107028771736305, 3.9469367735175886, 4.120118262947799);
fn wavelengthToRGBMask(lambda: f32) -> vec3f {
  return RT_SPEC_NORM * xyzToLinearSRGB(wavelengthToXYZ(lambda));
}
/* true two-term Cauchy dispersion (n = A + B/lambda^2), continuous — A and B solved so this curve
   passes through exactly the SAME two ior offsets basic mode's discrete R(630nm)/B(465nm) bins use
   (m.ior -/+ m.dispersion*0.10), so a given material's "fire strength" reads consistently strong in
   either mode; every wavelength between and beyond those two anchors is a real smooth curve instead
   of a 3-value stairstep. dispersionMag<=0 (unset) short-circuits to the material's flat ior. */
fn cauchyIorAtLambda(iorBase: f32, dispersionMag: f32, lambda: f32) -> f32 {
  if (dispersionMag <= 0.0) { return iorBase; }
  let nR = iorBase - dispersionMag * 0.10;   // anchor at 630nm (basic mode's R bin)
  let nB = iorBase + dispersionMag * 0.10;   // anchor at 465nm (basic mode's B bin)
  let invR2 = 1.0 / (630.0 * 630.0); let invB2 = 1.0 / (465.0 * 465.0);
  let Bc = (nB - nR) / (invB2 - invR2);
  let Ac = nR - Bc * invR2;
  return Ac + Bc / (lambda * lambda);
}

@group(0) @binding(0) var<uniform> u: U;
@group(0) @binding(1) var<storage, read_write> accum: array<vec4f>;
@group(0) @binding(2) var<storage, read_write> idBuf: array<u32>;
@group(0) @binding(3) var<storage, read> nodes: array<vec4f>;   // 2 vec4 / node: [min,lf][max,count]
@group(0) @binding(4) var<storage, read> tris:  array<vec4f>;   // 3 vec4 / tri: v0(w=mat|part<<16), v1, v2
@group(0) @binding(5) var<storage, read> norms: array<vec4f>;   // 3 vec4 / tri: n0, n1, n2
@group(0) @binding(6) var<storage, read> mats:  array<vec4f>;   // 12 vec4 / material now (this comment's own vec4 count drifted stale across a few growths — see getMat()'s own struct comments for the accurate, maintained history; most recently grew 11→12 for Phase 7 INTERFERENCE's filmIor/thicknessNm)
@group(0) @binding(7) var<storage, read> envAux: array<f32>;    // [marg ch+1][cond ch*(cw+1)][pdf ch*cw]
@group(0) @binding(8) var envTex: texture_2d<f32>;
@group(0) @binding(9) var envSamp: sampler;
@group(0) @binding(10) var<storage, read> partMats: array<u32>;  // per-part material index; bit31 = hidden
/* [11] LABELS — pictures projected onto parts, each with its own finish. decal.hdr.x is the count; each label is
   six vec4 (rtLabelPack): r0 (projection 0 planar · 1 cylindrical · 2 uv · 3 box, part+1 or 0 for every part
   but the floor, opacity, finish 0 printed · 1 foil · 2 etched · 3 embossed), r1 origin + width, r2 axisU +
   height, r3 axisV + arc (cylindrical: the wrap's angle), r4 the picture's rect in the atlas, r5 (cos rot,
   sin rot, reach along the normal, 0 = unlimited). origin is the axis point for cylindrical, (u, v) for uv. */
const RT_LABELS: u32 = 32u;
struct Labels { hdr: vec4f, rec: array<vec4f, 192> };
@group(0) @binding(11) var decalTex: texture_2d<f32>;   // every label's picture, packed in one atlas
@group(0) @binding(12) var decalSamp: sampler;
@group(0) @binding(20) var matTex: texture_2d_array<f32>;   // IMAGE TEXTURES — one 1024² sRGB layer per image in rt.texLib
@group(0) @binding(21) var matSamp: sampler;
@group(0) @binding(13) var<uniform> decal: Labels;
/* [12] PAINT — per-corner vertex color+coverage, SAME triangle order as tris/norms (3 vec4/tri); brushed
   live by rtPaintDab (a BVH sphere query, no GPU readback) — no UVs, no atlas, bulletproof at mesh density. */
@group(0) @binding(14) var<storage, read> paintBuf: array<vec4f>;   // 3 vec4 / tri: c0(rgb,coverage), c1, c2
/* [Phase 13 V4b] SDF field — a baked signed distance field for ONE medium at a time. r32float is not
   filterable, so this is read with textureLoad and blended by hand (sdfAt), which also keeps it
   identical to the CPU-side rtSampleSDF that V3's analytic gate verified. */
@group(0) @binding(16) var sdfTex: texture_3d<f32>;
/* [Phase 13 V5] The same uniform now carries the FIELD STACK as well, so it is no longer "sdf info":
   the baked distance field is one term of a composed density expression (§3.5), not the whole of it.
   Deliberately still ONE small dedicated uniform rather than two more bindings or a bigger struct U —
   U's lights array sits at a hand-written float offset that has already gone stale once.
   Layer slots are fixed at 4 and the count is carried, so an unused slot is never read rather than
   being zeroed and evaluated for nothing. */
struct VolLayer {
  fao:   vec4f,   // x = frequency, y = amplitude, z = octaves, w = type (0 = unused, 1 = FBM, 2 = RIDGED, 3 = CURL_WARP)
  drift: vec4f,   // xyz = directional bias per unit time, w = speed
  seedT: vec4f,   // x = seed, y = this layer's RESOLVED time (see §6.1 — never a clock in here), zw reserved
};
struct VolInfo {
  origin: vec4f,                    // xyz = grid origin, w = voxel size
  dims:   vec4f,                    // xyz = grid dims, w = the part id this field belongs to, -1 = none
  shape:  vec4f,                    // x = skinInner, y = skinOuter, z = dissolve, w = R (bounding-sphere radius; §2.1 normalization)
  mix:    vec4f,                    // x = layer count, y = max displacement (§3.4), zw reserved
  layers: array<VolLayer, 4>,
};
@group(0) @binding(17) var<uniform> volInfo: VolInfo;
/* [15] LIGHT RIG + AFTERIMAGE — analytic disk lights, NEE-only (never inserted into the BVH, never
   hit by a camera/bounce ray — a deliberate v1 simplification: no MIS needed against BSDF-sampled
   continuation since there's no second technique that can ever reach the same light, at the cost of
   no catchlights/specular pings on mirror-sharp or clear-glass materials — a real, known v1 limit,
   not an oversight; known). Geometry (pos/radius/normal) rides u.lights (a fixed max-8 array
   inside the UNIFORM buffer — see struct U's own comment for why this isn't a storage buffer) —
   color/intensity live in a SEPARATE lightMix storage buffer the PRESENT pass alone reads (this
   shader never sees it), so a color/intensity edit is never a re-trace. */
/* BREAKUP (BREAKUP_SPEC_v00000-001) — kind reuses the old _pad slot (0 = no breakup, an
 early-out sentinel); scaleU/scaleV/rot/contrast and softness/phaseU/phaseV/seed are two new vec4.
 phaseU/phaseV/rot already carry THIS FRAME's evolved phase (driftU*t/driftV*t/spin*t folded in
 CPU-side at upload, see rtUploadLights) — the shader never sees raw time, only a frozen value, so
 a still's thousands of accumulated samples converge to a crisp pattern instead of smearing to gray. */
struct Light { pos: vec3f, radius: f32, nrm: vec3f, kind: f32,
  scaleU: f32, scaleV: f32, rot: f32, contrast: f32,
  softness: f32, phaseU: f32, phaseV: f32, seed: f32 }
fn getLight(li: u32) -> Light {
  var a: vec4f; var b: vec4f; var c: vec4f; var d: vec4f;
  if (li < 8u) { a = u.lights[li*4u]; b = u.lights[li*4u+1u]; c = u.lights[li*4u+2u]; d = u.lights[li*4u+3u]; }
  else { let k = (li - 8u)*4u; a = u.lights2[k]; b = u.lights2[k+1u]; c = u.lights2[k+2u]; d = u.lights2[k+3u]; }
  var l: Light; l.pos = a.xyz; l.radius = a.w; l.nrm = b.xyz; l.kind = b.w;
  l.scaleU = c.x; l.scaleV = c.y; l.rot = c.z; l.contrast = c.w;
  l.softness = d.x; l.phaseU = d.y; l.phaseV = d.z; l.seed = d.w;
  return l;
}
fn rot2(uv: vec2f, a: f32) -> vec2f {
  let c = cos(a); let s = sin(a);
  return vec2f(c*uv.x - s*uv.y, s*uv.x + c*uv.y);
}
/* BREAKUP mask library (BREAKUP_SPEC_v00000-001 S5) — maskEval is a pure function of
   (uv, seed, soft); every mask reuses the marble material's own noise primitives (mVnoise/mFbm/mVoro),
 already proven cheap enough to run per-hit elsewhere in this same shader. All animation (drift/spin)
 is folded into uv/rot BEFORE this call — at upload time (rtUploadLights) and in breakupFactor below —
 so this function is trivially unit-testable and every frame of a still converges to a CRISP pattern
   (never a per-sample-varying one, which would smear to gray as samples accumulate). */
fn maskEval(kind: f32, uv: vec2f, seed: f32, soft: f32) -> f32 {
  let s = max(soft, 0.001);
  if (kind < 1.5) {   // 1 blinds — duty-cycle bars across fract(uv.y)
    let f = fract(uv.y);
    return smoothstep(0.0, s, f) * smoothstep(1.0, 1.0 - s, f);
  }
  if (kind < 2.5) {   // 2 foliage — layered value/fBm noise thresholded soft: organic dapple/holes
    let n = mFbm(uv*3.0 + seed*17.0, 4, seed);
    return smoothstep(0.35 - soft, 0.35 + soft, n);
  }
  if (kind < 3.5) {   // 3 caustics — animated Voronoi edge-distance: a bright cell-boundary network, water-like
    let v = mVoro(uv*2.5 + seed*11.0, 1.0, seed);
    return smoothstep(0.0, max(soft, 0.02), v.z);
  }
  if (kind < 4.5) {   // 4 window — mullion grid: bx/by are "how much light passes" (1 mid-pane, 0 at a
    // bar) in each axis, so light only passes where BOTH axes clear a bar — min, not max, is the union
    // of the two shadow sets a real window frame casts (max would only darken where bars CROSS, i.e.
    // isolated corner dots instead of a full grid — caught by a visual screenshot check, not the
    // numeric verify, same class of catch as the HDRI strobe off-by-one bug earlier this project).
    let bx = smoothstep(0.0, s, fract(uv.x)) * smoothstep(1.0, 1.0 - s, fract(uv.x));
    let by = smoothstep(0.0, s, fract(uv.y)) * smoothstep(1.0, 1.0 - s, fract(uv.y));
    return min(bx, by);
  }
  if (kind < 5.5) {   // 5 clouds — fBm remapped soft: slow drifting overcast breakup
    let n = mFbm(uv*1.2 + seed*23.0, 5, seed);
    return smoothstep(0.4 - soft, 0.4 + soft, n);
  }
  if (kind < 6.5) {   // 6 iris — radial smoothstep: a soft circular pool/spot
    let r = length(uv);
    return 1.0 - smoothstep(0.8 - soft, 0.8 + soft, r);
  }
  if (kind < 7.5) {   // 7 water — pool caustics: thin bright ridges (with a soft glow) of two Voronoi layers over one fBm-warped
    // domain, the second turned 0.9 rad and 2.1/1.3 finer, over a bed at 0.3. A drift slides the layers at different scales, so
    // the lines wander against each other; the mean over a frame is 0.93, so the light keeps about its brightness.
    let wq = uv + 1.8*(vec2f(mFbm(uv*0.7 + seed*5.0, 3, seed), mFbm(uv*0.7 + vec2f(5.2, 1.3) + seed*5.0, 3, seed)) - vec2f(0.5));
    let a = mVoro(wq*1.3 + seed*13.0, 1.0, seed).z;
    let b = mVoro(rot2(wq, 0.9)*2.1 + vec2f(3.1, 7.7) + seed*7.0, 1.0, seed + 1.0).z;
    let w = 0.018 + soft*0.06;
    return 0.3 + 1.6*(exp(-a/w) + 0.35*exp(-a/(5.0*w)) + 0.45*exp(-b/(0.8*w)) + 0.15*exp(-b/(5.0*w)));
  }
  return 1.0;   // kind==0 (none) never actually reaches here — gated in breakupFactor's own early-out
}
/* COOKIE projection (S4) — a pinhole/gnomonic projection through the light, so the pattern spreads
   with distance exactly like a real slide projector. lt.rot/phaseU/phaseV already carry THIS FRAME's
   evolved phase (spin*t / drift*t folded in CPU-side at upload) — this function never sees raw time. */
fn breakupFactor(lt: Light, P: vec3f) -> f32 {
  if (lt.kind < 0.5) { return 1.0; }   // off — the gate that keeps a no-breakup light byte-identical
  let w = normalize(P - lt.pos);
  let f = lt.nrm;
  let up0 = select(vec3f(0.0, 1.0, 0.0), vec3f(1.0, 0.0, 0.0), abs(f.y) > 0.99);
  let right = normalize(cross(up0, f));
  let up = cross(f, right);
  let d = dot(w, f);
  if (d <= 1e-4) { return 1.0; }   // behind the light — no gating
  var uv = vec2f(dot(w, right), dot(w, up)) / d;
  uv = rot2(uv, lt.rot) * vec2f(lt.scaleU, lt.scaleV) + vec2f(lt.phaseU, lt.phaseV);
  let m = maskEval(lt.kind, uv, lt.seed, lt.softness);
  return mix(1.0, m, lt.contrast);   // contrast=0 -> 1.0 (off), contrast=1 -> full black<->white bite
}
@group(0) @binding(15) var<storage, read_write> accumLights: array<vec4f>;   // one unit-white radiance slot per light, W*H each

fn pcg(s: ptr<function, u32>) -> u32 {
  let st = *s * 747796405u + 2891336453u; *s = st;
  let w = ((st >> ((st >> 28u) + 4u)) ^ st) * 277803737u;
  return (w >> 22u) ^ w;
}
/* LOW-DISCREPANCY FIRST DIMENSIONS. The first 16 draws of a traced path (pixel jitter, lens, the first
   bounce and its light samples) come in pairs from the R2 sequence (plastic-number increments), each pair
   Cranley-Patterson rotated by a per-pixel hash and its sample order shuffled inside blocks of 64 by a
   per-pixel bijection, so two pairs never share a pattern. A pixel's samples then cover each pair's square
   evenly instead of clumping — the same expectation, less noise at a given count. Past 16 draws, and in
   every entry point that does not switch it on, rnd is plain PCG. */
var<private> ldOn: bool;
var<private> ldDim: u32;
var<private> ldSample: u32;
var<private> ldPix: u32;
fn ldHash(a: u32, b: u32) -> u32 {
  var x = (a * 0x9E3779B1u) ^ ((b + 0x7F4A7C15u) * 0x85EBCA77u);
  x ^= x >> 15u; x *= 0x2C1B3C6Du; x ^= x >> 12u; x *= 0x297A2D39u; x ^= x >> 15u; return x;
}
fn rnd(s: ptr<function, u32>) -> f32 {
  if (ldOn && ldDim < 16u) {
    let pr = ldDim >> 1u; let h = ldHash(ldPix, pr);
    let j = (((ldSample & 63u) ^ (h & 63u)) * (((h >> 6u) & 31u) * 2u + 1u)) & 63u;
    let t = (ldSample & ~63u) | j;
    let off = ldHash(ldPix, pr + 977u + (ldDim & 1u) * 131u);
    let v = off + t * select(3242174889u, 2447445414u, (ldDim & 1u) == 1u);
    ldDim = ldDim + 1u;
    return f32(v >> 8u) * 5.9604644775390625e-8;
  }
  return f32(pcg(s)) * 2.3283064365386963e-10;
}

struct Hit { t: f32, n: vec3f, gn: vec3f, mp: u32, triId: u32, bu: f32, bv: f32,
             carved: bool }   /* RELIEF MARCH v1: this hit came from the relief march, so its height is already in the geometry and the shading bump must not add it again. A flag rather than a triId sentinel (triId indexes paintBuf, so an out-of-range value there is a real read) and rather than re-deriving the cove condition at the shading site. ⚠ EVERY writer of Hit must set it — see triHit and volShellHit. */
fn triHit(ti: u32, ro: vec3f, rd: vec3f, tBest: ptr<function, f32>, h: ptr<function, Hit>) {
  let a = tris[ti*3u]; let b = tris[ti*3u+1u]; let c = tris[ti*3u+2u];
  if ((partMats[bitcast<u32>(a.w)] & 0x80000000u) != 0u) { return; }   // part hidden via eyeball
  let e1 = b.xyz - a.xyz; let e2 = c.xyz - a.xyz;
  let pv = cross(rd, e2); let det = dot(e1, pv);
  if (abs(det) < 1e-10) { return; }
  let inv = 1.0 / det;
  let tv = ro - a.xyz;
  let uu = dot(tv, pv) * inv; if (uu < 0.0 || uu > 1.0) { return; }
  let qv = cross(tv, e1);
  let vv = dot(rd, qv) * inv; if (vv < 0.0 || uu + vv > 1.0) { return; }
  let t = dot(e2, qv) * inv;
  if (t < 1e-4 || t >= *tBest) { return; }
  if (u.cutAxis >= 0.0) {   // SECTION CUT (view-only): a hit past the plane is treated as absent, revealing whatever's behind it — same rule for primary rays (intersect) and shadow rays (occluded), since both call triHit
    let p = ro + rd * t;
    let c = select(select(p.z, p.y, u.cutAxis < 1.5), p.x, u.cutAxis < 0.5) * u.cutSign;
    if (c > u.cutPos) { return; }
  }
  *tBest = t;
  let n0 = norms[ti*3u]; let n1 = norms[ti*3u+1u]; let n2 = norms[ti*3u+2u];
  var sn = normalize(n0.xyz*(1.0-uu-vv) + n1.xyz*uu + n2.xyz*vv);
  var gn = normalize(cross(e1, e2));
  if (dot(gn, sn) < 0.0) { gn = -gn; }
  (*h).t = t; (*h).n = sn; (*h).gn = gn; (*h).mp = bitcast<u32>(a.w);
  (*h).triId = ti; (*h).bu = uu; (*h).bv = vv; (*h).carved = false;   /* a triangle is never marched in v1, and this Hit may be overwriting a carved ground hit — a flag that is only ever set never clears */
}
fn boxT(ni: u32, ro: vec3f, inv: vec3f, tBest: f32) -> f32 {
  let mn = nodes[ni*2u].xyz; let mx = nodes[ni*2u+1u].xyz;
  let t0 = (mn - ro) * inv; let t1 = (mx - ro) * inv;
  let tmin = min(t0, t1); let tmax = max(t0, t1);
  let a = max(max(tmin.x, tmin.y), max(tmin.z, 0.0));
  let b = min(min(tmax.x, tmax.y), min(tmax.z, tBest));
  return select(1e30, a, a <= b);
}
/* ====== RELIEF MARCH (v1) — THE FLOOR IS CARVED, NOT SHADED TO LOOK CARVED ======
   Bump moves the shading normal and leaves the surface flat, so its mortar lines hold no shadow, catch
   no grazing light and never occlude each other. This marches the same height field as real geometry at
   INTERSECTION time, which in a path tracer is the whole point: self-shadowing, contact occlusion and
   the light that pools inside a recess all fall out of the transport rather than being faked a second
   time. The rasterizer technique this comes from has to fake its own self-shadowing with a second march
   toward the light; that hack is not ported, it is unnecessary.

   ⚠ THE FLOOR, BECAUSE THE CONSISTENCY IS STRUCTURAL THERE. groundHit is called by BOTH intersect()
   and nearestShadowHit(), so camera, bounce and shadow rays read the carved surface from ONE function
   and cannot disagree about where it is — no amplitude field or view-dependent term is needed to force
   that. The plane is also a single analytic primitive with nothing behind it and no neighbor to march
   into, so the polygon-edge seam and shadow leak that follow a triangle implementation cannot arise.
   Meshes are v2.

   ⚠ THE HEIGHT SOURCE IS bumpHeight. Do not add a second one: it would give every bump-carrying
   material two disagreeing definitions of its own surface, and no parameter matching survives a later
   edit to either. Depth is therefore the ONLY new number — frequency is m.bumpScale, which already
   exists and already round-trips. */
/* ⚠ STEP LENGTH IS THE INVARIANT, NOT STEP COUNT — the same conclusion r329 reached for the shadow
   quadrature, and it applies here for the same reason. A fixed count spread over the whole slab chord
   means the LATERAL distance between samples grows as the ray flattens: at normal incidence the chord
   is the carve depth, but at a grazing angle it is depth/|rd.n|, which is unbounded. Those are exactly
   the rays a raking light sends, so a fixed count steps clean over a crest and lets light into a recess
   the crest should be shadowing — the failure this feature exists to prevent, arriving through the
   sampling rather than through the geometry.
   So the count follows the lateral distance actually covered, holding the sample spacing near half the
   carve depth: a carve cannot express detail much finer than its own depth, so that is the scale worth
   resolving. RELIEF_STEPS becomes the FLOOR (unchanged at normal incidence, where it always was the
   whole story) and RELIEF_STEPS_MAX the runaway guard. */
const RELIEF_STEPS: u32 = 24u;
const RELIEF_STEPS_MAX: f32 = 96.0;
const RELIEF_REFINE: u32 = 5u;
/* Steps for a march of span length whose direction covers "lateral" world units per unit of t. */
fn reliefSteps(span: f32, lateral: f32, depth: f32) -> f32 {
  return clamp(ceil(span * lateral / max(depth * 0.5, 1e-6)), f32(RELIEF_STEPS), RELIEF_STEPS_MAX);
}
fn reliefSurfaceY(m: Mat, p: vec3f, depth: f32) -> f32 {
  /* INWARD ONLY: crests sit exactly ON the base plane and troughs at depth below it, so the carved
     surface never leaves the original primitive's volume. A wall then reads as mortar recessed behind
     stone rather than stone glued onto mortar, and depth = 0 is the base plane EXACTLY, with no
     epsilon to argue about.
     ⚠ bumpHeight is not normalized per kind — WOVEN returns a cell relief, GRAIN a 5-octave FBM sum
     that never reaches its own nominal maximum, GRID a bar height. So a wood carve is measurably
     shallower than its slider says and a woven one is not. Clamped, NOT rescaled per kind: the depth
     distribution has not been measured and a per-kind constant chosen by eye is the kind of tuning
     that outlives the reason for it. */
  let hb = clamp(bumpHeight(m, p, vec3f(0.0, 1.0, 0.0)), 0.0, 1.0);
  return u.groundY - depth * (1.0 - hb);
}
/* Signed clearance above the carved surface: positive is in open air, negative is inside stone. */
fn reliefF(m: Mat, ro: vec3f, rd: vec3f, t: f32, depth: f32) -> f32 {
  let p = ro + rd * t;
  return p.y - reliefSurfaceY(m, p, depth);
}
/* The cove is a sphere seen from INSIDE, so its carve displaces radially OUTWARD (into the material)
   rather than downward. Positive is open air, negative is inside stone — the same sign convention as
   reliefF, so both marches read the same way.
   The height is sampled with the cove's own inward normal, which near the floor is (0,1,0), the same
   argument bumpHeight gets from the plane. So where the sphere is tangent to the plane, under the
   subject, the two surfaces carve IDENTICALLY by construction rather than by matched constants. */
fn reliefCoveF(m: Mat, cen: vec3f, coveR: f32, ro: vec3f, rd: vec3f, t: f32, depth: f32) -> f32 {
  let p = ro + rd * t;
  let d = length(p - cen);
  let nn = (cen - p) / max(d, 1e-6);
  let hb = clamp(bumpHeight(m, p, nn), 0.0, 1.0);
  return (coveR + depth * (1.0 - hb)) - d;
}
fn groundHit(ro: vec3f, rd: vec3f, tBest: ptr<function, f32>, h: ptr<function, Hit>, primary: bool) {
  if (u.groundPart == 0xffffffffu) { return; }
  if ((partMats[u.groundPart] & 0x80000000u) != 0u) { return; }   // eyeballed off
  if (primary && u.envVis == 0u && u.backdrop.x < 0.5) {   // a white backdrop takes the flat floor: its far edge is unshadowed, so it meets the white sky without a line
    /* THE SWEPT INFINITY COVE (radius stabilized ): in surround mode the floor IS the
       backdrop — ONE analytic sphere interior, bottom tangent to groundY under the model: locally
       flat under the sculpt, sweeping up continuously into the wall. One surface, one material,
       one shading path — no second geometry, so no horizon seam can exist (a tried-and-failed
       approach of a separate bowl/dome behind an infinite plane ALWAYS seams, because the
       plane and the backdrop get different global illumination — the floor has the model's
       ambient occlusion + ground bounce, an infinitely-far backdrop does not; no shading can
       reconcile two surfaces with different GI at the horizon. The single sphere is the only
       seam-free design). Secondary + shadow rays keep the infinite plane + the full environment.

       RADIUS: the build sized the sphere per-frame from camera HEIGHT — coveR ∝ H²/dy —
       which BALLOONED as you tilted toward the floor (dy→0), flattening the ramp to nothing
       (killing the background ramp surround), and changed every frame as you orbited
       ("sometimes good, sometimes gone"). Now it's tied to the camera's ORBIT DISTANCE D, which
       is constant as you rotate → a STABLE ramp, no breathing, and scaled so it encloses big
       imported/last-sized scenes too. The only residual limit is the geometry's: a floor-tangent
       sphere cannot both keep a tight ramp AND enclose a camera at near-floor grazing — below
       ~a few degrees of elevation the ramp gently flattens (consistently, not flickering). */
    /* ⚠ FROM u.camPos, NOT ro. The comment below says "camera distance", and for a ray that has only
       ever traveled from the camera those are the same point — but a ray that crossed a medium
       boundary, a phantom shell or an isolate gem has had ro ADVANCED past it. Sizing the cove from
       that advanced origin gives those rays a DIFFERENT SPHERE, so the backdrop changes shape exactly
       along the silhouette of whatever was crossed: a dark polygon over the scene, with a horizon line
       inside it that the cove exists to make impossible. The cove is a property of the VIEW, so it has
       to be built from the view. */
    let D = length(vec3f(u.camPos.x, u.camPos.y - u.groundY, u.camPos.z));   // camera distance from the floor-origin — constant during an orbit
    let coveR = max(u.stage.x, 8.0 * D);
    let cen = vec3f(0.0, u.groundY + coveR, 0.0);
    let oc = ro - cen;
    let c2 = dot(oc, oc);
    if (c2 < coveR * coveR) {                          // camera inside the cove
      let bq = dot(oc, rd);
      let disc = bq * bq - (c2 - coveR * coveR);
      let t = -bq + sqrt(max(disc, 0.0));              // far root — the interior wall
      let gmiC = partMats[u.groundPart] & 0x7fffffffu;
      let depthC = max(mats[gmiC*13u+12u].x, 0.0);
      if (t > 1e-4 && depthC > 0.0 && t < *tBest) {
        /* ⚠ THE COVE IS CARVED, AND WITHOUT A DISTANCE TAPER ON PURPOSE. In surround mode this sphere
           IS the floor a primary ray sees, so leaving it flat meant a carved floor the camera could not
           see — the feature reaching only shadows and bounced light. And a taper is precisely what this
           surface exists to avoid: its whole design is ONE seam-free surface, so fading the carve out
           with distance would manufacture the visible band the cove was built to prevent. Cost stays
           opt-in instead: depth 0 takes the smooth branch below and pays one vec4 load. */
        let rOut = coveR + depthC;
        let disc2 = bq * bq - (c2 - rOut * rOut);
        let t2 = -bq + sqrt(max(disc2, 0.0));
        let mC = getMat(gmiC);
        /* Lateral coverage per unit t on a sphere is the component of rd perpendicular to the radius. */
        let radAt = normalize(ro + rd * t - cen);
        let latC = length(rd - radAt * dot(rd, radAt));
        let nC2 = reliefSteps(t2 - t, latC, depthC);
        let dtC = (t2 - t) / nC2;
        var tPrevC = t; var hitC = -1.0;
        if (reliefCoveF(mC, cen, coveR, ro, rd, t, depthC) <= 0.0) { hitC = t; }
        else {
          for (var i = 1u; i <= u32(nC2); i++) {
            let tc = t + dtC * f32(i);
            if (reliefCoveF(mC, cen, coveR, ro, rd, tc, depthC) <= 0.0) {
              var lo = tPrevC; var hi = tc;
              for (var k = 0u; k < RELIEF_REFINE; k++) {
                let mid = 0.5 * (lo + hi);
                if (reliefCoveF(mC, cen, coveR, ro, rd, mid, depthC) <= 0.0) { hi = mid; } else { lo = mid; }
              }
              hitC = hi; break;
            }
            tPrevC = tc;
          }
        }
        /* A crossing is guaranteed: at the outer bound the ray sits at coveR+depth, at or beyond every
           possible carved radius. Reaching here means the march never got there, so fall back to the
           smooth sphere — the backdrop must never become see-through. */
        if (hitC < 0.0) { hitC = t; }
        *tBest = hitC;
        let pC = ro + rd * hitC;
        let dC = length(pC - cen);
        let inw = (cen - pC) / max(dC, 1e-6);
        let bas = onb(inw); let tu = bas[0]; let tv = bas[1];
        let epsC = clamp(dtC * latC, 2e-4, 0.05);
        let c0 = depthC * (1.0 - clamp(bumpHeight(mC, pC, inw), 0.0, 1.0));
        let cu = depthC * (1.0 - clamp(bumpHeight(mC, pC + tu * epsC, inw), 0.0, 1.0));
        let cv = depthC * (1.0 - clamp(bumpHeight(mC, pC + tv * epsC, inw), 0.0, 1.0));
        let nC = normalize(inw + ((cu - c0) / epsC) * tu + ((cv - c0) / epsC) * tv);
        (*h).t = hitC; (*h).n = nC; (*h).gn = inw; (*h).mp = u.groundPart; (*h).carved = true;
        return;
      }
      if (t > 1e-4 && t < *tBest) {
        *tBest = t;
        let n = normalize(cen - (ro + rd * t));        // inward normal
        (*h).t = t; (*h).n = n; (*h).gn = n; (*h).mp = u.groundPart; (*h).carved = false;   /* ⚠ THE COVE IS NOT MARCHED. In surround mode (env hidden) a PRIMARY ray sees this swept sphere, not the plane, so a carved floor reaches shadow and bounce rays but not the camera. The flag must stay false here or the bump suppression strips the cove's shading height and gives it nothing back. */
      }
      return;
    }                                                  // outside (extreme zoom-out): fall through to the plane
  }
  if (abs(rd.y) < 1e-7) { return; }
  let tPlane = (u.groundY - ro.y) / rd.y;
  /* ONE vec4 load, not a getMat, so a scene with no carved floor pays almost nothing for the test —
     and the branch is uniform across the whole draw because it is a property of the MATERIAL, not of
     the hit. That is where the early-out's value is; see the header above reliefSurfaceY. */
  let gmi = partMats[u.groundPart] & 0x7fffffffu;
  let depth = max(mats[gmi*13u+12u].x, 0.0);
  if (depth <= 0.0) {
    if (tPlane < 1e-4 || tPlane >= *tBest) { return; }
    *tBest = tPlane;
    (*h).t = tPlane; (*h).n = vec3f(0.0, 1.0, 0.0); (*h).gn = vec3f(0.0, 1.0, 0.0); (*h).mp = u.groundPart; (*h).carved = false;
    return;
  }
  /* The carve occupies the slab between the base plane and depth below it, and the ray's own crossings
     of those two heights bound the march exactly — no guessing an extent. */
  let tFloor = (u.groundY - depth - ro.y) / rd.y;
  var tA = max(min(tPlane, tFloor), 1e-4);
  let tB = min(max(tPlane, tFloor), *tBest);
  if (tA >= tB) { return; }
  let m = getMat(gmi);
  let nSteps = reliefSteps(tB - tA, length(vec2f(rd.x, rd.z)), depth);
  let dt = (tB - tA) / nSteps;
  let stepCount = u32(nSteps);
  var tPrev = tA;
  var hitT = -1.0;
  if (reliefF(m, ro, rd, tA, depth) <= 0.0) { hitT = tA; }        // already under the carved surface at entry
  else {
    for (var i = 1u; i <= stepCount; i++) {
      let tc = tA + dt * f32(i);
      if (reliefF(m, ro, rd, tc, depth) <= 0.0) {
        /* Bisect the bracket the linear march found. Without this, a grazing hit stair-steps at the
           march's own resolution — visible as terracing on exactly the shallow angles the feature is
           for. Five halvings take the residual to dt/32. */
        var lo = tPrev; var hi = tc;
        for (var k = 0u; k < RELIEF_REFINE; k++) {
          let mid = 0.5 * (lo + hi);
          if (reliefF(m, ro, rd, mid, depth) <= 0.0) { hi = mid; } else { lo = mid; }
        }
        hitT = hi; break;
      }
      tPrev = tc;
    }
  }
  if (hitT < 0.0) {
    /* NO CROSSING — the right answer depends on direction, and on a heightfield over a plane the
       march is exact, so no conservative fudge is needed.
       DOWNWARD: a crossing is guaranteed at the slab's bottom, so reaching here means the march never
       got there — either numerics, or the slab was TRUNCATED by tBest/maxT, which happens for a shadow
       ray to a light sitting below groundY inside a recess. Falling back to the flat hit keeps the
       floor solid, and slightly over-occludes in that one case rather than letting light through.
       UPWARD (a shadow ray leaving a trough): no crossing is CORRECT — it cleared the crests. Reporting
       a hit here would shadow every recess that should be lit. */
    if (rd.y >= 0.0) { return; }
    hitT = tPlane;
    if (hitT < 1e-4 || hitT >= *tBest) { return; }
  }
  *tBest = hitT;
  let hp = ro + rd * hitT;
  /* THE NORMAL IS EXACT HERE, not the generic tangent-frame perturbation: the carved surface is
     y = f(x,z) over a plane, whose normal is (-df/dx, 1, -df/dz) in closed form. eps follows the
     march's own lateral step so the normal cannot resolve finer than the hit it belongs to — a fixed
     eps aliases at grazing angles, which is exactly where this feature is looked at. */
  let eps = clamp(dt * length(vec2f(rd.x, rd.z)), 2e-4, 0.05);
  let yC = reliefSurfaceY(m, hp, depth);
  let dX = (reliefSurfaceY(m, hp + vec3f(eps, 0.0, 0.0), depth) - yC) / eps;
  let dZ = (reliefSurfaceY(m, hp + vec3f(0.0, 0.0, eps), depth) - yC) / eps;
  let rn = normalize(vec3f(-dX, 1.0, -dZ));
  /* gn STAYS FLAT, and that is safe rather than lazy: the surface height depends only on x and z, so
     offsetting a secondary ray along +Y strictly increases its clearance above the carved surface. A
     heightfield cannot overhang, so there is no direction the true normal would protect against that
     straight up does not. Same split applyBump already keeps — shading normal moves, gn stays true. */
  (*h).t = hitT; (*h).n = rn; (*h).gn = vec3f(0.0, 1.0, 0.0); (*h).mp = u.groundPart; (*h).carved = true;
}
/* ====== THE FIELD'S OWN BOUNDS (Phase 13, stage V5b) ======
   WHY A FIELD MEDIUM IS NOT DELIMITED BY ITS MESH. A field medium's shape is its DENSITY, and the
   density is defined over the baked grid — which §2.1a already pads by a constant 0.35R beyond the
   surface. Ending the span at the mesh meant the medium could only ever be a fill OF the mesh: smoke
   could not leave the object it came from, which is most of what smoke does.

   The span is now the grid's box, and the box is a CONTAINER, not an edge anyone can see: at the grid
   face the distance field reads about 0.35R, far past skinOuter, so density there is exactly zero and
   the smoke has faded out long before. skinOuter is the control that decides how far it escapes —
   density survives out to F = skinOuter, i.e. skinOuter * R beyond the surface.

   Reported as an ordinary medium boundary hit so every span walk, tracking loop and shadow traversal
   downstream is untouched. Same shape as groundHit: an analytic primitive resolved against tBest
   before the BVH. A scene with no field bound returns immediately, which is what keeps the byte
   identity gates green. */
const VOL_SHELL_TRI: u32 = 0xfffffffeu;   // marks a Hit as the field's shell rather than a real triangle
fn volShellHit(ro: vec3f, rd: vec3f, tBest: ptr<function, f32>, h: ptr<function, Hit>) {
  if (volInfo.dims.w < 0.0) { return; }
  /* ⚠ HIDING THE PART MUST HIDE ITS SMOKE. The mesh used to BE the boundary, so dropping it from the
     BVH took the medium with it; the shell does not depend on the triangles, so without this an
     eyeballed-off part keeps filling the scene with the volume it no longer has. Caught by the V5
     gate's own "an EMPTY furnace measures exactly L0" control, which read 0.247 instead of 1.0 — the
     control existed precisely because "invisible" is also what an unrendered medium measures.
     Same guard, same bit, as groundHit's. */
  if ((partMats[u32(volInfo.dims.w)] & 0x80000000u) != 0u) { return; }
  let lo = volInfo.origin.xyz;
  let hi = lo + volInfo.dims.xyz * volInfo.origin.w;
  let inv = 1.0 / rd;
  let a = (lo - ro) * inv;
  let b = (hi - ro) * inv;
  let tn = min(a, b); let tf = max(a, b);
  let t0 = max(max(tn.x, tn.y), tn.z);
  let t1 = min(min(tf.x, tf.y), tf.z);
  if (t1 <= t0 || t1 <= 1e-4) { return; }                 // missed the box, or it is entirely behind
  let t = select(t1, t0, t0 > 1e-4);                      // the near face from outside, the far face from within
  if (t >= *tBest || t <= 1e-4) { return; }
  (*h).t = t; (*h).mp = u32(volInfo.dims.w);
  (*h).n = vec3f(0.0, 1.0, 0.0); (*h).gn = (*h).n;         // never read — a medium boundary is crossed, never shaded
  (*h).triId = VOL_SHELL_TRI; (*h).carved = false;
  *tBest = t;
}
fn intersect(ro: vec3f, rd: vec3f, primary: bool) -> Hit {
  var h: Hit; h.t = -1.0; h.triId = 0xffffffffu;
  var tBest = 1e30;
  let inv = 1.0 / rd;
  var stack: array<u32, 40>;
  var sp = 0;
  var node = 0u;
  groundHit(ro, rd, &tBest, &h, primary);
  volShellHit(ro, rd, &tBest, &h);
  if (arrayLength(&nodes) < 2u) { return h; }
  if (boxT(0u, ro, inv, tBest) >= 1e30) { return h; }
  loop {
    let lf = bitcast<u32>(nodes[node*2u].w);
    let count = bitcast<u32>(nodes[node*2u+1u].w);
    if (count > 0u) {
      for (var i = 0u; i < count; i++) { triHit(lf + i, ro, rd, &tBest, &h); }
      if (sp == 0) { break; } sp--; node = stack[sp];
    } else {
      var n1 = lf; var n2 = lf + 1u;
      var t1 = boxT(n1, ro, inv, tBest); var t2 = boxT(n2, ro, inv, tBest);
      if (t2 < t1) { let tn = n1; n1 = n2; n2 = tn; let tt = t1; t1 = t2; t2 = tt; }
      if (t1 >= 1e30) { if (sp == 0) { break; } sp--; node = stack[sp]; }
      else { node = n1; if (t2 < 1e30 && sp < 40) { stack[sp] = n2; sp++; } }
    }
  }
  if (h.t > 0.0 && tBest < 1e30) { h.t = tBest; }
  else if (tBest < 1e30) { h.t = tBest; }
  return h;
}
/* ====== SHADOW TRANSMITTANCE (Phase 13, stage V1) ======
   This was occluded() -> bool, the hottest function in the shader. §5.2's ratio tracking cannot be
   expressed against a boolean: a medium does not block or not-block, it attenuates, and a shadow ray
   that early-outs the moment it meets something is the classic source of volumes that look right alone
   and wrong once lit. So the answer becomes a vec3f transmittance — vec3f(1) clear, vec3f(0) blocked,
   and in V2 anything between.

   V1 CHANGES NO PIXELS. The traversal is untouched, including its early return on the first real
   blocker; only the value it reports changed. Callers multiply the shadow term into the throughput
   they already had, and (T * vec3f(1.0)) is exactly T, so a zero-medium scene renders bit-identically.
   That claim is not taken on faith — a test asserts it against the shipped
   build over a set that exercises every feature riding this function.

   ⚠ THE TWO SHADOW FUNCTIONS ARE NOW ONE. occluded() and occludedDist() were the same traversal
   written twice, deliberately, so the hot env path would not carry a branch for the finite-distance
   case. Reading them side by side they were character-for-character identical with 1e30 in one where
   the other had maxT — so the distance cap is a PARAMETER, not a branch, and the split bought
   nothing while costing a second place to forget an edit. It was about to cost more than that: V2 adds
   medium accumulation to this traversal, and maintaining that in two hand-synced copies is precisely
   how a duplicate drifts. The env caller passes 1e30 and gets exactly what it had.

   maxT is the distance cap: geometry BEHIND a finite-distance light must not count as an occluder, and
   the env (infinitely far) caps at 1e30, which is also boxT's own miss sentinel. */
const SHADOW_GROUND_MP: u32 = 0xfffffffeu;   // sentinel: the hit was the ground plane, which has no part id and is always opaque

/* MEDIUM extinction (Phase 13, stage V2) — homogeneous absorption only.
   kind = 6 packs its density scale into the veinScale slot and takes its tint from base, and the
   formula is deliberately the SAME ONE the dielectric interior already uses
   (medAbsorb = -log(base) * absorb): base reads as "the color transmitted through one scene unit", so a
   white medium is perfectly clear and density scales the optical depth from there. Reusing the
   established convention rather than inventing a second one means an author's intuition for thick
   glass transfers directly, and it is what makes an analytic Beer-Lambert reference meaningful —
   exp(-sigma * d) with this sigma is the whole model at V2, no approximation to argue about.
   V4 introduces scattering, at which point albedo stops being ignored. */
fn medSigmaT(m: Mat) -> vec3f {
  return -log(clamp(m.base, vec3f(1e-3), vec3f(1.0))) * max(m.veinScale, 0.0);
}
fn isMedium(m: Mat) -> bool { return m.kind > 5.5 && m.kind < 6.5; }   // bounded above: kind 7 (PRINT) is a surface
/* ====== MEDIUM SCATTERING (Phase 13, stage V4a — homogeneous, isotropic-to-HG) ======
   V2 shipped absorption: every real collision kills the ray. V4 adds the other half — a collision can
   instead SCATTER, which is what makes smoke read as smoke rather than as tinted glass.

   ⚠ ONE MODELING CHOICE, STATED PLAINLY RATHER THAN BURIED. Extinction here is chromatic (it comes
   from base via -log, the convention V2 validated against Beer-Lambert), but distance sampling needs a
   SCALAR. Rather than bias the absorption path that already passes an analytic gate, the two are kept
   apart: albedo == 0 keeps V2's exact per-channel Beer-Lambert untouched, and only a SCATTERING medium
   (albedo > 0) engages tracking, where the scalar majorant is the max extinction component and color
   enters through the albedo instead. That is §5.1's own model — scalar sigma_max, vec3 albedo, scalar
   survival probability — and it is the right one for the destination: smoke has essentially gray
   extinction and colored albedo. A medium with BOTH a strong tint and strong scattering is therefore
   approximated, and that is a real limitation, not a rounding error.

   The survival decision uses a SCALAR probability, per §5.1's own correction: albedo is a vec3 and
   using it directly as a probability is one of the six math errors -003 caught in -002. */
fn medAlbedo(m: Mat) -> vec3f { return clamp(m.veinCol, vec3f(0.0), vec3f(1.0)); }      // o+16..18
fn medPhaseG(m: Mat) -> f32 { return clamp(m.redox, -0.95, 0.95); }                     // o+25, 0 = isotropic
fn medMaxScatter(m: Mat) -> u32 { return u32(clamp(m.clastScale, 1.0, 256.0)); }        // o+27, deliberately NOT rt.bounces
fn medScatters(m: Mat) -> bool { let a = medAlbedo(m); return max(a.x, max(a.y, a.z)) > 1e-4; }
/* A FIELD medium must ALWAYS track, even at albedo 0: V2's analytic exp(-sigma*d) is exact only for
   constant density, so applying it to a varying field would be a quiet bias. Homogeneous + albedo 0
   keeps the analytic path untouched, which is what leaves V2's Beer-Lambert gate green. */
fn medUsesTracking(m: Mat, mp: u32) -> bool { return medScatters(m) || medHasField(m, mp); }
fn medSigmaScalar(m: Mat) -> f32 { let s = medSigmaT(m); return max(s.x, max(s.y, s.z)); }
/* The extinction of the span a ray is CURRENTLY inside, which is not the same number as the one used to
   attenuate a segment analytically. medAbsorb is zero for a scattering medium on purpose — tracking
   carries that medium's extinction — so anything asking "how dense is the thing I am standing in"
   must ask here instead, or it gets told "perfectly clear". */
fn medSpanSigma(absorb: vec3f, sigS: f32, scattering: bool) -> vec3f { return select(absorb, vec3f(sigS), scattering); }
/* Henyey-Greenstein, parameterised about the PROPAGATION direction so that g > 0 reads as forward
   scattering — the sign convention costs nothing to fix here and is a classic silent inversion.
   For HG the phase VALUE and its sampling PDF are the same function, so a phase-sampled bounce carries
   a throughput factor of exactly 1 and MIS can weight against it directly. */
fn hgPhase(g: f32, cosT: f32) -> f32 {
  let g2 = g*g;
  let d = max(1.0 + g2 - 2.0*g*cosT, 1e-6);
  return (1.0 - g2) / (4.0*PI * d * sqrt(d));
}
/* Trilinear sample of the baked field, by hand because r32float is not filterable. Mirrors
   rtSampleSDF's CPU arithmetic exactly, which is the version V3 proved against analytic sphere, torus
   and box fields — so the shader inherits that proof instead of needing its own. */
fn sdfAt(wp: vec3f) -> f32 {
  let d = volInfo.dims.xyz;
  let f = (wp - volInfo.origin.xyz) / volInfo.origin.w - vec3f(0.5);
  let i0 = floor(f); let t = f - i0;
  let mx = d - vec3f(1.0);
  var acc = 0.0;
  for (var k = 0u; k < 8u; k++) {
    let o = vec3f(f32(k & 1u), f32((k >> 1u) & 1u), f32((k >> 2u) & 1u));
    let c = clamp(i0 + o, vec3f(0.0), mx);
    let w = (o.x*t.x + (1.0-o.x)*(1.0-t.x)) * (o.y*t.y + (1.0-o.y)*(1.0-t.y)) * (o.z*t.z + (1.0-o.z)*(1.0-t.z));
    acc += w * textureLoad(sdfTex, vec3i(c), 0).x;
  }
  return acc;
}
fn medHasField(m: Mat, mp: u32) -> bool { return m.structure > 0.5 && volInfo.dims.w >= 0.0 && u32(volInfo.dims.w) == mp; }
/* ====== THE FIELD STACK (Phase 13, stage V5) — §3 ======
   A Field is a PURE function of (position, t) with NO retained state between samples, frames or
   bounces. §6.1 is the reason and it is not a style preference: a path tracer folds hundreds of samples
   into one frame, so a field that read a clock would converge to a TEMPORAL AVERAGE — smeared mush
   instead of a frozen instant. Time therefore arrives already resolved, per layer, in the uniform;
   nothing below reads a clock, a frame counter or the rng.

   The noise here is genuinely 3D. The existing mHash21/mVnoise/mFbm family is 2D and serves marble's
   TRIPLANAR path, where three 2D slices are blended by normal — that trick works on a surface and is
   meaningless inside a volume, where a 2D field extruded along any axis reads as a striped curtain.
   Same construction (hash lattice + smoothstep interpolation + octave sum), one more dimension. */
fn vHash31(p0: vec3f) -> f32 {
  var p = fract(p0 * vec3f(0.1031, 0.1030, 0.0973));
  p += vec3f(dot(p, p.yzx + vec3f(33.33)));
  return fract((p.x + p.y) * p.z);
}
fn vNoise3(x: vec3f) -> f32 {
  let i = floor(x); let f = fract(x);
  let u = f*f*(3.0 - 2.0*f);
  let c000 = vHash31(i + vec3f(0.0,0.0,0.0)); let c100 = vHash31(i + vec3f(1.0,0.0,0.0));
  let c010 = vHash31(i + vec3f(0.0,1.0,0.0)); let c110 = vHash31(i + vec3f(1.0,1.0,0.0));
  let c001 = vHash31(i + vec3f(0.0,0.0,1.0)); let c101 = vHash31(i + vec3f(1.0,0.0,1.0));
  let c011 = vHash31(i + vec3f(0.0,1.0,1.0)); let c111 = vHash31(i + vec3f(1.0,1.0,1.0));
  return mix(mix(mix(c000,c100,u.x), mix(c010,c110,u.x), u.y),
             mix(mix(c001,c101,u.x), mix(c011,c111,u.x), u.y), u.z);
}
/* Octave-summed, normalized to [0,1] by its own gain sum so amplitude is a real amount rather than a
   number whose meaning drifts with the octave count. The loop bound is a constant with an early break —
   a dynamic bound would serialise the whole warp across a workgroup. */
fn vFbm3(x0: vec3f, oct: u32, seed: f32) -> f32 {
  var v = 0.0; var a = 0.5; var norm = 0.0; var xx = x0 + vec3f(seed * 17.13, seed * 9.71, seed * 23.29);
  for (var i = 0u; i < 6u; i++) {
    if (i >= oct) { break; }
    v += a * vNoise3(xx); norm += a; xx *= 2.02; a *= 0.5;
  }
  return select(0.0, v / norm, norm > 0.0);
}
/* ⚠ WHY §3.5's MODEL ALONE CANNOT LOOK LIKE SMOKE, and what DETAIL adds. The composed density is
   1 - smoothstep(skinInner, skinOuter, F): a threshold on a distance field. Everywhere deeper than the
   ramp it SATURATES AT 1, so the layer stack can only ever perturb the surface — the interior is a
   uniform slab and the result reads as a soft-edged solid morphing about, not as smoke. That is exactly
   the "too smooth, doesn't look like smoke" report, and no amount of samples or additive amplitude
   fixes it, because the saturation is structural.
   A DETAIL layer MULTIPLIES the finished density instead of offsetting F, which is how a coverage term
   and a detail term are separated in any smoke shader worth the name: the falloff decides WHERE the
   form is, the detail decides how thick it is at each point INSIDE it. Its term is built as
   mix(1-amplitude, 1, noise) so it is bounded in [0,1] by construction — the product of the falloff
   and any number of detail terms is therefore still bounded by 1, and the homogeneous extinction
   remains a conservative majorant exactly as before. Nothing about delta tracking changes.
   This is an addition to §3.5, not a reading of it; the spec's stack is additive-only and additive-only
   cannot break the saturation. */
/* One ADDITIVE layer's contribution to F. RIDGED folds the noise about its midpoint, which is what
   turns soft billows into the wispy filaments smoke actually has. A CURL_WARP layer contributes
   nothing here — it displaces the sample position instead (§3.3), and lands with V5c. */
fn volDetail(p: vec3f, li: u32) -> f32 {
  let L = volInfo.layers[li];
  let q = (p - L.drift.xyz * (L.seedT.y * L.drift.w)) * L.fao.x;
  let n = vFbm3(q, u32(clamp(L.fao.z, 1.0, 6.0)), L.seedT.x);
  let a = clamp(L.fao.y, 0.0, 1.0);
  return mix(1.0 - a, 1.0, clamp(n, 0.0, 1.0));   // amplitude 0 = no change; 1 = the noise decides the whole density
}
fn volLayer(p: vec3f, li: u32) -> f32 {
  let L = volInfo.layers[li];
  let kind = L.fao.w;
  if (kind < 0.5 || kind > 2.5) { return 0.0; }
  let q = (p - L.drift.xyz * (L.seedT.y * L.drift.w)) * L.fao.x;   // sampling at p - drift*t makes a feature TRAVEL in the +drift direction, so a rising column is a positive Y drift
  let n = vFbm3(q, u32(clamp(L.fao.z, 1.0, 6.0)), L.seedT.x);
  let s = select(n - 0.5, (0.5 - abs(n - 0.5)) - 0.25, kind > 1.5);   // RIDGED: fold about the midpoint, then recentre
  return s * L.fao.y;
}
/* §3.3 CURL WARP — the layer that makes this read as fluid rather than as wobbling texture. The curl of
   any vector field is divergence-free, so the displacement neither compresses nor expands the form; a
   cheaper displace-by-noise warp has no such property and reads as jelly. Do not substitute one.

   THE NORMALIZATION IS LOAD-BEARING TWICE, and it is the correction that mattered most in this spec's
   review. It makes amplitude a real DISTANCE, so the control means what it says and §2.3's numbers are
   checkable; and it makes the sum of curl amplitudes an EXACT bound on displacement, which §2.1a's bake
   pad and every majorant argument depend on. Un-normalized, |curl(P)| scales with amplitude x frequency
   x octave gain and that bound is fiction. Zero where the curl vanishes, rather than a normalized
   nothing. */
/* ONE COMPONENT of the vector potential. The seed offsets (0 / 41 / 97) are the whole difference
   between the three, so this is the same arithmetic the three-component form produced — component c
   here is bit-identical to .xyz[c] there, and volPotential below is written in terms of it so the two
   cannot drift into being two definitions of the potential. */
fn volPotentialC(p: vec3f, li: u32, c: u32) -> f32 {
  let L = volInfo.layers[li];
  let oct = u32(clamp(L.fao.z, 1.0, 6.0));
  let q = (p - L.drift.xyz * (L.seedT.y * L.drift.w)) * L.fao.x;
  let so = select(select(0.0, 41.0, c == 1u), 97.0, c == 2u);
  return vFbm3(q, oct, L.seedT.x + so);
}
fn volPotential(p: vec3f, li: u32) -> vec3f {
  return vec3f(volPotentialC(p, li, 0u), volPotentialC(p, li, 1u), volPotentialC(p, li, 2u));
}
fn volCurl(p: vec3f, li: u32) -> vec3f {
  /* Forward differences: four potential evaluations rather than six. The potential is smooth at this
     step size, so a central difference buys accuracy the density expression cannot use, at 1.5x the
     cost of the most expensive thing in the field.

     ⚠ ONLY NINE OF THE TWELVE COMPONENTS ARE READ: a forward-difference curl uses each offset
     potential's OTHER TWO only, so Px.x, Py.y and Pz.z are never referenced. Request them
     individually — this layer is ~75% of the field's cost, so computing the three dead ones is a
     quarter of it wasted. Written out rather than left to driver DCE, which may not see through
     vFbm3's loop. */
  let h = max(volInfo.origin.w, 1e-4);
  let P0 = volPotential(p, li);                                 // all three components are read below
  let px = p + vec3f(h,0.0,0.0); let py = p + vec3f(0.0,h,0.0); let pz = p + vec3f(0.0,0.0,h);
  let Pxy = volPotentialC(px, li, 1u); let Pxz = volPotentialC(px, li, 2u);
  let Pyx = volPotentialC(py, li, 0u); let Pyz = volPotentialC(py, li, 2u);
  let Pzx = volPotentialC(pz, li, 0u); let Pzy = volPotentialC(pz, li, 1u);
  let c = vec3f((Pyz - P0.z) - (Pzy - P0.y),
                (Pzx - P0.x) - (Pxz - P0.z),
                (Pxy - P0.y) - (Pyx - P0.x)) / h;
  let m = length(c);
  return select(vec3f(0.0), c / m, m > 1e-6);
}
/* §3.5, composed density. F is the distance field plus every additive layer; density falls as F rises,
   so dissolve ADDS to F and raising it dissolves the form — which is what its name promises, and the
   opposite of what the un-reviewed draft of this spec did.

   TWO PROPERTIES THIS FORM IS CHOSEN TO KEEP, both load-bearing elsewhere:
   (a) density is MONOTONICALLY DECREASING in F, so bounding F from below over a region bounds density
       from above over it — the whole basis of any majorant argument.
   (b) 1 - smoothstep(..) is bounded by 1 no matter what the layers do, because they perturb F and not
       the result. So the homogeneous extinction remains a CONSERVATIVE MAJORANT for the entire field
       stack, exactly as it was for V4b's bare ramp, and delta tracking still needs no majorant grid.
   The distance is normalized by the bounding-sphere radius (§2.1) so skinInner/skinOuter mean the same
   thing on a ring and on a building. */
fn medFieldDensity(wp: vec3f) -> f32 {
  let R = max(volInfo.shape.w, 1e-6);
  let n = u32(clamp(volInfo.mix.x, 0.0, 4.0));
  /* ONE walk of the stack, in order: a CURL_WARP layer displaces the position used by everything ABOVE
     it (§3.3), and the additive layers accumulate into F at whatever position is current. With the warp
     layers authored first — how a preset is written — this reduces exactly to §3.5's composed formula.
     ⚠ THE SDF IS SAMPLED AT THE WARPED POSITION. Sampling it un-warped is the mistake §0A/M2 caught in
     the previous draft: the warp would then move only the noise and never the form, which defeats the
     one design constraint (§2.3) the whole feature is built around. */
  var x = wp;
  var acc = 0.0;
  var det = 1.0;
  for (var i = 0u; i < 4u; i++) {
    if (i >= n) { break; }
    let kind = volInfo.layers[i].fao.w;
    if (kind > 3.5)      { det *= volDetail(x, i); }                                   // DETAIL — multiplies the finished density
    else if (kind > 2.5) { x += volCurl(x, i) * volInfo.layers[i].fao.y; }             // CURL_WARP — displaces everything above it
    else                 { acc += volLayer(x, i); }                                    // FBM / RIDGED — offsets F
  }
  let F = sdfAt(x) / R + acc;
  let lo = volInfo.shape.x; let hi = max(volInfo.shape.y, lo + 1e-5);
  return (1.0 - smoothstep(lo, hi, F + volInfo.shape.z)) * det;
}
fn hgSample(g: f32, wProp: vec3f, s: ptr<function, u32>) -> vec3f {
  let u1 = rnd(s); let u2 = rnd(s);
  var cosT: f32;
  if (abs(g) < 1e-3) { cosT = 1.0 - 2.0*u1; }                       // isotropic: uniform on the sphere
  else { let sq = (1.0 - g*g) / (1.0 + g - 2.0*g*u1); cosT = (1.0 + g*g - sq*sq) / (2.0*g); }
  let sinT = sqrt(max(0.0, 1.0 - cosT*cosT));
  let phi = 2.0*PI*u2;
  return onb(wProp) * vec3f(sinT*cos(phi), sinT*sin(phi), cosT);     // onb's third column IS wProp
}

/* The lean shadow traversal, now reporting WHAT it hit instead of deciding on the spot. Stage V2 needs
   to walk past a medium boundary and keep going, which a function that returns the moment it finds
   anything cannot do; splitting the query from the decision keeps ONE traversal rather than growing a
   second one that would have to be kept in sync with this. For a scene with no media the caller below
   makes exactly the decision this function used to make inline, on the same first hit. */
struct ShadowHit { t: f32, mp: u32, hit: bool, shell: bool }   // shell = this boundary is the field's grid box, not one of its triangles
fn nearestShadowHit(ro: vec3f, rd: vec3f, maxT: f32) -> ShadowHit {
  var out: ShadowHit; out.hit = false; out.t = maxT; out.mp = 0u; out.shell = false;
  var tBest = maxT;
  var h: Hit;
  groundHit(ro, rd, &tBest, &h, false);               // plane, never the cove — env light must reach
  if (tBest < maxT) { out.hit = true; out.t = tBest; out.mp = SHADOW_GROUND_MP; return out; }   // the floor shadows like the real thing
  /* The field's shell is a boundary on the shadow side too, or a shadow ray would leave the smoke at the
     mesh while the camera ray leaves it at the shell — two traversals disagreeing about where the medium
     ends, which is the same class of bias the startField fix was about.
     ⚠ Resolved into its OWN locals and merged at the end, NOT by lowering tBest before the traversal.
     The leaf test compares tBest against its value from before each triHit call, so pre-lowering it
     would hide every real hit behind the shell's distance instead of finding the nearest. (That test
     used to read tBest < maxT, which this note warned made stale-Hit re-reads possible; it does not
     read that any more, and the reason to keep the shell out of tBest is unchanged either way.) */
  var shellT = -1.0; var shellMp = 0u;
  { var sT = maxT; var sh: Hit; volShellHit(ro, rd, &sT, &sh);
    if (sT < maxT) { shellT = sT; shellMp = sh.mp; } }
  let inv = 1.0 / rd;
  var stack: array<u32, 40>;
  var sp = 0; var node = 0u;
  var phantomSkips = 0u;   // PHANTOM: a ghost shell must NOT occlude — a shadow ray passes straight through it
  var fieldSkips = 0u;     // FIELD MEDIUM: its own triangles are not its boundary — see the leaf loop
  /* ⚠ NEITHER TEST MAY RETURN — shellT is already resolved above and returning here discards it. The
     shell box is the mesh bounds plus a 0.35R pad, i.e. strictly LARGER than the BVH root, so a shadow
     ray crossing only the pad (where curl-displaced smoke lives) misses the root and would report
     nothing in the way. Every exit falls through to the merge. intersect() does the same. */
  var bail = false;
  if (arrayLength(&nodes) >= 2u && boxT(0u, ro, inv, tBest) < 1e30) {
  loop {
    let lf = bitcast<u32>(nodes[node*2u].w);
    let count = bitcast<u32>(nodes[node*2u+1u].w);
    if (count > 0u) {
      for (var i = 0u; i < count; i++) {
        /* ⚠ "DID *THIS* CALL FIND SOMETHING NEARER" — not "has anything been found". tBest persists
           across iterations, so testing it against maxT re-enters this block with a STALE h once any
           hit exists, which would let a skip arm re-count a triangle it already skipped. */
        let tPrev = tBest;
        triHit(lf + i, ro, rd, &tBest, &h);
        if (tBest < tPrev) {
          let pm = getMat(partMats[h.mp] & 0x7fffffffu);
          /* Reopen the search only as far as the answer we already hold. Resetting flat to maxT let a
             skipped triangle re-admit candidates BEHIND an already-recorded nearer hit: they could
             never win (the record guard below rejects them) but they still consumed the skip budget and
             defeated boxT pruning for the rest of the traversal. */
          let keep = select(maxT, out.t, out.hit);
          if (pm.phantom > 0.5) { phantomSkips++; tBest = keep; if (phantomSkips > 16u) { bail = true; break; } }   // ignore this hit for occlusion purposes and keep looking past it. The bail keeps its original meaning: give up and report what was accumulated so far
          /* ⚠ A FIELD MEDIUM'S OWN TRIANGLES ARE NOT ITS BOUNDARY — the shell is — so they can never
             occlude and never toggle a span. Culled here rather than returned for the caller to
             discard: returned, each one costs a full traversal plus a fresh field quadrature for the
             sub-span it chops the chord into, and each one spends a crossing from transmittanceFrom's
             budget. Exhausting that budget mid-smoke returns the transmittance so far, i.e. too bright.
             Gated on isMedium AND medHasField, matching the caller's own pair: m.structure is an
             overloaded slot (marble stone type, Grid cell shape, weave structure), so the kind gate is
             what makes the field test mean what it says. */
          else if (isMedium(pm) && medHasField(pm, h.mp)) { fieldSkips++; tBest = keep; if (fieldSkips > 64u) { bail = true; break; } }
          else {
            /* ⚠ RECORD AND KEEP GOING — do NOT return here. As a boolean occlusion test this could stop
               at the FIRST blocking triangle it happened to meet, because any hit meant "shadowed" and
               which one was irrelevant. A medium span walk is not that test: it alternates enter/exit
               and needs the NEAREST boundary each time. Returning the first hit in BVH order meant a
               shadow ray entering a slab could be handed a face out of order, register a single
               crossing, and never accumulate the interior span at all — so a medium cast essentially
               no shadow (measured: one crossing where there should be two, transmittance 0.99 where
               the closed form wants 0.50). tBest keeps shrinking to the nearest, and the traversal's
               own boxT pruning against it now does real work. */
            /* ⚠ AND ONLY IF IT IS ACTUALLY NEARER. Both skip arms reopen tBest to look past what they
               ignored; without this guard a later FARTHER triangle then overwrites an already-recorded
               nearer hit, and the span walk needs the nearest boundary each time. With no skips tBest
               shrinks monotonically and the guard never fires, so a scene with neither renders the
               same bits. */
            if (!out.hit || tBest < out.t) { out.hit = true; out.t = tBest; out.mp = h.mp; }
          }
        }
      }
      if (bail) { break; }
      if (sp == 0) { break; } sp--; node = stack[sp];
    } else {
      var n1 = lf; var n2 = lf + 1u;
      var t1 = boxT(n1, ro, inv, tBest); var t2 = boxT(n2, ro, inv, tBest);
      if (t2 < t1) { let tn = n1; n1 = n2; n2 = tn; let tt = t1; t1 = t2; t2 = tt; }
      if (t1 >= 1e30) { if (sp == 0) { break; } sp--; node = stack[sp]; }
      else { node = n1; if (t2 < 1e30 && sp < 40) { stack[sp] = n2; sp++; } }
    }
  }
  }
  /* Every exit above now arrives HERE. Both skip bails used to return from inside the loop, which threw
     the shell away for precisely the ray that had ground through the most geometry — the one whose
     boundary mattered most. */
  if (shellT > 0.0 && (!out.hit || shellT < out.t)) { out.hit = true; out.t = shellT; out.mp = shellMp; out.shell = true; }
  return out;
}
/* V2: a shadow ray now attenuates through a medium instead of being stopped by its boundary.
   §5.2 is emphatic that this must NOT early-out — a shadow ray that gives up inside a volume is the
   classic reason a medium looks right on its own and wrong the moment it is lit. Each boundary crossing
   toggles the span and the span's own optical depth is multiplied in; a genuinely opaque surface still
   returns zero on first contact, exactly as before, so a scene with no media does the same work and
   produces the same bits.
   The 64-crossing cap is the same shape as the main path's phantomDepth/isolateSkips guards: a
   pathological or self-intersecting mesh must terminate, and giving up reports the transmittance
   accumulated so far rather than a wrong absolute. (It read 32 here long after the camera path's twin
   was raised to 64 — the two halves of one split disagreeing about how much geometry a ray may cross.) */
fn transmittanceTo(ro0: vec3f, rd: vec3f, maxT0: f32) -> vec3f { return transmittanceFrom(ro0, rd, maxT0, false, vec3f(0.0), false); }
/* THE SHADOW-SIDE STEP BUDGET — the one knob trading this feature's cost against its accuracy.
   MEASURED, not inherited. Swept 8 / 24 / 96 steps per radius against both the white furnace's field
   row and the shipped "Resin, Smoke" preset, whose DETAIL layers run at frequency 9 and 22 and are the
   highest-frequency thing the quadrature has to resolve:
     furnace deviation   8 -> 0.02%     24 -> 0.03%     96 -> 0.03%   (tolerance 1.5%)
     smoke render mean   8 -> 100.255   24 -> 100.250   96 -> 100.250
     smoke wall time     8 -> 64s       24 -> 71s       96 -> 89s
   8 is converged: it differs from 96 by 0.005% in mean and 0.001 in sd, while 96 costs 39% more for
   nothing. ⚠ WHAT IS NOT MEASURED: a user-authored field at HIGHER frequency than the shipped preset.
   If one ever aliases in shadow, this is the number to raise — and re-measure rather than guess. */
const MED_SHADOW_STEPS_PER_R: f32 = 8.0;
const MED_SHADOW_STEPS_MAX: f32 = 96.0;   // at 8 per radius this holds the rate out to a 12R chord, far past the shell's own diagonal — the cap is a runaway guard, not a working limit
/* ONE SPAN'S ATTENUATION, so the span a ray ENDS on is computed by the same code as every span it
   crosses. Keep it that way: a second copy of this quadrature is how the two drift. */
fn medSpanAtten(ro: vec3f, rd: vec3f, len: f32, sigma: vec3f, isField: bool) -> vec3f {
  if (!isField) { return exp(-sigma * len); }        // constant density — Beer-Lambert is exact, no quadrature needed
  /* A VARYING field makes the analytic exp(-sigma*d) wrong — that form is exact only for constant
     density. §5.2 reaches for ratio tracking here; this integrates the optical depth along the span
     with fixed steps instead, which for a bounded, smooth field is both unbiased in the limit and
     NOISE-FREE, where ratio tracking would inject variance into every shadow ray. It also needs no rng,
     so the shadow function keeps its signature.
     ⚠ STEP LENGTH IS THE INVARIANT, NOT STEP COUNT. A flat 24 per span made the accuracy of this
     integral a function of the medium's TRIANGLE COUNT — retessellate the same smoke and the shadow
     integral got finer. That was never physics, and with the chord now arriving whole a fixed count
     would instead stretch the same 24 samples over the full length. Clamped in FLOAT before the u32
     cast: len is a real distance, but an out-of-range float conversion is not a merely large integer. */
  let steps = clamp(ceil(len * MED_SHADOW_STEPS_PER_R / max(volInfo.shape.w, 1e-6)), 8.0, MED_SHADOW_STEPS_MAX);
  let N = u32(steps); let dt = len / steps;
  var tau = 0.0;
  for (var q = 0u; q < N; q++) { tau += medFieldDensity(ro + rd * (dt * (f32(q) + 0.5))); }
  return exp(-sigma * (tau * dt));
}
/* startIn/startSigma exist because a shadow ray does not always begin OUTSIDE every medium. A volume
   scatter happens in the middle of one, and a surface can sit inside one; in both cases the first
   boundary the ray meets is an EXIT, and a walk that assumed it started outside would toggle the wrong
   way and attenuate the empty space beyond instead of the span it actually crossed — an inversion that
   looks like "the medium casts no shadow from within". Callers outside any medium pass false and get
   exactly the code path, and the bits, they had before. */
/* ⚠ startField is the twin of startIn, and leaving it out was a real bug with a real number on it. The
   FIELD branch below was reached only via the entering test that sets spanField — so it never ran for a
   ray that BEGAN inside a field medium, which is every next-event ray cast from a volume scatter. Those
   rays attenuated with the analytic exp(-sigma*t) of a HOMOGENEOUS medium at the full majorant, while
   the tracking path they are combined with under MIS used the true tapered density. Two estimators of
   the same transmittance disagreeing is a bias, and it had a signature: a white furnace that was clean
   to 0.07-0.21% for a homogeneous medium read 5.49% DARK for a field one — dark because the majorant
   over-estimates the density it stands in for, so NEE under-contributed.
   The tell that found it: raising the quadrature from 24 steps to 192 produced a BIT-IDENTICAL render.
   A knob that changes nothing is not a well-converged knob, it is a knob nothing reads. */
fn transmittanceFrom(ro0: vec3f, rd: vec3f, maxT0: f32, startIn: bool, startSigma: vec3f, startField: bool) -> vec3f {
  var Tr = vec3f(1.0);
  var ro = ro0; var maxT = maxT0;
  var inMed = startIn; var sigma = startSigma;
  var spanField = startIn && startField;
  /* 64 matches the camera path's medDepth cap — a detailed mesh presents many crossings along one
     ray, and the two halves of that split must agree. Overrunning returns the transmittance so far,
     i.e. reads TOO BRIGHT rather than erroring. Keep them equal. */
  for (var i = 0u; i < 64u; i++) {
    let sh = nearestShadowHit(ro, rd, maxT);
    if (!sh.hit) {
      /* ⚠ THE TAIL SPAN. Reaching the light with no further boundary does not mean the ray left the
         medium — it means the medium's far side is beyond the light. A light inside the smoke (or
         inside the shell's 0.35R pad) is that case, and without this every NEE ray to it returns
         Tr = 1.0: full brightness through arbitrarily dense smoke.
         ⚠⚠ FIELD SPANS ONLY, and the narrowing is load-bearing: inMed is NOT exclusively a
         participating-medium flag — the DIELECTRIC INTERIOR shares it, since glass absorption uses the
         same Beer-Lambert convention and rides the same startSigma. Gating on inMed alone therefore
         also attenuates shadow rays inside glass. spanField is false for every dielectric, which
         separates the two exactly.
         FINITE CAPS ONLY: an env ray carries maxT = 1e30 and must meet the shell on its way out; if it
         does not, attenuating over 1e30 would paint the environment black instead of admitting a
         degenerate state.
         OPEN: the homogeneous and dielectric tails are still dropped. Closing them means deciding what
         "inside with no exit boundary" means for glass, where it is usually a near-miss on the exit
         face — a decision, not a cleanup. */
      if (inMed && spanField && maxT < 1e29) { Tr *= medSpanAtten(ro, rd, maxT, sigma, spanField); }
      break;
    }
    if (sh.mp == SHADOW_GROUND_MP) { return vec3f(0.0); }     // the ground is opaque, and carries no material to read
    let pm = getMat(partMats[sh.mp] & 0x7fffffffu);
    if (pm.kind < 5.5) { return vec3f(0.0); }                 // a real surface — blocked, same answer and same cost as before media existed
    /* The same rule as the camera path: a field medium's own triangles are not its boundary, so they
       must not toggle the span here either. The two traversals have to agree about where the medium
       ends — one walking out at the mesh while the other walks out at the shell is precisely the
       shape of the NEE-vs-tracking disagreement that cost 5.49% of the furnace.
       ⚠ Skips the TOGGLE only. The attenuation for the span just crossed still has to be applied, or a
       shadow ray would cross most of the smoke for free. */
    /* ⚠ KEPT THOUGH UNREACHABLE. nearestShadowHit culls these triangles at the leaf on the same pair
       of tests, so this cannot fire today — but the cull is the OPTIMIZATION and this is the
       CORRECTNESS RULE. Narrow the cull for any reason and the span still must not close at the mesh.
       ⚠⚠ THE CAMERA PATH MUST NOT GET THE SAME CULL, and the reason is not cost. A field medium's id
       reaches idBuf ONLY through its own mesh triangles: the firstId capture deliberately excludes
       VOL_SHELL_TRI, so the shell cannot supply it. Cull the mesh on the camera path and a medium
       silently drops out of the ALPHA MATTE. intersect() therefore keeps paying medDepth++ and a
       re-traversal per field triangle; _medium_field_cost measures that residual as the field arm
       rising 666 -> 742 ms while crossings go 2.0 -> 7.3. Pay it, or find another id source first. */
    let passThrough = !sh.shell && medHasField(pm, sh.mp);
    let entering = !inMed;
    if (inMed) { Tr *= medSpanAtten(ro, rd, sh.t, sigma, spanField); }
    if (!passThrough) {
      inMed = !inMed;
      sigma = select(vec3f(0.0), medSigmaT(pm), inMed);
      if (entering) { spanField = medHasField(pm, sh.mp); }
    }
    let adv = sh.t + 2e-4;
    ro = ro + rd * adv;
    maxT = maxT - adv;
    if (maxT <= 0.0) { break; }
  }
  return Tr;
}
fn transmittance(ro: vec3f, rd: vec3f, startIn: bool, startSigma: vec3f, startField: bool) -> vec3f { return transmittanceFrom(ro, rd, 1e30, startIn, startSigma, startField); }   // the env is infinitely far — no distance cap

/* environment — equirect; rotation in u.envRot (turns of the dome) */
fn dirToUV(d0: vec3f) -> vec2f {
  let d = normalize(d0 + vec3f(0.0, u.envH, 0.0));     // HEIGHT: pitch the dome around the model
  let uu = (atan2(d.z, d.x) + PI) / (2.0 * PI) - u.envRot;
  return vec2f(fract(uu), acos(clamp(d.y, -1.0, 1.0)) / PI);
}
fn rtLumT(c: vec3f) -> f32 { return dot(c, vec3f(0.2126, 0.7152, 0.0722)); }
fn envEval(d: vec3f) -> vec3f {
  return textureSampleLevel(envTex, envSamp, dirToUV(d), 0.0).rgb * u.envInt;
}
fn envPdfDir(d: vec3f) -> f32 {
  let uv = dirToUV(d);
  let x = min(u32(uv.x * f32(u.cdfW)), u.cdfW - 1u);
  let y = min(u32(uv.y * f32(u.cdfH)), u.cdfH - 1u);
  let p = envAux[u.pdfOff + y * u.cdfW + x];
  return p / (2.0 * PI * PI * max(sin(uv.y * PI), 1e-4));
}
struct EnvS { dir: vec3f, rad: vec3f, pdf: f32 }
fn envSample(s: ptr<function, u32>) -> EnvS {
  var es: EnvS; es.pdf = 0.0;
  let r1 = rnd(s); let r2 = rnd(s);
  /* marginal row */
  var lo = 0u; var hi = u.cdfH;
  while (hi - lo > 1u) { let mid = (lo + hi) / 2u; if (envAux[mid] <= r1) { lo = mid; } else { hi = mid; } }
  let y = lo;
  let my0 = envAux[y]; let my1 = envAux[y + 1u];
  let fv = (f32(y) + clamp((r1 - my0) / max(my1 - my0, 1e-9), 0.0, 1.0)) / f32(u.cdfH);
  /* conditional column */
  let co = u.condOff + y * (u.cdfW + 1u);
  lo = 0u; hi = u.cdfW;
  while (hi - lo > 1u) { let mid = (lo + hi) / 2u; if (envAux[co + mid] <= r2) { lo = mid; } else { hi = mid; } }
  let x = lo;
  let cx0 = envAux[co + x]; let cx1 = envAux[co + x + 1u];
  let fu = (f32(x) + clamp((r2 - cx0) / max(cx1 - cx0, 1e-9), 0.0, 1.0)) / f32(u.cdfW);
  let theta = fv * PI;
  let phi = (fu + u.envRot) * 2.0 * PI - PI;
  let st = sin(theta);
  var td = vec3f(st * cos(phi), cos(theta), st * sin(phi));
  /* inverse of the height warp: the texel direction back to a world direction */
  if (abs(u.envH) > 1e-4) {
    let h = u.envH;
    let s2 = h * td.y + sqrt(max(1.0 - h * h * (1.0 - td.y * td.y), 0.0));
    td = normalize(td * s2 - vec3f(0.0, h, 0.0));
  }
  es.dir = td;
  let p = envAux[u.pdfOff + y * u.cdfW + x];
  es.pdf = p / (2.0 * PI * PI * max(st, 1e-4));
  es.rad = textureSampleLevel(envTex, envSamp, vec2f(fu, fv), 0.0).rgb * u.envInt;
  return es;
}

/* LIGHT RIG — uniform-area disk sampling (r=sqrt(r1), same well-tested shape cosHemi already uses one
   line below in this file, just without the cosine weight — a plain uniform-area disk sample needs
   none), converted to a solid-angle pdf for NEE. onb(l.nrm) reuses the SAME branchless orthonormal
   basis the grain-axis code already relies on elsewhere in this file. */
struct LS { dir: vec3f, dist: f32, pdf: f32 }
/* EMITTER LIGHTS — a glowing part registered as a rig light (kind = -1; a gobo's kind is never negative, so
   breakupFactor's kind < 0.5 early-out already returns 1). Its record reuses the gobo words: scaleU/scaleV/rot =
   the rectangle's tangent axis, contrast/softness = its half width/half height, phaseU = the part index, phaseV =
   shape (1 = rectangle, 0 = disk of `radius`). The face's emission is lightMix; the kernel samples the face as
   an area light and the BSDF-sampled hits on it are MIS-weighted against that sample (emitMisWeight). */
fn lightIsEmitter(l: Light) -> bool { return l.kind < -0.5; }
fn lightIsRect(l: Light) -> bool { return l.kind < -0.5 && l.phaseV > 0.5; }
fn sampleLight(l: Light, hp: vec3f, s: ptr<function, u32>) -> LS {
  var ls: LS; ls.pdf = 0.0;
  let r1 = rnd(s); let r2 = rnd(s);
  var samplePos: vec3f; var area: f32;
  if (lightIsRect(l)) {
    let tt = vec3f(l.scaleU, l.scaleV, l.rot);
    samplePos = l.pos + tt * (l.contrast * (2.0 * r1 - 1.0)) + cross(l.nrm, tt) * (l.softness * (2.0 * r2 - 1.0));
    area = 4.0 * l.contrast * l.softness;
  } else {
    let rr = sqrt(r1) * l.radius; let phi = 2.0 * PI * r2;
    samplePos = l.pos + onb(l.nrm) * vec3f(rr * cos(phi), rr * sin(phi), 0.0);
    area = PI * l.radius * l.radius;
  }
  let toL = samplePos - hp;
  let dist2 = dot(toL, toL);
  if (dist2 < 1e-8) { return ls; }
  let dist = sqrt(dist2);
  let dir = toL / dist;
  let cosL = dot(-dir, l.nrm);
  if (cosL <= 1e-4) { return ls; }   // sampled the light's own back face — no emission that way
  ls.dir = dir; ls.dist = dist;
  ls.pdf = dist2 / (cosL * area);   // cosL already gated >1e-4 above, area>0 for any real light — no dead clamping needed
  return ls;
}
/* A BSDF-sampled path that lands on a registered emitter face: the weight its emission carries against the area
   sample the previous vertex took of that same face (pdfs in solid angle, the env term's own power-free form).
   1 for any hit that is not on a registered face. */
/* How far a shadow ray toward light sample `ls` may run from origin `so`. A virtual disk light is stopped 4e-4 short
   of the sample. An emitter face is real geometry in the BVH, so the ray must stop short of that face's plane
   measured from where the ray actually starts (the origin is lifted off the surface, which at a slant moves it
   a good deal closer to the plane than the sample distance says). */
fn lightShadowT(l: Light, so: vec3f, ls: LS) -> f32 {
  if (!lightIsEmitter(l)) { return ls.dist - 4e-4; }
  let dn = min(dot(ls.dir, l.nrm), -1e-3);
  return dot(l.pos - so, l.nrm) / dn - 4e-4 / max(-dn, 0.05);
}
fn emitNeeWeight(lightPdf: f32, bsdfPdf: f32) -> f32 {   // stage.w is a gate switch: 1 = no MIS, 2 = the face sample alone, 3 = BSDF hits alone; 0 in every real render
  let mode = u32(u.stage.w);
  if (mode == 1u) { return 1.0; }
  if (mode == 2u) { return 1.0; }
  if (mode == 3u) { return 0.0; }
  return lightPdf / (lightPdf + bsdfPdf);
}
fn emitMisWeight(hp: vec3f, rd: vec3f, t: f32, mp: u32, bsdfPdf: f32) -> f32 {
  let nL = min(u32(u.numLights), 16u);
  for (var li = 0u; li < nL; li++) {
    let lt = getLight(li);
    if (!lightIsEmitter(lt) || u32(lt.phaseU) != mp) { continue; }
    let cosL = -dot(rd, lt.nrm);
    if (cosL <= 1e-4) { continue; }
    let rel = hp - lt.pos;
    let pd = dot(rel, lt.nrm);
    var inside = false; var area = 0.0; var tol = 0.0;
    if (lightIsRect(lt)) {
      let tt = vec3f(lt.scaleU, lt.scaleV, lt.rot);
      tol = 2e-3 * max(lt.contrast, lt.softness) + 1e-5;
      inside = abs(dot(rel, tt)) <= lt.contrast + tol && abs(dot(rel, cross(lt.nrm, tt))) <= lt.softness + tol;
      area = 4.0 * lt.contrast * lt.softness;
    } else {
      tol = 2e-3 * lt.radius + 1e-5;
      inside = length(rel - lt.nrm * pd) <= lt.radius + tol;
      area = PI * lt.radius * lt.radius;
    }
    if (abs(pd) <= tol && inside) {
      let pdfL = t * t / (cosL * max(area, 1e-12));
      let mode = u32(u.stage.w);
      if (mode == 1u || mode == 3u) { return 1.0; }
      if (mode == 2u) { return 0.0; }
      return bsdfPdf / max(bsdfPdf + pdfL, 1e-12);
    }
  }
  return 1.0;
}
/* ---- BSDF: metallic-roughness + coat + sheen + transmission (principled-lite) ---- */
struct Mat { base: vec3f, metallic: f32, rough: f32, ior: f32, trans: f32, alpha: f32,
             emis: vec3f, sheen: f32, coat: f32, coatRough: f32,
             kind: f32, structure: f32, veinCol: vec3f, clastCol: vec3f,   // kind: 0=flat · 1=MARMO marble · 2=WOVEN cloth · 3=GRAIN wood · 4=GRID mesh/lattice · 5=MOTTLE camo · 6=MEDIUM participating media · 7=PRINT 3D-printed layers (every member past 0 reuses these same MARMO slots rather than growing the struct; structure carries marble's stone type OR Grid's cell shape OR a medium's density source; clastCol carries marble's clast tint OR Mottle's 3rd camo tone OR a medium's reserved emission color)
             veinScale: f32, veinContrast: f32, warp: f32, redox: f32,
             speckle: f32, clastScale: f32, clastRand: f32, hue: f32, seed: f32, absorb: f32,
             aniso: f32, sss: f32, dispersion: f32, bump: f32, bumpScale: f32, grainAxis: vec3f,
             phantom: f32, frontOp: f32, edgeOp: f32, falloff: f32,
             filmIor: f32, thicknessNm: f32, isolate: f32, mottleSoft: f32,
             reliefDepth: f32, texLayer: f32, texScale: f32, texMode: f32,
             weaveFade: f32, fiberT: vec3f }   // per hit, never packed: how far the weave has faded under the pixel, and the yarn on top as a world direction (resolvePatterns; zero = none)
fn getMat(i: u32) -> Mat {
  var m: Mat;
  let a = mats[i*13u]; let b = mats[i*13u+1u]; let c = mats[i*13u+2u]; let d = mats[i*13u+3u];
  let e = mats[i*13u+4u]; let g = mats[i*13u+5u]; let h2 = mats[i*13u+6u]; let k2 = mats[i*13u+7u];
  let x2 = mats[i*13u+8u]; let x3 = mats[i*13u+9u]; let x4 = mats[i*13u+10u]; let x5 = mats[i*13u+11u];
  let x6 = mats[i*13u+12u];
  m.base = a.xyz; m.metallic = a.w;
  m.rough = b.x; m.ior = b.y; m.trans = b.z; m.alpha = b.w;
  m.emis = c.xyz; m.sheen = c.w;
  m.coat = d.x; m.coatRough = d.y; m.kind = d.z; m.structure = d.w;
  m.veinCol = e.xyz; m.veinScale = e.w;
  m.clastCol = g.xyz; m.veinContrast = g.w;
  m.warp = h2.x; m.redox = h2.y; m.speckle = h2.z; m.clastScale = h2.w;
  m.clastRand = k2.x; m.hue = k2.y; m.seed = k2.z; m.absorb = k2.w;   // P0-1: Beer-Lambert absorption density
  m.aniso = x2.x; m.sss = x2.y;   // P0-3: anisotropic GGX strength (0=isotropic) · subsurface wrap-diffuse amount (0=lambert)
  m.dispersion = x2.z;   // P0-2: spectral dispersion (Abbe-ish) on the transmission lobe · 0=off (achromatic glass)
  m.bump = x2.w;   // materials Phase 3: procedural bump strength · 0=off, byte-identical to every material authored before this field existed
  m.bumpScale = x3.x;   // 10th vec4 (struct grew 9→10 to make room): independent frequency multiplier on the bump pattern — 1.0=byte-identical to pre-this-field behavior, since the original bump implementation had no way to control how fine/coarse it reads
  m.grainAxis = x3.yzw;   // materials Phase 5: authored world-space direction for oriented patterns (Woven, Aniso's brushed streak) — the 10th vec4's last 3 free floats, no struct growth. (0,0,0) = unset, byte-identical to every material authored before this field existed (falls back to the old world-Y-locked default everywhere it's read)
  m.phantom = x4.x; m.frontOp = x4.y; m.edgeOp = x4.z; m.falloff = x4.w;   // PHANTOM (11th vec4, struct grew 10→11 to make room): non-refracting facing-driven ghost shell — phantom=0 is byte-identical to every material authored before this field existed
  m.filmIor = x5.x; m.thicknessNm = x5.y;   // Phase 7 INTERFERENCE (12th vec4, struct grew 11→12): a thin-film coating on top of whatever base material this is — thicknessNm=0 is byte-identical to every material authored before this field existed
  m.isolate = x5.z;   // [13] ISOLATED GEM REFRACTION — same 12th vec4, no struct growth (x5.z/.w were free): a transmission ray already inside one isolate-flagged gem passes straight through a DIFFERENT isolate-flagged gem instead of refracting/reflecting off it, so a dense pavé setting reads as clean individual stones rather than one muddied cluster — isolate=0 is byte-identical to every material authored before this field existed
  m.reliefDepth = x6.x;   /* RELIEF MARCH v1 (13th vec4 — the 12th was full, so this is the first real struct growth since INTERFERENCE): carve depth in WORLD UNITS, not a strength. 0 = off and byte-identical to every material authored before this field existed. x6.yzw are free; spend them before growing again. */
  m.texLayer = x6.y; m.texScale = x6.z; m.texMode = x6.w;   // IMAGE: layer+1 (0 = none) · repeats · 0 = the mesh's UVs where it has them, 1 = box projection
  m.mottleSoft = x5.w;   // MOTTLE softness — same 12th vec4's last free float: 0 (default/unset) keeps mottle2D's original hard 3-way threshold byte-identical to every mottle material authored before this field existed; >0 opts a single material into the smooth-Voronoi blend below
  return m;
}
/* ====== IMAGE — a color map. The mesh's own UVs where the triangle carries them (packed two halves per
   vertex into the position/normal w slots: tris[1].w, tris[2].w, norms[0].w; norms[1].w = 1 marks a UV
   triangle), otherwise a box projection in world units blended by the normal. Returns linear rgb. ====== */
/* foot = the world-space width of one pixel's footprint at the hit (camera rays only; 0 elsewhere): the
   mip level is log2 of how many texels fall across it — the texel density is the repeat × layer size for
   Box, and the triangle's own UV-to-world area ratio for UV */
fn imageShade(m: Mat, hh: Hit, hp: vec3f, foot: f32) -> vec3f {
  let layer = i32(m.texLayer - 0.5);
  let sc = max(m.texScale, 1e-4);
  let tsz = f32(textureDimensions(matTex).x);
  if ((m.texMode < 0.5 || m.texMode > 1.5) && hh.mp != u.groundPart && hh.triId != VOL_SHELL_TRI && norms[hh.triId*3u+1u].w > 0.5) {
    let t0 = unpack2x16float(bitcast<u32>(norms[hh.triId*3u].w));
    let t1 = unpack2x16float(bitcast<u32>(tris[hh.triId*3u+1u].w));
    let t2 = unpack2x16float(bitcast<u32>(tris[hh.triId*3u+2u].w));
    var uv0 = t0 * (1.0 - hh.bu - hh.bv) + t1 * hh.bu + t2 * hh.bv;
    if (m.texMode > 1.5) { uv0.y = 1.0 - uv0.y; }   // an exporter that wrote UVs bottom-up (Rhino's glTF)
    let uv = uv0 * sc;
    var lod = 0.0;
    if (foot > 0.0) {
      let a = tris[hh.triId*3u].xyz; let e1 = tris[hh.triId*3u+1u].xyz - a; let e2 = tris[hh.triId*3u+2u].xyz - a;
      let d1 = t1 - t0; let d2 = t2 - t0;
      let uvA = abs(d1.x * d2.y - d1.y * d2.x); let wA = length(cross(e1, e2));
      lod = log2(max(foot * sqrt(uvA / max(wA, 1e-20)) * sc * tsz, 1.0));
    }
    return textureSampleLevel(matTex, matSamp, uv, layer, lod).rgb;
  }
  let lod = select(0.0, log2(max(foot * sc * tsz, 1.0)), foot > 0.0);
  let p = hp * sc;
  var w = abs(hh.n); w = w * w; w = w * w; w = w / max(w.x + w.y + w.z, 1e-6);
  let cx = textureSampleLevel(matTex, matSamp, vec2f(p.z, -p.y), layer, lod).rgb;
  let cy = textureSampleLevel(matTex, matSamp, vec2f(p.x, p.z), layer, lod).rgb;
  let cz = textureSampleLevel(matTex, matSamp, vec2f(p.x, -p.y), layer, lod).rgb;
  return cx * w.x + cy * w.y + cz * w.z;
}
/* ====== MARMO — procedural Italian marble (triplanar, by world position; ported from Designo/Marezzo) ====== */
struct MarbleOut { col: vec3f, rough: f32 }
fn mHash21(p0: vec2f) -> f32 { var p = fract(p0 * vec2f(123.34, 456.21)); p += vec2f(dot(p, p + vec2f(45.32))); return fract(p.x * p.y); }
fn mHash22(p: vec2f) -> vec2f { var a = fract(p.xyx * vec3f(123.34,234.34,345.65)); a += vec3f(dot(a, a + vec3f(34.45))); return fract(vec2f(a.x*a.y, a.y*a.z)); }
fn mVnoise(x: vec2f, seed: f32) -> f32 {
  let i = floor(x); let f = fract(x); let u = f*f*(3.0 - 2.0*f);
  let a = mHash21(i + seed);
  let b = mHash21(i + vec2f(1.0,0.0) + seed);
  let c = mHash21(i + vec2f(0.0,1.0) + seed);
  let d = mHash21(i + vec2f(1.0,1.0) + seed);
  return mix(mix(a,b,u.x), mix(c,d,u.x), u.y);
}
fn mFbm(x0: vec2f, oct: i32, seed: f32) -> f32 {
  var v = 0.0; var a = 0.5; var xx = x0;
  for (var i = 0; i < 8; i++) { if (i >= oct) { break; } v += a * mVnoise(xx, seed); xx *= 2.0; a *= 0.5; }
  return v;
}
fn mWarp(uv: vec2f, per: f32, amt: f32, seed: f32) -> vec2f {
  /* A zero period is an infinitely large pattern — there is no figure left to warp, and the divide on
     the last line would return ±inf (or NaN when amt is 0 too), which propagates all the way out
     through the shading normal and paints the surface black. Hand the coordinates back untouched. */
  if (per <= 0.0) { return uv; }
  let wx = mFbm(uv*per + vec2f(0.0,0.0), 4, seed);
  let wy = mFbm(uv*per + vec2f(5.2,1.3), 4, seed);
  let rx = mFbm(uv*per + 3.0*vec2f(wx,wy) + vec2f(1.7,9.2), 4, seed);
  let ry = mFbm(uv*per + 3.0*vec2f(wx,wy) + vec2f(8.3,2.8), 4, seed);
  return uv + amt*(vec2f(rx,ry) - vec2f(0.5))/per;
}
fn mVoro(x: vec2f, jit: f32, seed: f32) -> vec3f {     // (F1, cellId, edgeDist) — non-periodic
  let n = floor(x); let f = fract(x);
  var mr = vec2f(0.0); var mg = vec2f(0.0); var md = 8.0; var cid = 0.0;
  for (var j = -1; j <= 1; j++) { for (var i = -1; i <= 1; i++) {
    let g = vec2f(f32(i), f32(j));
    var o = mHash22(n + g + seed); o = vec2f(0.5) + (o - vec2f(0.5))*jit;
    let r = g + o - f; let d = dot(r, r);
    if (d < md) { md = d; mr = r; mg = g; cid = mHash21(n + g + seed); }
  }}
  var md2 = 8.0;
  for (var j = -2; j <= 2; j++) { for (var i = -2; i <= 2; i++) {
    let g = mg + vec2f(f32(i), f32(j));
    var o = mHash22(n + g + seed); o = vec2f(0.5) + (o - vec2f(0.5))*jit;
    let r = g + o - f;
    if (dot(mr - r, mr - r) > 1e-4) { md2 = min(md2, dot(0.5*(mr + r), normalize(r - mr))); }
  }}
  return vec3f(sqrt(md), cid, md2);
}
fn mHueShift(c: vec3f, hsh: f32) -> vec3f {
  let k = vec3f(0.57735);
  let cs = cos(hsh*6.28318530718); let sn = sin(hsh*6.28318530718);
  return c*cs + cross(k, c)*sn + k*dot(k, c)*(1.0 - cs);
}
/* PATTERN PERIOD FLOOR, RELAXABLE TO ZERO. Every pattern period carries a floor so a mid-range scale
   cannot collapse into aliasing mush. That floor also made "no pattern at all" unreachable: it held the
   period open however far down the scale went, so the bottom of the slider did nothing. Below s0 - the
   scale at which the floor used to start biting, i.e. the old slider minimum - the floor now falls away
   in proportion, reaching 0 exactly at scale 0, where the period is 0 and the pattern is infinitely
   large: flat. At or above s0 the floor is untouched, so every existing material renders identically. */
fn perFloor(scale: f32, lo: f32, s0: f32) -> f32 { return lo * clamp(scale/s0, 0.0, 1.0); }
fn marble2D(uv: vec2f, m: Mat) -> MarbleOut {          // the master marble in a 2D world plane
  let seed = m.seed;
  let per  = min(max(m.veinScale*2.0, perFloor(m.veinScale, 2.0, 0.5)), 20.0);
  let cper = min(max(m.clastScale*1.4, perFloor(m.clastScale, 2.0, 1.0)), 24.0);
  let sper = min(max(m.clastScale*2.2, perFloor(m.clastScale, 6.0, 1.0)), 40.0);
  let base = m.base; let vein = m.veinCol; let clast = m.clastCol;
  var col = base; var rough = m.rough; var ao = 1.0;
  let st = m.structure;
  if (st < 0.5) {                                      // VEINED
    let w = mWarp(uv, per, m.warp, seed);
    let field = mFbm(w*per, 6, seed);
    let band = sin(6.28318530718*(w.x*per*0.5 + field*1.2));
    let sharp = mix(0.55, 0.045, m.veinContrast);
    let vn = 1.0 - smoothstep(0.0, sharp, abs(band));
    let w2 = mWarp(uv, per, m.warp*0.6, seed);
    let band2 = sin(6.28318530718*(w2.y*per + mFbm(w2*per*2.0, 4, seed)*0.8));
    let vn2 = (1.0 - smoothstep(0.0, sharp*1.6, abs(band2))) * 0.45;
    let tone = (field - 0.5)*0.18;
    col = base*(1.0 + tone);
    col = mix(col, vein, clamp(vn + vn2, 0.0, 1.0));
    rough = m.rough + (vn+vn2)*0.05; ao = 1.0 - (vn+vn2)*0.10;
  } else if (st < 1.5) {                               // CLOUDED
    let w = mWarp(uv, per, m.warp, seed);
    let drift = mFbm(w*per*0.55, 5, seed);
    let drift2 = mFbm(w*per*1.7 + vec2f(11.0), 4, seed);
    let deep = base * vec3f(0.72,0.58,0.46);
    col = mix(base*1.10, deep, smoothstep(0.34,0.74,drift));
    col *= mix(0.90,1.07,drift2);
    let field = mFbm(w*per, 5, seed);
    let vw = mix(0.11,0.022,m.veinContrast);
    let v1 = 1.0 - smoothstep(0.0, vw, abs(sin(6.28318530718*(w.x*per*0.5 + field*1.7))));
    let v2 = 1.0 - smoothstep(0.0, vw*1.3, abs(sin(6.28318530718*(w.y*per*0.42 + field*1.3))));
    let frac = max(v1, v2*0.65);
    col = mix(col, vein, frac*m.veinContrast*0.9);
    rough = m.rough + frac*0.04; ao = 1.0 - frac*0.12 - (1.0-drift)*0.05;
  } else if (st < 2.5) {                               // BRECCIA (the redox map)
    let w = mWarp(uv, cper, 0.45*m.warp + 0.25, seed);
    let vo = mVoro(w*cper, m.clastRand, seed);
    let cid = vo.y;
    let isClast = step(cid, m.redox);
    let cj = mHash21(vec2f(cid*7.0, cid*3.1));
    let jit = mix(0.05, 0.40, isClast);
    let clastCol = clast * (1.0 + (cj-0.5)*jit*2.0);
    let matrixCol = base * (1.0 + (cj-0.5)*0.10);
    let cellCol = mix(matrixCol, clastCol, isClast);
    let vn = 1.0 - smoothstep(0.0, 0.030, vo.z);
    col = mix(cellCol, vein, clamp(vn,0.0,1.0)*m.veinContrast*(0.35+0.65*isClast));
    if (m.speckle > 0.001) {
      let fp = max(3.0, floor(cper*2.5));
      let fv = mVoro(uv*fp, 1.0, seed);
      let fl = (1.0 - smoothstep(0.05,0.11,fv.x)) * step(mHash21(vec2f(fv.y, fv.y*1.7) + seed + 3.1), m.speckle*0.6);
      col = mix(col, vein*1.02, fl*0.55*(1.0-isClast));
    }
    rough = m.rough + vn*0.06 + isClast*0.015; ao = 1.0 - vn*0.26;
  } else if (st < 3.5) {                               // SPECKLED (porphyry)
    col = base * mix(0.86, 1.12, mFbm(uv*per, 3, seed));
    let vo = mVoro(uv*sper, 0.95, seed);
    let spotSize = mix(0.05, 0.17, m.speckle);
    let spot = (1.0 - smoothstep(spotSize-0.03, spotSize+0.012, vo.x)) * step(mHash21(vec2f(vo.y, vo.y*1.7)+seed), m.speckle);
    let vo2 = mVoro(uv*sper*0.5, 0.9, seed);
    let spot2 = (1.0 - smoothstep(0.14,0.17,vo2.x)) * step(mHash21(vec2f(vo2.y*2.3, vo2.y)+seed), m.speckle*0.30);
    let ph = clamp(spot + spot2, 0.0, 1.0);
    let phc = vein * mix(0.80,1.06, mHash21(vec2f(vo.y*3.0, vo.y)));
    col = mix(col, phc, ph);
    rough = m.rough + ph*0.025; ao = 1.0 - ph*0.05;
  } else {                                             // UNIFORM (nero)
    let w = mWarp(uv, per, m.warp*0.5, seed);
    let drift = mFbm(w*per, 4, seed);
    col = base * mix(0.85,1.18,drift);
    let field = mFbm(w*per*1.3, 4, seed);
    let hair = sin(6.28318530718*(w.x*per + field*1.4));
    let hairM = (1.0 - smoothstep(0.0,0.018,abs(hair)))*0.5;
    col = mix(col, vein, hairM*m.veinContrast);
    rough = m.rough + hairM*0.03; ao = 1.0 - hairM*0.08;
  }
  col = mHueShift(col, m.hue);
  col *= mix(1.0, ao, 0.6);                            // fold AO into albedo so recesses read with no normal map
  var o: MarbleOut; o.col = max(col, vec3f(0.0)); o.rough = clamp(rough, 0.02, 1.0);
  return o;
}
fn marbleShade(m: Mat, wp: vec3f, n: vec3f) -> MarbleOut {   // triplanar — blend the 3 plane reads by |n|
  let an = pow(abs(n), vec3f(4.0));
  let wsum = an.x + an.y + an.z + 1e-5;
  let ox = marble2D(wp.yz, m);
  let oy = marble2D(wp.zx, m);
  let oz = marble2D(wp.xy, m);
  var o: MarbleOut;
  o.col   = (ox.col*an.x   + oy.col*an.y   + oz.col*an.z)   / wsum;
  o.rough = (ox.rough*an.x + oy.rough*an.y + oz.rough*an.z) / wsum;
  return o;
}
/* ====== WOVEN — procedural cloth/mesh interlace (triplanar, by world position; sibling to MARMO) ======
   Two perpendicular thread bands with a checkerboard over/under swap — a real plain-weave structure,
   not the isotropic bump-noise every "fabric" material was routed through before this (the whole reason
   this exists: a woven cloth material didn't look like cloth anywhere, isotropic blob or not). Reuses
   MARMO's own vein/warp/seed slots — kind picks the branch, so no struct growth: veinScale→thread pitch,
   veinContrast→weave depth, warp→yarn irregularity, veinCol→the second (weft) thread tint against base
   (the first/warp thread). World-axis-locked like Aniso's streak — no authored per-part direction yet,
   so it reads as real cloth on roughly planar/axis-aligned panels and can run crooked across a curved
   fold not aligned to X/Y/Z. This tradeoff was accepted deliberately: looking weird on some objects
   reads better than a fabric material that doesn't look like fabric anywhere. */
/* WEAVE STRUCTURE (m.structure, the slot MARBLE uses for stone type and GRID for cell shape — free for
   WOVEN until now, so this costs no struct growth).
   WHY it had to exist: the library shipped ten fabric families with ten different weave names — twill,
   welt, ribbon, yarn-folds — and ONE weave behind all of them. Measured: two cloth rows
   differed in nothing but woven.seed, a noise offset. Five families' worth of
   entries came back for one search and were the same cloth. A name that promises a structure the
   (no backticks in this file's WGSL — it lives inside a JS template literal; see the parse gate)
   renderer cannot draw is the redundancy, not the count.
   Each arm below is the real over/under sequence of that weave, which is what a weave IS — the thread
   geometry is shared, only the interlacing order changes:
     0 PLAIN  over 1 under 1, checkerboard          — poplin, canvas
     1 TWILL  2/2, shifted one cell per row         — the diagonal wale of denim and gabardine
     2 SATIN  5-harness, one face thread in five    — long floats, almost no relief, lustrous
     3 BASKET threads paired 2x2                    — hopsack, chunky and open
     4 RIB    the weft rides in cords across        — grosgrain, faille, welt
   The sequence is weaveOver; the yarn geometry over it is wovenCell. */
fn wMod(a: f32, n: f32) -> f32 { return fract(a / n) * n; }   // positive modulo, sign-safe
/* INTERLACED YARNS (2026-10-17, replacing one flat segment per cell). Every cell holds BOTH yarns: the warp runs
   along v at its column's centre, the weft along u at its row's, each a smooth (1 − d²) section. A yarn's
   elevation along its length is its cell's over/under blended toward the next cell's at their shared edge, so it
   arches over a crossing, dives under the next, and continues into the next cell with no cliff; the yarn passing
   underneath shows in the gap. Jitter, thickness and tint are per YARN (the column's hash for the warp, the row's
   for the weft) with a slow wobble along it, which is a slub. The old one-segment-per-cell field read as cobbles:
   a cliff at every cell edge and per-cell jitter, so no thread ever continued. */
fn weaveOver(c: vec2f, st: f32) -> f32 {   // 1 where the warp (the yarn along v) is on top in cell c
  if (st < 0.5) { return step(0.25, fract((c.x + c.y)*0.5)); }                         // PLAIN — checkerboard
  if (st < 1.5) { return 1.0 - step(2.0, wMod(c.x - c.y, 4.0)); }                       // TWILL — over 2, under 2, shifted a cell a row: the diagonal
  if (st < 2.5) { return 1.0 - step(1.0, wMod(c.x - 2.0*c.y, 5.0)); }                   // SATIN — 5-harness, never beside itself
  if (st < 3.5) { return step(0.25, fract((floor(c.x*0.5) + floor(c.y*0.5))*0.5)); }   // BASKET — the checkerboard over pairs
  return step(0.25, fract(c.y*0.5));                                                    // RIB — the face yarn follows the across-axis alone
}
struct Weave { h: f32, overU: f32, tint: f32 }   // height 0.28…1 · 1 where the warp is on top · that yarn's tint offset (−0.5…0.5)
fn wovenCell(uv: vec2f, pitch: f32, irregular: f32, seed: f32, st: f32) -> Weave {
  var aspect = vec2f(1.0, 1.0); var dip = 0.45;
  if (st > 1.5 && st < 2.5) { dip = 0.16; }                                  // SATIN — floats barely dip
  else if (st > 2.5 && st < 3.5) { aspect = vec2f(0.55, 0.55); dip = 0.5; }  // BASKET — paired yarns read coarser
  else if (st > 3.5) { aspect = vec2f(1.0, 0.42); dip = 0.6; }              // RIB — cords across, pronounced
  let p = uv * pitch * aspect;
  let cell = floor(p); let f = fract(p);
  let hw = mHash21(vec2f(cell.x, seed*1.7 + 3.1)); let hf = mHash21(vec2f(seed*2.3 + 31.7, cell.y));
  let wobW = mVnoise(vec2f(p.y*0.35, cell.x*1.37 + seed), seed) - 0.5;          // slow drift along the warp
  let wobF = mVnoise(vec2f(p.x*0.35, cell.y*1.37 + seed + 9.1), seed) - 0.5;    // and along the weft
  let cw = 0.5 + ((hw - 0.5)*0.12 + wobW*0.22) * irregular;
  let cf = 0.5 + ((hf - 0.5)*0.12 + wobF*0.22) * irregular;
  let rw = 0.46 * (1.0 + (hw - 0.5)*0.3*irregular) * (1.0 + wobW*0.25*irregular);   // half-width: thicker in a slub
  let rf = 0.46 * (1.0 + (hf - 0.5)*0.3*irregular) * (1.0 + wobF*0.25*irregular);
  let dw = (f.x - cw) / rw; let df = (f.y - cf) / rf;
  let sw = max(1.0 - dw*dw, 0.0); let sf = max(1.0 - df*df, 0.0);
  let o0 = weaveOver(cell, st);
  let ny = select(-1.0, 1.0, f.y > 0.5); let nx = select(-1.0, 1.0, f.x > 0.5);
  let oW = mix(o0, weaveOver(cell + vec2f(0.0, ny), st), 0.5*smoothstep(0.0, 0.5, abs(f.y - 0.5)));
  let oF = mix(1.0 - o0, 1.0 - weaveOver(cell + vec2f(nx, 0.0), st), 0.5*smoothstep(0.0, 0.5, abs(f.x - 0.5)));
  // fibres: fine striations along each yarn, so its face reads as spun staple rather than a smooth tube
  let fibW = mVnoise(vec2f(p.x*11.0, p.y*1.6), seed + 3.3); let fibF = mVnoise(vec2f(p.x*1.6, p.y*11.0), seed + 5.9);
  let hW = sw * (1.0 - dip*(1.0 - oW)) * (0.88 + 0.24*fibW);
  let hF = sf * (1.0 - dip*(1.0 - oF)) * (0.88 + 0.24*fibF);
  var w: Weave;
  w.h = 0.28 + 0.72*max(hW, hF);
  w.overU = select(0.0, 1.0, hW >= hF);
  w.tint = select(hf, hw, hW >= hF) - 0.5;
  return w;
}
fn wovenPitch(m: Mat) -> f32 { return clamp(m.veinScale*3.0, 3.0, 120.0); }
/* the yarn on top under a hit, as a world direction, read on the plane the triplanar blend leans on most: the warp
   runs along that plane's v, the weft along its u. The highlight then swaps between warp and weft as the weave
   does (the floats of Irawan–Marschner). */
fn wovenFiber(m: Mat, hp: vec3f, n: vec3f, far: f32) -> vec3f {
  let gr = grainRot(m); let wp = grainWP(m, gr, hp); let a = abs(grainN(m, gr, n));
  var uv = wp.xy; var du = vec3f(1.0, 0.0, 0.0); var dv = vec3f(0.0, 1.0, 0.0);
  if (a.x >= a.y && a.x >= a.z) { uv = wp.yz; du = vec3f(0.0, 1.0, 0.0); dv = vec3f(0.0, 0.0, 1.0); }
  else if (a.y >= a.z) { uv = wp.zx; du = vec3f(0.0, 0.0, 1.0); dv = vec3f(1.0, 0.0, 0.0); }
  let wv = wovenCell(uv, wovenPitch(m), m.warp, m.seed, m.structure);
  var d = select(du, dv, wv.overU > 0.5);
  if (m.structure > 1.5 && m.structure < 2.5) { d = normalize(mix(d, du, far)); }   // SATIN — past the pixel the weft floats (4 of 5 cells) set one sheen direction
  return select(d, gr * d, hasGrainAxis(m));
}
fn woven2D(uv: vec2f, m: Mat) -> MarbleOut {
  let wv = wovenCell(uv, wovenPitch(m), m.warp, m.seed, m.structure);
  var col = mix(m.veinCol, m.base, wv.overU) * (1.0 + wv.tint*0.1*clamp(m.warp + 0.3, 0.0, 1.0));   // each yarn a shade apart (heathered)
  col *= mix(1.0 - 0.26*m.veinContrast, 1.0, (wv.h - 0.28) / 0.72);   // the gap reads darker, and the normals carry the shape
  col = mHueShift(col, m.hue);
  var o: MarbleOut;
  o.col = max(col, vec3f(0.0));
  o.rough = clamp(m.rough + (1.0 - wv.h)*0.18*m.veinContrast, 0.02, 1.0);
  if (m.structure > 1.5 && m.structure < 2.5) { o.rough = clamp(o.rough - 0.22*m.rough, 0.02, 1.0); }   // SATIN — long floats present an unbroken face: glossier
  /* FOOTPRINT — a yarn smaller than the pixel fades toward the cloth's average color and adds the lost relief
     to roughness, so a far or grazing weave turns soft instead of a shimmering grid (LEAN / Toksvig) */
  if (m.weaveFade > 0.0) {   // the average keeps the structure: the warp's share of the face, the relief by its dip, satin's gloss
    let satin = m.structure > 1.5 && m.structure < 2.5;
    var dip = 0.45;
    if (satin) { dip = 0.16; } else if (m.structure > 2.5 && m.structure < 3.5) { dip = 0.5; } else if (m.structure > 3.5) { dip = 0.6; }
    let avg = mHueShift(mix(m.veinCol, m.base, select(0.5, 0.2, satin)) * (1.0 - 0.2*dip*m.veinContrast), m.hue);
    o.col = mix(o.col, max(avg, vec3f(0.0)), m.weaveFade);
    o.rough = clamp(mix(o.rough, m.rough*select(1.0, 0.78, satin) + 0.27*dip, m.weaveFade), 0.02, 1.0);
  }
  return o;
}
fn wovenShade(m: Mat, wp: vec3f, n: vec3f) -> MarbleOut {   // triplanar — blend the 3 plane reads by |n|, same as marbleShade
  let an = pow(abs(n), vec3f(4.0)); let wsum = an.x + an.y + an.z + 1e-5;
  let ox = woven2D(wp.yz, m); let oy = woven2D(wp.zx, m); let oz = woven2D(wp.xy, m);
  var o: MarbleOut;
  o.col   = (ox.col*an.x   + oy.col*an.y   + oz.col*an.z)   / wsum;
  o.rough = (ox.rough*an.x + oy.rough*an.y + oz.rough*an.z) / wsum;
  return o;
}
/* ====== GRAIN — procedural wood grain (triplanar in the AUTHORED grain-axis frame, sibling to WOVEN)
   ======
   Unlike marble/woven, wood is fundamentally directional — this is the pattern the grain axis
   (materials Phase 5) was built for. Reuses marble's own vein/warp/seed slots exactly like Woven does.
   The two triplanar faces that CONTAIN the grain axis get long fiber streaks (noise squashed hard along
   the grain, like a board's long face); the one face perpendicular to it — looking straight down the
   axis, a cut end — gets concentric growth rings instead. Same world-axis-locked-by-default tradeoff as
   Woven/Aniso when no grain axis is set: falls back to worldY as "along the grain" so old materials
   that add this pattern still get something plausible immediately, not a degenerate/undefined look. */
fn grainSide2D(uv: vec2f, m: Mat) -> MarbleOut {   // uv = (across-grain, along-grain) — long fiber streaks running along uv.y
  let seed = m.seed;
  let per = min(max(m.veinScale*4.0, perFloor(m.veinScale, 2.0, 0.5)), 40.0);   // across-grain frequency — same order of magnitude as MARMO/Woven's own per, so a unit-scale part actually shows several fiber bands instead of sitting inside one giant noise cell
  let elongation = 6.0;   // fixed stretch factor along the grain — independent of per, so it can't collapse to near-zero frequency the way per*0.1 did
  let stretched = vec2f(uv.x*per, uv.y*per/elongation);
  let fiber = mFbm(stretched, 5, seed);
  let fine  = mFbm(stretched*3.3 + vec2f(11.0, 0.0), 4, seed+7.0);
  let streak = clamp(fiber*0.6 + fine*0.4, 0.0, 1.0);
  let contrast = clamp(m.veinContrast, 0.0, 1.0);
  var o: MarbleOut;
  o.col = max(mix(m.base, m.veinCol, streak*contrast), vec3f(0.0));
  o.rough = clamp(m.rough + streak*0.08*contrast, 0.02, 1.0);
  return o;
}
fn grainEnd2D(uv: vec2f, m: Mat) -> MarbleOut {   // end grain — concentric growth rings around the axis
  let seed = m.seed;
  let per = min(max(m.veinScale*3.0, perFloor(m.veinScale, 1.5, 0.5)), 30.0);
  let r = length(uv)*per;
  let w = mFbm(uv*per*0.4 + vec2f(seed, seed*1.3), 4, seed);
  let rings = sin(6.28318530718*(r*1.3 + w*0.6));
  let contrast = clamp(m.veinContrast, 0.0, 1.0);
  let band = 1.0 - smoothstep(0.0, mix(0.6, 0.10, contrast), abs(rings));
  var o: MarbleOut;
  o.col = max(mix(m.base, m.veinCol, band*contrast), vec3f(0.0));
  o.rough = clamp(m.rough + band*0.05, 0.02, 1.0);
  return o;
}
fn grainShade(m: Mat, wpG: vec3f, nG: vec3f) -> MarbleOut {   // wpG/nG are ALREADY rotated into grain-local space (Z = along the axis) by the caller
  let an = pow(abs(nG), vec3f(4.0)); let wsum = an.x + an.y + an.z + 1e-5;
  let s1 = grainSide2D(vec2f(wpG.y, wpG.z), m);   // YZ face (facing local X) — contains the grain axis
  let s2 = grainSide2D(vec2f(wpG.x, wpG.z), m);   // ZX face (facing local Y) — contains the grain axis
  let e  = grainEnd2D(vec2f(wpG.x, wpG.y), m);    // XY face (facing local Z, i.e. straight down the axis) — the cut end
  var o: MarbleOut;
  o.col   = (s1.col*an.x   + s2.col*an.y   + e.col*an.z)   / wsum;
  o.rough = (s1.rough*an.x + s2.rough*an.y + e.rough*an.z) / wsum;
  return o;
}
/* ====== GRID — procedural mesh/lattice (triplanar, world position; sibling to WOVEN/GRAIN) ======
   A regular periodic bar pattern — square, circular, or diamond cells — for perforated-mesh and lattice
   materials the generic isotropic-blob bump couldn't tell apart from each other (a circular mesh and a
   square mesh looked identical). Color/relief only, like Woven/Grain, not real geometric holes — a true
   perforated grille with actual see-through holes needs real alpha-cutout geometry, a separate, bigger
   feature (Rendre's whole material system is texture-free/no-UVs by design). Reuses MARMO's structure
   slot to pick the cell shape (0=square, 1=circular, 2=diamond) and its vein/warp slots for bar color,
   pitch, thickness — same no-struct-growth pattern as Woven/Grain. Same grain-axis rotation Woven gets
   (a mesh grid still has a natural "aligned to this face" direction), same world-axis-locked-by-default
   tradeoff when no axis is set. */
fn gridCellDist(cell: vec2f, structure: f32) -> f32 {
  if (structure < 0.5) { return max(abs(cell.x), abs(cell.y)); }        // square cell
  else if (structure < 1.5) { return length(cell); }                    // circular cell
  else { return abs(cell.x) + abs(cell.y); }                            // diamond cell
}
fn gridBarHeight(uv: vec2f, per: f32, thickness: f32, structure: f32) -> f32 {
  let cell = fract(uv*per) - vec2f(0.5);
  let d = gridCellDist(cell, structure);
  return 1.0 - smoothstep(thickness-0.02, thickness+0.02, d);   // 1 = on the bar/frame, 0 = in the hole
}
fn grid2D(uv: vec2f, m: Mat) -> MarbleOut {
  let per = clamp(m.veinScale*4.0, 2.0, 160.0);   // ceiling doubled again to match Pitch's doubled range, same reason as Woven's
  let thickness = 0.5*(1.0 - clamp(m.veinContrast, 0.0, 0.92));   // contrast controls bar thickness — clamped <1 so there's always some visible hole
  let inBar = gridBarHeight(uv, per, thickness, m.structure);
  var o: MarbleOut;
  o.col = max(mix(m.base, m.veinCol, inBar), vec3f(0.0));
  o.rough = clamp(m.rough + inBar*0.05, 0.02, 1.0);
  return o;
}
fn gridShade(m: Mat, wp: vec3f, n: vec3f) -> MarbleOut {   // triplanar — blend the 3 plane reads by |n|, same as marbleShade/wovenShade
  let an = pow(abs(n), vec3f(4.0)); let wsum = an.x + an.y + an.z + 1e-5;
  let ox = grid2D(wp.yz, m); let oy = grid2D(wp.zx, m); let oz = grid2D(wp.xy, m);
  var o: MarbleOut;
  o.col   = (ox.col*an.x   + oy.col*an.y   + oz.col*an.z)   / wsum;
  o.rough = (ox.rough*an.x + oy.rough*an.y + oz.rough*an.z) / wsum;
  return o;
}
/* ====== MOTTLE — procedural multi-tone patch pattern (triplanar, world position; sibling to
   WOVEN/GRAIN/GRID) ======
   For camo/disruptive-pattern materials, which are a fundamentally different problem from every other
   pattern here: their whole identity is a multi-color 2D blotch, not a single accent color over a base
   or a surface relief — before this they had nowhere to go but bump=0 and a single flat averaged tint,
   losing the one thing their name promised. Uses marble's own warped-Voronoi cells (mWarp/mVoro) to get
   organic, non-repeating blob edges, then hashes each cell to ONE of THREE tones — base, veinCol, and
   (newly, for this pattern only) clastCol, marble's own third color slot, unused by Woven/Grain/Grid —
   so this is the one pattern of the four that needed a real third color, not just reused-slot juggling.
   Deliberately NOT wired into bumpHeight: camo's identity is color, not relief, so it falls through to
   the same generic isotropic bump every material had before Woven/Grain/Grid existed — appropriate here
   (real disruptive-pattern fabric doesn't have a strong directional texture), not an oversight.
   mottleSoft (opt-in, default 0) is the one exception to "hard edges everywhere": real disruptive-pattern
   fabric wants the crisp cell boundary mVoro/the hash-threshold below already give it, but an oxidized
   patina (a weathered copper) reads as soft overlapping blotches, not cut fabric panels — no single mottle
   material should be forced to choose one look for every use. mVoroF1F2 finds the true two nearest
   feature points (a second search, distinct from mVoro's bisector-edge-distance return, since blending
   needs an actual second CELL's color, not just a distance to the boundary) and mottleTone blends between
   them by how close F2 is to F1 — near a boundary the two are nearly equal so the blend sits near 50/50,
   deep inside a cell F2 is much larger than F1 so it falls back to that cell's own solid color, matching
   the soft=0 branch's look in the interior and only softening at the seams. */
fn mVoroF1F2(x: vec2f, jit: f32, seed: f32) -> vec4f {     // (F1, id1, F2, id2) — true nearest-two Worley
  let n = floor(x); let f = fract(x);
  var d1 = 8.0; var id1 = 0.0; var d2 = 8.0; var id2 = 0.0;
  for (var j = -1; j <= 1; j++) { for (var i = -1; i <= 1; i++) {
    let g = vec2f(f32(i), f32(j));
    var o = mHash22(n + g + seed); o = vec2f(0.5) + (o - vec2f(0.5))*jit;
    let r = g + o - f; let d = dot(r, r);
    let id = mHash21(n + g + seed);
    if (d < d1) { d2 = d1; id2 = id1; d1 = d; id1 = id; } else if (d < d2) { d2 = d; id2 = id; }
  }}
  return vec4f(sqrt(d1), id1, sqrt(d2), id2);
}
fn mottleTone(cid: f32, m: Mat, seed: f32) -> vec3f {
  let h = mHash21(vec2f(cid*7.0 + seed, cid*3.1 + seed*1.7));
  if (h < 0.34) { return m.base; } else if (h < 0.67) { return m.veinCol; } else { return m.clastCol; }
}
fn mottle2D(uv: vec2f, m: Mat) -> MarbleOut {
  let seed = m.seed;
  let per = min(max(m.veinScale*2.0, perFloor(m.veinScale, 1.0, 0.5)), 20.0);
  let warped = mWarp(uv, per, m.warp, seed);
  var col: vec3f;
  if (m.mottleSoft > 0.001) {
    let vf = mVoroF1F2(warped*per, 0.9, seed);
    let c1 = mottleTone(vf.y, m, seed); let c2 = mottleTone(vf.w, m, seed);
    let width = mix(0.004, 0.60, m.mottleSoft);
    let t = smoothstep(0.0, width, vf.z - vf.x);
    col = mix(c2, c1, t);
  } else {
    let vo = mVoro(warped*per, 0.9, seed);
    let h = mHash21(vec2f(vo.y*7.0 + seed, vo.y*3.1 + seed*1.7));
    if (h < 0.34) { col = m.base; } else if (h < 0.67) { col = m.veinCol; } else { col = m.clastCol; }
  }
  var o: MarbleOut;
  o.col = max(col, vec3f(0.0));
  o.rough = m.rough;
  return o;
}
fn mottleShade(m: Mat, wp: vec3f, n: vec3f) -> MarbleOut {   // triplanar — blend the 3 plane reads by |n|, same as marbleShade/wovenShade
  let an = pow(abs(n), vec3f(4.0)); let wsum = an.x + an.y + an.z + 1e-5;
  let ox = mottle2D(wp.yz, m); let oy = mottle2D(wp.zx, m); let oz = mottle2D(wp.xy, m);
  var o: MarbleOut;
  o.col   = (ox.col*an.x   + oy.col*an.y   + oz.col*an.z)   / wsum;
  o.rough = (ox.rough*an.x + oy.rough*an.y + oz.rough*an.z) / wsum;
  return o;
}
fn onb(n: vec3f) -> mat3x3f {                 // branchless orthonormal basis (Duff et al.)
  let s = select(-1.0, 1.0, n.z >= 0.0);
  let a = -1.0 / (s + n.z); let b = n.x * n.y * a;
  return mat3x3f(vec3f(1.0 + s*n.x*n.x*a, s*b, -s*n.x), vec3f(b, s + n.y*n.y*a, -n.y), n);
}
/* materials Phase 5 — GRAIN AXIS: an authored, per-material world-space direction that replaces the two
   previously-unsteerable defaults (Woven's raw-world-XYZ triplanar, Aniso's world-Y circumferential
   streak) with something the part can actually be aimed along. onb() is reused here on the AXIS itself
   (not the surface normal) to build a stable rotation into "grain-local" space: column 2 of the result
   is the axis, so transposing it and multiplying a world vector re-expresses that vector as if the axis
   were world-Z. (0,0,0) means unset — grainWP/grainN below become no-ops (byte-identical to every
   material authored before this field existed, which had no grain axis to speak of). */
fn hasGrainAxis(m: Mat) -> bool { return dot(m.grainAxis, m.grainAxis) > 1e-6; }
fn grainRot(m: Mat) -> mat3x3f { return onb(select(vec3f(0.0,1.0,0.0), normalize(m.grainAxis), hasGrainAxis(m))); }
fn grainWP(m: Mat, rot: mat3x3f, wp: vec3f) -> vec3f { return select(wp, transpose(rot) * wp, hasGrainAxis(m)); }
fn grainN(m: Mat, rot: mat3x3f, n: vec3f) -> vec3f { return select(n, transpose(rot) * n, hasGrainAxis(m)); }
/* ====== PRINT — a 3D-printed surface: FDM extrusion beads or SLA slices stacked along the grain axis (world-up when
   unset, so the layers lie parallel to the ground). MARMO slots reused: veinScale = layers per scene unit (packed
   from a layer height in mm through rtMMPerUnit, so 0.2 mm reads 0.2 mm whatever the model's span) · clastScale =
   top-face extrusion lines per unit · veinContrast = groove darkening · warp = per-layer wobble · structure 0=FDM
   (a bulging bead per layer; top faces carry the 45° solid-infill lines) 1=SLA (a near-flat slice, no top lines). Heights are in LAYER units; applyBump turns
   them into world units with 1/L, so the relief's slope is independent of the model's scale.
   Where the print sits (every one 0 when unset, which leaves the pattern exactly as before these existed):
   veinCol = the print's anchor in world units (the plate axis through it, the first layer's foot on it) · redox = the
   first layer's height in layers (boundaries at origin + k layers above it, one taller layer below) · speckle = the top
   pattern (0 = 45° lines, 1 = rings about the axis) · clastRand = the bottom (0 = as the top, 1 = 45° lines, 2 = rings,
   3 = glass: the face printed on the bed, smooth and glossy with faint rings) · hue = a spiral's direction (+1 rising
   counter-clockwise seen from above, -1 clockwise, 0 flat layers) · clastCol.x = the spiral's seam angle in radians,
   clastCol.y = the height in layers above the anchor where the spiral starts. */
struct PrintOut { h: f32, groove: f32, layerVar: f32, gloss: f32 }
fn printBead(t: f32) -> f32 { return sqrt(max(0.0, 1.0 - (2.0*t - 1.0)*(2.0*t - 1.0))); }   // a bead's rounded outer face: 1 at the crest, 0 at the groove
fn printField(m: Mat, wp: vec3f, n: vec3f) -> PrintOut {
  let rot = grainRot(m); let lp = transpose(rot) * wp; let ln = transpose(rot) * n;   // lp.z runs up the build axis
  let lc = transpose(rot) * m.veinCol;   // the anchor in the same frame: lp - lc is measured from the plate axis and the bed
  let q = lp.xy - lc.xy;
  let L = max(m.veinScale, 1.0);
  let hb = (lp.z - lc.z) * L;   // layers above the bed
  let O = m.redox;
  var hz = hb - O;
  if (abs(m.hue) > 0.5 && hb >= m.clastCol.y) {   // a spiral: the layer phase advances one layer per turn about the axis
    hz = hz - sign(m.hue) * fract((atan2(q.y, q.x) - m.clastCol.x) * 0.15915494);
  }
  var li = floor(hz); var t = hz - li;
  if (O > 0.0 && hb >= 0.0 && hb < O) { li = -1.0; t = hb / O; }   // the first layer, origin tall, sits on the bed
  let r = mHash21(vec2f(li, m.seed*7.0));   // one draw per layer
  let wob = clamp(m.warp, 0.0, 1.0);
  let bead = printBead(t) * (1.0 + wob * 0.6 * (r - 0.5));
  /* On a wall the surface is the beads' rounded faces. On a shallow slope it is a staircase: each layer is cut at
     one contour and overshoots the nominal surface by more the flatter the slope — a ramp inside the layer and a
     riser at its boundary (signed by ln.z, so an overhang steps the other way). The dome-top contour rings come
     from this term; the bead alone fades to nothing there. */
  let beadAmp = select(0.4, 0.15, m.structure > 0.5);   // an FDM bead bulges; a cured SLA slice barely does
  let hSide = mix(beadAmp * bead, ln.z * (t - 0.5), ln.z * ln.z);
  let Lw = max(m.clastScale, 1.0);
  let bot = m.clastRand;
  let down = ln.z < 0.0 && bot > 0.5;
  let glass = down && bot > 2.5 && hb <= max(O, 1.0) + 0.25;   // only the face that lay on the bed is glass
  let fm = select(m.speckle, select(bot - 1.0, 1.0, bot > 2.5), down);   // 0 = 45° lines, 1 = rings about the axis
  let tq = select(fract((q.x + q.y) * 0.70710678 * Lw), fract(length(q) * Lw), fm > 0.5);   // top solid infill: parallel lines at 45°, or concentric rings
  let beadTop = printBead(tq);
  let wTop = select(0.0, smoothstep(0.985, 0.999, abs(ln.z)), m.structure < 0.5);
  var o: PrintOut;
  o.h = mix(hSide, 0.4 * beadTop, wTop);
  o.groove = mix(pow(1.0 - clamp(printBead(t), 0.0, 1.0), 1.5), pow(1.0 - beadTop, 1.5), wTop);
  o.layerVar = 1.0 + wob * 0.10 * (r - 0.5);
  o.gloss = 0.0;
  if (glass) {   // printed against glass: the rings are faint and the face shines
    let wg = smoothstep(0.985, 0.999, -ln.z);
    o.h = mix(o.h, 0.04 * beadTop, wg);
    o.groove = mix(o.groove, 0.12 * pow(1.0 - beadTop, 1.5), wg);
    o.gloss = wg;
  }
  return o;
}
fn printShade(m: Mat, wp: vec3f, n: vec3f) -> MarbleOut {
  let o = printField(m, wp, n);
  let c = clamp(m.veinContrast, 0.0, 1.0);
  var r: MarbleOut;
  r.col = m.base * (1.0 - c * o.groove) * o.layerVar;
  r.rough = clamp(m.rough + c * 0.3 * o.groove, 0.0, 1.0);
  if (o.gloss > 0.0) { r.rough = mix(r.rough, min(m.rough, 0.06), o.gloss); }
  return r;
}
/* ====== PROCEDURAL BUMP (materials Phase 3) — normal-only perturbation from a procedural height ======
   Reuses marble's own warped-fbm building blocks (mWarp/mFbm) rather than inventing a second noise
   system: a material WITH a pattern (m.kind>0.5) gets a bump field drawn from that same pattern's
   veinScale/warp/seed, so the bump reads as belonging to the visible marble, not a mismatched overlay;
   a material with no pattern gets the same math fed its own (JS-packed, currently-zero) veinScale/warp/
   seed slots as a generic fallback — different-looking per material via base color/seed, cheap, no new
   per-material JS fields required. Bump initially had no user-facing scale control at all —
   the frequency above was entirely DERIVED (from veinScale when a pattern exists, or a
   fixed clamp floor when not) with no user-facing control at all. bumpScale is a plain multiplier on
   TOP of that derived frequency (default 1.0, byte-identical to prior behavior) rather than a
   replacement — keeps bump correlated with a material's own marble pattern when one exists (the original
   design intent) while making it genuinely adjustable either way. */
fn bumpField(uv: vec2f, per: f32, warp: f32, seed: f32) -> f32 {
  let w = mWarp(uv, per, warp, seed);
  return mFbm(w * per, 5, seed);
}
fn bumpHeight(m: Mat, wp: vec3f, n: vec3f) -> f32 {
  let an = pow(abs(n), vec3f(4.0)); let wsum = an.x + an.y + an.z + 1e-5;
  // bumpScale reads as a literal SIZE multiplier now (small number = very small texture scale,
  // higher number = bigger) — DIVIDE the frequency by it, don't multiply: a bigger scale number means a
  // bigger (lower-frequency) feature, matching how "scale" behaves everywhere else (scale an image up,
  // its features get bigger, not smaller). 1.0 stays neutral either way, so old scenes are unaffected.
  let scaleDiv = clamp(select(m.bumpScale, 1.0, m.bumpScale<=0.0), 0.1, 30.0);
  if (m.kind > 1.5 && m.kind < 2.5) {   // WOVEN — bump follows the SAME crossed-thread relief as the visible weave (same
    // principle as the marble-pattern bump below: the relief belongs to the pattern, not a mismatched
    // isotropic overlay on top of it), rotated into the SAME grain axis as the albedo above so the two
    // never drift apart into a glitchy misalignment
    let gr = grainRot(m); let wpg = grainWP(m, gr, wp); let ng = grainN(m, gr, n);
    let ang = pow(abs(ng), vec3f(4.0)); let wsumg = ang.x + ang.y + ang.z + 1e-5;
    let pitch = wovenPitch(m) / scaleDiv;
    let wx = wovenCell(wpg.yz, pitch, m.warp, m.seed, m.structure); let wy = wovenCell(wpg.zx, pitch, m.warp, m.seed, m.structure); let wz = wovenCell(wpg.xy, pitch, m.warp, m.seed, m.structure);   // the bump relief must be the SAME weave as the albedo, structure included, or a twill's color runs diagonally over a plain-weave surface
    return (wx.h*ang.x + wy.h*ang.y + wz.h*ang.z) / wsumg;
  }
  if (m.kind > 2.5 && m.kind < 3.5) {   // GRAIN — same story: bump follows the wood's own fiber/ring height field, not generic noise
    let gr = grainRot(m); let wpg = grainWP(m, gr, wp); let ng = grainN(m, gr, n);
    let ang = pow(abs(ng), vec3f(4.0)); let wsumg = ang.x + ang.y + ang.z + 1e-5;
    let per1 = min(max(m.veinScale*4.0, perFloor(m.veinScale, 2.0, 0.5)), 40.0) / scaleDiv;
    let per2 = min(max(m.veinScale*3.0, perFloor(m.veinScale, 1.5, 0.5)), 30.0) / scaleDiv;
    let elongation = 6.0;
    let h1 = mFbm(vec2f(wpg.y*per1, wpg.z*per1/elongation), 5, m.seed);
    let h2 = mFbm(vec2f(wpg.x*per1, wpg.z*per1/elongation), 5, m.seed);
    let h3 = mFbm(vec2f(wpg.x, wpg.y)*per2, 4, m.seed);
    return (h1*ang.x + h2*ang.y + h3*ang.z) / wsumg;
  }
  if (m.kind > 3.5 && m.kind < 4.5) {   // GRID — bump follows the SAME bar/hole boundary as the visible grid, not generic noise
    let gr = grainRot(m); let wpg = grainWP(m, gr, wp); let ng = grainN(m, gr, n);
    let ang = pow(abs(ng), vec3f(4.0)); let wsumg = ang.x + ang.y + ang.z + 1e-5;
    let per = clamp(m.veinScale*4.0, 2.0, 160.0) / scaleDiv;   // matches grid2D's own doubled ceiling
    let thickness = 0.5*(1.0 - clamp(m.veinContrast, 0.0, 0.92));
    let bx = gridBarHeight(wpg.yz, per, thickness, m.structure);
    let by = gridBarHeight(wpg.zx, per, thickness, m.structure);
    let bz = gridBarHeight(wpg.xy, per, thickness, m.structure);
    return (bx*ang.x + by*ang.y + bz*ang.z) / wsumg;
  }
  if (m.kind > 6.5 && m.kind < 7.5) { return printField(m, wp, n).h; }   // PRINT — the layer relief, in layer units; applyBump scales it by 1/L
  /* kind 0 carries NO pattern at all: its veinScale slot is packed zero (see this section's header),
     and the fixed floor above is the only thing that ever gave those materials a frequency. The
     relaxable floor exists so a REAL pattern's Scale slider can reach 0 and read flat — fed a slot
     that is zero because nothing authored it, it drives the period to 0 for every plain material
     instead. Pattern materials relax; plain ones keep the fixed floor they have always had. */
  let vper = select(clamp(m.veinScale*2.0, 2.0, 20.0),
                    min(max(m.veinScale*2.0, perFloor(m.veinScale, 2.0, 0.5)), 20.0),
                    m.kind > 0.5 && m.kind < 5.5);   // bounded above for the same reason the shading chain is: kind=6=MEDIUM packs a density scale into the veinScale slot, which is not a pattern period. An unbounded "has a pattern" test would feed it to the relaxable floor — the exact shape of the division-by-a-foreign-zero that blacked out 37% of the library. A medium takes the plain material's fixed floor.
  let per = vper / scaleDiv;
  let hx = bumpField(wp.yz, per, m.warp, m.seed);
  let hy = bumpField(wp.zx, per, m.warp, m.seed);
  let hz = bumpField(wp.xy, per, m.warp, m.seed);
  return (hx*an.x + hy*an.y + hz*an.z) / wsum;
}
/* ====== LABELS ([11]): the picture's texel at (uu, vv) of its atlas rect, clamped half a texel inside so the
   linear filter never reads a neighbor's picture ====== */
fn labelTexel(rect: vec4f, uu: f32, vv: f32) -> vec4f {
  let dim = vec2f(textureDimensions(decalTex));
  let lo = rect.xy + 0.5 / dim; let hi = max(rect.zw - 0.5 / dim, lo);
  let st = clamp(mix(rect.xy, rect.zw, vec2f(uu, 1.0 - vv)), lo, hi);
  return textureSampleLevel(decalTex, decalSamp, st, 0.0);
}
/* the hit's mesh UV and the world directions u and v run along (IMAGE's packing); ok = false where the triangle
   carries no UVs */
struct LabelUV { uv: vec2f, tU: vec3f, tV: vec3f, ok: bool }
fn labelMeshUV(hh: Hit) -> LabelUV {
  var r: LabelUV; r.ok = false; r.uv = vec2f(0.0); r.tU = vec3f(1.0, 0.0, 0.0); r.tV = vec3f(0.0, 1.0, 0.0);
  if (hh.mp == u.groundPart || hh.triId >= VOL_SHELL_TRI || norms[hh.triId*3u+1u].w <= 0.5) { return r; }
  let t0 = unpack2x16float(bitcast<u32>(norms[hh.triId*3u].w));
  let t1 = unpack2x16float(bitcast<u32>(tris[hh.triId*3u+1u].w));
  let t2 = unpack2x16float(bitcast<u32>(tris[hh.triId*3u+2u].w));
  r.uv = t0 * (1.0 - hh.bu - hh.bv) + t1 * hh.bu + t2 * hh.bv;
  let a = tris[hh.triId*3u].xyz; let e1 = tris[hh.triId*3u+1u].xyz - a; let e2 = tris[hh.triId*3u+2u].xyz - a;
  let d1 = t1 - t0; let d2 = t2 - t0;
  let det = d1.x * d2.y - d1.y * d2.x;
  if (abs(det) > 1e-12) {
    let pu = (e1 * d2.y - e2 * d1.y) / det; let pv = (e2 * d1.x - e1 * d2.x) / det;
    if (dot(pu, pu) > 1e-20 && dot(pv, pv) > 1e-20) { r.tU = normalize(pu); r.tV = normalize(pv); }
  }
  r.ok = true;
  return r;
}
/* Every label on the hit's part, in list order (a later one lies over an earlier one): printed mixes the
   picture's color over the material, foil turns it to polished metal in that color, etched darkens and
   roughens the material under the picture's coverage, embossed raises it (the returned world-space slope,
   subtracted from the shading normal after bump). */
fn applyLabels(m: ptr<function, Mat>, hh: Hit, hp: vec3f) -> vec3f {
  var dn = vec3f(0.0);
  let cnt = min(u32(decal.hdr.x), RT_LABELS);
  let pid = f32(hh.mp + 1u);
  for (var i = 0u; i < cnt; i++) {
    let r0 = decal.rec[i * 6u];
    if (r0.y != pid && !(r0.y == 0.0 && hh.mp != u.groundPart)) { continue; }
    let r1 = decal.rec[i * 6u + 1u]; let r2 = decal.rec[i * 6u + 2u]; let r3 = decal.rec[i * 6u + 3u];
    let r4 = decal.rec[i * 6u + 4u]; let r5 = decal.rec[i * 6u + 5u];
    var un = 0.0; var vn = 0.0; var ok = false; var fullWrap = false;
    var tU = r2.xyz; var tV = r3.xyz;
    if (r0.x < 0.5) {
      /* PLANAR: a flat picture projected along its normal onto the side that faces it */
      let rel = hp - r1.xyz;
      un = dot(rel, r2.xyz) / r1.w;
      vn = dot(rel, r3.xyz) / r2.w;
      let projDir = normalize(cross(r2.xyz, r3.xyz));
      ok = dot(hh.gn, projDir) > 0.0 && (r5.z <= 0.0 || abs(dot(rel, projDir)) <= r5.z);
    } else if (r0.x < 1.5) {
      /* CYLINDRICAL: wrapped around axisV through origin, centered on axisU; points on the axis itself (the end
         caps' centers, where the angle is undefined) are skipped */
      let rel = hp - r1.xyz;
      let onAxis = dot(rel, r3.xyz) * r3.xyz;
      let radial = rel - onAxis;
      let rlen = length(radial);
      vn = dot(rel, r3.xyz) / r2.w;
      if (rlen > 1e-5) {
        let axisW = cross(r3.xyz, r2.xyz);
        let ang = atan2(dot(radial, axisW), dot(radial, r2.xyz));
        un = ang / r3.w;
        ok = true; fullWrap = r3.w >= 6.2831;
        tU = cross(r3.xyz, radial / rlen);
      }
    } else if (r0.x < 2.5) {
      /* UV: the mesh's own coordinates, centered on (origin.x, origin.y) */
      let mu = labelMeshUV(hh);
      if (mu.ok) { un = (mu.uv.x - r1.x) / r1.w; vn = (mu.uv.y - r1.y) / r2.w; ok = true; tU = mu.tU; tV = mu.tV; }
    } else {
      /* BOX: projected along whichever of the label's three axes the surface faces most */
      let rel = hp - r1.xyz;
      let nz = normalize(cross(r2.xyz, r3.xyz));
      let au = dot(hh.n, r2.xyz); let av = dot(hh.n, r3.xyz); let an = dot(hh.n, nz);
      var pu = r2.xyz; var pv = r3.xyz; var pn = nz;
      if (abs(au) >= abs(av) && abs(au) >= abs(an)) { pu = -nz * sign(au); pn = r2.xyz; }
      else if (abs(av) >= abs(an)) { pv = -nz * sign(av); pn = r3.xyz; }
      else { pu = r2.xyz * sign(an); }
      un = dot(rel, pu) / r1.w; vn = dot(rel, pv) / r2.w;
      ok = r5.z <= 0.0 || abs(dot(rel, pn)) <= r5.z;
      tU = pu; tV = pv;
    }
    if (!ok) { continue; }
    if (r5.y != 0.0 || r5.x != 1.0) {   // rotation, in the label's own plane (world units, so a long label turns true)
      let x = un * r1.w; let y = vn * r2.w;
      un = (x * r5.x + y * r5.y) / r1.w; vn = (y * r5.x - x * r5.y) / r2.w;
    }
    let uu = un + 0.5; let vv = vn + 0.5;
    if (vv < 0.0 || vv > 1.0 || (!fullWrap && (uu < 0.0 || uu > 1.0))) { continue; }
    let tx = labelTexel(r4, uu, vv);
    let a = tx.a * r0.z;
    if (r0.w < 0.5) {
      (*m).base = mix((*m).base, tx.rgb, a);
    } else if (r0.w < 1.5) {
      (*m).base = mix((*m).base, tx.rgb, a);
      (*m).metallic = mix((*m).metallic, 1.0, a);
      (*m).rough = mix((*m).rough, 0.12, a);
      (*m).trans = mix((*m).trans, 0.0, a);
      (*m).sheen = mix((*m).sheen, 0.0, a);
    } else if (r0.w < 2.5) {
      (*m).base = mix((*m).base, (*m).base * 0.22, a);
      (*m).rough = mix((*m).rough, 0.85, a);
    } else {
      /* the picture's coverage as a height: central differences 1.5 texels apart, chained through the rotation to
         world slope along tU / tV, scaled by the label's size so the relief reads the same at any size */
      let dim = vec2f(textureDimensions(decalTex));
      let ew = 1.5 / max((r4.z - r4.x) * dim.x, 1.0); let eh = 1.5 / max((r4.w - r4.y) * dim.y, 1.0);
      let gU = (labelTexel(r4, uu + ew, vv).a - labelTexel(r4, uu - ew, vv).a) * r0.z / (2.0 * ew);
      let gV = (labelTexel(r4, uu, vv + eh).a - labelTexel(r4, uu, vv - eh).a) * r0.z / (2.0 * eh);
      let dx = gU * r5.x / r1.w - gV * r5.y / r2.w;
      let dy = gU * r5.y / r1.w + gV * r5.x / r2.w;
      dn += (tU * dx + tV * dy) * (0.004 * max(r1.w, r2.w));
    }
  }
  return dn;
}
fn applyBump(m: Mat, wp: vec3f, n: vec3f) -> vec3f {   // perturbs the SHADING normal only — geometric normal (gn) stays true for ray offsets + medium tests
  if (m.bump <= 0.001) { return n; }
  /* PRINT heights are in layer units and a layer is 1/L world units: the step is 4% of a layer (a fixed 0.015 would
     straddle several) and the gradient carries the layer's real size, so the relief's slope is the bead's own and not
     the model's scale. |grad| is capped so a stair riser reads as a dark line, not a flipped normal. */
  let isPrint = m.kind > 6.5 && m.kind < 7.5;
  let L = max(m.veinScale, 1.0);
  /* WOVEN heights are in cells: the step is a fifth of a yarn and the slope is per cell, so Bump 1 is a yarn about
     35° steep whatever the thread count. A fixed 0.015 step straddled cells and the slope grew with the count:
     cloth came out at 60–80° normals, a third of them facing away (black), which read as rock. */
  let isWoven = m.kind > 1.5 && m.kind < 2.5;
  let wPitch = wovenPitch(m) / clamp(select(m.bumpScale, 1.0, m.bumpScale<=0.0), 0.1, 30.0);
  var eps = select(0.015, 0.04 / L, isPrint);
  if (isWoven) { eps = 0.2 / wPitch; }
  let basis = onb(n); let t = basis[0]; let b = basis[1];
  let h0 = bumpHeight(m, wp, n);
  let ht = bumpHeight(m, wp + t*eps, n);
  let hb = bumpHeight(m, wp + b*eps, n);
  var grad = vec2f(ht - h0, hb - h0) / eps;
  if (isPrint) { grad = grad * (2.857 / L); let gl = length(grad); if (gl > 7.0) { grad = grad * (7.0 / gl); } }   // ×1/0.35 undoes the strength scale below: Bump 1 is the bead's own physical slope, 0.35 a third of it
  if (isWoven) {
    var sl = grad * (m.bump * 0.65 * (1.0 - m.weaveFade) / wPitch);   // the yarn's slope; a faded weave flattens with its color
    let sll = length(sl); if (sll > 0.84) { sl = sl * (0.84 / sll); }   // never past 40°
    return normalize(n - (sl.x*t + sl.y*b));
  }
  let strength = m.bump * 0.35;   // tuned so bump=1 reads as a strong-but-plausible micro-relief, not a spike field
  return normalize(n - strength * (grad.x*t + grad.y*b));
}
fn schlick3(f0: vec3f, c: f32) -> vec3f { let m = pow(1.0 - c, 5.0); return f0 + (vec3f(1.0) - f0) * m; }
fn fresnelDiel(ci: f32, etaI: f32, etaT: f32) -> f32 {   // exact dielectric Fresnel
  let si = sqrt(max(0.0, 1.0 - ci*ci));
  let st = etaI / etaT * si;
  if (st >= 1.0) { return 1.0; }
  let ct = sqrt(max(0.0, 1.0 - st*st));
  let rs = (etaI*ci - etaT*ct) / (etaI*ci + etaT*ct);
  let rp = (etaT*ci - etaI*ct) / (etaT*ci + etaI*ct);
  return 0.5 * (rs*rs + rp*rp);
}
/* Phase 7 INTERFERENCE — single-layer thin-film reflectance (Airy summation of the two-beam
   interference at a coating's top and bottom surfaces, generalized to infinite internal bounces —
   the standard textbook result for a non-absorbing film). Evaluated once per representative
   wavelength (630/532/465nm, the same three bins dispersion already uses) since the effect is a
   REFLECTANCE tint at a fixed ray direction, not a direction change — unlike dispersion, no
   stochastic hero-wavelength sampling is needed here, just three closed-form evaluations.
   Recovers the ordinary (uncoated) Fresnel reflectance exactly as thicknessNm -> 0 (a real property
   of this formula), but every call site still gates on thicknessNm > 0.5 so every material authored
   before this field existed stays byte-identical rather than relying on that limit numerically. */
fn thinFilmChannel(cosTheta0: f32, n1: f32, thicknessNm: f32, n2: f32, lambdaNm: f32) -> f32 {
  let sinT0sq = clamp(1.0 - cosTheta0*cosTheta0, 0.0, 1.0);
  let cosT1 = sqrt(max(0.0, 1.0 - sinT0sq/(n1*n1)));
  let r1 = (cosTheta0 - n1*cosT1) / max(cosTheta0 + n1*cosT1, 1e-4);
  let cosT2 = sqrt(max(0.0, 1.0 - sinT0sq/(n2*n2)));
  let r2 = (n1*cosT1 - n2*cosT2) / max(n1*cosT1 + n2*cosT2, 1e-4);
  let phi = (4.0 * PI * n1 * thicknessNm * cosT1) / max(lambdaNm, 1.0);
  let cosPhi = cos(phi);
  let num = r1*r1 + r2*r2 + 2.0*r1*r2*cosPhi;
  let den = 1.0 + r1*r1*r2*r2 + 2.0*r1*r2*cosPhi;
  return clamp(num / max(den, 1e-4), 0.0, 1.0);
}
fn thinFilmTint(cosTheta0: f32, m: Mat, f0: vec3f) -> vec3f {
  let n1 = max(m.filmIor, 1.001);
  /* substrate index: a plain dielectric already HAS a real IOR (m.ior), used directly; a metal's own
     f0 is a Schlick reflectance COLOR, not an index, so it's inverted back to an effective per-channel
     IOR via the same Schlick relationship the rest of this codebase already uses for metals — an
     approximation (real metals have a complex IOR), consistent with how this engine treats metals
     everywhere else, not a new one invented for this feature alone. */
  var n2 = vec3f(max(m.ior, 1.01));
  if (m.metallic > 0.5) {
    let sf0 = sqrt(clamp(f0, vec3f(0.0), vec3f(0.98)));
    n2 = (vec3f(1.0) + sf0) / max(vec3f(1.0) - sf0, vec3f(0.02));
  }
  let rR = thinFilmChannel(cosTheta0, n1, m.thicknessNm, n2.x, 630.0);
  let rG = thinFilmChannel(cosTheta0, n1, m.thicknessNm, n2.y, 532.0);
  let rB = thinFilmChannel(cosTheta0, n1, m.thicknessNm, n2.z, 465.0);
  return vec3f(rR, rG, rB);
}
fn ggxD(a2: f32, nh: f32) -> f32 { let d = nh*nh*(a2 - 1.0) + 1.0; return a2 / max(PI * d * d, 1e-8); }
/* P0-3 anisotropic GGX NDF — ht is the half-vector in the (T,B,N) tangent frame.
   Reduces EXACTLY to ggxD(a*a, nh) when ax=ay=a and ht.z=nh: then d = (htx²+hty²)/a² + nh²
   = (1-nh²)/a² + nh² = (nh²(a²-1)+1)/a², so 1/(PI·ax·ay·d²) = a²·a²/(PI·a²·(nh²(a²-1)+1)²) = ggxD(a²,nh). */
fn ggxDan(ax: f32, ay: f32, ht: vec3f) -> f32 {
  let d = ht.x*ht.x/(ax*ax) + ht.y*ht.y/(ay*ay) + ht.z*ht.z;
  return 1.0 / max(PI * ax * ay * d * d, 1e-8);
}
fn smithG(a2: f32, nv: f32, nl: f32) -> f32 {
  let gv = nv * sqrt(a2 + (1.0 - a2) * nl * nl);
  let gl = nl * sqrt(a2 + (1.0 - a2) * nv * nv);
  return 2.0 * nv * nl / max(gv + gl, 1e-8);
}
fn sampleGGXH(n: vec3f, a: f32, s: ptr<function, u32>) -> vec3f {  // NDF half-vector sample
  let r1 = rnd(s); let r2 = rnd(s);
  let ct = sqrt((1.0 - r1) / (1.0 + (a*a - 1.0) * r1));
  let st = sqrt(max(0.0, 1.0 - ct*ct));
  let phi = 2.0 * PI * r2;
  return normalize(onb(n) * vec3f(st * cos(phi), st * sin(phi), ct));
}
/* ====== ANISOTROPIC SAMPLING ==========================================================
 THE PROBLEM THIS REPLACES. sampleBSDF used to propose the spec half-vector from the ISOTROPIC lobe
 at the WIDER of the two axes, while evalBSDF returned the true anisotropic NDF. That is unbiased —
 f/pdf were consistent, and the old comments said so deliberately — but at aniso 1.0 the axis ratio
 is 10:1 (asp = sqrt(1-0.9) = 0.316), so every sample came from a lobe ten times wider than the one
 being evaluated and f/pdf swung enormously. MEASURED on "a brushed metal": grain over the object
 15.34 at 48 samples and 7.13 at 384 — converging at roughly the Monte-Carlo rate but from a base
 needing about 8,700 samples to reach the ~1.5 of a clean render. Every one of the eleven shipped
   "Combed" materials rendered as a crusty speckle, and so did anything a person made with the
 editor's own Aniso slider.
 THE FIX: sample the anisotropic NDF directly, exactly parallel to the isotropic path — the same
 inverse-CDF, in the tangent frame, with ax/ay instead of one a. The pdf in evalBSDF moves to
 ggxDan() to match, so the pair stays consistent and unbiased as before, but the proposal now has
 the shape of the thing it is estimating.
   ⚠ THE FRAME IS SHARED ON PURPOSE. Sampling and eval must build the SAME (T,B,N) or f/pdf disagree
 and the result is biased rather than merely noisy — and two copies of a tangent basis is precisely
 the duplicate that drifts. One function, both callers. */
fn anisoFrame(m: Mat, n: vec3f) -> mat3x3f {
  /* a woven hit's highlight follows the yarn on top, the way a brushed groove does: the tangent is the yarn */
  let ft = m.fiberT - n * dot(m.fiberT, n);
  if (dot(ft, ft) > 1e-4) { let T = normalize(ft); return mat3x3f(T, cross(n, T), n); }
  let upT0 = select(vec3f(0.0,1.0,0.0), vec3f(1.0,0.0,0.0), abs(n.y) > 0.999);
  let upT = select(upT0, normalize(m.grainAxis), hasGrainAxis(m));
  let T = normalize(cross(select(upT, upT0, abs(dot(upT,n))>0.999), n));
  return mat3x3f(T, cross(n, T), n);
}
fn anisoAxes(m: Mat, a: f32) -> vec2f {
  let asp = sqrt(1.0 - 0.9 * m.aniso);
  /* a FIBER (thread) is narrow ALONG its length and wide ACROSS it: its facets all lie in the plane across the fiber, so the highlight is a
     broad soft band across the thread, brightest where light and eye sit symmetric about that plane. A brushed groove is the other way round. */
  if (m.kind < 0.5 && m.structure > 0.5 && m.structure < 1.5) { return vec2f(max(a * asp, 1e-4), max(a / asp, 1e-4)); }
  return vec2f(max(a / asp, 1e-4), max(a * asp, 1e-4));
}
fn sampleGGXHAniso(m: Mat, n: vec3f, a: f32, s: ptr<function, u32>) -> vec3f {
  let ax = anisoAxes(m, a).x; let ay = anisoAxes(m, a).y;
  let r1 = rnd(s); let r2 = rnd(s);
  /* phi is warped so the azimuth follows the ellipse rather than a circle; atan2 keeps the quadrant,
     which a plain atan(tan()) loses and which shows up as half the lobe never being sampled. */
  let p = 2.0 * PI * r2;
  let phi = atan2(ay * sin(p), ax * cos(p));
  let cp = cos(phi); let sp = sin(phi);
  let d = (cp*cp)/(ax*ax) + (sp*sp)/(ay*ay);
  let t2 = r1 / max((1.0 - r1) * d, 1e-9);
  let ct = 1.0 / sqrt(1.0 + t2);
  let st = sqrt(max(0.0, 1.0 - ct*ct));
  return normalize(anisoFrame(m, n) * vec3f(st * cp, st * sp, ct));
}
fn cosHemi(n: vec3f, s: ptr<function, u32>) -> vec3f {
  let r1 = rnd(s); let r2 = rnd(s);
  let r = sqrt(r1); let phi = 2.0 * PI * r2;
  return normalize(onb(n) * vec3f(r * cos(phi), r * sin(phi), sqrt(max(0.0, 1.0 - r1))));
}
fn lum(c: vec3f) -> f32 { return dot(c, vec3f(0.2126, 0.7152, 0.0722)); }

/* lobe weights: coat-spec / spec / transmission / diffuse(+sheen).
   Transmission materials route reflection through the trans lobe's exact
   Fresnel split, so the GGX spec lobe is scaled by opaqueW to avoid
   double-counting glass reflections. tot = unnormalized lobe-energy sum:
   the delta trans lobe's estimator needs it (tput = S_trans/p_trans = tot). */
struct Lobes { wCoat: f32, wSpec: f32, wTrans: f32, wDiff: f32, f0: vec3f, fCoat: f32, opaqueW: f32, tot: f32 }
fn lobes(m: Mat, nv: f32) -> Lobes {
  var L: Lobes;
  let f0d = (m.ior - 1.0) / (m.ior + 1.0);
  L.f0 = mix(vec3f(f0d * f0d), m.base, m.metallic);
  L.fCoat = m.coat * (0.04 + 0.96 * pow(1.0 - nv, 5.0));
  let transW = (1.0 - m.metallic) * m.trans;
  L.opaqueW = 1.0 - transW;
  let fSpec = lum(schlick3(L.f0, nv));
  L.wCoat = L.fCoat;
  L.wSpec = (1.0 - L.fCoat) * L.opaqueW * fSpec;
  L.wTrans = (1.0 - L.fCoat) * transW;
  L.wDiff = (1.0 - L.fCoat) * L.opaqueW * (1.0 - fSpec) * max((lum(m.base) + 0.2*m.sheen) * (1.0 - m.metallic), 0.0) + 1e-5;   // + the sheen's albedo, so a dark velour samples its own glow
  L.tot = max(L.wCoat + L.wSpec + L.wTrans + L.wDiff, 1e-6);
  L.wCoat /= L.tot; L.wSpec /= L.tot; L.wTrans /= L.tot; L.wDiff /= L.tot;
  return L;
}
/* eval for NEE/MIS — reflective lobes only (transmission treated as delta-ish, no NEE through it) */
struct FP { f: vec3f, pdf: f32 }
fn evalBSDF(m: Mat, n: vec3f, v: vec3f, l: vec3f) -> FP {
  var r: FP; r.f = vec3f(0.0); r.pdf = 0.0;
  let nv = dot(n, v); let nl = dot(n, l);
  if (nv <= 0.0 || nl <= 0.0) { return r; }
  let h = normalize(v + l);
  let nh = max(dot(n, h), 0.0); let vh = max(dot(v, h), 1e-4);
  let lo = lobes(m, nv);
  let a = max(m.rough * m.rough, 1e-3); let a2 = a * a;
  /* spec — scaled by opaqueW (glass reflection lives in the trans lobe) */
  if (lo.wSpec > 0.0) {
    var F = schlick3(lo.f0, vh);
    if (m.thicknessNm > 0.5) { F = thinFilmTint(vh, m, lo.f0); }   // INTERFERENCE replaces the achromatic Schlick term with the real wavelength-dependent reflectance; 0=off, byte-identical
    if (m.aniso > 0.0) {
      /* P0-3 anisotropic GGX. Brushed direction = circumferential around the material's grain axis when
         one is authored (materials Phase 5), falling back to the original world-up tangent otherwise —
         byte-identical for every material that never sets grainAxis. This is the fix for the streak
         being "fixed in world space, not the part's own rotation": aiming the grain axis at the part
         now turns the streak with it.
         Eval uses the true aniso NDF; the PDF term uses the ISOTROPIC max(ax,ay) NDF because that's
         the lobe we actually sample from (sampleBSDF), keeping f/pdf consistent + unbiased. */
      let FR = anisoFrame(m, n);
      let axy = anisoAxes(m, a); let ax = axy.x; let ay = axy.y;
      let ht = vec3f(dot(h, FR[0]), dot(h, FR[1]), nh);
      let Dan = ggxDan(ax, ay, ht);
      let spec = F * Dan * smithG(ax*ay, nv, nl) / (4.0 * nv * nl);
      r.f += (1.0 - lo.fCoat) * lo.opaqueW * spec;
      /* the ANISOTROPIC pdf now, matching sampleGGXHAniso. It used to be the isotropic NDF at
         max(ax,ay) because that was the lobe being proposed from — see the note on sampleGGXHAniso. */
      r.pdf += lo.wSpec * Dan * nh / (4.0 * vh);
    } else {
      let spec = F * ggxD(a2, nh) * smithG(a2, nv, nl) / (4.0 * nv * nl);
      r.f += (1.0 - lo.fCoat) * lo.opaqueW * spec;
      r.pdf += lo.wSpec * ggxD(a2, nh) * nh / (4.0 * vh);
    }
  }
  /* coat */
  if (lo.wCoat > 0.0) {
    let ac = max(m.coatRough * m.coatRough, 1e-3); let ac2 = ac * ac;
    let Fc = 0.04 + 0.96 * pow(1.0 - vh, 5.0);
    r.f += vec3f(m.coat * Fc * ggxD(ac2, nh) * smithG(ac2, nv, nl) / (4.0 * nv * nl));
    r.pdf += lo.wCoat * ggxD(ac2, nh) * nh / (4.0 * vh);
  }
  /* diffuse + sheen */
  if (lo.wDiff > 0.0) {
    var fd = m.base * ((1.0 - m.metallic) * (1.0 - m.trans) * (1.0 - lo.fCoat) / PI);
    /* P0-3 SSS — gated wrap-diffuse (velvet/plush soft terminator). The caller multiplies f by nl,
       so fd*=wnl/nl makes the effective term base/PI*wnl: light wraps past the geometric terminator.
       sss=0 → branch skipped → BYTE-IDENTICAL Lambert. */
    if (m.sss > 0.0) { let wnl = clamp((nl + m.sss) / (1.0 + m.sss), 0.0, 1.0); fd *= wnl / max(nl, 1e-3); }
    /* SHEEN — the Estevez–Kulla "Charlie" microfiber lobe with the Neubelt–Pettineo visibility (Filament's cloth): it
       peaks where the half-vector grazes, so silhouettes and folds glow under any light. The Burley (1 − v·h)^5 term
       it replaces lit only when the light sat behind the surface. Its color is √base (Filament's cloth): a black
       velour keeps a dark face and a gray rim; the diffuse under it gives up what the sheen takes. */
    if (m.sheen > 0.0) {
      let sr = clamp(0.2 + 0.3*m.rough, 0.2, 0.5);
      let sinh2 = max(1.0 - nh*nh, 0.0);
      let Dc = (2.0 + 1.0/sr) * pow(sinh2, 0.5/sr) / (2.0*PI);
      let Vc = 1.0 / max(4.0*(nl + nv - nl*nv), 1e-3);
      fd = fd * (1.0 - 0.15*m.sheen) + m.sheen * sqrt(max(m.base, vec3f(0.0))) * (Dc * Vc * (1.0 - m.metallic));
    }
    r.f += fd;
    r.pdf += lo.wDiff * nl / PI;
  }
  return r;
}
struct BS { dir: vec3f, tput: vec3f, pdf: f32, delta: bool, ok: bool, glass: bool }
/* leaving: the ray is inside this part and meets its surface from within. other: the index on the far side of that
   surface (1 = air), or 0 when there is no optical interface here (the part is overlapped by the one the ray is in).
   n faces the ray, so its direction says nothing about the side; the path loop's interior state does. */
fn sampleBSDF(m: Mat, n: vec3f, leaving: bool, other: f32, v: vec3f, s: ptr<function, u32>) -> BS {
  var bs: BS; bs.ok = false; bs.delta = false; bs.tput = vec3f(1.0); bs.glass = false;
  let nv = dot(n, v);
  if (nv <= 0.0) { return bs; }
  let lo = lobes(m, nv);
  let pick = rnd(s);
  let a = max(m.rough * m.rough, 1e-3); let a2 = a * a;
  if (pick < lo.wTrans) {
    /* transmission — Fresnel split, Snell refraction, GGX-roughened microfacet normal */
    bs.glass = true;
    if (other <= 0.0) { bs.dir = -v; bs.delta = true; bs.pdf = 0.0; bs.ok = true; bs.tput *= lo.tot; return bs; }
    var mfn = n;
    if (m.rough > 0.02) { mfn = sampleGGXH(n, a, s); if (dot(mfn, v) <= 0.0) { mfn = n; } }
    /* P0-2 spectral dispersion — hero-wavelength trick: pick one of R/G/B per sample, jitter IOR by wavelength
       (blue bends more → higher IOR), and carry only that channel (×3 mask) so the 3-sample mean reconstructs
 white. dispersion=0 → the rnd is NOT consumed and disp stays (1,1,1) → BYTE-IDENTICAL to the achromatic path.
 DISPERSION ADVANCED — u.dispMode>0.5 swaps the 3-bin approximation for a CONTINUOUS hero
 wavelength drawn uniformly over [380,780]nm, a true two-term Cauchy IOR at that wavelength (cauchyIorAtLambda),
 and a CIE-based continuous RGB mask (wavelengthToRGBMask) instead of the 3-value one — same "consumes one
 extra rnd only when dispersion>0" discipline, same byte-identical-when-off guarantee; dispMode itself
 defaults to 0 (basic mode) so this whole branch is unreachable until a future Preferences toggle sets it. */
    var ior = m.ior;
    var disp = vec3f(1.0);
    if (m.dispersion > 0.0) {
      if (u.dispMode > 0.5) {
        let lambda = 380.0 + rnd(s) * 400.0;
        ior = cauchyIorAtLambda(m.ior, m.dispersion, lambda);
        disp = wavelengthToRGBMask(lambda);
      } else {
        let bin = min(2, i32(floor(rnd(s) * 3.0)));            // 0=R 1=G 2=B
        ior = m.ior + (f32(bin) - 1.0) * m.dispersion * 0.10;  // R=−, G=0, B=+ (real dispersion: blue refracts more)
        disp = select(select(vec3f(0.0,0.0,3.0), vec3f(0.0,3.0,0.0), bin==1), vec3f(3.0,0.0,0.0), bin==0);
      }
    }
    let etaI = select(other, ior, leaving); let etaT = select(ior, other, leaving);
    let ci = abs(dot(v, mfn));
    let F = fresnelDiel(ci, etaI, etaT);
    if (rnd(s) < F) { bs.dir = reflect(-v, mfn); }
    else {
      let eta = etaI / etaT;
      let r = refract(-v, mfn, eta);
      if (dot(r, r) < 1e-9) { bs.dir = reflect(-v, mfn); }   // TIR
      else { bs.dir = normalize(r); }
    }
    bs.delta = true; bs.pdf = 0.0; bs.ok = true;
    bs.tput *= lo.tot;                                      // S_trans / p_trans (see lobes())
    bs.tput *= disp;                                         // P0-2 hero-wavelength mask (×1 when dispersion=0 → byte-identical)
    return bs;
  }
  if (pick < lo.wTrans + lo.wDiff) {
    bs.dir = cosHemi(n, s);
    let fp = evalBSDF(m, n, v, bs.dir);
    let nl = max(dot(n, bs.dir), 0.0);
    if (fp.pdf <= 0.0 || nl <= 0.0) { return bs; }
    bs.tput = fp.f * nl / fp.pdf;
    bs.pdf = fp.pdf; bs.ok = true;
    bs.delta = false;
    return bs;
  }
  /* spec or coat: GGX half-vector reflect */
  let useCoat = pick >= lo.wTrans + lo.wDiff + lo.wSpec;
  var ar = select(a, max(m.coatRough * m.coatRough, 1e-3), useCoat);
  let useAniso = m.aniso > 0.0 && !useCoat;
  /* propose from the SHAPE being estimated, not from a circle around it — see sampleGGXHAniso.
     Isotropic materials (aniso == 0) take the identical path they always did, which is asserted
     byte-for-byte by a test rather than assumed. */
  /* ⚠ AN if, NOT select(). WGSL's select evaluates BOTH arms, so a select here would call both
     samplers and each consumes two rnd(s) draws — silently shifting the random stream for every
     ISOTROPIC material in the library and destroying the byte-identity this change depends on. The
     branch is not an optimization, it is the correctness. */
  var h: vec3f;
  if (useAniso) { h = sampleGGXHAniso(m, n, a, s); } else { h = sampleGGXH(n, ar, s); }
  bs.dir = reflect(-v, h);
  if (dot(n, bs.dir) <= 0.0) { return bs; }
  let sharp = select(m.rough, m.coatRough, useCoat) < RT_DELTA_ROUGH;   // the SAME constant the NEE gate reads — see there for what drifting them apart costs
  let fp = evalBSDF(m, n, v, bs.dir);
  let nl = dot(n, bs.dir);
  if (fp.pdf <= 0.0) { return bs; }
  bs.tput = fp.f * nl / fp.pdf;
  bs.pdf = fp.pdf; bs.delta = sharp; bs.ok = true;
  return bs;
}

/* ====== FIBER — a thread, hair or wire mesh carries its own direction. The tangent rides the part's UV slots as an
   octahedral code (two numbers per vertex, half-float precision is enough for a direction), so an anisotropic highlight
   can follow each stitch instead of one global grain axis. A material opts in with fiber:1 (structure slot 1 on a plain
   kind-0 material); a triangle without UVs gives zero, and the frame falls back to the grain axis as before. ====== */
fn octDecode(e: vec2f) -> vec3f {
  var v = vec3f(e.x, e.y, 1.0 - abs(e.x) - abs(e.y));
  if (v.z < 0.0) { let s = select(vec2f(-1.0), vec2f(1.0), v.xy >= vec2f(0.0)); let xy = (1.0 - abs(v.yx)) * s; v = vec3f(xy.x, xy.y, v.z); }
  return normalize(v);
}
fn fibHash(x: f32) -> f32 { return fract(sin(x * 127.1 + 311.7) * 43758.5453); }
fn fibH3(p: vec3f) -> f32 { var q = fract(p * vec3f(0.1031, 0.1030, 0.0973)); q += dot(q, q.yzx + 33.33); return fract((q.x + q.y) * q.z); }
fn fibNoise3(p: vec3f) -> f32 {
  let i = floor(p); let f = p - i; let w = f * f * (3.0 - 2.0 * f);
  let a = mix(mix(fibH3(i), fibH3(i + vec3f(1.0, 0.0, 0.0)), w.x), mix(fibH3(i + vec3f(0.0, 1.0, 0.0)), fibH3(i + vec3f(1.0, 1.0, 0.0)), w.x), w.y);
  let b = mix(mix(fibH3(i + vec3f(0.0, 0.0, 1.0)), fibH3(i + vec3f(1.0, 0.0, 1.0)), w.x), mix(fibH3(i + vec3f(0.0, 1.0, 1.0)), fibH3(i + vec3f(1.0)), w.x), w.y);
  return mix(a, b, w.z);
}
fn fibNoise(x: f32) -> f32 { let i = floor(x); let f = x - i; let s = f * f * (3.0 - 2.0 * f); return mix(fibHash(i), fibHash(i + 1.0), s); }
fn meshFiber(hh: Hit) -> vec3f {
  if (hh.mp == u.groundPart || hh.triId == VOL_SHELL_TRI || norms[hh.triId*3u+1u].w < 0.5) { return vec3f(0.0); }
  let t0 = unpack2x16float(bitcast<u32>(norms[hh.triId*3u].w));
  let t1 = unpack2x16float(bitcast<u32>(tris[hh.triId*3u+1u].w));
  let t2 = unpack2x16float(bitcast<u32>(tris[hh.triId*3u+2u].w));
  let f = octDecode(t0) * (1.0 - hh.bu - hh.bv) + octDecode(t1) * hh.bu + octDecode(t2) * hh.bv;
  let l = length(f);
  return select(vec3f(0.0), f / l, l > 1e-4);
}
/* a hit's material after its pattern (marble, woven, grain, grid, mottle, print) and its picture — ONE
   definition for the tracer and for the denoiser's albedo pass (aovMain), so the guide the denoiser reads
   is the color the tracer shaded */
fn resolvePatterns(m0: Mat, hh: Hit, hp: vec3f, rd: vec3f, primary: bool) -> Mat {
  var m = m0;
  if (m.kind > 0.5 && m.kind < 1.5) { let mo = marbleShade(m, hp, hh.n); m.base = mo.col; m.rough = mo.rough; }   // MARBLE — albedo + polish by world position (organic/isotropic by design, no grain axis)
  else if (m.kind > 1.5 && m.kind < 2.5) {   // WOVEN — crossed-thread albedo + polish, rotated into the authored grain axis when one is set
    /* yarns per pixel on a camera ray (a secondary ray reads the weave as it is): past about two the weave fades */
    if (primary) { let ft = hh.t * 2.0 * u.tanFov / f32(u.h) / max(abs(dot(hh.n, rd)), 0.25); m.weaveFade = smoothstep(0.35, 1.0, ft * wovenPitch(m)); }
    let gr = grainRot(m); let mo = wovenShade(m, grainWP(m, gr, hp), grainN(m, gr, hh.n)); m.base = mo.col; m.rough = mo.rough;
    /* the yarn's own highlight, stretched along it (satin's floats the most); faded with the weave */
    let satin = m.structure > 1.5 && m.structure < 2.5;
    if (m.weaveFade < 0.99 || satin) {
      m.fiberT = wovenFiber(m, hp, hh.n, m.weaveFade);
      if (m.aniso <= 0.0) { m.aniso = select(0.45*(1.0 - m.weaveFade), mix(0.8, 0.5, m.weaveFade), satin); }
    }
  } else if (m.kind > 2.5 && m.kind < 3.5) {   // GRAIN — wood fiber/rings, always rotated into the grain axis (world-Y when unset)
    let gr = grainRot(m); let mo = grainShade(m, grainWP(m, gr, hp), grainN(m, gr, hh.n)); m.base = mo.col; m.rough = mo.rough;
  } else if (m.kind > 3.5 && m.kind < 4.5) {   // GRID — mesh/lattice bars, rotated into the authored grain axis when one is set
    let gr = grainRot(m); let mo = gridShade(m, grainWP(m, gr, hp), grainN(m, gr, hh.n)); m.base = mo.col; m.rough = mo.rough;
  } else if (m.kind > 4.5 && m.kind < 5.5) {   // MOTTLE — multi-tone camo patch, world-position only (organic/isotropic by design, no grain axis — same reasoning as MARBLE). Upper bound added with kind=6=MEDIUM: this was the chain's open-ended final arm, so a new kind would have silently shaded as camo. Every arm is now bounded, and an unhandled kind falls through to plain PBR rather than to whichever branch happens to be last.
    let mo = mottleShade(m, hp, hh.n); m.base = mo.col; m.rough = mo.rough;
  } else if (m.kind > 6.5 && m.kind < 7.5) {   // PRINT — layer grooves darken and roughen the albedo; the relief itself is applyBump's
    let mo = printShade(m, hp, hh.n); m.base = mo.col; m.rough = mo.rough;
  }
  if (m.kind < 0.5 && m.structure > 0.5 && m.structure < 1.5) {   // FIBER — the highlight follows the thread (see meshFiber)
    let T = meshFiber(hh); m.fiberT = T;
    if (dot(T, T) > 0.5) {
      /* A strand is a bundle of filaments. The pattern is read by the ANGLE around the strand (the normal's direction square to T) plus a slow drift
         with position, never by position across it: T turns with the twist, and position times a turning direction draws contour swirls.
         About 25 filaments go round a strand, each holds its value for a few strand widths, then another takes its place. */
      let np = hh.n - T * dot(hh.n, T); let nl = length(np);
      if (nl > 0.05) {
        let c = np / nl; let sp = max(m.veinScale, 1e-5); let sd = vec3f(m.seed * 17.0, m.seed * 5.0, 3.0);
        let q = hp / (sp * 45.0); let f1 = fibNoise3(c * 4.2 + q + sd); let f2 = fibNoise3(c * 9.5 + q * 1.7 + sd * 2.3 + vec3f(11.0)); let slow = fibNoise3(hp / (sp * 90.0) + sd);
        let v = (f1 - 0.5) * 1.2 + (f2 - 0.5) * 1.6;
        m.base = m.base * max(0.25, 1.0 + m.veinContrast * 2.0 * v) * (0.88 + 0.24 * slow);
        m.rough = clamp(m.rough * (1.0 - 0.35 * v), 0.06, 1.0);
        let ang = (f2 - 0.5) * 0.5; m.fiberT = normalize(T * cos(ang) + cross(c, T) * sin(ang));
      }
    }
  }
  if (m.texLayer > 0.5) {
    let foot = select(0.0, hh.t * 2.0 * u.tanFov / f32(u.h) / max(abs(dot(hh.n, rd)), 0.25), primary);
    m.base = m.base * imageShade(m, hh, hp, foot);
  }   // IMAGE — the map times the material's own color
  return m;
}

/* The view axis under a lens shift: camFwd carries the shift along camUp and camRight (an off-axis frustum), and the
   focal plane and depth stay square to the axis with those components removed. An unshifted camFwd is used as is. */
fn camAxis() -> vec3f {
  var axisF = u.camFwd;
  let shUp = dot(axisF, u.camUp); if (abs(shUp) > 1e-5) { axisF = axisF - shUp * u.camUp; }
  let shRight = dot(axisF, u.camRight); if (abs(shRight) > 1e-5) { axisF = axisF - shRight * u.camRight; }
  return normalize(axisF);
}

/* A WHITE BACKDROP IS WHITE WHERE NOTHING SHADOWS IT. With the white floor on (rtWhiteFloor), a camera
   ray that lands on the floor records only how much of the studio's light reaches that point past the
   model: environment directions drawn by importance, each weighted by its luminance × cos, and the
   share that gets through (transmittance, so glass casts a partial shadow). The present pass paints
   the floor as the background color times that share — 1 away from the model, darker under it.
   One definition for both places a camera ray reaches the floor in trace(): its first hit, and the hit
   behind a crossing. */
fn whiteFloorShare(hp0: vec3f, rng: ptr<function, u32>) -> vec3f {
  var vis = vec3f(0.0); var tot = 0.0;
  for (var k = 0u; k < 4u; k++) {
    let es = envSample(rng);
    let cw = es.dir.y;
    if (cw > 0.0 && es.pdf > 0.0) {
      let w = 0.25 * rtLumT(es.rad) * cw / es.pdf;   // the mean of four, beside one sample per light
      tot += w; vis += w * transmittanceTo(hp0, es.dir, 1e30);
    }
  }
  /* each light the same way, unit white weighted by its own luminance × intensity (u.lightK): what
     reaches the floor past the model against what would with nothing in the way */
  let nLw = min(u32(u.numLights), 16u);
  for (var li = 0u; li < nLw; li++) {
    let lt = getLight(li);
    let kl = select(u.lightK[(li & 7u) / 4u][li % 4u], u.lightK2[(li & 7u) / 4u][li % 4u], li >= 8u);
    let ls = sampleLight(lt, hp0, rng);
    let cw = ls.dir.y;
    if (kl > 0.0 && ls.pdf > 0.0 && cw > 0.0) {
      let w = kl * cw / ls.pdf * breakupFactor(lt, hp0);
      tot += w; vis += w * transmittanceTo(hp0, ls.dir, lightShadowT(lt, hp0, ls));
    }
  }
  /* radiance 1 × the lit share: a background miss returns 1 too, so a silhouette pixel that is part floor
     and part model blends against white, and bloom treats the floor as it treats the sky */
  return select(vec3f(1.0), clamp(vis / max(tot, 1e-12), vec3f(0.0), vec3f(1.0)), tot > 0.0);
}

/* THE PHOTO FORM of this kernel (rtPhotoForm) compiles the text inside the PHOTO markers, and leaves out what a PLAIN
   marker opens. A camera path then ends in one of three ways, kept apart per sample: the model's light and its
   coverage, or the share of the photo that shows there. The share is per color channel: 1 where nothing stands
   between the floor and its lights, less under the model, tinted where one colored light of several is blocked.
   accum holds the light at [0, WH) and, at [WH, 2WH), the share with the coverage in w. */
/*@PHOTO
struct PhotoT { opt: vec4f, light: array<vec4f, 16> }   // opt.x: floor reflection 0-1, opt.y: the share of paths that leave a Filigrana cage out; light: each light's color x intensity
@group(0) @binding(29) var<uniform> ph: PhotoT;
/* THE ROOM THE PHOTO SHOWS, as light on the model. A direction inside the photo's view is the photo itself; a ray that
   goes down is followed to the floor, and that point is found in the photo from the camera. Outside the view the photo is
   folded back on itself (phFold); over it is pl.fill, a soft map of the sphere made from the photo's own colors. The
   studio adds only its lights: what is brighter than its own average (pl.sky.w). */
struct PhotoP { frame: vec4f, uv: vec4f, org: vec4f, sky: vec4f, edge: array<vec4f, 5>, fill: array<vec4f, 2048> }
@group(0) @binding(26) var<uniform> pl: PhotoP;
@group(0) @binding(27) var roomTex: texture_2d<f32>;
@group(0) @binding(28) var roomSamp: sampler;
const PH_FILL_W = 64; const PH_FILL_H = 32;
/* the scene light the display transform shows as this photo color: agx() run backward, or pbrNeutral() with True color */
fn phScene(disp: vec3f) -> vec3f {
  if (pl.edge[4].z > 0.5) {
    var c = select(pow((disp + 0.055) / 1.055, vec3f(2.4)), disp / 12.92, disp <= vec3f(0.04045));
    let p = max(c.r, max(c.g, c.b));
    if (p > 0.76) {
      let lo = min(c.r, min(c.g, c.b));   // past the second bound a strong color would turn gray, so it is shown less bright
      let peak = max(p, min(0.0576 / max(1.0 - p, 1e-3) + 0.52, p + lo / (0.15 * max(p - lo, 1e-4))));
      let g = 1.0 - 1.0 / (0.15 * (peak - p) + 1.0);
      c = max((c - p * g) / (1.0 - g), vec3f(0.0)) * (peak / p);
    }
    let m = min(c.r, min(c.g, c.b));
    return c + select(0.04, 0.4 * sqrt(m) - m, m < 0.04);
  }
  let M = mat3x3f(vec3f(0.842479062253094, 0.0423282422610123, 0.0423756549057051),
                  vec3f(0.0784335999999992, 0.878468636469772, 0.0784336),
                  vec3f(0.0792237451477643, 0.0791661274605434, 0.879142973793104));
  let Mi = mat3x3f(vec3f(1.196879005120174, -0.052896851757456, -0.052971635514444),
                   vec3f(-0.098020881140137, 1.151903129904173, -0.098043450117124),
                   vec3f(-0.099029744079720, -0.098961176844843, 1.151073672641161));
  let y = M * disp;
  var lo = vec3f(0.0); var hi = vec3f(1.0);
  for (var i = 0; i < 12; i++) { let m = (lo + hi) * 0.5; let up = agxContrast(m) < y; lo = select(lo, m, up); hi = select(m, hi, up); }
  return max(Mi * exp2((lo + hi) * 0.5 * 16.499999 - 12.47393), vec3f(0.0));
}
fn phSpline(t: f32) -> vec4f {
  let a = 1.0 - t; let t2 = t * t; let t3 = t2 * t;
  return vec4f(a * a * a, 3.0 * t3 - 6.0 * t2 + 4.0, 1.0 + 3.0 * t + 3.0 * t2 - 3.0 * t3, t3) / 6.0;
}
fn phFill(d: vec3f) -> vec3f {
  let g = vec2f((atan2(d.z, d.x) / (2.0 * PI) + 0.5) * f32(PH_FILL_W), acos(clamp(d.y, -1.0, 1.0)) / PI * f32(PH_FILL_H)) - 0.5;
  let c0 = floor(g); let wx = phSpline(g.x - c0.x); let wy = phSpline(g.y - c0.y);
  var c = vec3f(0.0);
  for (var j = 0; j < 4; j++) {
    let y = clamp(i32(c0.y) + j - 1, 0, PH_FILL_H - 1);
    for (var i = 0; i < 4; i++) { c += pl.fill[y * PH_FILL_W + (i32(c0.x) + i - 1 + PH_FILL_W) % PH_FILL_W].rgb * (wx[i] * wy[j]); }
  }
  return c;
}
/* A place the photo does not show is folded back into it over the photo's own edges (pl.edge: each one's plane through the
   eye, as a line on the floor), the way a pattern repeats in mirrors: boards and tiles go on with no seam. p: across the
   floor from under the eye, y: down to it; at y = 0 p is a direction along the horizon. */
fn phFold(p0: vec2f, y: f32, which: u32) -> vec2f {
  var p = p0;
  for (var i = 0; i < 6; i++) {
    var held = true;
    for (var k = 0; k < 4; k++) {
      let e = pl.edge[k];
      if ((u32(e.w) & which) == 0u) { continue; }
      let m = dot(e.xy, p) + e.z * y;
      if (m < 0.0) { p -= 2.0 * m * e.xy; held = false; }
    }
    if (held) { break; }
  }
  return p;
}
/* where the photo shows what lies along r from the eye (0-1 inside it) */
fn phUv(r: vec3f) -> vec2f {
  let z = max(dot(normalize(r), camAxis()), 1e-3) * length(r);
  let t = vec2f(dot(r, u.camRight), dot(r, u.camUp)) / z - vec2f(dot(u.camFwd, u.camRight), dot(u.camFwd, u.camUp));
  let px = vec2f(t.x / (u.aspect * u.tanFov) + 1.0, 1.0 - t.y / u.tanFov) * 0.5 * vec2f(f32(u.w), f32(u.h));
  let q = (px - pl.frame.xy) * pl.frame.z;
  return pl.org.xy + vec2f(dot(pl.uv.xy, q), dot(pl.uv.zw, q));
}
/* 0 where the photo shows this direction, 1 well outside it: clear glass shows the studio's lights only there, never laid over the photo */
fn phOutside(d: vec3f) -> f32 {
  if (dot(d, camAxis()) < 0.02) { return 1.0; }
  let uv = phUv(d);
  return smoothstep(0.0, 0.3, max(max(-uv.x, uv.x - 1.0), max(-uv.y, uv.y - 1.0)));
}
/* the room along d0 from the eye, floor: d0 ends on the floor. Away from the view the photo softens and its lamps turn
   into pale walls; high over it only its tones are left (pl.fill). sharp: a mirror or clear glass looks, else it is light */
fn phRoomFrom(d0: vec3f, floorHit: bool, sharp: bool) -> vec3f {
  let d = normalize(d0);
  if (floorHit && pl.edge[4].y < 0.5) { return phFill(d); }
  let flat = max(length(d.xz), 1e-5);
  let p0 = select(d.xz / flat, d.xz, floorHit);
  let p = phFold(p0, select(0.0, d.y, floorHit), select(2u, 1u, floorHit));
  let r = vec3f(p.x, select(d.y / flat, d.y, floorHit), p.y);
  let away = smoothstep(0.0, 1.2, length(p - p0));
  var uv = phUv(r);
  let over = max(max(-uv.x, uv.x - 1.0), max(-uv.y, uv.y - 1.0));   // past the photo's top, or an edge the fold leaves
  let gone = smoothstep(0.0, 0.5, over);
  if (gone >= 1.0) { return phFill(d); }
  let band = max(pl.edge[4].x, 0.02);
  let back = band * (1.0 - exp(-max(over, 0.0) / band));   // over the top the walls turn back, never down to the floor
  uv = select(select(uv, vec2f(1.0 - back), uv > vec2f(1.0)), vec2f(back), uv < vec2f(0.0));
  let soft = max(away, gone);
  let lod = max(select(abs(pl.org.w) - 7.0, pl.org.z, sharp), 0.0);
  let c = min(phScene(textureSampleLevel(roomTex, roomSamp, uv, mix(lod, max(lod, abs(pl.org.w) - 5.5), soft)).rgb), vec3f(mix(select(8.0, 16.0, sharp), 1.0, soft)));
  return mix(c, phFill(d), gone);
}
fn phRoom(ro: vec3f, rd: vec3f, sharp: bool) -> vec3f {
  if (rd.y < -1e-4 && ro.y > u.groundY) { return phRoomFrom(ro + rd * ((u.groundY - ro.y) / rd.y) - u.camPos, true, sharp); }
  return phRoomFrom(rd, false, sharp);
}
fn phStudio(rd: vec3f) -> vec3f {
  let c = envEval(rd);
  return c * smoothstep(0.5 * pl.sky.w, 1.5 * pl.sky.w, rtLumT(c));
}
/* How much of the light that falls on the floor here gets past the model. The light is the room's and the studio's
   together (its sum over an open floor is pl.sky.rgb) and each rig light's. Turning the environment down turns the room's part
   down with it, so a lamp of the rig can throw a deep shadow. Two estimates of one number: seen adds up
   what arrives, else 1 less what is blocked, which is exactly 1 where nothing stands in the way. */
fn photoFloorShare(hp0: vec3f, n: u32, seen: bool, rng: ptr<function, u32>) -> vec3f {
  var got = vec3f(0.0); var lost = vec3f(0.0); var tot = pl.sky.rgb;
  for (var k = 0u; k < 2u * n; k++) {
    var d: vec3f; var pe = 0.0;
    if ((k & 1u) == 0u) { let es = envSample(rng); if (es.pdf <= 0.0) { continue; } d = es.dir; pe = es.pdf; }
    else { let r = rnd(rng); let a = 2.0 * PI * rnd(rng); d = vec3f(sqrt(r) * cos(a), sqrt(1.0 - r), sqrt(r) * sin(a)); pe = envPdfDir(d); }
    if (d.y <= 1e-4) { continue; }
    let tr = transmittanceTo(hp0, d, 1e30);
    if (!seen && all(tr >= vec3f(1.0))) { continue; }
    let w = (phRoom(hp0, d, false) * clamp(u.envInt, 0.01, 1.0) + phStudio(d)) * (d.y / (pe + d.y / PI) / f32(n));
    got += w * tr; lost += w * (1.0 - tr);
  }
  let nLw = min(u32(u.numLights), 16u);
  for (var li = 0u; li < nLw; li++) {
    let lt = getLight(li);
    let ls = sampleLight(lt, hp0, rng);
    if (ls.pdf > 0.0 && ls.dir.y > 0.0) {
      let w = ph.light[li].rgb * ls.dir.y / ls.pdf * breakupFactor(lt, hp0);
      let tr = transmittanceTo(hp0, ls.dir, lightShadowT(lt, hp0, ls));
      tot += w; got += w * tr; lost += w * (1.0 - tr);
    }
  }
  tot = max(tot, vec3f(1e-9));
  return select(1.0 - lost / tot, got / tot, seen);
}
PHOTO@*/
@compute @workgroup_size(8, 8)
fn trace(@builtin(global_invocation_id) gid: vec3u) {
  /* TDR-SAFE ROW-BAND CHUNKING (ported from glisten ): rendreTick dispatches a full-width
     band of rows per submit rather than the whole canvas in one call, so gid.y is BAND-LOCAL —
     add u.rowOff to recover the real pixel row. This lets the OS GPU-driver watchdog preempt
     between bands on a heavy scene's first frame instead of timing out one monolithic dispatch. */
  let gy = gid.y + u32(u.rowOff);
  if (gid.x >= u.w || gy >= u.h) { return; }
  let idx = gy * u.w + gid.x;
  var rng = (idx * 9781u) ^ (u.frame * 26699u) ^ 0x9e3779b9u;
  ldOn = true; ldDim = 0u; ldPix = idx; ldSample = u32(max(u.spp, 0.0));
  rng = rng * 747796405u + 2891336453u;
  let jx = rnd(&rng) - 0.5; let jy = rnd(&rng) - 0.5;
  let px = ((f32(gid.x) + 0.5 + jx) / f32(u.w) * 2.0 - 1.0) * u.aspect * u.tanFov;
  let py = (1.0 - (f32(gy) + 0.5 + jy) / f32(u.h)) * 2.0;
  let py2 = (py - 1.0) * u.tanFov;
  var ro = u.camPos;
  var rd = normalize(u.camFwd + px * u.camRight + py2 * u.camUp);
  if (u.aperture > 0.0) {                                       // DEPTH OF FIELD — thin-lens: jitter the origin on a lens disk, re-aim at the focus plane
    let ct = max(dot(rd, camAxis()), 1e-3);
    let focal = ro + rd * (u.focusDist / ct);                   // the in-focus point this pixel's pinhole ray hits
    let r2 = sqrt(rnd(&rng)); let ang = 6.28318530718 * rnd(&rng);
    let lens = (cos(ang) * r2 * u.aperture) * u.camRight + (sin(ang) * r2 * u.aperture) * u.camUp;
    ro = ro + lens;
    rd = normalize(focal - ro);
  }
  var L = vec3f(0.0); var T = vec3f(1.0);
  var firstId = 0u;
  var lastPdf = 1.0; var lastDelta = true; var lastNee = false;   // lastNee: the previous vertex took a rig-light sample covering the direction it then sampled (the emitter MIS weight applies only then)
  /* WHICH TRANSPARENT PART THE PATH IS INSIDE. inMed/medAbsorb is the current span: entered at a transmissive surface,
     Beer-Lambert accumulated over each segment, left at the far side. The medium primitive (kind=6) uses the same span,
     so the two can't disagree about whether a ray is inside something. */
  var inMed = false; var medAbsorb = vec3f(0.0);   // P0-1: are we inside a dielectric, and its per-unit absorption
  var medPartId = 0xffffffffu;   // the part the path is inside while inMed is true: the one entered last
  /* THE SPAN AROUND THE CURRENT ONE: a part entered while inside another remembers the outer one, and leaving it
     restores that (liquid in glass). Leaving the outer part first drops it here, so overlapping parts end in step. */
  var medIor = 1.0; var outPartId = 0xffffffffu; var outAbsorb = vec3f(0.0); var outIor = 1.0; var outScatter = false; var outField = false;
  var glassHits = 0u;
  var wbFloor = false; var wbL = vec3f(0.0);   // white floor: the lit share, environment + every light
/*@PHOTO
  var phShare = vec3f(0.0); var phCov = 1.0;
  var phThru = true;     // no event yet but clear glass let through: the photo lies behind, bent, and no studio light hangs in it
  var phMirror = 0.0;    // the floor's reflectance while a path that left the floor looks for the model
PHOTO@*/
  var lightAcc: array<vec3f, 16>;   // LIGHT RIG — zero-initialized per WGSL's var-default rule; one running sum per light across every bounce this sample, written to accumLights ONCE at the end (avoids N storage read-modify-writes per bounce, which would be N× the memory traffic for no benefit)
  /* V4: a VOLUME SCATTER must not spend a surface bounce. rt.bounces ships at 2 and a scattering medium
     at 2 events is a gray blob (§1.2), which is exactly why max_scatter_events is a separate budget on
     the medium record. Expressing that without rewriting the loop: the step is a variable, set to 0 on
     an iteration that scattered in a volume and 1 otherwise. A scene with no media never sets it to 0,
     so the loop is bit-for-bit what it was — proven, not assumed, by the V1 byte-identity gate.
     medIters is the backstop the variable step makes necessary: a dense medium could otherwise cycle
     forever on zero-cost iterations, so total passes are hard-capped regardless of either budget. */
  var bStep = 1u; var medRemain = 0.0; var scatterEvents = 0u; var medIters = 0u; var isPrimary = true;
  var medScatterOn = false; var medField = false; var medAlb = vec3f(0.0); var medG = 0.0; var medMaxSc = 8u; var medSigS = 1.0;
  /* ⚠ THE CAMERA CAN START INSIDE THE SMOKE, and with the field's shell it does so far more readily
     than it ever did with a mesh — the shell is the mesh's bounds plus §2.1a's 0.35R pad, so a close
     shot is inside it while still looking at the object from outside. Starting a path with inMed
     false there means the FIRST boundary the ray meets is the far face, which the walk reads as an
     ENTRY: the span is inverted, and the smoke renders inside-out. Settled once, before the loop,
     from the same box test the shell itself uses. */
  var volStart = false;
  if (volInfo.dims.w >= 0.0) {
    let vlo = volInfo.origin.xyz;
    let vhi = vlo + volInfo.dims.xyz * volInfo.origin.w;
    volStart = all(ro >= vlo) && all(ro <= vhi);
    if (volStart) {
      let vpm = getMat(partMats[u32(volInfo.dims.w)] & 0x7fffffffu);
      if (isMedium(vpm) && medHasField(vpm, u32(volInfo.dims.w))) {
        inMed = true; medPartId = u32(volInfo.dims.w);
        medScatterOn = medUsesTracking(vpm, medPartId);
        medField = true;
        medAbsorb = select(medSigmaT(vpm), vec3f(0.0), medScatterOn);
        if (medScatterOn) {
          medAlb = medAlbedo(vpm); medG = medPhaseG(vpm); medMaxSc = medMaxScatter(vpm);
          medSigS = max(medSigmaScalar(vpm), 1e-6);
          medRemain = -log(max(1.0 - rnd(&rng), 1e-9)) / medSigS;
        }
      }
    }
  }
  for (var b = 0u; b <= u.bounces; b = b + bStep) {
    bStep = 1u;
    medIters++;
    if (medIters > 512u) { break; }
    /* primary rays see the SWEPT INFINITY COVE as the floor (see groundHit) — the
       separate miss-bowl is gone; the surround is the floor surface itself now. */
    var hh = intersect(ro, rd, isPrimary);
    /* PHANTOM + idBuf: firstId must be captured from THIS geometric hit, before the phantom walk below can
       mutate hh — idBuf is written ONCE at sample 0 (see the u.spp<0.5 branch far below) and never revisited
       for the rest of accumulation, so it has to be deterministic per-pixel like every other material's hit
       is. Capturing it after the phantom roulette walk (the original version of this code) froze a single
       random coin-flip per pixel for the object's entire footprint — a real bug an adversarial review caught:
       it corrupted the transparent-PNG alpha cutout, the shadow-catcher/backplate composite, denoise edge-
       stopping, and the selection outline with permanent salt-and-pepper noise over any phantom material,
       never converging no matter how many samples ran. This has zero effect on non-phantom hits — hh is
       identical whether captured here or after a loop that never runs for them. */
    /* ⚠ THE SHELL MUST NOT CLAIM THE PIXEL. idBuf is what the a-trous denoiser stops its blur at and
       what the shadow catcher turns into alpha — so if the field's bounding shell writes its id, every
       pixel inside that box is tagged as the object, the denoiser smooths the background right up to
       the box and stops dead at its faces, and a HARD RECTANGULAR EDGE appears around the smoke. It is
       not density: the density really is zero out there (measured: F = 0.56 at the box face against a
       falloff that ends at 0.14). It is the matte. The id is taken from the first hit that is a real
       surface — for a field medium that is its own mesh, which is exactly the §11.4 behavior V2
       decided and measured, and it leaves the escaped smoke out of the matte rather than a box. */
    if (isPrimary && hh.t > 0.0 && hh.triId != VOL_SHELL_TRI) { firstId = hh.mp + 1u; }
    /* A WHITE BACKDROP IS WHITE WHERE NOTHING SHADOWS IT: a camera ray's first hit on the floor, with the
       white floor on, records the floor's lit share (whiteFloorShare) and ends the path. */
    if (/*@PHOTO false && PHOTO@*/isPrimary && hh.t > 0.0 && hh.mp == u.groundPart && u.backdrop.x > 0.5) {
      if (inMed) { T *= exp(-medAbsorb * hh.t); }   // a camera that starts inside an absorbing medium sees the floor through it
      wbL = T * whiteFloorShare(ro + rd * hh.t + vec3f(0.0, 2e-4, 0.0), &rng);
      wbFloor = true;
      break;
    }
    /* ⚠ b IS NO LONGER A PROXY FOR "not the primary ray". A volume scatter deliberately does not spend a
       surface bounce, so b can still be 0 several scatters deep — and the MIS gate below used to read
       b > 0u, which then skipped the weight entirely and counted the environment BOTH through NEE and
       through the phase-sampled path. That is energy creation, and it showed up as a white furnace 28%
       to 56% too BRIGHT. The path's own "have I had any event yet" flag is the thing that was actually
       meant, and for a scene with no media it is true exactly when b == 0. */
    let wasPrimary = isPrimary;
    isPrimary = false;
    var phantomDepth = 0u;   // PHANTOM: a hollow ghost shell is TWO surfaces (near+far wall) — this walks through them WITHOUT spending a bounce off the outer for-loop's own counter
    var isolateSkips = 0u;   // [13] ISOLATED GEM REFRACTION: same shape, a different reason to walk through a hit without spending a bounce
    var medDepth = 0u;       // MEDIUM (V2): and a third — a medium boundary is crossed, never shaded
    var medHitT = -1.0;      // MEDIUM (V4): distance to a volume collision on this pass, -1 = none
    /* ⚠ THE RE-INTERSECTS BELOW KEEP wasPrimary. All three arms here — medium boundary, phantom,
       isolate — pass THROUGH a hit without spending a bounce, so the ray on the far side is still
       whatever it was on the near side. Passing a hard false told groundHit the ray was secondary, and
       groundHit uses that flag to choose between the SWEPT INFINITY COVE (primary) and the infinite
       plane plus full environment (secondary). So one frame could hold TWO DIFFERENT BACKDROPS, split
       along the silhouette of whatever was crossed: inside it a horizon and whatever the environment
       shows above it, outside it the seamless ramp. With the environment hidden — which is the whole
       point of the cove — that reads as a hard black polygon over the scene plus a horizon line that
       is not supposed to exist.
       ⚠ THIS WAS FOUND, TRIED, AND WRONGLY REVERTED ONCE. On a scene with a VISIBLE environment the
       cove branch never runs, so the fix moved 2 pixels and looked like nothing; it was reverted for
       not earning the byte-identity gates it broke. It took a report from a scene with env.visible =
       false to show what it actually costs. A fix measured only where its own precondition is absent
       measures nothing — see the cove's own guard: primary AND u.envVis == 0. */
    loop {
      if (hh.t <= 0.0) { break; }
      /* ...and if the shell WAS the first hit, the id is claimed by the first real surface behind it,
         which is what keeps an object standing in smoke out of the background matte. */
      if (wasPrimary && firstId == 0u && hh.triId != VOL_SHELL_TRI) { firstId = hh.mp + 1u; }
      let pm = getMat(partMats[hh.mp] & 0x7fffffffu);
      if (inMed && pm.isolate > 0.5 && hh.mp != medPartId) {   // [13] a transmission ray already inside one isolate-flagged gem (medPartId) hit a DIFFERENT isolate-flagged gem — pass straight through, unaffected. Only ever true while genuinely mid-transmission (inMed); primary rays, reflections, and a gem re-hitting its OWN far wall (hh.mp==medPartId) are all unaffected.
        isolateSkips++;
        if (isolateSkips > 8u) { break; }   // pathological nesting guard, same shape as phantomDepth's own
        /* ⚠ SETTLE THE SPAN BEFORE SKIPPING THE SURFACE — the same two steps, in the same order, that
           the medium-boundary arm below performs. A pass-through changes what the ray MEETS, never
           what it has already traveled through: skipping without this hands the ray free passage
           across real medium or glass, so a phantom shell or an isolate gem standing inside tinted
           glass or smoke made the enclosing volume locally thinner and could never scatter before the
           skipped surface. Collision test first, so a scatter that should happen on this leg still
           happens at the right distance. */
        if (inMed && medScatterOn && medRemain < hh.t) { medHitT = medRemain; break; }
        if (inMed) { T *= exp(-medAbsorb * hh.t); medRemain -= hh.t; }
        ro = ro + rd * (hh.t + 2e-4);
        hh = intersect(ro, rd, wasPrimary);   // crossings do not change what the ray IS — see above
        continue;
      }
      /* MEDIUM BOUNDARY (V2) — the mesh is a SHAPE INPUT, not a surface. There is no BSDF event here:
         no refraction, no reflection, no bounce spent. The ray carries straight on and the crossing
         only toggles the span, which is why this sits in the same inner walk that phantom and isolate
         already use to pass through a hit without costing a bounce.
         This EXTENDS the existing inMed/medAbsorb tracker rather than running beside it — §1.3 is
         explicit that two trackers disagreeing about whether a ray is inside something is the failure
         mode to design against. The absorption itself is applied by the same exp(-medAbsorb * t) line
         the dielectric interior has always used; only the span just traveled is settled up here,
         before ro moves past the boundary. */
      if (isMedium(pm)) {
        medDepth++;
        if (medDepth > 64u) { hh.t = -1.0; break; }             // pathological/self-intersecting mesh — same guard shape as phantomDepth. Raised from 32 with the shell: a field medium's own triangles are now passed through rather than toggling, and a detailed mesh can present many of them along one ray
        /* ⚠ A FIELD MEDIUM'S BOUNDARY IS ITS SHELL, NOT ITS MESH. The mesh triangles sit INSIDE the
           shell, so letting them toggle the span would close the medium at the surface it exists to
           escape — the ray would enter at the shell, leave at the mesh, and the smoke would stop
           exactly where it stopped before. Passed through instead: no toggle, no bounce, no shading.
           Only the field-bound part is affected, and only for its real triangles; the shell itself
           carries VOL_SHELL_TRI and falls through to the toggle below. */
        /* ⚠ IT SKIPS THE TOGGLE, AND ONLY THE TOGGLE. The first version of this returned early, which
           also skipped the collision test and the span bookkeeping below — so a ray inside the medium
           sailed past every mesh triangle without ever being allowed to scatter and without spending
           any of its sampled optical depth. Measured: the medium rendered NOTHING at all. The span it
           just crossed is real span and has to be settled up exactly as any other. */
        let passThrough = (hh.triId != VOL_SHELL_TRI) && medHasField(pm, hh.mp);
        /* A SCATTERING medium may interact before the ray ever reaches this boundary. Checked here, on
           the span about to be crossed, so a medium several boundaries deep still gets its collision at
           the right distance rather than only on the last leg. */
        if (inMed && medScatterOn && medRemain < hh.t) { medHitT = medRemain; break; }
        if (inMed) {
          T *= exp(-medAbsorb * hh.t);                          // zero for a scattering medium — tracking accounts for its extinction instead
          medRemain -= hh.t;
        }
        if (!passThrough) {
        /* ⚠⚠ KNOWN, MEASURED, AND DELIBERATELY NOT FIXED HERE. The first boundary of a path is not
           necessarily an ENTRY: a path that begins inside a medium meets its far face first, and this
           blind toggle reads that as an entry, so the span inverts and the medium renders inside-out.
           The FIELD volume has a guard (volStart, above) because its shell gives it a cheap box test.
           A homogeneous medium MESH and a dielectric have no box and no guard — dolly the camera into
           the glass bottle or the amber block and the inversion is waiting.
           The obvious cheap fix is WRONG AND WAS TRIED: infer "started inside" from a back-facing
           first hit. It depends on outward-consistent winding, which imported meshes routinely do not
           have (see the V3 bake's own pole-triangle lesson), and a wrong inference cancels the entry
           and SILENTLY DISABLES THE MEDIUM. Measured: _medium_v2_beer_lambert's floor stopped
           darkening at all — every density read 0.28495 — while the camera was plainly outside.
           Trading a rare inside-out view for media that vanish on badly-wound geometry is a bad trade.
           The correct fix is a per-frame CPU point-in-mesh test for transmissive and medium parts,
           uploaded as state, so the shader is told rather than guessing. That is a real feature, not a
           line here. Until then this is a stated limitation. */
        let isOuter = outPartId == hh.mp;
        if (isOuter) { outPartId = 0xffffffffu; }
        else if (!(inMed && medPartId == hh.mp)) {
          if (inMed) { outPartId = medPartId; outAbsorb = medAbsorb; outIor = medIor; outScatter = medScatterOn; outField = medField; }
          inMed = true; medPartId = hh.mp; medIor = 1.0;
          /* Entering. A scattering medium and an absorbing one are deliberately NOT the same path: with
             albedo 0 the analytic per-channel Beer-Lambert that V2 proved against a closed form is left
             exactly as it was, and only albedo > 0 engages tracking. See medAlbedo's own header. */
          medScatterOn = medUsesTracking(pm, hh.mp);
          medField = medHasField(pm, hh.mp);
          medAbsorb = select(medSigmaT(pm), vec3f(0.0), medScatterOn);
          if (medScatterOn) {
            medAlb = medAlbedo(pm); medG = medPhaseG(pm); medMaxSc = medMaxScatter(pm);
            medSigS = max(medSigmaScalar(pm), 1e-6);
            medRemain = -log(max(1.0 - rnd(&rng), 1e-9)) / medSigS;   // homogeneous: sigma_max == sigma_t, so every collision is real
          }
        } else {
          inMed = outPartId != 0xffffffffu; medPartId = outPartId; outPartId = 0xffffffffu;
          medScatterOn = inMed && outScatter; medField = inMed && outField;
          medAbsorb = select(vec3f(0.0), outAbsorb, inMed); medIor = select(1.0, outIor, inMed);
        }
        }
        ro = ro + rd * (hh.t + 2e-4);
        hh = intersect(ro, rd, wasPrimary);   // crossings do not change what the ray IS — see above
        continue;
      }
      if (pm.phantom < 0.5) { break; }
      let pn = select(-hh.n, hh.n, dot(hh.gn, rd) <= 0.0);        // face the ray, same convention the real shading below uses
      let pf = abs(dot(pn, -rd));                                 // 1 = facing camera/ray, 0 = grazing silhouette
      let pop = mix(pm.frontOp, pm.edgeOp, pow(1.0 - pf, pm.falloff));
      if (rnd(&rng) >= pop) {                                     // PASS — straight through, no bend, no tint, no bounce spent
        phantomDepth++;
        if (phantomDepth > 16u) { hh.t = -1.0; break; }           // pathological nesting → treat the rest of this bounce as a miss
        /* ⚠ SETTLE THE SPAN BEFORE SKIPPING THE SURFACE — the same two steps, in the same order, that
           the medium-boundary arm below performs. A pass-through changes what the ray MEETS, never
           what it has already traveled through: skipping without this hands the ray free passage
           across real medium or glass, so a phantom shell or an isolate gem standing inside tinted
           glass or smoke made the enclosing volume locally thinner and could never scatter before the
           skipped surface. Collision test first, so a scatter that should happen on this leg still
           happens at the right distance. */
        if (inMed && medScatterOn && medRemain < hh.t) { medHitT = medRemain; break; }
        if (inMed) { T *= exp(-medAbsorb * hh.t); medRemain -= hh.t; }
        ro = ro + rd * (hh.t + 2e-4);
        hh = intersect(ro, rd, wasPrimary);   // crossings do not change what the ray IS — see above
        continue;
      }
      break;                                                      // roulette says shade — fall through to the normal BSDF path below
    }
    /* The final leg: the walk stopped at a surface (or a miss) while still inside a scattering medium,
       so the collision may fall short of it. Checked here rather than inside the walk because this span
       is the one the walk does not itself cross. */
    if (medHitT < 0.0 && inMed && medScatterOn) {
      let legT = select(hh.t, 1e30, hh.t <= 0.0);              // a miss means the span runs to infinity
      if (medRemain < legT) { medHitT = medRemain; } else { medRemain -= legT; }
    }
/*@PHOTO
    if (medHitT < 0.0) {
      let past = hh.t <= 0.0 || hh.mp == u.groundPart;
      if (phMirror > 0.0) {   // off the floor: the model's reflection covers the photo by the floor's reflectance, anything else leaves it alone
        if (past) { break; }
        phCov = phMirror; phShare *= 1.0 - phMirror; phMirror = 0.0;
      } else if (past && !wasPrimary && hh.t > 0.0) {   // the model sees the floor
        if (inMed) { T *= exp(-medAbsorb * hh.t); }
        L += T * phRoom(ro, rd, lastDelta) * photoFloorShare(ro + rd * hh.t + vec3f(0.0, 2e-4, 0.0), 1u, true, &rng);
        break;
      } else if (past && wasPrimary) {
        phCov = 0.0;
        if (hh.t <= 0.0) { phShare = T; break; }
        if (inMed) { T *= exp(-medAbsorb * hh.t); }
        let fp = ro + rd * hh.t + vec3f(0.0, 2e-4, 0.0);
        phShare = T * photoFloorShare(fp, 2u, false, &rng);
        if (ph.opt.x <= 0.0) { break; }
        let fr = ph.opt.x * mix(0.04 + 0.96 * pow(1.0 - clamp(abs(rd.y), 0.0, 1.0), 5.0), 1.0, ph.opt.x);
        let soft = 0.12 * (1.0 - ph.opt.x) * (vec3f(rnd(&rng), rnd(&rng), rnd(&rng)) - 0.5);
        T *= fr; phMirror = fr; phThru = false; inMed = false; medScatterOn = false;
        ro = fp; rd = normalize(vec3f(rd.x, abs(rd.y), rd.z) + soft); rd.y = max(rd.y, 1e-4);
        lastDelta = true; lastNee = false;
        continue;
      }
    }
PHOTO@*/
    /* THE WHITE FLOOR BEHIND A CROSSING. The branch at the top of this loop sees only a camera ray's FIRST
       hit, so a camera ray that first crossed something it passes through (a field's shell or mesh, a
       medium boundary, a phantom or isolate skip) reached the floor here instead and was shaded as an
       ordinary surface. Under a field medium that drew the shell's footprint as a gray box on the white
       floor, with no density anywhere in it. The ray has had no event, so it is still the camera ray:
       the floor takes the same lit share, times what the crossed medium let through. A collision on
       this leg (medHitT) is a real event and is handled below as before. */
    if (wasPrimary && medHitT < 0.0 && hh.t > 0.0 && hh.mp == u.groundPart && u.backdrop.x > 0.5) {
      if (inMed) { T *= exp(-medAbsorb * hh.t); }
      wbL = T * whiteFloorShare(ro + rd * hh.t + vec3f(0.0, 2e-4, 0.0), &rng);
      wbFloor = true;
      break;
    }
    /* ====== VOLUME SCATTER (V4) ======
       A real collision. §5.1's correction is load-bearing here: the survival probability is a SCALAR
       (the max albedo component), because using the vec3 albedo directly as a probability is one of the
       six math errors -003 caught in -002. Surviving costs albedo/p, which is unbiased; absorbing
       terminates the path, which is how a scattering medium's absorption is accounted for at all — its
       medAbsorb is deliberately zero, since tracking already carries the extinction. */
    if (medHitT >= 0.0) {
      let sp = ro + rd * medHitT;
      /* NULL COLLISION (§5.1). With a varying field the tracked distance is sampled against the
         MAJORANT, not the local extinction, so a tracked point is only a REAL collision with
         probability sigma_t(x)/sigma_max — here exactly the normalized field density, since the
         majorant is the homogeneous extinction and the density is bounded by 1. Otherwise the ray
         carries straight on with no event, which is what lets one tracking loop serve a field that
         varies from empty to full without ever biasing the result. */
      if (medField) {
        let dens = medFieldDensity(sp);
        if (rnd(&rng) >= dens) {
          ro = sp;
          medRemain = -log(max(1.0 - rnd(&rng), 1e-9)) / medSigS;
          bStep = 0u;
          /* ⚠ AND NOT A LOSS OF PRIMARY STATUS EITHER. This continue restarts the OUTER loop, which
             re-runs intersect() with isPrimary — already set false at the top of the first iteration.
             groundHit reads that flag to choose between the SWEPT INFINITY COVE and the infinite plane
             plus environment, so a camera ray that merely passed through the empty part of a medium's
             bounds came out the other side seeing a different backdrop: a dark polygon the shape of
             those bounds, with a horizon line inside it that the cove exists to make impossible. The
             ray has had NO event — that is what "null" means — so it is still the primary ray it was.
             A real scatter below does not restore it, and must not. */
          isPrimary = wasPrimary;
          continue;                                     // null collision: not an event, not a bounce
        }
      }
      /* ⚠ COUNTED HERE, AFTER the null test. A null collision is not an event — the line above says so
         and the integrator depends on it — so spending the medium's scatter budget on one is wrong: a
         FIELD medium's density tapers to zero near the surface, most of its tracked collisions ARE
         null, and a walk that exhausts its budget on them breaks early and drops the energy it was
         carrying. Termination does not depend on this counter; medIters caps the whole loop at 512.
         HONEST NOTE ON WHAT THIS DID AND DID NOT FIX. It was moved while chasing a 5.49% white-furnace
         deficit on a field medium (homogeneous reads 0.07-0.21% at the same sample count). It did not
         fix it: the renders are bit-identical either way, because at these densities the budget of 96
         is never reached. So this is a LATENT bug — real at higher density or a lower budget, not the
         cause of that deficit. The deficit is tracked separately. */
      scatterEvents++;
      if (scatterEvents > medMaxSc) { break; }                 // the medium's OWN budget, not rt.bounces
      let pSurv = clamp(max(medAlb.x, max(medAlb.y, medAlb.z)), 0.0, 1.0);
      if (pSurv <= 0.0 || rnd(&rng) >= pSurv) { break; }       // absorbed
      T *= medAlb / pSurv;
      let medSig = vec3f(medSigS);
      /* NEE from inside the volume. The shadow ray starts INSIDE this medium, which is exactly what
         transmittanceFrom's startIn exists for — without it the walk would toggle the wrong way and
         attenuate the empty space beyond instead of the span actually crossed. */
      {
        var es = envSample(&rng);
        if (es.pdf > 0.0) {
/*@PHOTO
          es.rad = phRoom(sp, es.dir, false) + phStudio(es.dir);
PHOTO@*/
          let sh = transmittance(sp, es.dir, true, medSig, medField);            // the scatter happened INSIDE this medium, so the span it starts in is a field span whenever the medium has one
          if (any(sh > vec3f(0.0))) {
            let ph = hgPhase(medG, dot(rd, es.dir));            // phase value == its own pdf, so MIS weights against it directly
            let w = es.pdf / (es.pdf + ph);
            L += T * sh * ph * es.rad * (w / es.pdf);
          }
        }
        let nL = min(u32(u.numLights), 16u);
        for (var li = 0u; li < nL; li++) {
          let lt = getLight(li);
          let ls = sampleLight(lt, sp, &rng);
          if (ls.pdf > 0.0) {
            let sh2 = transmittanceFrom(sp, ls.dir, lightShadowT(lt, sp, ls), true, medSig, medField);
            if (any(sh2 > vec3f(0.0))) {
              let ph2 = hgPhase(medG, dot(rd, ls.dir));
              let wmv = select(1.0, emitNeeWeight(ls.pdf, ph2), lightIsEmitter(lt));
              lightAcc[li] += T * sh2 * ph2 / ls.pdf * breakupFactor(lt, sp) * wmv;   // §5.5 — volume scattering accumulates per light exactly as surface shading does, or a remix silently loses all smoke lighting
            }
          }
        }
      }
      /* Phase-sampled continuation. For HG the sampling pdf IS the phase value, so the throughput
         factor is exactly 1 and nothing is multiplied in here. */
      let nd = hgSample(medG, rd, &rng);
      lastPdf = hgPhase(medG, dot(rd, nd)); lastDelta = false; lastNee = true;
      ro = sp; rd = nd;
      medRemain = -log(max(1.0 - rnd(&rng), 1e-9)) / medSigS;
      bStep = 0u;                                              // a volume event does not spend a surface bounce
      continue;
    }
    if (hh.t <= 0.0) {
      /* THE ENVIRONMENT IS NEVER THE BACKGROUND. A camera ray that reaches nothing returns the flat
         background color, always - the studio lights the product and is never shown behind it. This
         is the one place that decision can be made for every surface at once: the viewport, a still,
         a film frame and every shot preset all arrive here.
         SECONDARY and shadow rays still read the environment, because that is LIGHTING rather than
         backdrop - erase the distinction and every reflection goes flat. */
      if (wasPrimary) { L += T * u.bgColor; break; }
      var c = /*@PLAIN*/envEval(rd)/*@PHOTO phRoom(ro, rd, lastDelta) + phStudio(rd) * select(1.0, phOutside(rd), phThru && lastDelta) PHOTO@*/;
      if (!lastDelta) { c *= lastPdf / (lastPdf + envPdfDir(rd)); }
      L += T * c;
      break;
    }
    let hp = ro + rd * hh.t;
    if (inMed) { T *= exp(-medAbsorb * hh.t); }   // P0-1 Beer-Lambert: absorb over the segment just traveled inside the medium
    var m = resolvePatterns(getMat(partMats[hh.mp] & 0x7fffffffu), hh, hp, rd, wasPrimary);
    let emisMat = m.emis;   // the material's own glow, before a label adds its own
    var lblDn = vec3f(0.0);
    if (decal.hdr.x > 0.5) { lblDn = applyLabels(&m, hh, hp); }   // [11] LABELS
    if (hh.triId != 0xffffffffu) {   // [12] PAINT — barycentric-blend the brushed vertex color over albedo
      let pc0 = paintBuf[hh.triId * 3u]; let pc1 = paintBuf[hh.triId * 3u + 1u]; let pc2 = paintBuf[hh.triId * 3u + 2u];
      let pw0 = 1.0 - hh.bu - hh.bv;
      let pcov = clamp(pc0.a * pw0 + pc1.a * hh.bu + pc2.a * hh.bv, 0.0, 1.0);
      if (pcov > 0.002) {
        let psum = max(pc0.a * pw0 + pc1.a * hh.bu + pc2.a * hh.bv, 1e-4);
        let pcol = (pc0.rgb * pc0.a * pw0 + pc1.rgb * pc1.a * hh.bu + pc2.rgb * pc2.a * hh.bv) / psum;
        m.base = mix(m.base, pcol, pcov);
      }
    }
    var n = hh.n; var gn = hh.gn;
    if (dot(gn, rd) > 0.0) { n = -n; gn = -gn; }     // face the ray (two-sided; glass interiors)
    /* ⚠ RELIEF REPLACES BUMP WHERE IT ACTUALLY CARVED, AND ONLY THERE. Both read the same height
       field, so on a marched surface applyBump would add that height a second time — double strength,
       with the shading disagreeing with its own shadows. Keyed on the hit's carved flag, not on
       reliefDepth: a relief material on a MESH is not carved in v1 and must keep its bump, or those
       surfaces go flat with no height at all. The flag widens itself when meshes learn to march. */
    let carved = hh.carved;
    if (m.bump > 0.0 && !carved) {
      n = applyBump(m, hp, n);   // materials Phase 3 — SHADING normal only; gn (medium/offset tests) stays true
      /* a bumped normal turned away from the eye shades black (the BSDF returns 0 for n·v ≤ 0): lean it back toward
         the geometric normal until it faces the viewer by a hair */
      let fv = dot(n, -rd);
      if (fv < 0.05) { n = normalize(n + gn * ((0.05 - fv) / max(dot(gn, -rd), 0.05))); }
    }
    if (any(lblDn != vec3f(0.0))) {   // embossed labels: the slope taken off the shading normal (n faces the ray, so a flipped side adds it)
      let ld = lblDn * select(1.0, -1.0, dot(hh.gn, rd) > 0.0);
      n = normalize(n - (ld - n * dot(ld, n)));
    }
    if (lastNee && u.stage.z > 0.5 && any(emisMat > vec3f(0.0))) {   // a registered emitter face was also sampled by the previous vertex: its glow is weighted against that sample
      L += T * (emisMat * emitMisWeight(hp, rd, hh.t, hh.mp, lastPdf) + (m.emis - emisMat));
    } else { L += T * m.emis; }
    let v = -rd;
    /* NEE: sample the environment (the lighting workflow IS the env — load-bearing sampler).
       ⚠ THE THRESHOLD HERE IS THE DELTA THRESHOLD, and it must stay that way. Skipping NEE is only
       free when the lobe really is a delta, because the miss path applies an MIS down-weight that
       assumes the complementary NEE estimator ran. This gate used to read rough > 0.2 while the delta
       test cleared at 0.07 — two constants describing one boundary — so a semi-transmissive material
       between them was down-weighted for an estimator that had been switched off. Measured as a 21.6%
       cliff in the frame at exactly rough 0.20, where physics is continuous. One named constant now,
       shared with sampleBSDF's own sharp test. */
    if (m.trans < 0.5 || m.rough >= RT_DELTA_ROUGH) {
      var es = envSample(&rng);
      let nl = dot(n, es.dir);
      if (es.pdf > 0.0 && nl > 0.0) {
        /* V1: a shadow ray reports transmittance, not a boolean. The guard keeps the fully-blocked case
           costing exactly what it did, and multiplying the clear case by vec3f(1.0) is exact, so this
           is bit-identical until a medium can actually attenuate it. */
        /* ⚠ medSpanSigma, NOT medAbsorb. medAbsorb is deliberately ZERO for a scattering medium — the
           tracking loop accounts for that medium's extinction instead — so handing it to a shadow ray
           as its starting optical density says "the span you are standing in is perfectly clear". A
           surface inside scattering smoke then received the light unattenuated while everything around
           it was correctly shadowed, and the join between the two is a HARD EDGE along the medium's own
           silhouette projected onto that surface: a bright quad on the floor exactly the shape of the
           volume above it. The volume-scatter NEE a few lines up always passed the real extinction; the
           surface path did not, and the two had to agree. Absorbing media were unaffected, which is why
           the analytic shadow gate (albedo 0) never saw it. */
/*@PHOTO
        es.rad = phRoom(hp, es.dir, false) + phStudio(es.dir);
PHOTO@*/
        let sh = transmittance(hp + gn * 2e-4, es.dir, inMed, medSpanSigma(medAbsorb, medSigS, medScatterOn), medField);   // a surface can sit INSIDE a medium; passing the live span state — INCLUDING whether that span is field-driven — stops its own shadow rays from inverting or from reading a tapered field as a solid one
        if (any(sh > vec3f(0.0))) {
          let fp = evalBSDF(m, n, v, es.dir);
          if (fp.pdf > 0.0) {
            let w = es.pdf / (es.pdf + fp.pdf);
            L += T * sh * fp.f * nl * es.rad * (w / es.pdf);
          }
        }
      }
      /* LIGHT RIG NEE — each light is unbiased on its own (only ONE technique can ever reach it, so
         no MIS split needed, unlike the env term above). Written UNIT-WHITE into lightAcc (T*f*nl/pdf,
         no light color/intensity applied) — that scaling happens once, later, in the present pass. */
      let nLights = min(u32(u.numLights), 16u);
      for (var li = 0u; li < nLights; li++) {
        let lt = getLight(li);
        let ls = sampleLight(lt, hp, &rng);
        let nl2 = dot(n, ls.dir);
        if (ls.pdf > 0.0 && nl2 > 0.0) {
          let sh2 = transmittanceFrom(hp + gn * 2e-4, ls.dir, lightShadowT(lt, hp + gn * 2e-4, ls), inMed, medSpanSigma(medAbsorb, medSigS, medScatterOn), medField);
          if (any(sh2 > vec3f(0.0))) {
            let fp2 = evalBSDF(m, n, v, ls.dir);
            if (fp2.pdf > 0.0) {
              let g = breakupFactor(lt, hp);   // BREAKUP — a scalar mask, so lightAcc stays R==G==B; kind==0 (no breakup) returns 1.0, byte-identical to before
              /* sh2 is a vec3f, and that is correct: a colored medium tints the light reaching this
 surface, and that tint belongs in the layer. It is NOT the double-apply hazard it first
 looks like — the remix applies the LIGHT's own color later, and a medium's absorption is
 not the light's color, exactly as a colored material's BSDF response here is not. The
                 "per-light layers are unit-white" rule this seems to violate was already false and was
 retired, when the AfterImage payload stopped storing one channel per light
 and started packing a full RGB image each. Verified against that fix, not assumed. */
              let wm = select(1.0, emitNeeWeight(ls.pdf, fp2.pdf), lightIsEmitter(lt));   // an emitter face is also reachable by the BSDF sample: MIS
              lightAcc[li] += T * sh2 * fp2.f * nl2 / ls.pdf * g * wm;
            }
          }
        }
      }
    }
    /* continue the path */
    let atInner = inMed && medPartId == hh.mp; let atOuter = !atInner && outPartId == hh.mp;
    var other = select(1.0, medIor, inMed);
    if (atInner) { other = select(1.0, outIor, outPartId != 0xffffffffu); }
    else if (atOuter) { other = select(1.0, 0.0, medIor > 1.0); }
    let bs = sampleBSDF(m, n, atInner || atOuter, other, v, &rng);
    if (!bs.ok) { break; }
    T *= bs.tput;
    lastPdf = bs.pdf; lastDelta = bs.delta;
    lastNee = !bs.delta && (m.trans < 0.5 || m.rough >= RT_DELTA_ROUGH) && dot(bs.dir, n) > 0.0;
/*@PHOTO
    phThru = phThru && bs.glass && (atInner || dot(bs.dir, gn) < 0.0);
PHOTO@*/
    if (bs.glass && glassHits < 12u) { bStep = 0u; glassHits++; }   // clear glass spends its own budget first: a path through a wall and back out is 4 events, and one cut off inside is black
    /* Which side the path is on follows the ray it leaves with, not the event: a shading normal can bend a reflection
       below the true surface or a refraction back above it, and the next hit has to agree with where the ray is. */
    if (dot(bs.dir, gn) < 0.0 && m.trans * (1.0 - m.metallic) > 0.0) {
      if (atOuter) { outPartId = 0xffffffffu; }
      else if (atInner) {
        inMed = outPartId != 0xffffffffu; medPartId = outPartId; outPartId = 0xffffffffu;
        medScatterOn = inMed && outScatter; medField = inMed && outField;
        medAbsorb = select(vec3f(0.0), outAbsorb, inMed); medIor = select(1.0, outIor, inMed);
      } else {
        if (inMed) { outPartId = medPartId; outAbsorb = medAbsorb; outIor = medIor; outScatter = medScatterOn; outField = medField; }
        inMed = true; medPartId = hh.mp; medIor = max(m.ior, 1.0); medScatterOn = false; medField = false;
        medAbsorb = -log(clamp(m.base, vec3f(1e-3), vec3f(1.0))) * m.absorb;
      }
    }
    let off = select(gn, -gn, dot(bs.dir, gn) < 0.0);
    ro = hp + off * 2e-4;
    rd = bs.dir;
    /* russian roulette */
    if (b > 2u) {
      let q = clamp(max(T.x, max(T.y, T.z)), 0.02, 0.95);
      if (rnd(&rng) > q) { break; }
      T /= q;
    }
  }
  if (any(L != L)) { L = vec3f(0.0); }              // NaN scrub — one bad sample on quirky GPUs must not poison the accumulator forever (clamp() does not catch NaN)
  L = clamp(L, vec3f(0.0), vec3f(60.0));            // firefly clamp
  if (wbFloor) { L = select(wbL, vec3f(1.0), any(wbL != wbL)); }
  if (u.spp < 0.5) { accum[idx] = vec4f(L, 1.0); idBuf[idx] = firstId; }
  else { accum[idx] += vec4f(L, 1.0); }
/*@PHOTO
  let WHph = u.w * u.h;
  let phS = vec4f(clamp(select(phShare, vec3f(0.0), phShare != phShare), vec3f(-60.0), vec3f(4.0)), phCov);   // one sample can block more than its even part; the sum cannot
  if (u.spp < 0.5) { accum[idx + WHph] = phS; } else { accum[idx + WHph] += phS; }
PHOTO@*/
  /* LIGHT RIG — one write per light per pixel per SAMPLE (not per bounce), same reset-via-overwrite-at-
     spp<0.5 trick the main accum buffer above already uses, so rtReset() (just rt.spp=0, no GPU clear)
     works identically for both. Same NaN scrub + firefly clamp as L above, same reasoning. */
  let nLights2 = min(u32(u.numLights), 16u);
  let WH = u.w * u.h;
  for (var li2 = 0u; li2 < nLights2; li2++) {
    var lv = lightAcc[li2];
    if (any(lv != lv)) { lv = vec3f(0.0); }
    lv = clamp(lv, vec3f(0.0), vec3f(60.0));
    let li2idx = li2 * WH + idx;
    if (u.spp < 0.5) { accumLights[li2idx] = vec4f(lv, 1.0); } else { accumLights[li2idx] += vec4f(lv, 1.0); }
  }
}

/* ====== DENOISER GUIDES (aovMain) — per pixel, the first hit's albedo and normal, averaged over 8
   jittered camera rays (the same lens as the render, so depth of field blurs the guide as it blurs the
   picture). Albedo is the color resolvePatterns gives the tracer; clear glass reads as white, metal as its
   tint. A miss reads as the background, a white-backdrop floor as white. Its own pipeline and layout
   (rtAovPipeline): the trace kernel has no storage slot to spare for two more outputs. ====== */
@group(0) @binding(22) var<storage, read_write> aovAlb: array<vec4f>;
@group(0) @binding(23) var<storage, read_write> aovNrm: array<vec4f>;
@compute @workgroup_size(8, 8)
fn aovMain(@builtin(global_invocation_id) gid: vec3u) {
  let gy = gid.y + u32(u.rowOff);
  if (gid.x >= u.w || gy >= u.h) { return; }
  let idx = gy * u.w + gid.x;
  var rng = (idx * 9781u) ^ 0x51ed27u;
  var alb = vec3f(0.0); var nrm = vec3f(0.0);
  for (var k = 0u; k < 8u; k++) {
    ldOn = true; ldDim = 0u; ldPix = idx; ldSample = k;
    let jx = rnd(&rng) - 0.5; let jy = rnd(&rng) - 0.5;
    let px = ((f32(gid.x) + 0.5 + jx) / f32(u.w) * 2.0 - 1.0) * u.aspect * u.tanFov;
    let py2 = ((1.0 - (f32(gy) + 0.5 + jy) / f32(u.h)) * 2.0 - 1.0) * u.tanFov;
    var ro = u.camPos;
    var rd = normalize(u.camFwd + px * u.camRight + py2 * u.camUp);
    if (u.aperture > 0.0) {
      let ct = max(dot(rd, camAxis()), 1e-3);
      let focal = ro + rd * (u.focusDist / ct);
      let r2 = sqrt(rnd(&rng)); let ang = 6.28318530718 * rnd(&rng);
      ro = ro + (cos(ang) * r2 * u.aperture) * u.camRight + (sin(ang) * r2 * u.aperture) * u.camUp;
      rd = normalize(focal - ro);
    }
    let hh = intersect(ro, rd, true);
    if (hh.t <= 0.0) { alb += u.bgColor; continue; }
    if (hh.mp == u.groundPart && u.backdrop.x > 0.5) { alb += vec3f(1.0); nrm += vec3f(0.0, 1.0, 0.0); continue; }
    let hp = ro + rd * hh.t;
    let m = resolvePatterns(getMat(partMats[hh.mp] & 0x7fffffffu), hh, hp, rd, true);
    alb += mix(clamp(m.base, vec3f(0.0), vec3f(1.0)), vec3f(1.0), clamp(m.trans, 0.0, 1.0) * (1.0 - m.metallic));
    nrm += select(hh.n, -hh.n, dot(hh.n, rd) > 0.0);
  }
  aovAlb[idx] = vec4f(alb * 0.125, 1.0);
  let nl = length(nrm);
  aovNrm[idx] = vec4f(select(vec3f(0.0), nrm / nl, nl > 1e-6) * 0.5 + 0.5, 1.0);   // the network reads OIDN's preprocessed range, n*0.5+0.5; oidn-web's GPU path passes this buffer through as is
}
