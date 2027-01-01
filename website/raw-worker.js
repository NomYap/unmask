/* Unmask Web RAW Decoder Worker (100% Client-Side, Lazy-Loaded)
   Wraps vendored @colorhythm/libraw-wasm (LibRaw 0.22.1) directly via C API.
   Outputs unclipped extended-sRGB Float32 RGBA (preserving wide-gamut Rec.2020
   and highlight headroom) with strict WASM heap cleanup after every frame. */

import initializeLibRawWasm from "./wasm/libraw.mjs";

let modPromise = null;
let mod = null;
let lr = 0;
let wasmAborted = false;

function linToExtendedSrgb(c) {
  if (!Number.isFinite(c)) return 0.0;
  const a = Math.abs(c);
  const v = a <= 0.0031308 ? (12.92 * a) : (1.055 * Math.pow(a, 1.0 / 2.4) - 0.055);
  return c < 0 ? -v : v;
}

function readCString(heapU8, ptr, maxLen) {
  if (!ptr) return "";
  let end = ptr;
  const limit = ptr + maxLen;
  while (end < limit && heapU8[end] !== 0) end++;
  if (end === ptr) return "";
  try {
    return new TextDecoder("utf-8", { fatal: false }).decode(heapU8.subarray(ptr, end)).trim();
  } catch (_) {
    let s = "";
    for (let i = ptr; i < end; i++) s += String.fromCharCode(heapU8[i]);
    return s.trim();
  }
}

async function ensureModule(id) {
  if (mod && lr) return mod;
  if (!modPromise) {
    self.postMessage({ id, type: "progress", stage: "loading-wasm", message: "Loading RAW engine (first time only)…" });
    modPromise = (async () => {
      const wasmUrl = new URL("./wasm/libraw.wasm", import.meta.url);
      const resp = await fetch(wasmUrl, { credentials: "same-origin" });
      if (!resp.ok) {
        throw new Error(`Failed to load RAW engine (${resp.status})`);
      }
      const wasmBytes = await resp.arrayBuffer();
      wasmAborted = false;
      const instance = await new Promise((resolve, reject) => {
        let settled = false;
        const fail = (err) => {
          if (settled) return;
          settled = true;
          reject(err instanceof Error ? err : new Error(String(err)));
        };
        initializeLibRawWasm({
          onAbort(what) {
            wasmAborted = true;
            fail(new WebAssembly.RuntimeError(`Aborted(${what})`));
          },
          instantiateWasm(imports, receiveInstance) {
            WebAssembly.instantiate(wasmBytes, imports).then(
              (res) => {
                try {
                  receiveInstance(res.instance, res.module);
                } catch (err) {
                  fail(err);
                }
              },
              (err) => fail(err)
            );
            return {};
          },
        }).then((inst) => {
          if (settled) return;
          settled = true;
          resolve(inst);
        }, fail);
      });
      mod = instance;
      lr = mod._libraw_init(0);
      if (!lr) throw new Error("Failed to initialize LibRaw decoder");
      return mod;
    })().catch((err) => {
      modPromise = null;
      throw err;
    });
  }
  return modPromise;
}

function checkCode(code, step) {
  if (code !== 0) {
    let detail = "";
    if (mod && mod._libraw_strerror) {
      const p = mod._libraw_strerror(code);
      if (p) detail = readCString(mod.HEAPU8, p, 128);
    }
    throw new Error(`RAW decode error during ${step}${detail ? `: ${detail}` : ` (code ${code})`}`);
  }
}

