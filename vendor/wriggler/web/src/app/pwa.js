// Install + offline: registers sw.js (scope /wriggler/) and, once it is active, hands it the files this page loaded so the cache
// holds exactly this build. Without a service worker (file://, an old browser) the app runs as before.
(function () {
  if (!('serviceWorker' in navigator) || !/^https?:$/.test(location.protocol)) return;
  window.addEventListener('load', function () {
    navigator.serviceWorker.register('sw.js').then(function () { return navigator.serviceWorker.ready; }).then(function (reg) {
      var urls = performance.getEntriesByType('resource').map(function (r) { return r.name; }).filter(function (u) { return u.indexOf(location.origin) === 0; });
      var w = reg.active || navigator.serviceWorker.controller;
      if (w) w.postMessage({ type: 'cache-these', urls: urls.concat([location.href.replace(/#.*$/, '')]) });
    }).catch(function () { /* the app works online without it */ });
  });
})();
