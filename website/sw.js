/* Unmask Web Studio Service Worker
   - Network-first for HTML so deploys arrive immediately
   - Cache-first for versioned app shell
   - Strictly lazy cache-first for /wasm/* & /raw-worker.js (NEVER pre-cached on cold load) */

const SHELL_CACHE = "unmask-shell-v0.2.0";
const WASM_CACHE = "unmask-wasm-v0.2.0";
const KEEP_CACHES = new Set([SHELL_CACHE, WASM_CACHE]);

const SHELL_URLS = [
  "/",
  "/styles.css",
  "/converter.js",
  "/encoders.js",
  "/raw-decoder.js",
  "/app.js",
  "/manifest.webmanifest",
  "/assets/icon.png",
  "/assets/favicon.png",
];

self.addEventListener("install", (event) => {
  event.waitUntil(
    caches.open(SHELL_CACHE)
      .then((cache) => cache.addAll(SHELL_URLS))
      .catch(() => {})
      .then(() => self.skipWaiting())
  );
});

self.addEventListener("activate", (event) => {
  event.waitUntil(
    caches.keys()
      .then((keys) => Promise.all(keys.filter((k) => !KEEP_CACHES.has(k)).map((k) => caches.delete(k))))
      .then(() => self.clients.claim())
  );
});

self.addEventListener("fetch", (event) => {
  const req = event.request;
  if (req.method !== "GET") return;

  const url = new URL(req.url);
  if (url.origin !== self.location.origin) return;

  const isHtml =
    req.mode === "navigate" ||
    url.pathname === "/" ||
    url.pathname.endsWith(".html");

  if (isHtml) {
    event.respondWith(
      fetch(req)
        .then((res) => {
          if (res && res.ok) {
            const copy = res.clone();
            caches.open(SHELL_CACHE).then((c) => c.put(req, copy)).catch(() => {});
          }
          return res;
        })
        .catch(() => caches.match(req).then((hit) => hit || caches.match("/")))
    );
    return;
  }

  const isWasm = url.pathname.startsWith("/wasm/") || url.pathname === "/raw-worker.js";
  const cacheName = isWasm ? WASM_CACHE : SHELL_CACHE;

  event.respondWith(
    caches.open(cacheName).then((cache) =>
      cache.match(req).then((cached) => {
        if (cached) return cached;
        return fetch(req).then((res) => {
          if (res && res.ok) {
            cache.put(req, res.clone()).catch(() => {});
          }
          return res;
        });
      })
    )
  );
});
