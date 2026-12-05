// GENERATED from the web edition (rendre.html) — do not edit.
// source lines: #wgsl-common 3112-3235 + template 13820-13831 (_rtTestCMF, verify hook); lambdas = [380,555,600,700,780,500,450,650] from line 13818, N = 8
// entry points: cmfTest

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

@group(0) @binding(0) var<storage, read_write> out: array<vec4f>;
@compute @workgroup_size(1)
fn cmfTest(@builtin(global_invocation_id) gid: vec3u) {
  var lambdas = array<f32,8>(380.0,555.0,600.0,700.0,780.0,500.0,450.0,650.0);
  let lam = lambdas[gid.x];
  let xyz = wavelengthToXYZ(lam);
  let rgb = xyzToLinearSRGB(xyz);
  out[gid.x] = vec4f(xyz, 0.0);
  out[gid.x + 8u] = vec4f(rgb, 0.0);
}
