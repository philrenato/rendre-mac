// The Help drawer: short plain sections, one per step, with a search box. Verbs, form kinds and Feel stops are
// listed from VERBS, KINDS and FEELS themselves, so the lists cannot drift from what the app offers.
import { VERBS, FEELS } from '../core.js';
import { h, wordmark } from './dom.js';
import { limitsFor, fmtTris } from '../limits.js';
import { STEPS, KINDS, KIND_TEXT, STOPS, NEEDS, KEY } from './words.js';

const VERB_TEXT = {
  squeeze: 'Two flat palms press the region from opposite sides and let go. A short thick bar counts too.',
  poke: 'A round fingertip presses into the form at the point you clicked, or at its highest point.',
  bend: 'Curls the free end of a long form about a hinge while the other end stays. The Feel\'s bend limit caps the curl.',
  flex: 'Folds the form about the flex line nearest your clicked point, or the first flex line, and back.',
  twist: 'Turns one end about the long axis while the other end stays.',
  stretch: 'Pulls one end along the length. Stretchy Feels pull farther.',
  sag: 'Lifts the ends (the nodes you hold, else both ends) and raises gravity so the span between them hangs.',
  dangle: 'Swings the highest end side to side and lets the rest hang and follow.',
  wobble: 'Kicks the soft regions and lets them jiggle and settle.',
  jelly: 'A big sway that rings down: the whole form wobbles hard at first and settles. The one to reach for on a small or stiff-looking part.',
  hop: 'Jumps the form on an arc sized to its height. It crouches and squashes, stretches as it leaves the ground, and squashes again on landing.',
  step: 'A shoe step: toe-up, flat, then heel-up about the ball line.',
};
const FEEL_TEXT = {
  gel: 'Very soft, Shore 00-30. It keeps its volume and settles slowly.',
  silicone: 'Soft, Shore A 20. It returns quickly.',
  rubber: 'Shore A 50. It squashes a little and bends.',
  tpu: 'Firm, Shore A 85. It bends and barely squashes.',
  pp: 'Springy, Shore D 50. It bends far and does not squash.',
  hard: 'Stiff, Shore D 80. Only flex lines move it much.',
  cloth: 'No bending stiffness. It drapes.',
  cord: 'No bending stiffness. It hangs and swings.',
  paper: 'Stiff, with some Memory: a fold stays partly.',
  metal: 'Stiff, with full Memory: a bend stays bent.',
};

