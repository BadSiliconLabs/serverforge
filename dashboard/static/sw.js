// serverforge dashboard: installable on a phone. This worker keeps only what the offline page needs
// (the page, its style sheet, the logo, the font) and shows that page when the server does not answer.
// Nothing else is cached: the dashboard's data is always fetched fresh, and never stored here.
const CACHE = "sf-dash-offline-2";
const OFFLINE = ["/static/offline.html", "/static/style.css", "/static/anvil.svg", "/static/space-grotesk.ttf"];

self.addEventListener("install", (e) => {
  e.waitUntil(caches.open(CACHE).then((c) => c.addAll(OFFLINE)).then(() => self.skipWaiting()));
});
self.addEventListener("activate", (e) => {
  e.waitUntil(caches.keys().then((ks) => Promise.all(ks.filter((k) => k !== CACHE).map((k) => caches.delete(k)))).then(() => self.clients.claim()));
});
self.addEventListener("fetch", (e) => {
  if (e.request.mode === "navigate") {                     // a page: the network, or the offline page
    e.respondWith(fetch(e.request).catch(() => caches.match("/static/offline.html")));
  } else if (OFFLINE.includes(new URL(e.request.url).pathname)) {   // the offline page's own style, logo, font
    e.respondWith(fetch(e.request).catch(() => caches.match(new URL(e.request.url).pathname)));
  }                                                        // everything else (the API, the data) goes to the network as always
});
