// GENERATED from the web edition (rendre.html) — do not edit.
// source lines: #wgsl-common 3483-3607 + #wgsl-present 6404-6659 (RT_PRESENT; rtMakePipelines, rtPresentPipeline)
// entry points: vsMain, fsMain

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
  backdrop: vec4f,   // x > 0.5: the floor is painted as the white background, darkened only where the model shadows it; y: the first Filigrana part; z: the share of paths that leave the cage out (1 - its opacity, 0 = always in, and one accumulation); w > 0.5: both accumulations are already resolved
  lightK: array<vec4f, 2>,   // each light's luminance × intensity (0 when off): its weight in the white floor's lit share
  stage: vec4f,   // x: the cove's smallest radius, a multiple of the product's bounding radius (rtCoveMin); y: the white floor's shadow lifted, 0 full (Floor shadow 1 − y); z: emitter lights in the rig (0 = none); w: gate switch for the emitter weights, 0 in every real render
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
@group(0) @binding(1) var<storage, read> accum: array<vec4f>;
@group(0) @binding(2) var<storage, read> idBuf: array<u32>;
@group(0) @binding(3) var<storage, read> accumLights: array<vec4f>;   // LIGHT RIG — one unit-white radiance slot per light
@group(0) @binding(4) var<storage, read> lightMix: array<vec4f>;      // AFTERIMAGE — color*intensity per light; the whole remix lives in this one small buffer
@vertex
fn vsMain(@builtin(vertex_index) vi: u32) -> @builtin(position) vec4f {
  let p = array<vec2f, 3>(vec2f(-1.0, -3.0), vec2f(-1.0, 1.0), vec2f(3.0, 1.0));
  return vec4f(p[vi], 0.0, 1.0);
}
fn rtLum(c: vec3f) -> f32 { return dot(c, vec3f(0.2126, 0.7152, 0.0722)); }
/* POST — energy-preserving soft-knee bright-extract (Unity/Kino-style): a hard cutoff shimmers as
   samples cross the line frame to frame, this ramps smoothly over one knee-width instead. */
fn rtBloomThreshold(col: vec3f, threshold: f32) -> vec3f {
  let knee = max(threshold * 0.5, 1e-4);
  let br = max(col.r, max(col.g, col.b));
  let soft = clamp(br - threshold + knee, 0.0, 2.0 * knee);
  let soft2 = soft * soft / (4.0 * knee);
  let contrib = max(soft2, br - threshold);
  return col * (contrib / max(br, 1e-5));
}
/* a fixed-radius ring of taps (the first version of this) leaves the DISC's interior unsampled — at wide
   spread it reads as a hollow halo / concentric "ghost" rings around the object rather than a filled soft
   glow (caught by an external screenshot review, not by any numeric check). Vogel/sunflower disc sampling
   distributes taps evenly from center to radiusPx instead, radius growing with sqrt(i) so density stays
   even (equal-AREA rings, not equal-radius steps) and no two taps share an angle. */
const RT_BLOOM_N = 24;
const RT_GOLDEN_ANGLE = 2.399963;   // radians, ~137.5°
/* FILIGRANA OPACITY (spec 115 §3.2): with u.backdrop.z > 0 the tracer keeps two accumulations, the
   paths that saw the cage at [0, WH) and the paths that left it out at [WH, 2WH) (accumLights likewise,
   one block of lights per class, and idBuf one block of first-sample ids per class), each counting its
   own samples in .w. Each is resolved to a display color on its own, background, floor and cutout alpha
   decided from its own id, and the two are mixed there, so the cage fades as one layer over the picture without
   it: a gold highlight at 50% reads half as bright, as it would in a compositor. */