function decodeRawBuffer(arrayBuffer, options, id) {
  const halfSize = options && options.halfSize !== undefined ? Boolean(options.halfSize) : true;
  const maxDim = options && options.maxDim > 0 ? Math.floor(options.maxDim) : 0;

  if (!arrayBuffer || arrayBuffer.byteLength === 0) {
    throw new Error("Empty RAW file");
  }

  let inputPtr = 0;
  let errcPtr = 0;
  let memPtr = 0;

  try {
    mod._libraw_recycle(lr);
    // Reset half_size before open so _libraw_get_iwidth/iheight always report full native sensor dimensions
    mod._libraw_set_half_size(lr, 0);

    const byteLen = arrayBuffer.byteLength;
    inputPtr = mod._malloc(byteLen);
    if (!inputPtr) {
      throw new Error("Insufficient WebAssembly memory to load RAW file");
    }
    mod.HEAPU8.set(new Uint8Array(arrayBuffer), inputPtr);

    checkCode(mod._libraw_open_buffer(lr, inputPtr, byteLen), "open");

    // Read native geometry & camera metadata (refetch HEAPU8/DataView after any WASM call)
    // _libraw_get_iwidth/iheight report unrotated sensor dimensions while dcraw_make_mem_image
    // applies EXIF orientation; swap native axes when flip is 4..7 (EXIF Orientations 5..8).
    const rawNativeWidth = mod._libraw_get_iwidth(lr) | 0;
    const rawNativeHeight = mod._libraw_get_iheight(lr) | 0;
    const flip = mod._libraw_get_flip ? (mod._libraw_get_flip(lr) | 0) : 0;
    const swapAxes = flip >= 4 && flip <= 7;
    const nativeWidth = swapAxes ? rawNativeHeight : rawNativeWidth;
    const nativeHeight = swapAxes ? rawNativeWidth : rawNativeHeight;

    let make = "", model = "", lens = "", iso = 0, timestamp = 0;
    const ipPtr = mod._libraw_get_iparams ? mod._libraw_get_iparams(lr) : 0;
    if (ipPtr) {
      const h = mod.HEAPU8;
      make = readCString(h, ipPtr + 196, 64) || readCString(h, ipPtr + 4, 64);
      model = readCString(h, ipPtr + 260, 64) || readCString(h, ipPtr + 68, 64);
    }
    const otherPtr = mod._libraw_get_imgother ? mod._libraw_get_imgother(lr) : 0;
    if (otherPtr) {
      const dv = new DataView(mod.HEAPU8.buffer);
      const rawIso = dv.getFloat32(otherPtr, true);
      if (Number.isFinite(rawIso) && rawIso > 0 && rawIso < 1e7) iso = Math.round(rawIso);
      const tsLo = dv.getUint32(otherPtr + 16, true);
      const tsHi = dv.getInt32(otherPtr + 20, true);
      const ts = tsHi * 4294967296 + tsLo;
      if (Number.isFinite(ts) && ts > 0 && ts < 1e11) timestamp = ts;
    }
    const lensPtr = mod._libraw_get_lensinfo ? mod._libraw_get_lensinfo(lr) : 0;
    if (lensPtr) {
      const rawLens = readCString(mod.HEAPU8, lensPtr + 148, 128);
      if (rawLens && /^[\x20-\x7e]+$/.test(rawLens)) lens = rawLens;
    }

    // Configure true unclipped 16-bit Linear Rec.2020 pipeline (zero S-curve, zero orange-mask clipping)
    mod._libraw_set_half_size(lr, halfSize ? 1 : 0);
    mod._libraw_set_use_camera_wb(lr, 1);
    mod._libraw_set_output_color(lr, 8);       // Linear Rec.2020 (wide gamut, no sRGB negative clip)
    mod._libraw_set_output_bps(lr, 16);        // Full 16-bit tonal precision
    mod._libraw_set_gamma(lr, 0, 1.0);         // Linear gamma (power = 1)
    mod._libraw_set_gamma(lr, 1, 1.0);         // Linear toe slope = 1
    mod._libraw_set_no_auto_bright(lr, 1);     // Never auto-brighten/clip C-41 orange mask
    mod._libraw_set_bright(lr, 0.35355339);    // -1.5 EV headroom matching RAWDecoder.swift
    mod._libraw_set_highlight(lr, 1);          // Unclip highlights
    mod._libraw_set_demosaic(lr, 3);           // AHD interpolation

    self.postMessage({ id, type: "progress", stage: "decoding", message: "Unpacking & demosaicing RAW…" });
    checkCode(mod._libraw_unpack(lr), "unpack");
    checkCode(mod._libraw_dcraw_process(lr), "process");

    errcPtr = mod._malloc(4);
    memPtr = mod._libraw_dcraw_make_mem_image(lr, errcPtr);
    const dvMem = new DataView(mod.HEAPU8.buffer);
    const errc = dvMem.getInt32(errcPtr, true);
    if (!memPtr) {
      checkCode(errc, "make_mem_image");
      throw new Error("LibRaw returned empty processed image");
    }

    const imgType = dvMem.getUint32(memPtr, true);
    const srcH = dvMem.getUint16(memPtr + 4, true);
    const srcW = dvMem.getUint16(memPtr + 6, true);
    const colors = dvMem.getUint16(memPtr + 8, true);
    const bits = dvMem.getUint16(memPtr + 10, true);
    const dataSize = dvMem.getUint32(memPtr + 12, true);
    const dataPtr = memPtr + 16;

    if (imgType !== 2 || srcW < 1 || srcH < 1 || (colors !== 3 && colors !== 1) || bits !== 16) {
      throw new Error(`Unsupported LibRaw output format (type=${imgType}, ${srcW}x${srcH}, ch=${colors}, bps=${bits})`);
    }
    if (dataSize < srcW * srcH * colors * 2) {
      throw new Error("Truncated LibRaw image buffer");
    }

    // Target output dimensions (optional linear area-averaged downsampling inside worker to keep RAM lean)
    let outW = srcW;
    let outH = srcH;
    if (maxDim > 0 && Math.max(srcW, srcH) > maxDim) {
      const scale = maxDim / Math.max(srcW, srcH);
      outW = Math.max(1, Math.round(srcW * scale));
      outH = Math.max(1, Math.round(srcH * scale));
    }

    const u16 = new Uint16Array(mod.HEAPU8.buffer, dataPtr, srcW * srcH * colors);
    const pixels = new Float32Array(outW * outH * 4);
    const inv65535 = 1.0 / 65535.0;

    if (outW === srcW && outH === srcH) {
      const count = srcW * srcH;
      if (colors === 3) {
        for (let i = 0; i < count; i++) {
          const si = i * 3;
          const r20 = u16[si] * inv65535;
          const g20 = u16[si + 1] * inv65535;
          const b20 = u16[si + 2] * inv65535;
          // Linear Rec.2020 -> Extended Linear sRGB (exact inverse of converter.js srgbLinToRec2020)
          const sr =  1.6604910 * r20 - 0.5876411 * g20 - 0.0728499 * b20;
          const sg = -0.1245505 * r20 + 1.1328999 * g20 - 0.0083494 * b20;
          const sb = -0.0181508 * r20 - 0.1005789 * g20 + 1.1187297 * b20;
          const di = i * 4;
          pixels[di]     = linToExtendedSrgb(sr);
          pixels[di + 1] = linToExtendedSrgb(sg);
          pixels[di + 2] = linToExtendedSrgb(sb);
          pixels[di + 3] = 1.0;
        }
      } else {
        for (let i = 0; i < count; i++) {
          const v = linToExtendedSrgb(u16[i] * inv65535);
          const di = i * 4;
          pixels[di] = v; pixels[di + 1] = v; pixels[di + 2] = v; pixels[di + 3] = 1.0;
        }
      }
    } else {
      // Photometric box-filter downsample in linear Rec.2020 before extended sRGB encoding
      for (let dy = 0; dy < outH; dy++) {
        const y0 = Math.floor((dy * srcH) / outH);
        const y1 = Math.min(srcH, Math.max(y0 + 1, Math.floor(((dy + 1) * srcH) / outH)));
        for (let dx = 0; dx < outW; dx++) {
          const x0 = Math.floor((dx * srcW) / outW);
          const x1 = Math.min(srcW, Math.max(x0 + 1, Math.floor(((dx + 1) * srcW) / outW)));
          let s0 = 0, s1 = 0, s2 = 0, n = 0;
          if (colors === 3) {
            for (let sy = y0; sy < y1; sy++) {
              const row = sy * srcW;
              for (let sx = x0; sx < x1; sx++) {
                const si = (row + sx) * 3;
                s0 += u16[si]; s1 += u16[si + 1]; s2 += u16[si + 2]; n++;
              }
            }
            const k = inv65535 / n;
            const r20 = s0 * k, g20 = s1 * k, b20 = s2 * k;
            const sr =  1.6604910 * r20 - 0.5876411 * g20 - 0.0728499 * b20;
            const sg = -0.1245505 * r20 + 1.1328999 * g20 - 0.0083494 * b20;
            const sb = -0.0181508 * r20 - 0.1005789 * g20 + 1.1187297 * b20;
            const di = (dy * outW + dx) * 4;
            pixels[di]     = linToExtendedSrgb(sr);
            pixels[di + 1] = linToExtendedSrgb(sg);
            pixels[di + 2] = linToExtendedSrgb(sb);
            pixels[di + 3] = 1.0;
          } else {
            for (let sy = y0; sy < y1; sy++) {
              const row = sy * srcW;
              for (let sx = x0; sx < x1; sx++) { s0 += u16[row + sx]; n++; }
            }
            const v = linToExtendedSrgb((s0 * inv65535) / n);
            const di = (dy * outW + dx) * 4;
            pixels[di] = v; pixels[di + 1] = v; pixels[di + 2] = v; pixels[di + 3] = 1.0;
          }
        }
      }
    }

    return {
      pixels,
      width: outW,
      height: outH,
      nativeWidth: nativeWidth > 0 ? nativeWidth : srcW,
      nativeHeight: nativeHeight > 0 ? nativeHeight : srcH,
      bitDepth: 16,
      isLinear: false,
      metadata: { make, model, lens, iso, timestamp },
    };
  } finally {
    if (memPtr && mod) {
      try { mod._libraw_dcraw_clear_mem(memPtr); } catch (_) {}
    }
    if (errcPtr && mod) {
      try { mod._free(errcPtr); } catch (_) {}
    }
    if (lr && mod) {
      try { mod._libraw_recycle(lr); } catch (_) {}
    }
    if (inputPtr && mod) {
      try { mod._free(inputPtr); } catch (_) {}
    }
  }
}

