/* Unmask Lazy-Loaded Camera RAW Decoder Bridge (< 4 KB, Zero Eager WASM Fetch) */
(function (global) {
  "use strict";

  const RAW_EXTENSIONS = new Set([
    "nef", "nrw", "cr2", "cr3", "arw", "dng", "raf", "orf", "rw2",
    "pef", "srw", "erf", "3fr", "fff", "iiq", "mos", "rwl", "x3f",
  ]);

  let worker = null;
  let engineLoaded = false;
  let nextId = 1;
  let queue = Promise.resolve();

  function isRawFile(fileOrName) {
    const name = typeof fileOrName === "string" ? fileOrName : (fileOrName && fileOrName.name) || "";
    const dot = name.lastIndexOf(".");
    return dot >= 0 && RAW_EXTENSIONS.has(name.slice(dot + 1).toLowerCase());
  }

  function isEngineLoaded() { return engineLoaded; }

  function terminate() {
    if (worker) {
      try { worker.terminate(); } catch (_) {}
      worker = null;
    }
  }

  function makeAbortError() {
    try { return new DOMException("RAW decode aborted", "AbortError"); }
    catch (_) { const e = new Error("RAW decode aborted"); e.name = "AbortError"; return e; }
  }

  function runSingleDecode(file, opts) {
    const o = opts || {};
    const signal = o.signal;
    const onProgress = typeof o.onProgress === "function" ? o.onProgress : null;

    return new Promise(async (resolve, reject) => {
      if (signal && signal.aborted) return reject(makeAbortError());
      let ab;
      try {
        ab = file instanceof ArrayBuffer ? file.slice(0)
          : ArrayBuffer.isView(file) ? file.buffer.slice(file.byteOffset, file.byteOffset + file.byteLength)
          : await file.arrayBuffer();
      } catch (err) { return reject(err); }
      if (signal && signal.aborted) return reject(makeAbortError());

      if (!worker) {
        if (typeof Worker === "undefined") return reject(new Error("Web Workers unavailable"));
        worker = new Worker("./raw-worker.js", { type: "module" });
      }
      const w = worker;
      const id = nextId++;
      let settled = false;

      const cleanup = () => {
        w.removeEventListener("message", onMsg);
        w.removeEventListener("error", onErr);
        if (signal) signal.removeEventListener("abort", onAbort);
      };
      const onAbort = () => {
        if (settled) return;
        settled = true; cleanup(); terminate();
        reject(makeAbortError());
      };
      const onErr = (ev) => {
        if (settled) return;
        settled = true; cleanup(); terminate();
        reject(new Error((ev && ev.message) || "RAW decoder worker failed"));
      };
      const onMsg = (ev) => {
        const d = ev.data;
        if (!d || d.id !== id) return;
        if (d.type === "progress") {
          if (d.stage === "decoding") engineLoaded = true;
          if (onProgress) { try { onProgress(d.stage, d.message || ""); } catch (_) {} }
          return;
        }
        if (settled) return;
        settled = true; cleanup();
        if (d.type === "result") {
          engineLoaded = true;
          resolve({
            pixels: new Float32Array(d.pixelsBuffer),
            width: d.width, height: d.height,
            nativeWidth: d.nativeWidth, nativeHeight: d.nativeHeight,
            bitDepth: d.bitDepth || 16, isLinear: Boolean(d.isLinear),
            metadata: d.metadata || { make: "", model: "", lens: "", iso: 0, timestamp: 0 },
          });
        } else {
          reject(new Error(d.message || "Failed to decode RAW file"));
        }
      };

      w.addEventListener("message", onMsg);
      w.addEventListener("error", onErr);
      if (signal) signal.addEventListener("abort", onAbort, { once: true });
      w.postMessage({
        id, type: "decode", buffer: ab,
        options: { halfSize: o.halfSize !== undefined ? Boolean(o.halfSize) : true, maxDim: o.maxDim > 0 ? Math.floor(o.maxDim) : 0 },
      }, [ab]);
    });
  }

  function decodeRawFile(file, options) {
    const run = queue.then(() => runSingleDecode(file, options), () => runSingleDecode(file, options));
    queue = run.catch(() => {});
    return run;
  }

  global.UnmaskRawDecoder = { RAW_EXTENSIONS, isRawFile, isEngineLoaded, decodeRawFile, terminate };
})(typeof window !== "undefined" ? window : globalThis);