struct RtPx { c: vec3f, share: vec3f }
/* a pixel's primary hit decides its color past the tonemap: the background, or the white-backdrop floor */
fn rtIdColor(c: vec3f, id: u32, floorC: vec3f) -> vec3f {
  if (id == 0u) { return u.bgColor; }
  if (id == u.groundPart + 1u && u.backdrop.x > 0.5) { return floorC; }
  return c;
}
/* cutout alpha: the object's coverage, mixed between the two classes at the opacity when split */
fn rtCover(idx: u32, op: f32) -> f32 {
  if (u.backdrop.z > 0.0) { return mix(select(0.0, 1.0, idBuf[u.w * u.h + idx] != 0u), select(0.0, 1.0, idBuf[idx] != 0u), op); }
  return select(0.0, 1.0, idBuf[idx] != 0u);
}
/* per-part matte alpha: where part id m is the primary hit, mixed like rtCover when split */
fn rtMatte(idx: u32, op: f32, m: u32) -> f32 {
  if (u.backdrop.z > 0.0) { return mix(select(0.0, 1.0, idBuf[u.w * u.h + idx] == m), select(0.0, 1.0, idBuf[idx] == m), op); }
  return select(0.0, 1.0, idBuf[idx] == m);
}
fn rtAcc(i: u32, base: u32, invS: f32) -> vec3f {
  if (u.backdrop.z > 0.0) { let a = accum[base + i]; return a.rgb / max(a.w, 1.0); }
  return accum[i].rgb * invS;
}
fn rtAccLight(i: u32, base: u32, invS: f32) -> vec3f {
  if (u.backdrop.z > 0.0) { let a = accumLights[base + i]; return a.rgb / max(a.w, 1.0); }
  return accumLights[i].rgb * invS;
}
/*@CA the taps chromatic aberration reads */
/* a pixel's full linear colour as the centre sees it before bloom: base accumulation + every rig light x its mix */
fn rtLinAt(px: u32, py: u32, base: u32, lbase: u32, invS: f32) -> vec3f {
  let i = py * u.w + px;
  var c = rtAcc(i, base, invS);
  let nL = min(u32(u.numLights), 16u);
  let WHq = u.w * u.h;
  for (var l = 0u; l < nL; l++) { c += rtAccLight(l * WHq + i, lbase, invS) * lightMix[l].rgb; }
  return c;
}
/* bilinear rtLinAt at a (sub-)pixel position (pixel centres at integer coordinates, edge-clamped) */
fn rtLinBil(p: vec2f, base: u32, lbase: u32, invS: f32) -> vec3f {
  let q = clamp(p, vec2f(0.0), vec2f(f32(u.w - 1u), f32(u.h - 1u)));
  let f = floor(q); let t = q - f;
  let x0 = u32(f.x); let y0 = u32(f.y);
  let x1 = min(x0 + 1u, u.w - 1u); let y1 = min(y0 + 1u, u.h - 1u);
  let a = mix(rtLinAt(x0, y0, base, lbase, invS), rtLinAt(x1, y0, base, lbase, invS), t.x);
  let b = mix(rtLinAt(x0, y1, base, lbase, invS), rtLinAt(x1, y1, base, lbase, invS), t.x);
  return mix(a, b, t.y);
}
/* CA@*/
/*@PHOTO
/* THE PHOTO BEHIND THE MODEL (the tracer's photo form). frame: the picture frame's center in px of this target, 1/its
   height, the lens blur's radius in px; uv: photo uv per frame height right and down; org: the uv at the frame's
   center, the mip level at rest. Colors join in linear light: the model's display color by its coverage, the
   photo by its share, a bloom on top. */
