/* Unmask Web Studio Service Worker (v0.3.7)
   - Cache-busting { cache: "reload" } precache (no HTTP disk cache poisoning; never swallows install failure)
   - Network-first for HTML & unversioned files so deploys arrive immediately without HTML/JS version skew
   - Exact-query versioned shell matching (?v=0.3.7) + immutable self-hosted WOFF2 fonts with offline fallback
   - Decoupled WASM_CACHE ("unmask-wasm-libraw-0.22.1") so CSS/JS updates never purge unchanged libraw.wasm
   - Strictly lazy caching for /wasm/*, /raw-worker.js, and sample JPEGs (NEVER pre-cached on cold load) */

const APP_VERSION = "0.3.7";
const SHELL_CACHE = `unmask-shell-v${APP_VERSION}`;
const WASM_CACHE = "unmask-wasm-libraw-0.22.1";
const KEEP_CACHES = new Set([SHELL_CACHE, WASM_CACHE]);

const SHELL_URLS = [
  "/",
  `/styles.css?v=${APP_VERSION}`,
  `/converter.js?v=${APP_VERSION}`,
  `/encoders.js?v=${APP_VERSION}`,
  `/raw-decoder.js?v=${APP_VERSION}`,
  `/app-state.js?v=${APP_VERSION}`,
  `/app-viewport.js?v=${APP_VERSION}`,
  `/app-export.js?v=${APP_VERSION}`,
  `/app.js?v=${APP_VERSION}`,
  `/404.js?v=${APP_VERSION}`,
  "/manifest.webmanifest",
  `/assets/favicon.svg?v=${APP_VERSION}`,
  `/assets/favicon.png?v=${APP_VERSION}`,
  "/assets/icon.png",
  "/assets/icon-192.png",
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

async function matchWithFallback(cache, cacheKey, isNavigation) {
  const exact = await cache.match(cacheKey, { ignoreSearch: false });
  if (exact) return exact;
  const loose = await cache.match(cacheKey, { ignoreSearch: true });
  if (loose) return loose;
  if (isNavigation) {
    return await cache.match("/");
  }
  return undefined;
}

async function networkFirst(req, cacheName, isNavigation) {
  const cache = await caches.open(cacheName);
  const url = new URL(req.url);
  const cacheKey = isNavigation ? new Request(url.origin + url.pathname) : req;
  try {
    const res = await fetch(req);
    if (res && res.ok && !res.redirected) {
      cache.put(cacheKey, res.clone()).catch(() => {});
    }
    return res;
  } catch (err) {
    const hit = await matchWithFallback(cache, cacheKey, isNavigation);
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

async function warmCacheUrls(cacheName, urls) {
  const cache = await caches.open(cacheName);
  for (const url of urls) {
    const existing = await cache.match(url, { ignoreSearch: false });
    if (existing) continue;
    try {
      const res = await fetch(new Request(url, { cache: "no-cache" }));
      if (res && res.ok && !res.redirected) {
        await cache.put(url, res);
      }
    } catch {
      /* quiet best-effort background warm-up */
    }
  }
}

self.addEventListener("message", (event) => {
  const data = event && event.data;
  if (!data || data.type !== "WARM_OFFLINE") return;
  const work = Promise.all([
    warmCacheUrls(SHELL_CACHE, [`/assets/sample-barbican.jpg?v=${APP_VERSION}`]),
    warmCacheUrls(WASM_CACHE, ["/raw-worker.js", "/wasm/libraw.mjs", "/wasm/libraw.wasm"]),
  ]).then(() => {
    if (event.ports && event.ports[0]) {
      try { event.ports[0].postMessage({ ok: true }); } catch { /* ignore */ }
    }
  });
  if (typeof event.waitUntil === "function") {
    event.waitUntil(work);
  }
});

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

  // Strictly lazy WASM binary/glue (cached on first RAW decode, never pre-cached; decoupled from APP_VERSION)
  if (url.pathname.startsWith("/wasm/")) {
    event.respondWith(cacheFirstExact(req, WASM_CACHE));
    return;
  }

  // Lazy RAW worker JS: network-first so worker updates land immediately, cached offline after first use
  if (url.pathname === "/raw-worker.js") {
    event.respondWith(networkFirst(req, WASM_CACHE, false));
    return;
  }

  // Immutable self-hosted fonts & versioned app shell (?v=0.3.7): exact cache hit avoids skew on future ?v= deploys
  const isImmutableFont = url.pathname.startsWith("/assets/fonts/");
  const isVersionedShell =
    url.search === `?v=${APP_VERSION}` &&
    (url.pathname.endsWith(".css") ||
      url.pathname.endsWith(".js") ||
      url.pathname.endsWith(".svg") ||
      url.pathname.endsWith(".png") ||
      url.pathname.endsWith(".jpg"));

  if (isImmutableFont || isVersionedShell) {
    event.respondWith(cacheFirstExact(req, SHELL_CACHE));
    return;
  }

  // All other same-origin JS/CSS/manifest/images: network-first so unversioned updates never skew against new HTML
  event.respondWith(networkFirst(req, SHELL_CACHE, false));
});