function isFatalWasmError(err) {
  if (wasmAborted) return true;
  if (!err) return false;
  if (typeof WebAssembly !== "undefined") {
    if (err instanceof WebAssembly.RuntimeError ||
        err instanceof WebAssembly.CompileError ||
        err instanceof WebAssembly.LinkError) {
      return true;
    }
  }
  const name = String(err.name || "");
  const msg = String(err.message || err);
  if (name === "RuntimeError" || name === "CompileError" || name === "LinkError" || name === "ExitStatus") return true;
  return /\bAborted\b|RuntimeError|CompileError|LinkError|unreachable|memory access out of bounds|table index is out of bounds|divide by zero/i.test(msg);
}

self.onmessage = async (event) => {
  const msg = event.data;
  if (!msg || msg.type !== "decode") return;
  const { id, buffer, options } = msg;
  try {
    await ensureModule(id);
    const result = decodeRawBuffer(buffer, options, id);
    self.postMessage(
      {
        id,
        type: "result",
        width: result.width,
        height: result.height,
        nativeWidth: result.nativeWidth,
        nativeHeight: result.nativeHeight,
        bitDepth: result.bitDepth,
        isLinear: result.isLinear,
        metadata: result.metadata,
        pixelsBuffer: result.pixels.buffer,
      },
      [result.pixels.buffer]
    );
  } catch (err) {
    const fatal = isFatalWasmError(err);
    if (fatal) {
      mod = null;
      lr = 0;
      modPromise = null;
      wasmAborted = false;
    }
    self.postMessage({
      id,
      type: "error",
      fatal,
      message: err && err.message ? err.message : String(err),
    });
  }
};