struct PhotoP { frame: vec4f, uv: vec4f, org: vec4f, sky: vec4f, edge: array<vec4f, 5>, fill: array<vec4f, 2048> }
@group(0) @binding(6) var photoTex: texture_2d<f32>;
@group(0) @binding(7) var photoSamp: sampler;
@group(0) @binding(8) var<uniform> pp: PhotoP;
@group(0) @binding(9) var<storage, read> rawAcc: array<vec4f>;   // the traced accumulation: coverage and counts stay readable under a denoised accum
var<private> phBloom: vec3f;
fn phCov(i: u32) -> f32 { return clamp(rawAcc[u.w * u.h + i].w / max(rawAcc[i].w, 1.0), 0.0, 1.0); }
fn phLin(c: vec3f) -> vec3f { return pow(max(c, vec3f(0.0)), vec3f(2.2)); }
fn phTexel(q: vec2f, lod: f32) -> vec3f {
  return phLin(textureSampleLevel(photoTex, photoSamp, pp.org.xy + vec2f(dot(pp.uv.xy, q), dot(pp.uv.zw, q)), lod).rgb);
}
const PH_TAPS = 48;
/* the lens blur's radius here, px. A photo the camera is matched to (pp.org.w < 0) has a floor: a pixel under the horizon
   lies at that floor's distance, so it is sharp where the lens is focused, and the blur grows up to the horizon's without
   a step, over the foot of a wall too. Else the whole photo is far away. */
fn phBlur(x: u32, y: u32) -> f32 {
  if (pp.org.w >= 0.0 || pp.frame.w <= 0.0) { return pp.frame.w; }
  let d = u.camFwd + ((f32(x) + 0.5) / f32(u.w) * 2.0 - 1.0) * u.aspect * u.tanFov * u.camRight + (1.0 - (f32(y) + 0.5) / f32(u.h) * 2.0) * u.tanFov * u.camUp;
  let k = max(-d.y, 0.0) / max(u.camPos.y - u.groundY, 1e-4);   // 1 / the floor's distance along the view axis
  return pp.frame.w * min(abs(1.0 - u.focusDist * k), 3.0);
}
/* past the photo's edge the background shows; a blurred photo keeps its edge color for the blur's radius beyond it, so
   one that fills the frame fills it still */