export function helpSections() {
  const LIM = limitsFor();
  const verbs = Object.keys(VERBS).map((v) => ({ attr: { 'data-verb': v }, term: v, text: `${VERB_TEXT[v] || ''} Needs ${NEEDS[v]}; greyed out without it.` }));
  const feels = Object.keys(FEELS).map((f) => ({ attr: { 'data-stop': f }, term: f, text: FEEL_TEXT[f] || '' }));
  const kinds = KINDS.map((k) => ({ attr: { 'data-kind': k }, term: k, text: KIND_TEXT[k] }));
  return [
    { id: 'about', title: 'What Wriggler does', items: [
      { text: 'Wriggler reads a form, works out which parts can bend, squash or swing, lets you say how each part feels, and plays soft motions on it. It sends the result as a rigged GLB with one clip per motion. Everything runs in this tab.' },
      { term: 'Steps', text: `${STEPS.join(', ')}. The steps after Load open once a model has been read.` },
      { term: 'Layout', text: 'The left card lists the steps. The strip above them fills as you go, and the line under each name says where it stands. The view sits in the middle. The right card holds the step\'s controls, with its main action at the foot; the arrow at its top hides it to widen the view.' },
      { term: 'View', text: `The round buttons over the view set what a drag does: orbit, pan or zoom. The fourth frames the model, as the ${KEY.frame} key does. Scroll zooms in any mode.` },
      { term: 'Undo', text: `The arrows beside Help, or ${KEY.undo} and ${KEY.redo}, undo and redo changes to kinds, flex lines, holds, feels, the floor, clips, the verb point and the stage.` },
      { term: 'Keys', text: `Escape stops playback and recording. ? opens Help. ${KEY.frame} frames the view. Delete removes the selected stage part, or the clip that is playing. Space plays the verb in Move. ${KEY.save} sends to Rendre when linked, else downloads the GLB.` },
      { term: 'Tour', text: 'Tour, at the foot of the left card, plays a short demo on the sample spatula, using the real controls, then puts back what you had.' },
    ] },
    { id: 'load', title: '1 Load', items: [
      { text: 'Drop a GLB, glTF or OBJ on the view, choose a file, or try a sample from the card in the middle. A GLB or glTF needs embedded buffers. Wriggler reads the form on load.' },
      { term: 'Units', text: 'GLB and glTF are in metres. OBJ has no unit: a file whose largest side is over 10 is read in millimetres, else in metres. Each OBJ object or group is a part.' },
      { term: 'Samples', text: 'The stress ball is a soft round lump. The spatula has a bar handle, a thin neck and a flat blade.' },
      { term: 'Size', text: 'The panel lists the model\'s vertices, triangles and size in centimetres.' },
      { term: 'Big models', text: `A model over ${fmtTris(LIM.softTris)} triangles gets an offer to make a lighter copy that keeps its shape; over ${fmtTris(LIM.hardTris)} here it must. The GLB you save then holds the lighter mesh. From Rendre, Rendre makes the copy and puts the motion back on the full model.` },
    ] },
    { id: 'read', title: '2 Read', items: [
      { text: 'Wriggler splits the form into regions, gives each a kind, and looks for flex lines. Region colours match the labels on the model.' },
      { term: 'Change a kind', text: 'Pick another kind from a label or from the panel. A region you have not given a Feel takes the new kind\'s starting Feel.' },
      { term: 'Flex lines', text: 'A flex line is where the form folds: a thin neck between two parts, or the thinnest place along a long form. Drag its yellow dot along the form to move it.' },
      { term: 'Please check', text: 'Guesses are listed. Remove deletes a flex line; It is right marks it as confirmed.' },
      { text: 'The form kinds:' },
      ...kinds,
    ] },
    { id: 'hold', title: '3 Hold', items: [
      { text: 'Held nodes stay put in clips and in live dragging; Sag lifts them by hand. Held nodes show in yellow. Leave all empty to let each verb hold what suits it, such as the narrower end for bend, twist and stretch.' },
      { term: 'Paint and erase', text: 'Click or paint on the form to hold. Hold the Shift key, or choose Erase, to release. Radius sets the brush size as a share of the form.' },
      { term: 'Whole region', text: 'A region button holds every node of that region, or releases it if all are held. Clear holds releases everything.' },
      { term: 'Floor', text: 'On: the form rests on the ground and gravity acts. Off: no ground, and live dragging has no gravity.' },
      { term: 'Clips', text: 'A clip keeps the holds it was made with.' },
    ] },
    { id: 'feel', title: '4 Feel', items: [
      { text: 'One stop per region, each region can differ. Hover a stop for its Shore hardness. Advanced shows the numbers, and typing one makes a custom feel.' },
      ...feels,
      { term: 'Give', text: 'How much the form sags under its own weight. Higher is softer.' },
      { term: 'Volume kept', text: '0 lets it squash flat; 1 keeps its volume nearly fixed.' },
      { term: 'Damping', text: 'How quickly motion dies away.' },
      { term: 'Bend limit', text: 'The largest curl in degrees the material allows. It limits how far bend, twist, flex and step can go.' },
      { term: 'Memory', text: '0 springs back; 1 stays where it was pushed. With some Memory, squeeze, poke, bend, twist, stretch and flex are let go at the peak and the set stays.' },
      { term: 'Stretch', text: '0 keeps lengths fixed; 1 lets it stretch freely. The stretch verb pulls farther as Stretch rises.' },
    ] },
    { id: 'stage', title: '5 Stage', items: [
      { text: 'The stage is a ground, rigid parts and one or more soft things. Things fall under gravity, land on the ground and the parts, and push on each other. Parts never move. The things you place are the ones you read, held and felt in the earlier steps; Stage ignores holds.' },
      { term: 'Ground', text: 'On puts a flat ground at height zero. Off leaves only the parts. Each ground and part has a surface.' },
      { term: 'Surfaces', text: 'Hard grips little and gives full bounce. Wood grips a little more with slightly less bounce. Mat grips well and absorbs half the bounce. Foam grips well and absorbs most of it.' },
      { term: 'Parts', text: 'Add a box, plate, step, ramp, bowl or dome, or load a GLB. Pick a part to set its position, lift, turn and size. A thin part is collided exactly but may be flagged as thin in the scene report.' },
      { term: 'Placing', text: 'Drag a part or a soft thing on the ground. Lift sets how high its underside starts above the surface it sits over.' },
      { term: 'More things', text: 'Add a soft thing loads another model; read, hold and feel it, then come back. Edit returns to a thing. Things collide with each other by their real shapes and weights, on one shared clock.' },
    ] },
    { id: 'move', title: '6 Move', items: [
      { text: 'Pick a verb, set Amount, Speed, Ease and Loop, and press Play. Each play adds a clip of 2 seconds at 30 frames a second. Playing the same verb again replaces its clip.' },
      ...verbs,
      { term: 'Where', text: 'Click once on the form to set a point: Poke presses there and Flex uses the nearest flex line. Clear point goes back to the whole form.' },
      { term: 'Amount', text: 'How far the verb goes, 0 to 3. The tick at 1 is natural for the Feel; past it is more than natural (the number turns accent-coloured), good for small parts. A move that would flatten, fling or lose the form is eased back. The Feel\'s bend limit still caps flex and step.' },
      { term: 'Speed', text: 'From 0.25x to 3x. A looped clip repeats about that many times in its 2 seconds.' },
      { term: 'Ease', text: 'Snappy starts fast and settles slowly. Lazy eases in and out.' },
      { term: 'Loop', text: 'Once plays the move and rests. Loop repeats it, and the last frame meets the first. Ping-pong goes out and back.' },
      { term: 'Drag and record', text: 'Drag any point on the form to poke it; it springs back on release. Press Record first to turn a drag and its spring back into a clip.' },
      { term: 'Clips', text: 'The strip along the foot of the view lists clips. Click one to play it; the cross removes it.' },
      { term: 'Drop and Throw', text: 'Drop lets go of every thing on the stage where the Stage step placed it. Throw arms an aim: drag on the ground and release, and the thing in Move is thrown that way at the Throw speed. Both run 3 seconds on one clock and replay in the view; Clear run goes back to the single thing. The verbs above do not use the stage.' },
    ] },
    { id: 'send', title: '7 Send', items: [
      { term: 'Download GLB', text: 'Writes a skinned GLB with one clip per clip in the strip, named after the model. With no clips it carries the skin only. Open it in Rendre r00000-472 or later; its Motion card lists the clips.' },
      { term: 'Back to Rendre', text: 'Shown when Wriggler was opened from Rendre. It sends the rigged parts back and Rendre replaces those parts in place, keeping their names and materials, with the clips on its Motion card.' },
      { term: 'Edit again', text: 'Open Wriggler from those parts in Rendre and your holds, feels, flex lines and verb settings come back with the clips.' },
      { term: 'Scene GLB', text: 'After a Drop or Throw, Download scene GLB writes every thing in one file, one skinned mesh per thing with the thing\'s name, and one clip named sim with their world positions, so the travel is in the clip. Download stage GLB writes the stage parts as they were collided.' },
      { term: 'Linked', text: 'Opened from Rendre, the left card says which parts came over and keeps a Back to Rendre button in reach at every step. Rendre\'s answer shows under it.' },
      { term: 'Rendre closed', text: 'If Rendre closes, the left card says so and Download GLB still works.' },
    ] },
  ];
}

