/* WorksOn: one small script an app loads first. It tests what the app needs, shows a mark (works / works with less / not here)
   and, only when something is missing or slow, a short panel. No app names in here: text comes from the table below.
   script tag attributes: data-app="Name" data-needs="webgl2,fsa?,wasm" data-slow="text" data-measured="Chrome 139, macOS"
   A "?" after a need makes it optional (lost, not blocking). ?workson=nogl,nogpu,noadapter,serial,slow,no<id> forces a failure.
   Browser letters below say which browsers offer the API (vendor docs); they are not our measurements. */
(function () {
  'use strict';
  if (window.WorksOn) return;
  var S = document.currentScript, D = (S && S.dataset) || {};
  var CFG = { app: D.app || 'This page', needs: D.needs || '', slow: D.slow || '', measured: D.measured || '' };
  var SW = 'Settings > System > "Use graphics acceleration when available", then restart ';
  var VM = 'In a virtual machine or remote desktop the GPU is hidden. Use the machine itself.';
  var CE = 'Use Chrome or Edge on a laptop.';
  // id: [name, why, {browser: step}, extra step, alt, browsers that offer it (c e s f), laptop-only]
  var F = {
    webgl2: ['WebGL2', 'no WebGL2 context', { chrome: SW + 'Chrome.', edge: SW + 'Edge.', firefox: 'Settings > General > Performance: turn on hardware acceleration, then restart.', safari: 'Update Safari and the system.' }, VM, 'Or open this link on another device.', 'cesf'],
    webgl: ['WebGL', 'no WebGL context', { chrome: SW + 'Chrome.', edge: SW + 'Edge.', firefox: 'Settings > General > Performance: turn on hardware acceleration, then restart.', safari: 'Update Safari and the system.' }, VM, 'Or open this link on another device.', 'cesf'],
    floatTex: ['float textures', 'no float render targets', { any: 'Update the browser and the graphics driver.' }, '', 'Or open this link on another device.', 'cesf'],
    webgpu: ['WebGPU', 'no GPU adapter', { chrome: 'Update Chrome. Then ' + SW.charAt(0).toLowerCase() + SW.slice(1) + 'Chrome.', edge: 'Update Edge. Then ' + SW.charAt(0).toLowerCase() + SW.slice(1) + 'Edge.', safari: 'Needs Safari 26.', firefox: 'Use Chrome, Edge or Safari 26.' }, VM, 'Or open this link on another device.', 'ces'],
    serial: ['Web Serial', 'not in this browser', { any: CE }, '', '', 'ce', 1],
    usb: ['WebUSB', 'not in this browser', { any: CE }, '', '', 'ce', 1],
    hid: ['WebHID', 'not in this browser', { any: CE }, '', '', 'ce', 1],
    bluetooth: ['Bluetooth', 'not in this browser', { any: CE }, '', '', 'ce', 1],
    midi: ['MIDI', 'not in this browser', { any: 'Use Chrome, Edge or Firefox.' }, '', '', 'cef'],
    fsa: ['file save and open', 'no file access API', { any: 'Use Chrome or Edge. Downloads still work.' }, '', '', 'ce', 1],
    camera: ['a camera', 'no camera access', { any: 'Open the page over https and allow the camera.' }, '', '', 'cesf'],
    mic: ['a microphone', 'no microphone access', { any: 'Open the page over https and allow the microphone.' }, '', '', 'cesf'],
    sab: ['shared memory', 'page is not cross-origin isolated', { any: 'Reload once. If it stays, use a current Chrome, Edge or Firefox.' }, '', '', 'cesf'],
    wasm: ['WebAssembly', 'module did not start', { any: 'Update the browser. Some school and work setups block it.' }, '', 'Or open this link on another device.', 'cesf'],
    simd: ['WebAssembly SIMD', 'not in this browser', { any: 'Update the browser.' }, '', '', 'cesf'],
    offscreen: ['OffscreenCanvas', 'not in this browser', { any: 'Update the browser.' }, '', '', 'cesf'],
    worklet: ['AudioWorklet', 'not in this browser', { any: 'Update the browser.' }, '', '', 'cesf'],
    idb: ['saved work (IndexedDB)', 'storage refused', { any: 'Private windows can block it. Open a normal window.' }, '', '', 'cesf'],
    storage: ['storage space', 'under 50 MB free', { any: 'Free some disk space.' }, '', '', 'cesf'],
    sw: ['offline install', 'no service worker', { any: 'Open the page over https in a normal window.' }, '', '', 'cesf'],
    memory: ['memory', 'under 4 GB reported', { any: 'Close other tabs, or use a computer with more memory.' }, '', 'Or open this link on another device.', 'cesf'],
    screen: ['a bigger screen', 'small or touch-only screen', { any: 'Open this link on a laptop or desktop.' }, '', '', 'cesf', 1]
  };
  var BR = { c: 'Chrome', e: 'Edge', s: 'Safari', f: 'Firefox' };
  var G = { renderer: '', adapter: '' }, LAST = null, ENV = null, TIMERS = {}, FAILED = {};

  var forced = (function () {
    var m = /[?&]workson=([^&#]*)/.exec(location.search), o = {};
    String(m ? decodeURIComponent(m[1]) : '').split(',').forEach(function (t) {
      t = t.trim(); if (!t) return;
      var al = { nogl: ['webgl', 'webgl2', 'floatTex'], nogpu: ['webgpu'], noadapter: ['webgpu'], serial: ['serial', 'usb', 'hid', 'bluetooth'], slow: ['slow'] }[t];
      (al || [t.replace(/^no/, '')]).forEach(function (k) { o[k] = t; });
    });
    return o;
  })();

  function T(p, ms, dflt) { return new Promise(function (res) { var d = setTimeout(function () { res(dflt); }, ms); Promise.resolve(p).then(function (v) { clearTimeout(d); res(v); }, function () { clearTimeout(d); res(dflt); }); }); }

  function env() {
    if (ENV) return ENV;
    var ua = navigator.userAgent, tp = navigator.maxTouchPoints || 0, E = {}, m, v = 0;
    var ios = /iPhone|iPad|iPod/.test(ua) || (tp > 1 && /Macintosh/.test(ua));
    E.os = ios ? 'ios' : /Android/.test(ua) ? 'android' : /CrOS/.test(ua) ? 'chromeos' : /Windows/.test(ua) ? 'windows' : /Macintosh|Mac OS X/.test(ua) ? 'mac' : /Linux|X11/.test(ua) ? 'linux' : 'other';
    E.osName = { ios: /iPad/.test(ua) ? 'iPadOS' : 'iOS', android: 'Android', chromeos: 'ChromeOS', windows: 'Windows', mac: 'macOS', linux: 'Linux', other: 'this system' }[E.os];
    E.phone = ios ? !/iPad/.test(ua) : E.os === 'android';
    if (/FxiOS\/|Firefox\//.test(ua)) { E.browser = 'firefox'; m = /Firefox\/(\d+)/.exec(ua); }
    else if (/EdgiOS\/|EdgA\/|Edg\//.test(ua)) { E.browser = 'edge'; m = /Edg[A-Za-z]*\/(\d+)/.exec(ua); }
    else if (/OPR\/|SamsungBrowser\//.test(ua)) { E.browser = 'chrome'; m = /(?:OPR|Chrome)\/(\d+)/.exec(ua); }
    else if (/Chrome\/|CriOS\//.test(ua)) { E.browser = 'chrome'; m = /Chrome\/(\d+)/.exec(ua); }
    else if (/Safari\//.test(ua)) { E.browser = 'safari'; m = /Version\/(\d+)/.exec(ua); }
    else E.browser = 'other';
    v = m ? +m[1] : 0; E.version = v;
    E.name = { chrome: 'Chrome', edge: 'Edge', firefox: 'Firefox', safari: 'Safari', other: 'This browser' }[E.browser] + (v ? ' ' + v : '');
    E.secure = window.isSecureContext !== false; E.cores = navigator.hardwareConcurrency || 0; E.memGB = navigator.deviceMemory || 0;
    E.gpu = { renderer: G.renderer, adapter: G.adapter, software: /swiftshader|llvmpipe|software|basic render/i.test(G.renderer) };
    return (ENV = E);
  }

  function glx(kind) {
    try {
      var g = document.createElement('canvas').getContext(kind); if (!g) return null;
      var d = g.getExtension('WEBGL_debug_renderer_info'); if (d && !G.renderer) { G.renderer = String(g.getParameter(d.UNMASKED_RENDERER_WEBGL) || ''); ENV = null; }
      return g;
    } catch (e) { return null; }
  }
  function drop(g) { try { var x = g && g.getExtension('WEBGL_lose_context'); if (x) x.loseContext(); } catch (e) { /* context already gone */ } }
  function has(o, k) { try { return k in o; } catch (e) { return false; } }
  var OKB = new Uint8Array([0, 97, 115, 109, 1, 0, 0, 0]);
  var SIMD = new Uint8Array([0, 97, 115, 109, 1, 0, 0, 0, 1, 5, 1, 96, 0, 1, 123, 3, 2, 1, 0, 10, 10, 1, 8, 0, 65, 0, 253, 15, 253, 98, 11]);
  // each test answers true (ok) or false / a reason string (not here)
  var TESTS = {
    webgl2: function () { var g = glx('webgl2'); drop(g); return !!g; },
    webgl: function () { var g = glx('webgl') || glx('experimental-webgl'); drop(g); return !!g; },
    floatTex: function () { var g = glx('webgl2'), ok; if (g) ok = !!g.getExtension('EXT_color_buffer_float'); else { g = glx('webgl'); ok = !!(g && g.getExtension('OES_texture_float')); } drop(g); return ok; },
    webgpu: function () {
      if (!navigator.gpu) return 'no navigator.gpu';
      return T(navigator.gpu.requestAdapter(), 5000, undefined).then(function (a) {
        if (a === undefined) return 'adapter request did not answer'; if (!a) return 'adapter is null';
        var i = a.info || {}; G.adapter = [i.vendor, i.architecture || i.device].filter(Boolean).join(' '); ENV = null; return true;
      });
    },
    serial: function () { return has(navigator, 'serial'); }, usb: function () { return has(navigator, 'usb'); },
    hid: function () { return has(navigator, 'hid'); }, bluetooth: function () { return has(navigator, 'bluetooth'); },
    midi: function () { return typeof navigator.requestMIDIAccess === 'function'; },
    fsa: function () { return typeof window.showOpenFilePicker === 'function'; },
    camera: function () { return !!(navigator.mediaDevices && navigator.mediaDevices.getUserMedia) && env().secure; },
    mic: function () { return !!(navigator.mediaDevices && navigator.mediaDevices.getUserMedia) && env().secure; },
    sab: function () { return window.crossOriginIsolated === true && typeof SharedArrayBuffer === 'function'; },
    wasm: function () {
      if (typeof WebAssembly !== 'object') return 'no WebAssembly';
      return T(WebAssembly.instantiate(OKB).then(function () { return true; }, function (e) { return 'instantiate failed: ' + String(e && e.message || e).slice(0, 80); }), 5000, 'instantiate did not answer');
    },
    simd: function () { try { return typeof WebAssembly === 'object' && WebAssembly.validate(SIMD); } catch (e) { return false; } },
    offscreen: function () { return typeof OffscreenCanvas === 'function'; },
    worklet: function () { return typeof AudioWorkletNode === 'function'; },
    idb: function () {
      return T(new Promise(function (res) { try { var r = indexedDB.open('workson-test'); r.onsuccess = function () { try { r.result.close(); indexedDB.deleteDatabase('workson-test'); } catch (e) { /* closed */ } res(true); }; r.onerror = r.onblocked = function () { res(false); }; } catch (e) { res(false); } }), 3000, false);
    },
    storage: function () { return navigator.storage && navigator.storage.estimate ? T(navigator.storage.estimate().then(function (e) { return !e.quota || e.quota - (e.usage || 0) > 5e7; }), 3000, true) : true; },
    sw: function () { return 'serviceWorker' in navigator && env().secure; },
    memory: function () { return !navigator.deviceMemory || navigator.deviceMemory >= 4; },
    screen: function () { return Math.max(innerWidth, innerHeight) >= 900 && !(matchMedia && matchMedia('(pointer:coarse)').matches && innerWidth < 900); }
  };

  function item(id) {
    var f = F[id] || [id, 'not available', { any: 'Update the browser.' }, '', '', '', 0], b = env().browser;
    var steps = [(f[2][b] || f[2].any || f[2].chrome || '')]; if (f[3]) steps.push(f[3]);
    return { id: id, name: f[0], why: f[1], steps: steps.filter(Boolean).slice(0, 2), alt: env().phone && f[6] ? 'Open this link on a laptop.' : f[4] };
  }
  function parse(needs) { return String(needs || '').split(',').map(function (s) { return s.trim(); }).filter(Boolean).map(function (s) { return { id: s.replace(/\?$/, ''), opt: /\?$/.test(s) }; }); }

  function check(needs) {
    var list = parse(needs == null ? CFG.needs : needs), R = { state: 'ok', missing: [], lost: [], slow: [], env: null, forced: Object.keys(forced).length > 0 };
    return Promise.all(list.map(function (n) {
      if (forced[n.id]) return 'forced ?workson=' + forced[n.id];
      var t = TESTS[n.id]; if (!t) return 'no test for ' + n.id;
      try { return Promise.resolve(t()).catch(function (e) { return String(e && e.message || e); }); } catch (e) { return String(e && e.message || e); }
    })).then(function (res) {
      list.forEach(function (n, i) { if (res[i] === true) return; var it = item(n.id); if (typeof res[i] === 'string') it.why = res[i]; (n.opt ? R.lost : R.missing).push(it); });
      if (forced.slow || env().gpu.software) R.slow.push({ id: 'software', name: 'software graphics', why: forced.slow ? 'forced' : G.renderer });
      R.state = R.missing.length ? 'no' : (R.lost.length || R.slow.length) ? 'slow' : 'ok'; R.env = env(); LAST = R; return R;
    });
  }

  var CSS = '.wo-mark{display:inline-block;margin-inline-start:.35em;box-sizing:border-box;width:.8em;height:.8em;border:.12em solid currentColor;border-radius:50%;vertical-align:-.05em;font:inherit;line-height:.55;text-align:center;cursor:help}' +
    '.wo-mark[data-s=ok]{background:currentColor}.wo-mark[data-s=slow]{background:linear-gradient(90deg,currentColor 50%,transparent 50%)}.wo-mark[data-s=no]::after{content:"\\00d7";font-size:1em}' +
    '.wo-wrap{position:absolute;inset:0;display:grid;place-items:center;padding:16px;pointer-events:none;z-index:50}.wo-wrap.wo-fixed{position:fixed;z-index:2147483000}' +
    '.wo-panel{pointer-events:auto;box-sizing:border-box;max-width:min(26em,100%);max-height:100%;overflow:auto;padding:12px 14px;border:1px solid var(--wo-line);border-radius:8px;background:var(--wo-bg);color:var(--wo-fg);font:inherit;font-size:14px;line-height:1.4;text-align:left}' +
    '.wo-panel>*{margin:0}.wo-panel>*+*{margin-top:6px}.wo-panel .wo-head{font-weight:600}.wo-panel .wo-alt,.wo-panel .wo-env{opacity:.7}.wo-panel .wo-env{font-size:12px}' +
    '.wo-panel button{font:inherit;color:inherit;background:none;border:1px solid var(--wo-line);border-radius:6px;padding:3px 10px;cursor:pointer}';
  function style() { if (document.getElementById('wo-style')) return; var s = document.createElement('style'); s.id = 'wo-style'; s.textContent = CSS; (document.head || document.documentElement).appendChild(s); }
  function dark(el) {
    for (var e = el; e && e.nodeType === 1; e = e.parentElement) {
      var c = /rgba?\((\d+)[ ,]+(\d+)[ ,]+(\d+)(?:[ ,/]+([\d.]+))?/.exec(getComputedStyle(e).backgroundColor);
      if (c && (c[4] === undefined || +c[4] > 0.5)) return (0.299 * c[1] + 0.587 * c[2] + 0.114 * c[3]) < 140;
    }
    return !!(matchMedia && matchMedia('(prefers-color-scheme:dark)').matches);
  }
  function tipOf(r) {
    var e = r.env || env(), p = [e.name + ', ' + e.osName + (G.adapter || G.renderer ? ', ' + (G.adapter || G.renderer) : '')];
    r.missing.forEach(function (m) { p.push('not here: ' + m.name + ' (' + m.why + ')'); });
    r.lost.forEach(function (m) { p.push('less: ' + m.name); });
    r.slow.forEach(function (m) { p.push('slow: ' + m.name + '. ' + (CFG.slow || 'Wait: not yet measured.')); });
    p.push('Measured on: ' + (CFG.measured || 'not yet measured')); return p.join('. ');
  }
  function mark(el, r) {
    r = r || LAST; if (!el || !r) return null; style();
    var m = el.querySelector && el.querySelector('.wo-mark') || document.createElement('span');
    m.className = 'wo-mark'; m.setAttribute('data-s', r.state); m.title = tipOf(r); m.setAttribute('role', 'img'); m.setAttribute('aria-label', 'Works on this machine: ' + r.state);
    m.hidden = r.state === 'ok'; if (!m.parentNode) el.appendChild(m); return m;
  }

  function show(id, r, mount, o) {
    style(); o = o || {}; var old = document.querySelector('.wo-wrap[data-wo="' + id + '"]'); if (old) old.remove();
    var host = mount || document.body, w = document.createElement('div'), p = document.createElement('div'), h = document.createElement('p');
    w.className = 'wo-wrap' + (mount ? '' : ' wo-fixed'); w.setAttribute('data-wo', id);
    if (mount && getComputedStyle(mount).position === 'static') mount.style.position = 'relative';
    var d = dark(host); p.className = 'wo-panel'; p.setAttribute('role', 'alert'); p.setAttribute('data-wo', id);
    p.style.setProperty('--wo-bg', d ? '#1c1c1e' : '#fff'); p.style.setProperty('--wo-fg', d ? '#f2f2f2' : '#111'); p.style.setProperty('--wo-line', d ? '#5a5a5e' : '#bbb');
    var mk = document.createElement('span'); mk.className = 'wo-mark'; mk.setAttribute('data-s', r.state === 'ok' ? 'slow' : r.state); mk.setAttribute('aria-hidden', 'true');
    h.className = 'wo-head'; h.appendChild(mk); h.title = tipOf(r);
    var names = r.missing.map(function (m) { return m.name; });
    h.appendChild(document.createTextNode(' ' + (o.head || (names.length ? CFG.app + ' needs ' + names.join(' and ') + '.' : CFG.app + ' is slow here.'))));
    p.appendChild(h);
    var seen = {}; r.missing.slice(0, 2).forEach(function (m) { m.steps.forEach(function (s) { if (!seen[s]) { seen[s] = 1; var q = document.createElement('p'); q.textContent = s; p.appendChild(q); } }); });
    (o.lines || []).forEach(function (s) { var q = document.createElement('p'); q.textContent = s; p.appendChild(q); });
    var alt = (r.missing.filter(function (m) { return m.alt; })[0] || {}).alt; if (alt) { var a = document.createElement('p'); a.className = 'wo-alt'; a.textContent = alt; p.appendChild(a); }
    var e = document.createElement('p'); e.className = 'wo-env'; e.textContent = r.env ? r.env.name + ', ' + r.env.osName : ''; if (e.textContent) p.appendChild(e);
    if (o.reload) { var b = document.createElement('button'); b.type = 'button'; b.textContent = 'Reload'; b.onclick = function () { location.reload(); }; p.appendChild(b); }
    w.appendChild(p); host.appendChild(w); return p;
  }
  function panel(r, mount, o) { r = r || LAST; if (!r || r.state === 'ok') return null; return show('check', r, mount, o); }

  function ready(id) { if (TIMERS[id]) { clearTimeout(TIMERS[id]); delete TIMERS[id]; } var n = document.querySelectorAll('.wo-wrap[data-wo="watch-' + id + '"]'); for (var i = 0; i < n.length; i++) n[i].remove(); }
  function watch(id, ms, o) {
    o = o || {}; ready(id);
    TIMERS[id] = setTimeout(function () {
      delete TIMERS[id];
      check(o.needs).then(function (r) {
        if (r.state === 'no') return show('watch-' + id, r, o.mount, { reload: true });
        var lines = (r.slow.length ? ['Software graphics here.'] : []).concat('Expect: ' + (CFG.slow || 'not yet measured') + '.');
        show('watch-' + id, r, o.mount, { head: (o.expect || CFG.app + ' is still starting.'), lines: lines.slice(0, 2), reload: true });
      });
    }, ms);
  }

  var GUESS = [[/wasm|webassembly|instantiate|\.wasm|compileStreaming/i, 'wasm'], [/webgl|context|createProgram|getParameter/i, 'webgl2'], [/gpu|adapter/i, 'webgpu'], [/serial|requestPort/i, 'serial'], [/usb/i, 'usb'], [/indexeddb|idb/i, 'idb']];
  function fail(id, err, o) {
    o = o || {}; var msg = String(err && err.message || err || 'failed').split('\n')[0].slice(0, 120), f = o.feature;
    if (!f) GUESS.some(function (g) { if (g[0].test(msg + ' ' + (o.hint || ''))) { f = g[1]; return true; } });
    if (FAILED[id]) return; FAILED[id] = 1; ready(id);
    try { console.warn('WorksOn ' + id + ': ' + msg); } catch (e) { /* no console */ }
    var it = item(f || 'unknown'); it.why = msg; if (f === 'wasm' && /fetch|network|load failed|404|status/i.test(msg)) it.steps = ['A file did not load. Check the connection, then reload.']; if (!f) { it.name = 'something it needs'; it.steps = ['Reload. If it stays, update the browser.']; }
    var r = { state: 'no', missing: [it], lost: [], slow: [], env: env() }; LAST = r;
    return show('fail-' + id, r, o.mount, { reload: true });
  }

  function line(needs) {
    var ids = parse(needs == null ? CFG.needs : needs).filter(function (n) { return !n.opt; }).map(function (n) { return n.id; }), set = 'cesf';
    ids.forEach(function (i) { var b = F[i] && F[i][5]; if (b) set = set.split('').filter(function (c) { return b.indexOf(c) >= 0; }).join(''); });
    var br = set.split('').map(function (c) { return BR[c]; }).join(', ');
    return (br ? br : 'No common browser') + (ids.length ? ' · needs ' + ids.map(function (i) { return F[i] ? F[i][0] : i; }).join(', ') : '') + ' · measured: ' + (CFG.measured || 'not yet measured');
  }

  function boot(o) {
    o = o || {}; if (o.app) CFG.app = o.app; if (o.slow) CFG.slow = o.slow;
    return check(o.needs).then(function (r) {
      var m = typeof o.mark === 'string' ? document.querySelector(o.mark) : o.mark; if (m) mark(m, r);
      if (r.state === 'no') panel(r, o.mount); return r;
    });
  }

  window.WorksOn = { env: env, check: check, mark: mark, panel: panel, watch: watch, ready: ready, fail: fail, line: line, boot: boot, config: CFG, forced: forced };
})();
