/* Unmask Web Studio Service Worker (v0.2.1)
   - Cache-busting { cache: "reload" } precache (no HTTP disk cache poisoning; never swallows install failure)
   - Network-first for HTML & unversioned files so deploys arrive immediately without HTML/JS version skew
   - Exact-query versioned shell matching (?v=0.2.1) + immutable self-hosted WOFF2 fonts with offline fallback
   - Strictly lazy caching for /wasm/*, /raw-worker.js, and sample JPEGs (NEVER pre-cached on cold load) */

const APP_VERSION = "0.2.1";
const SHELL_CACHE = `unmask-shell-v${APP_VERSION}`;
const WASM_CACHE = `unmask-wasm-v${APP_VERSION}`;
const KEEP_CACHES = new Set([SHELL_CACHE, WASM_CACHE]);

const SHELL_URLS = [
  "/",
  "/index.html",
  `/styles.css?v=${APP_VERSION}`,
  `/converter.js?v=${APP_VERSION}`,
  `/encoders.js?v=${APP_VERSION}`,
  `/raw-decoder.js?v=${APP_VERSION}`,
  `/app.js?v=${APP_VERSION}`,
  "/manifest.webmanifest",
  "/assets/favicon.png",
  "/assets/icon.png",
  "/assets/icon-192.png",
  "/assets/fonts/newsreader-400-latin.woff2",
  "/assets/fonts/newsreader-500-latin.woff2",
  "/assets/fonts/plus-jakarta-sans-latin.woff2",
  "/assets/fonts/ibm-plex-mono-400-latin.woff2",
  "/assets/fonts/ibm-plex-mono-500-latin.woff2",
];

self.addEventListener("install", (event) => {
  event.waitUntil(
    caches
      .open(SHELL_CACHE)
      .then((cache) =>
        cache.addAll(
          SHELL_URLS.map((url) => new Request(url, { cache: "reload" }))
        )
      )
      .then(() => self.skipWaiting())
  );
});

self.addEventListener("activate", (event) => {
  event.waitUntil(
    caches
      .keys()
      .then((keys) =>
        Promise.all(
          keys
            .filter((k) => !KEEP_CACHES.has(k))
            .map((k) => caches.delete(k))
        )
      )
      .then(() => self.clients.claim())
  );
});

async function matchWithFallback(cache, req, isNavigation) {
  const exact = await cache.match(req, { ignoreSearch: false });
  if (exact) return exact;
  const loose = await cache.match(req, { ignoreSearch: true });
  if (loose) return loose;
  if (isNavigation) {
    return (await cache.match("/")) || (await cache.match("/index.html"));
  }
  return undefined;
}

async function networkFirst(req, cacheName, isNavigation) {
  const cache = await caches.open(cacheName);
  try {
    const res = await fetch(req);
    if (res && res.ok) {
      cache.put(req, res.clone()).catch(() => {});
    }
    return res;
  } catch (err) {
    const hit = await matchWithFallback(cache, req, isNavigation);
    if (hit) return hit;
    throw err;
  }
}

async function cacheFirstExact(req, cacheName) {
  const cache = await caches.open(cacheName);
  const exact = await cache.match(req, { ignoreSearch: false });
  if (exact) return exact;
  try {
    const res = await fetch(req);
    if (res && res.ok) {
      cache.put(req, res.clone()).catch(() => {});
    }
    return res;
  } catch (err) {
    const loose = await cache.match(req, { ignoreSearch: true });
    if (loose) return loose;
    throw err;
  }
}

self.addEventListener("fetch", (event) => {
  const req = event.request;
  if (req.method !== "GET") return;

  const url = new URL(req.url);
  if (url.origin !== self.location.origin) return;

  const isNavigation =
    req.mode === "navigate" ||
    url.pathname === "/" ||
    url.pathname.endsWith(".html");

  if (isNavigation) {
    event.respondWith(networkFirst(req, SHELL_CACHE, true));
    return;
  }

  // Strictly lazy WASM binary/glue (cached on first RAW decode, never pre-cached)
  if (url.pathname.startsWith("/wasm/")) {
    event.respondWith(cacheFirstExact(req, WASM_CACHE));
    return;
  }

  // Lazy RAW worker JS: network-first so worker updates land immediately, cached offline after first use
  if (url.pathname === "/raw-worker.js") {
    event.respondWith(networkFirst(req, WASM_CACHE, false));
    return;
  }

  // Immutable self-hosted fonts & versioned app shell (?v=0.2.1): exact cache hit avoids skew on future ?v= deploys
  const isImmutableFont = url.pathname.startsWith("/assets/fonts/");
  const isVersionedShell =
    url.search === `?v=${APP_VERSION}` &&
    (url.pathname.endsWith(".css") || url.pathname.endsWith(".js"));

  if (isImmutableFont || isVersionedShell) {
    event.respondWith(cacheFirstExact(req, SHELL_CACHE));
    return;
  }

  // All other same-origin JS/CSS/manifest/images: network-first so unversioned updates never skew against new HTML
  event.respondWith(networkFirst(req, SHELL_CACHE, false));
});