// Builds the drawer inside `parent`. Returns { open(sectionId?), close, toggle, isOpen, el }.
export function mountHelp(parent, { onToggle } = {}) {
  const search = h('input', { type: 'search', id: 'helpSearch', placeholder: 'Search Help', 'aria-label': 'Search Help', title: 'Type to filter Help' });
  const closeBtn = h('button', { class: 'btn', id: 'helpClose', title: 'Close Help', onclick: () => api.close() }, 'Close');
  const nav = h('nav', { class: 'helpnav', 'aria-label': 'Help sections' });
  const body = h('div', { class: 'helpbody', id: 'helpBody' });
  const none = h('p', { class: 'small', id: 'helpNone', hidden: true }, 'Nothing in Help matches that.');
  const el = h('aside', { class: 'help', id: 'help', hidden: true, 'aria-label': 'Help' },
    h('div', { class: 'helphead' }, h('h2', {}, wordmark('small'), 'Help'), closeBtn), search, nav, body, none);
  const secEls = new Map(), itemEls = [];
  for (const s of helpSections()) {
    const sec = h('section', { 'data-section': s.id }, h('h3', {}, s.title));
    for (const it of s.items) {
      const row = h('p', { class: 'hitem', ...(it.attr || {}) }, it.term ? h('strong', {}, it.term + ' ') : null, it.text);
      sec.append(row); itemEls.push({ row, sec, text: ((it.term || '') + ' ' + it.text + ' ' + s.title).toLowerCase() });
    }
    body.append(sec); secEls.set(s.id, sec);
    nav.append(h('button', { class: 'chip', title: `Jump to ${s.title}`, onclick: () => { search.value = ''; filter(); show(s.id); } }, s.title));
  }
  function show(id) { const s = secEls.get(id); if (s && s.scrollIntoView) s.scrollIntoView({ block: 'start' }); }
  function filter() {
    const words = search.value.toLowerCase().split(/\s+/).filter(Boolean);
    let any = false;
    for (const s of secEls.values()) s.hidden = !words.length ? false : true;
    for (const it of itemEls) {
      const hit = words.every((w) => it.text.includes(w));
      it.row.hidden = words.length > 0 && !hit;
      if (hit && words.length) { it.sec.hidden = false; any = true; }
    }
    none.hidden = !words.length || any;
  }
  search.addEventListener('input', filter);
  const api = {
    el, isOpen: () => !el.hidden,
    open(id) { el.hidden = false; if (id) show(id); else search.focus(); if (onToggle) onToggle(true); },
    close() { el.hidden = true; if (onToggle) onToggle(false); },
    toggle(id) { if (el.hidden) api.open(id); else api.close(); },
  };
  parent.append(el);
  return api;
}
