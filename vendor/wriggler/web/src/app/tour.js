// The guided tour: a transport bar and a list of beats. Every beat clicks the real control it talks about,
// so the tour shows what the app does. It loads the sample spatula, reads it, holds the handle, picks a Feel
// for the blade, plays two verbs and shows Send and Undo, then puts the scene back as it was.

import { KEY } from './words.js';

export const TOUR_VERBS = ['bend', 'wobble'];

const q = (sel) => document.querySelector(sel);
const clickEl = (sel) => { const e = q(sel); if (e) e.click(); return !!e; };

// Each beat: say (caption), step (the step it opens, if any), sel (the control it points at), act (clicks it).
// `c` is the tour context: c.regionIndex(kind), c.until(fn, ms), c.dwell(ms), c.mark(sel), c.state().
export function tourBeats() {
  const verbBeat = (verb, say, step) => ({
    say, step, sel: () => `.verbs .btn[data-verb="${verb}"]`,
    async act(c) {
      clickEl(`.verbs .btn[data-verb="${verb}"]`);
      await c.dwell(700);
      const n = c.state().clips.length;
      c.mark('#playBtn');
      await c.dwell(700);
      clickEl('#playBtn');
      await c.until(() => c.state().clips.length > n && !c.state().playing, 40000);
    },
  });
  return [
    { say: 'Load: the tour starts from the sample spatula.', step: 1, sel: () => '#spatulaBtn',
      async act(c) { clickEl('#spatulaBtn'); await c.until(() => c.state().step === 2 && c.state().read, 60000); } },
    { say: 'The left card lists the steps. The right card holds each step\'s controls, main action at the foot.', sel: () => '#steps', async act() {} },
    { say: 'Read: Wriggler found the regions, and a flex line where the form folds.', sel: () => '.reg', async act() {} },
    { say: 'Hold: the handle is held, so it stays put.', step: 3, sel: (c) => `button[data-region="${c.regionIndex('bar')}"]`,
      async act(c) { clickEl(`button[data-region="${c.regionIndex('bar')}"]`); } },
    { say: 'Feel: the blade is set to silicone, so it flops.', step: 4, sel: (c) => `.feels .btn[data-region="${c.regionIndex('plate')}"][data-stop="silicone"]`,
      async act(c) { clickEl(`.feels .btn[data-region="${c.regionIndex('plate')}"][data-stop="silicone"]`); } },
    verbBeat(TOUR_VERBS[0], 'Move: Bend curls the free end. Each play makes a clip.', 6),
    verbBeat(TOUR_VERBS[1], 'Wobble kicks the soft parts and lets them settle.'),
    { say: 'Send: download the rigged GLB with both clips. The tour does not download anything.', step: 7, sel: () => '#sendBtn', async act() {} },
    { say: `Undo and redo sit beside Help; ${KEY.undo} works too.`, sel: () => '#undoBtn', async act() {} },
    { say: 'That is the tour. Your scene is put back.', sel: () => '#tourStop', async act() {} },
  ];
}

// env: { bar, state(), snapshot(), restore(snap), regionIndex(kind) }. Returns { start({ fast }), stop(), running(), log() }.
export function createTour(env) {
  const bar = env.bar, say = bar.querySelector('#tourSay'), count = bar.querySelector('#tourCount');
  const pauseBtn = bar.querySelector('#tourPause'), nextBtn = bar.querySelector('#tourNext'), stopBtn = bar.querySelector('#tourStop');
  let run = null, log = [];

  pauseBtn.addEventListener('click', () => { if (!run) return; run.paused = !run.paused; pauseBtn.textContent = run.paused ? 'Resume' : 'Pause'; pauseBtn.title = run.paused ? 'Continue the tour' : 'Hold the tour here'; });
  nextBtn.addEventListener('click', () => { if (run && run.skip) run.skip(); });
  stopBtn.addEventListener('click', () => { if (run) run.cancelled = true; if (run && run.skip) run.skip(); });

  function mark(sel) {
    for (const e of document.querySelectorAll('.tour-hl')) e.classList.remove('tour-hl');
    const el = sel && q(sel);
    if (sel) log.push({ sel, found: !!el });
    if (el) { el.classList.add('tour-hl'); if (el.scrollIntoView) el.scrollIntoView({ block: 'nearest', inline: 'nearest' }); }
  }

  async function start(opts = {}) {
    if (run) return null;
    const r = run = { paused: false, cancelled: false, skip: null, fast: !!opts.fast };
    log = [];
    const tick = (ms) => new Promise((res) => setTimeout(res, ms));
    const guard = () => { if (r.cancelled) throw new Error('tour stopped'); };
    const c = {
      state: env.state, regionIndex: env.regionIndex, mark,
      async until(fn, ms) { const t0 = performance.now(); for (;;) { guard(); if (fn()) return; if (performance.now() - t0 > ms) throw new Error('tour timed out'); await tick(40); } },
      async dwell(ms) {
        const end = performance.now() + (r.fast ? 30 : ms); let skipped = false;
        r.skip = () => { skipped = true; };
        while (!skipped && (performance.now() < end || r.paused)) { guard(); await tick(40); }
        r.skip = null; guard();
      },
    };
    const snap = env.snapshot();
    bar.hidden = false; document.body.classList.add('touring');
    const beats = tourBeats();
    let finished = false;
    try {
      for (let i = 0; i < beats.length; i++) {
        guard();
        const b = beats[i];
        count.textContent = `${i + 1} of ${beats.length}`; say.textContent = b.say;
        if (b.step) { clickEl(`.step[data-step="${b.step}"]`); await c.dwell(500); }
        mark(b.sel(c));
        await c.dwell(1800);
        await b.act(c);
        await c.dwell(1500);
      }
      finished = true;
    } catch (e) {
      if (!r.cancelled) say.textContent = 'The tour stopped: ' + (e && e.message || e);
    } finally {
      for (const e of document.querySelectorAll('.tour-hl')) e.classList.remove('tour-hl');
      env.restore(snap);
      document.body.classList.remove('touring'); bar.hidden = true; run = null;
      pauseBtn.textContent = 'Pause'; pauseBtn.title = 'Hold the tour here';
    }
    return { finished, log: log.slice() };
  }

  return { start, stop() { if (run) run.cancelled = true; }, running: () => !!run, log: () => log.slice() };
}