fn phPhoto(x: u32, y: u32) -> vec3f {
  let q = (vec2f(f32(x), f32(y)) + 0.5 - pp.frame.xy) * pp.frame.z;
  let r = phBlur(x, y);
  let uv = pp.org.xy + vec2f(dot(pp.uv.xy, q), dot(pp.uv.zw, q));
  let e = min(uv, vec2f(1.0) - uv) / (vec2f(length(pp.uv.xy), length(pp.uv.zw)) * pp.frame.z);   // px inside the edge
  var c = vec3f(0.0);
  if (r < 0.5) { c = phTexel(q, pp.org.z); } else {
    let lod = pp.org.z + log2(max(r * 0.3, 1.0));
    for (var i = 0; i < PH_TAPS; i++) {
      let fi = f32(i) + 0.5; let t = fi * RT_GOLDEN_ANGLE;
      c += phTexel(q + vec2f(cos(t), sin(t)) * (sqrt(fi / f32(PH_TAPS)) * r * pp.frame.z), lod);
    }
    c /= f32(PH_TAPS);
  }
  return mix(phLin(u.bgColor), c, clamp(min(e.x, e.y) + 0.5 + r, 0.0, 1.0));
}
/* the photo's share, smoothed on the live view as the model's light is: over neighbors as open as this pixel */
fn phShareAt(x: u32, y: u32, cov: f32) -> vec3f {
  let WH = u.w * u.h; let idx = y * u.w + x; let invS = 1.0 / max(u.spp + 1.0, 1.0);
  let s = accum[WH + idx].rgb * invS;
  let st = u.denoise * clamp(1.0 - u.spp / 256.0, 0.0, 1.0);
  if (st <= 0.01 || cov > 0.5) { return s; }
  let open = 1.0 - cov; let ls = rtLum(s) / open;
  var sum = vec3f(0.0); var wsum = 0.0;
  for (var dy = -2; dy <= 2; dy++) {
    for (var dx = -2; dx <= 2; dx++) {
      let n = u32(clamp(i32(y) + dy, 0, i32(u.h) - 1)) * u.w + u32(clamp(i32(x) + dx, 0, i32(u.w) - 1));
      let on = 1.0 - phCov(n); if (on < 0.5) { continue; }
      let c = accum[WH + n].rgb * invS;
      let w = exp(-abs(rtLum(c) / on - ls) * 3.0 - f32(dx * dx + dy * dy) * 0.22);
      sum += c * w; wsum += on * w;
    }
  }
  return mix(s, sum / max(wsum, 1e-4) * open, st);
}
fn phComp(x: u32, y: u32) -> vec3f {
  let cov = phCov(y * u.w + x);
  let m = rtShade(x, y, 0u, 0u).c;
  var s = max(phShareAt(x, y, cov), vec3f(0.0));
  s = max(s, mix(s, vec3f(1.0 - cov), u.stage.y));   // Floor shadow lifts it
  let c = cov * phLin(m) + phLin(toneMap(phBloom * u.exposure)) + phPhoto(x, y) * s;
  return pow(clamp(c, vec3f(0.0), vec3f(1.0)), vec3f(1.0 / 2.2));
}
fn phFrame(x: u32, y: u32) -> vec3f {
  var c = phComp(x, y);
  if (u.caAmount > 0.0) {   // the lens sees one picture: the photo's edges part with the model's
    let H = select(f32(u.h), st.fullH, st.fullH > 0.0);
    let n = vec2f((f32(x) + 0.5) / f32(u.w), (f32(y) + st.rowOff + 0.5) / H) * 2.0 - 1.0;
    let off = n * (u.caAmount * 0.015 * pow(clamp(dot(n, n), 0.0, 1.0), max(u.caFalloff, 0.1) * 0.5)) * vec2f(f32(u.w), H);
    let o = vec2i(off); let hi = vec2i(i32(u.w) - 1, i32(u.h) - 1); let p = vec2i(i32(x), i32(y));
    let a = vec2u(clamp(p + o, vec2i(0), hi)); let b = vec2u(clamp(p - o, vec2i(0), hi));
    c = vec3f(phComp(a.x, a.y).r, c.g, phComp(b.x, b.y).b);
  }
  return c;
}
PHOTO@*/
fn rtShade(x: u32, y: u32, base: u32, lbase: u32) -> RtPx {
  let idx = y * u.w + x;
  let invS = 1.0 / max(u.spp + 1.0, 1.0);
/*@PHOTO
  let phK = max(phCov(idx), 1e-4);   // the model's light is shaded as if it filled the pixel, then laid in by its coverage
PHOTO@*/
  var c = rtAcc(idx, base, invS)/*@PHOTO / phK PHOTO@*/;
  /* DENOISE — edge-aware 5×5 à-trous in the present pass (reuses the bound accum + idBuf;
     no extra buffers/passes). Edge stops on PART id + luminance; strength fades to 0 by ~256 spp
     so a converged / offline render is untouched. */
  if (u.denoise > 0.0 && u.spp < 256.0) {
    let st = u.denoise * clamp(1.0 - u.spp / 256.0, 0.0, 1.0);
    if (st > 0.01) {
      let meId = idBuf[base + idx]; let cl = rtLum(c);
      var sum = c/*@PHOTO * phK PHOTO@*/; var wsum = 1.0/*@PHOTO * phK PHOTO@*/;
      for (var dy = -2; dy <= 2; dy++) {
        for (var dx = -2; dx <= 2; dx++) {
          if (dx == 0 && dy == 0) { continue; }
          let nx = u32(clamp(i32(x) + dx, 0, i32(u.w) - 1));
          let ny = u32(clamp(i32(y) + dy, 0, i32(u.h) - 1));
          let nidx = ny * u.w + nx;
/*@PHOTO
          let nk = phCov(nidx); if (nk < 1e-3) { continue; }
PHOTO@*/
          let nc = rtAcc(nidx, base, invS)/*@PHOTO / nk PHOTO@*/;
          let wId = select(0.15, 1.0, idBuf[base + nidx] == meId);
          let wL = exp(-abs(rtLum(nc) - cl) * 7.0);
          let wS = exp(-f32(dx * dx + dy * dy) * 0.22);
          let w = wId * wL * wS/*@PHOTO * nk PHOTO@*/;
          sum += nc * w; wsum += w;
        }
      }
      c = mix(c, sum / wsum, st);
    }
  }
  /* AFTERIMAGE — the actual remix. Each light's unit-white accumulation × its OWN color*intensity
     (lightMix, never seen by the trace pass) is summed into the resolved image here — dragging a
     color/intensity slider only ever changes lightMix and re-runs this present pass, never rt.spp,
     never the compute trace pass. Composited BEFORE bloom/tonemap (linear HDR, additive is correct)
     but after denoise (v1 gap, known: light noise isn't denoised, only the base GI is). */
  let nLightsP = min(u32(u.numLights), 16u);
  let WHp = u.w * u.h;
  let floorShare = clamp(c, vec3f(0.0), vec3f(1.0));   // under a white backdrop the floor's accumulation IS the lit share (see the tracer)
  for (var lip = 0u; lip < nLightsP; lip++) {
    c += rtAccLight(lip * WHp + idx, lbase, invS) * lightMix[lip].rgb/*@PHOTO / phK PHOTO@*/;
  }
  /* POST — BLOOM: operates on the RESOLVED accum buffer only (this present pass), never the tracer or
     accumulator, so dialing it never rtResets. A single-pass 16-tap sparse spiral kernel (not a true
     multi-mip Kawase/Jimenez pyramid — this shader has no intermediate render targets to build one on
     top of) reading directly from the same accum buffer this pass already has bound; cheap enough to
     run every frame, gated off entirely when intensity is 0. */
  var bloomAdd = vec3f(0.0);
  if (u.bloomIntensity > 0.0) {
    let radiusPx = mix(3.0, 46.0, clamp(u.bloomSpread, 0.0, 1.0)) * (f32(u.w) / 1200.0);
    var sum = vec3f(0.0);
    for (var i = 0; i < RT_BLOOM_N; i++) {
      let fi = f32(i) + 0.5;
      let r = sqrt(fi / f32(RT_BLOOM_N)) * radiusPx;             // equal-area rings — fills the disc, center to edge
      let theta = fi * RT_GOLDEN_ANGLE;
      let o = vec2f(cos(theta), sin(theta)) * r;
      let nx = u32(clamp(i32(x) + i32(o.x), 0, i32(u.w) - 1));
      let ny = u32(clamp(i32(y) + i32(o.y), 0, i32(u.h) - 1));
      sum += rtBloomThreshold(rtAcc(ny * u.w + nx, base, invS), u.bloomThreshold);
    }
    bloomAdd = (sum / f32(RT_BLOOM_N)) * u.bloomIntensity * 3.0;   // ×3 — a sparse disc average reads much dimmer than a real weighted pyramid sum at the same intensity
  }
/*@PHOTO
  phBloom = bloomAdd; bloomAdd = vec3f(0.0);   // over the photo a glow lands on its own, wherever it reaches
PHOTO@*/
  c = c + bloomAdd;
  c = toneMap(c * u.exposure);
  /*@CA */
  /* POST — CHROMATIC ABERRATION: display-referred (after the tone map), a fringe not a cast. Zero at center, grows
     toward the edges. Red/blue come from bilinear taps (sub-pixel offsets grow smoothly) of the pixel's FULL
     linear colour (rtLinAt: base + every rig light x lightMix, the same terms the centre has), and are applied
     as a DELTA on the processed centre: c.r += toneMap(R)-toneMap(C). Flat regions give ~0, so denoise / noise can't
     bias the colour and a rig-lit scene can't collapse to green. Green is untouched. bloomAdd is the centre's. */
  if (/*@PHOTO false && PHOTO@*/u.caAmount > 0.0) {
    let ndcX = (f32(x) + 0.5) / f32(u.w) * 2.0 - 1.0; let ndcY = (f32(y) + 0.5) / f32(u.h) * 2.0 - 1.0;
    let r2 = clamp(ndcX * ndcX + ndcY * ndcY, 0.0, 1.0);
    let grow = pow(r2, max(u.caFalloff, 0.1) * 0.5);
    let off = vec2f(ndcX, ndcY) * (u.caAmount * 0.015 * grow) * vec2f(f32(u.w), f32(u.h));
    let rawC = toneMap((rtLinAt(x, y, base, lbase, invS) + bloomAdd) * u.exposure);
    let rawR = toneMap((rtLinBil(vec2f(f32(x), f32(y)) + off, base, lbase, invS) + bloomAdd) * u.exposure);
    let rawB = toneMap((rtLinBil(vec2f(f32(x), f32(y)) - off, base, lbase, invS) + bloomAdd) * u.exposure);
    c = vec3f(max(c.r + rawR.r - rawC.r, 0.0), c.g, max(c.b + rawB.b - rawC.b, 0.0));
  }
  /* CA@*/
  return RtPx(c, floorShare);
}
/* IMAGE STYLE (present binding 5): white balance, contrast, saturation, vignette and sharpen on the finished
   display picture; an even `on` skips all of it, 2 or more takes the True color tone map in place of AgX. rowOff/fullH place a band of a taller frame (0 = this frame). */
