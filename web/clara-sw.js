// Keep this application shell list in step with the URLs in index.html.
const shell = 'clara-app-shell-v15';
const assets = [
  '/',
  '/brand/clara-mark.png',
  '/clara-theme.js?v=4',
  '/clara-ui.css?v=2',
  '/clara-profile.css?v=3',
  '/clara-app.css?v=8',
  '/clara-capsule-parity.css?v=6',
  '/timeline-management.css?v=2',
  '/capsule-sources.css?v=2',
  '/sharing.css?v=6',
  '/vendor/clara-web-captcha.css?v=2',
  '/vendor/vue.global.prod.js',
  '/vendor/clara-captcha.js?v=2',
  '/vendor/hls.min.js',
  '/clara-auth.js?v=3',
  '/clara-offline.js?v=2',
  '/clara-app.js?v=9',
  '/clara-profile.js?v=6',
  '/clara-capsules.js?v=17',
  '/clara-shares.js?v=11',
  '/timeline-management.js?v=2',
  '/capsule-sources.js?v=4',
];

self.addEventListener('install', event => {
  event.waitUntil(caches.open(shell).then(cache => cache.addAll(assets)));
});

self.addEventListener('activate', event => {
  event.waitUntil(caches.keys().then(keys => Promise.all(keys.filter(key => key.startsWith('clara-app-shell-') && key !== shell).map(key => caches.delete(key)))));
});

self.addEventListener('fetch', event => {
  if (event.request.method !== 'GET') return;
  const url = new URL(event.request.url);
  if (url.origin !== self.location.origin) return;
  if (url.pathname === '/' && event.request.mode === 'navigate') {
    event.respondWith(fetch(event.request).catch(async () => (await caches.open(shell)).match('/')));
  } else if (url.pathname !== '/' && assets.includes(url.pathname + url.search)) {
    event.respondWith(caches.open(shell).then(async cache => (await cache.match(event.request)) || fetch(event.request)));
  }
});
