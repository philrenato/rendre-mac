// The words the panels, tooltips and Help share, so a verb, a form kind or a Feel stop reads the same everywhere.

export const STEPS = ['Load', 'Read', 'Hold', 'Feel', 'Stage', 'Move', 'Send'];
export const STEP_TIPS = [
  'Bring in a model: a file or a sample',
  'See the regions and flex lines Wriggler found',
  'Choose which parts stay put',
  'Choose how each region feels',
  'Place the ground, stage parts and soft things',
  'Play verbs and record drags as clips',
  'Download the rigged GLB or send it to Rendre',
];

// Shortcut words for the platform: the Mac way on Apple systems, Ctrl elsewhere. The keys take either modifier.
const APPLE = typeof navigator !== 'undefined' && /mac|iphone|ipad|ipod/i.test(navigator.platform || navigator.userAgent || '');
export const KEY = { undo: APPLE ? '⌘Z' : 'Ctrl+Z', redo: APPLE ? '⇧⌘Z' : 'Ctrl+Shift+Z', save: APPLE ? '⌘S' : 'Ctrl+S', frame: 'F' };

export const KINDS = ['strand', 'bar', 'plate', 'shell', 'blob', 'sheet', 'tube', 'leaf', 'limb', 'rigid'];

// What each form kind means, and the Feel a region of that kind starts with (see defaultFeel in src/feel.js).
export const KIND_TEXT = {
  strand: 'Thin and long, like a cord or a lanyard. Starts as cord.',
  bar: 'Long and solid, like a handle or a rod. Starts as pp; a short thick bar starts as rubber.',
  plate: 'Flat and wide, like a blade or a panel. Starts as pp.',
  shell: 'A thin wall around a hollow, like a shoe upper. Starts as silicone.',
  blob: 'A solid lump, like a ball or a sole. Starts as silicone.',
  sheet: 'Very thin and wide, like fabric. Starts as cloth.',
  tube: 'A hollow strand. Starts as tpu.',
  leaf: 'A thin flap. Starts as paper.',
  limb: 'A bar-like part that joins a body. Starts as rubber.',
  rigid: 'Stays stiff. Starts as hard, and no verb that picks regions by kind acts on it.',
};

// Feel stops in button order: [name, tooltip]. The names are the keys of FEELS in src/feel.js.
export const STOPS = [
  ['gel', 'Shore 00-30: very soft, slow return, volume kept'], ['silicone', 'Shore A 20: soft, quick return'], ['rubber', 'Shore A 50: squashes a little, bends'],
  ['tpu', 'Shore A 85: firm, bends, barely squashes'], ['pp', 'Shore D 50: springy, bends far, does not squash'], ['hard', 'Shore D 80: stiff, only flex lines move'],
  ['cloth', 'Cloth: no bending stiffness, drapes'], ['cord', 'Cord: no bending stiffness, hangs and swings'],
  ['paper', 'Paper: stiff sheet that creases and keeps the crease'], ['metal', 'Sheet metal: stiff, bends and stays bent'],
];

// What a form needs for a verb to be available; the rules are verbAvailable in src/verbs.js.
export const NEEDS = {
  squeeze: 'a blob, shell, sheet, plate, tube, limb or leaf',
  poke: 'a region that is not rigid',
  bend: 'a strand, bar, plate, tube or limb',
  flex: 'a flex line',
  twist: 'a strand, bar, plate, tube, limb or long blob',
  stretch: 'a strand, bar or tube',
  sag: 'a strand, sheet, plate, tube or leaf',
  dangle: 'a strand, sheet, plate, tube or leaf',
  wobble: 'a region that is not rigid',
  jelly: 'a region that is not rigid',
  hop: 'any form',
  step: 'a shoe-like form with a ball flex line',
};

// The stage's built-in parts and surfaces: tooltips shared with Help.
export const BUILTIN_TIPS = {
  hemisphere: 'Add a dome on a flat base',
  step: 'Add a two-tread stair',
  ramp: 'Add a wedge that rises along its length',
  bowl: 'Add a thick open bowl, opening up',
  box: 'Add a solid block',
  plate: 'Add a thin flat plate',
};
export const SURFACE_TIPS = {
  hard: 'Hard: grips little and gives full bounce',
  wood: 'Wood: grips a little more, slightly less bounce',
  mat: 'Mat: grips well and absorbs half the bounce',
  foam: 'Foam: grips well and absorbs most of the bounce',
};