struct Style { wb: f32, contrast: f32, saturation: f32, vignette: f32, sharpen: f32, rowOff: f32, fullH: f32, on: f32 }
@group(0) @binding(5) var<uniform> st: Style;
/* Khronos PBR Neutral: base colors come out as they went in, only highlights over 0.8 roll off; display-encoded like agx */
fn pbrNeutral(cIn: vec3f) -> vec3f {
  let start = 0.8 - 0.04; let desat = 0.15;
  var c = max(cIn, vec3f(0.0));
  let x = min(c.r, min(c.g, c.b));
  c -= vec3f(select(0.04, x - 6.25 * x * x, x < 0.08));
  let peak = max(c.r, max(c.g, c.b));
  if (peak >= start) {
    let d = 1.0 - start; let newPeak = 1.0 - d * d / (peak + d - start);
    c = mix(c * (newPeak / peak), vec3f(newPeak), 1.0 - 1.0 / (desat * (peak - newPeak) + 1.0));
  }
  c = clamp(c, vec3f(0.0), vec3f(1.0));
  return select(1.055 * pow(max(c, vec3f(1e-6)), vec3f(1.0 / 2.4)) - 0.055, c * 12.92, c <= vec3f(0.0031308));
}
fn toneMap(c: vec3f) -> vec3f { if (st.on > 1.5) { return pbrNeutral(c); } return agx(c); }
/* the Planckian locus at T kelvin (Kim et al. 2002 cubic fit, 1667-25000 K) as linear sRGB at unit Y */
fn rtPlanck(T: f32) -> vec3f {
  let t = clamp(T, 1667.0, 25000.0); let i1 = 1000.0 / t; let i2 = i1 * i1; let i3 = i2 * i1;
  var x = -3.0258469 * i3 + 2.1070379 * i2 + 0.2226347 * i1 + 0.240390;
  if (t <= 4000.0) { x = -0.2661239 * i3 - 0.2343589 * i2 + 0.8776956 * i1 + 0.179910; }
  let x2 = x * x; let x3 = x2 * x;
  var y = 3.0817580 * x3 - 5.87338670 * x2 + 3.75112997 * x - 0.37001483;
  if (t <= 2222.0) { y = -1.1063814 * x3 - 1.34811020 * x2 + 2.18555832 * x - 0.20219683; }
  else if (t <= 4000.0) { y = -0.9549476 * x3 - 1.37418593 * x2 + 2.09137015 * x - 0.16748867; }
  let X = x / y; let Z = (1.0 - x - y) / y;
  return max(vec3f(3.2404542 * X - 1.5371385 - 0.4985314 * Z, -0.9692660 * X + 1.8760108 + 0.0415560 * Z,
                   0.0556434 * X - 0.2040259 + 1.0572252 * Z), vec3f(1e-4));
}
/* the grade of one display color: white balance as a gain on the linearized color (the illuminant at wb corrected
   to the one at 6500 K, unit luminance: lower is cooler, higher warmer), contrast as an S-curve pivoting at 0.5 that
   keeps 0 and 1, saturation about Rec. 709 luminance (0 = R=G=B), vignette darkening from 35% of the half-diagonal out */
