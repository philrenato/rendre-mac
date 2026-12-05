// NOTICE: the compliance mapping follows the XPBD formulation of Macklin, Muller, Chentanez,
// "XPBD: Position-Based Simulation of Compliant Constrained Dynamics" (2016). Hardness-to-modulus
// ordering follows common Shore A/D conversions; the numbers here are visual stiffness, not lab values.
//
// Feel fields
//   compliance   sag strain of a 0.2 m object under its own weight (dimensionless). The solver turns it
//                into edge compliance so the whole object's fundamental frequency is
//                w1 = sqrt(g / (size * compliance)): equal visual stiffness at any size.
//   volume       0 = no volume constraint .. 1 = nearly incompressible
//   damping      1/s, removes motion relative to the region's rigid motion
//   bendLimitDeg largest curl a verb asks of this material
//   memory       0 elastic .. 1 plastic (fraction of an over-yield deformation that stays)
//   yieldStrain  strain a constraint takes before memory starts
//   stretch      0 inextensible .. 1 stretches freely
//   density      relative mass weight between regions
//   bend         0 no bending stiffness .. 1 stiff (extra constraints across two edges)
//   shape        0..1 shape-matching pull back to the rest shape (springback)
//   grip         the material's own friction against a surface (the contact uses sqrt(grip * surface))
//   rebound      the coefficient of restitution a ball of this stop reaches dropped on a hard surface
//                (rebound speed / impact speed): gel 0.15, silicone 0.5, rubber 0.75, tpu 0.8, pp 0.6, hard 0.5,
//                cloth 0.1, cord 0.2, paper 0.15, metal 0.3
//                Stage drops set the speed a body leaves a surface with from this value (src/world.js).
const mk = (name, shore, o) => Object.freeze({ name, shore, ...o });

export const FEELS = Object.freeze({
  gel:      mk('gel', '00-30',   { compliance: 0.150, volume: 0.90, damping: 1.5,  bendLimitDeg: 200, memory: 0,    yieldStrain: 0.30,  stretch: 1.0,  density: 0.9, bend: 0,   shape: 0.15, grip: 1.2, rebound: 0.15 }),
  silicone: mk('silicone', 'A20', { compliance: 0.080, volume: 0.95, damping: 2,  bendLimitDeg: 170, memory: 0,    yieldStrain: 0.30,  stretch: 1.0,  density: 1.1, bend: 0,   shape: 0.20, grip: 1.0, rebound: 0.5 }),
  rubber:   mk('rubber', 'A50',   { compliance: 0.035, volume: 0.95, damping: 3,  bendLimitDeg: 130, memory: 0,    yieldStrain: 0.25,  stretch: 0.9,  density: 1.1, bend: 0.1, shape: 0.25, grip: 1.0, rebound: 0.75 }),
  tpu:      mk('tpu', 'A85',      { compliance: 0.012, volume: 0.97, damping: 4.5,  bendLimitDeg: 100, memory: 0,    yieldStrain: 0.15,  stretch: 0.6,  density: 1.2, bend: 0.3, shape: 0.10, grip: 0.7, rebound: 0.8 }),
  pp:       mk('pp', 'D50',       { compliance: 0.005, volume: 0.98, damping: 7,  bendLimitDeg: 75,  memory: 0,    yieldStrain: 0.08,  stretch: 0.15, density: 0.9, bend: 0.6, shape: 0.06, grip: 0.4, rebound: 0.6 }),
  hard:     mk('hard', 'D80',     { compliance: 0.0008, volume: 0.99, damping: 12, bendLimitDeg: 8,   memory: 0,    yieldStrain: 0.05,  stretch: 0.05, density: 1.2, bend: 1.0, shape: 0.30, grip: 0.4, rebound: 0.5 }),
  cloth:    mk('cloth', 'cloth',  { compliance: 0.040, volume: 0.0,  damping: 2,  bendLimitDeg: 360, memory: 0,    yieldStrain: 0.10,  stretch: 0.30, density: 0.4, bend: 0,   shape: 0, grip: 0.6, rebound: 0.1 }),
  cord:     mk('cord', 'cord',    { compliance: 0.030, volume: 0.30, damping: 2,  bendLimitDeg: 360, memory: 0,    yieldStrain: 0.10,  stretch: 0.30, density: 0.8, bend: 0,   shape: 0, grip: 0.6, rebound: 0.2 }),
  paper:    mk('paper', 'paper',  { compliance: 0.004, volume: 0.10, damping: 6,  bendLimitDeg: 150, memory: 0.35, yieldStrain: 0.03,  stretch: 0.0,  density: 0.5, bend: 0.15, shape: 0.02, grip: 0.5, rebound: 0.15 }),
  metal:    mk('metal', 'sheet metal', { compliance: 0.006, volume: 0.98, damping: 6, bendLimitDeg: 80, memory: 1.0, yieldStrain: 0.01, stretch: 0.2, density: 2.0, bend: 1.0, shape: 0.30, grip: 0.4, rebound: 0.3 }),
});

const KIND_FEEL = {
  strand: 'cord', tube: 'tpu', bar: 'pp', plate: 'pp', shell: 'silicone', blob: 'silicone',
  sheet: 'cloth', leaf: 'paper', limb: 'rubber', rigid: 'hard',
};

// `region` (optional) refines the choice by shape: a short chunky bar is a soft block (rubber), not a rod (pp).
export function defaultFeel(kind, region) {
  if (kind === 'bar' && region && region.length <= 4 * Math.max(region.width, 1e-9) && region.thickness >= 0.35 * Math.max(region.width, 1e-9)) return FEELS.rubber;
  return FEELS[KIND_FEEL[kind] || 'rubber'];
}

/** Named stop, a Feel object, or { base: name, ...overrides } -> Feel. */
export function resolveFeel(f) {
  if (typeof f === 'string') return FEELS[f] || FEELS.rubber;
  if (f && f.base) return { ...(FEELS[f.base] || FEELS.rubber), ...f };
  return { ...FEELS.rubber, ...(f || {}) };
}

export const GRAVITY = 9.81;
/** Edge-compliance factor: inextensible forms get a stiffer length constraint. */
export const stretchFactor = (f) => 0.05 + 0.95 * f.stretch;