fn rtGrade(cIn: vec3f, x: u32, y: u32) -> vec3f {
  var c = clamp(cIn, vec3f(0.0), vec3f(1.0));
  if (st.wb != 6500.0) {
    var g = rtPlanck(6500.0) / rtPlanck(st.wb);
    g = g / rtLum(g);
    c = pow(min(pow(c, vec3f(2.2)) * g, vec3f(1.0)), vec3f(1.0 / 2.2));
  }
  if (st.contrast != 1.0) {
    let k = max(st.contrast, 0.05);
    let lo = 0.5 * pow(max(2.0 * c, vec3f(1e-6)), vec3f(k));
    let hi = 1.0 - 0.5 * pow(max(2.0 * (1.0 - c), vec3f(1e-6)), vec3f(k));
    c = select(hi, lo, c < vec3f(0.5));
  }
  if (st.saturation != 1.0) {
    let L = rtLum(c);
    c = clamp(vec3f(L) + (c - vec3f(L)) * st.saturation, vec3f(0.0), vec3f(1.0));
  }
  if (st.vignette > 0.0) {
    let H = select(f32(u.h), st.fullH, st.fullH > 0.0);
    let nx = (f32(x) + 0.5) / f32(u.w) * 2.0 - 1.0;
    let ny = (f32(y) + st.rowOff + 0.5) / H * 2.0 - 1.0;
    c = c * (1.0 - st.vignette * smoothstep(0.35, 1.0, length(vec2f(nx, ny)) * 0.70710678));
  }
  return c;
}
/* one pixel's finished color before the image style, and the split's mix weight (the alpha variants read it) */
struct RtFin { c: vec3f, op: f32 }
fn rtFrame(x: u32, y: u32) -> RtFin {
  let idx = y * u.w + x;
/*@PLAIN*/
  let pa = rtShade(x, y, 0u, 0u);
  var c = pa.c;
/*@PHOTO
  var c = phFrame(x, y); let pa = RtPx(c, c);
PHOTO@*/
  var op = 1.0;
  var floorC = u.bgColor * pow(mix(pa.share, vec3f(1.0), u.stage.y), vec3f(1.0 / 2.2));   // display-encoded like a photographed shadow on white card; stage.y lifts the shadow (Floor shadow)
  if (u.backdrop.z > 0.0) {
    let WH = u.w * u.h;
    let pb = rtShade(x, y, WH, min(u32(u.numLights), 16u) * WH);
    op = 1.0 - u.backdrop.z;
    if (u.backdrop.w < 0.5) { op = select(select(op, 1.0, accum[WH + idx].w < 0.5), 0.0, accum[idx].w < 0.5); }   // a class with no sample yet gives way to the other; w: both already resolved (a denoised still)
    c = mix(rtIdColor(pb.c, idBuf[WH + idx], u.bgColor * pow(mix(pb.share, vec3f(1.0), u.stage.y), vec3f(1.0 / 2.2))), rtIdColor(c, idBuf[idx], floorC), op);
  }
  /* selected-part outline from the primary-hit id buffer (pink, very glisten). Skip it entirely when the selected part IS the ground. The floor is deliberately built as an
     INFINITE analytic plane with "no edges from any POV" (see rtBuildScene's own comment) — its only true
     boundary is the horizon, off-screen by construction. The onEdge test below still correctly finds
     "where the floor stops being the nearest hit," but every ordinary object sitting ON the floor
     occludes it there too — so selecting the floor drew a halo around whatever model was standing on it,
     not a floor edge at all — the report reads "when Floor is selected nothing should be highlighted... which
     has edges out of frame I suppose". Not a math bug — u.selPart/idBuf agree correctly; the floor just
     has no meaningful on-screen edge to show, so don't try to show one. */
  if (u.selPart >= 0 && u32(u.selPart) != u.groundPart) {
    let sel = u32(u.selPart) + 1u;
    let ib = select(0u, u.w * u.h, u.backdrop.z > 0.0 && op < 0.5);   // the outline follows the class that dominates the mix
    /* the outline is the selection's coverage over a 3x3 window: strongest where it is half in, fading to nothing
       a pixel either side, so a curved edge reads as a smooth line rather than a staircase of whole pixels */
    var n = 0.0;
    for (var dy = -1; dy <= 1; dy++) {
      for (var dx = -1; dx <= 1; dx++) {
        let xx = u32(clamp(i32(x) + dx, 0, i32(u.w) - 1));
        let yy = u32(clamp(i32(y) + dy, 0, i32(u.h) - 1));
        n += select(0.0, 1.0, idBuf[ib + yy * u.w + xx] == sel);
      }
    }
    let edge = smoothstep(0.0, 0.67, 1.0 - abs(2.0 * n / 9.0 - 1.0));
    if (edge > 0.0) { c = mix(c, vec3f(0.5, 0.72, 1.0), 0.85 * edge); }   // azure selection outline (matches the wordmark glow)
  }
  /* THE BACKGROUND IS A DISPLAY COLOR, NOT A RADIANCE. A pixel the primary ray never landed on
     (idBuf == 0) IS the background, and the color a person picked in a swatch has to arrive on
     screen unchanged - pure white must read 255, not the 201 a linear 1.0 comes back as once the
     exposure and the AgX transform have had it. So it is written here, past the tonemap, rather than
     pre-corrected somewhere else and hoped for.
     The tracer still puts the same color into the accumulation buffer on a primary miss, and that
     is not redundant: bloom and denoise run on the resolved image, so leaving the environment in
     there would bleed a studio it is never allowed to show back around the product edge. */
  if (/*@PHOTO false && PHOTO@*/u.backdrop.z <= 0.0) {
    if (idBuf[idx] == 0u) { c = u.bgColor; }
    else if (idBuf[idx] == u.groundPart + 1u && u.backdrop.x > 0.5) { c = floorC; }
  }
  return RtFin(c, op);
}
@fragment
fn fsMain(@builtin(position) fc: vec4f) -> @location(0) vec4f {
  let x = min(u32(fc.x), u.w - 1u); let y = min(u32(fc.y), u.h - 1u);
  let idx = y * u.w + x;
  let f = rtFrame(x, y);
  var c = f.c; let op = f.op;
  if (st.on == 1.0 || st.on == 3.0) {
    if (st.sharpen > 0.0) {   // unsharp mask against the four neighbors' finished colors
      let n = (rtFrame(max(x, 1u) - 1u, y).c + rtFrame(min(x + 1u, u.w - 1u), y).c
             + rtFrame(x, max(y, 1u) - 1u).c + rtFrame(x, min(y + 1u, u.h - 1u)).c) * 0.25;
      c = clamp(c + (c - n) * (st.sharpen * 1.5), vec3f(0.0), vec3f(1.0));
    }
    c = rtGrade(c, x, y);
  }
  return vec4f(c, 1.0);
}
