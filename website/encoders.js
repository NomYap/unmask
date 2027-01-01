/* Unmask Pure-JS Encoders (Zero Dependencies, Streaming Blob-Backed ZIP64 + Unicode EXIF)
   encodeTIFF16 (48bpp 16-bit RGB + sRGB ICC + ExifIFD), injectJPEGExif (lossless APP1), crc32, buildStoreZip */
(function (global) {
  "use strict";

  const te = typeof TextEncoder !== "undefined" ? new TextEncoder() : null;
  const utf8 = (s) => te ? te.encode(String(s || "")) : Uint8Array.from(String(s || ""), (c) => c.charCodeAt(0) & 0x7f);

  const TRANSLIT_MAP = {
    "\u2014": "-", "\u2013": "-", "\u2212": "-",
    "\u2018": "'", "\u2019": "'", "\u201a": "'",
    "\u201c": '"', "\u201d": '"', "\u201e": '"',
    "\u2026": "...", "\u00b0": "deg", "\u00d7": "x", "\u00f7": "/",
    "\u00b1": "+/-", "\u00b7": "-", "\u2022": "-", "\u00a0": " ",
    "\u00a9": "(c)", "\u00ae": "(R)", "\u2122": "(TM)",
    "\u20ac": "EUR", "\u00a3": "GBP", "\u00a5": "JPY",
    "\u00df": "ss", "\u00c6": "AE", "\u00e6": "ae",
    "\u0152": "OE", "\u0153": "oe", "\u00d8": "O", "\u00f8": "o",
    "\u0141": "L", "\u0142": "l", "\u0110": "D", "\u0111": "d",
    "\u00d0": "D", "\u00f0": "d", "\u00de": "Th", "\u00fe": "th",
    "\u0131": "i",
  };

  function transliterateAscii(s) {
    let str = String(s || "");
    if (!str) return "";
    str = str.replace(/[\u2014\u2013\u2212\u2018\u2019\u201a\u201c\u201d\u201e\u2026\u00b0\u00d7\u00f7\u00b1\u00b7\u2022\u00a0\u00a9\u00ae\u2122\u20ac\u00a3\u00a5\u00df\u00c6\u00e6\u0152\u0153\u00d8\u00f8\u0141\u0142\u0110\u0111\u00d0\u00f0\u00de\u00fe\u0131]/g,
      (ch) => TRANSLIT_MAP[ch] || "");
    if (typeof str.normalize === "function") {
      str = str.normalize("NFKD").replace(/[\u0300-\u036f]/g, "");
    }
    return str.replace(/[^\x20-\x7e]/g, "").replace(/\s{2,}/g, " ").trim();
  }

  const asciiZ = (s) => {
    const t = transliterateAscii(s);
    const b = new Uint8Array(t.length + 1);
    for (let i = 0; i < t.length; i++) b[i] = t.charCodeAt(i);
    return b;
  };

  // EXIF 2.32 UserComment (tag 37510): "UNICODE\0" + UTF-16 matching TIFF endianness when any code point > 0x7E
  function encodeUserComment(s, littleEndian = true) {
    const str = String(s || "").trim();
    if (!str) return null;
    if (/[^\x00-\x7e]/.test(str)) {
      const uc = new Uint8Array(8 + str.length * 2);
      uc.set([0x55, 0x4e, 0x49, 0x43, 0x4f, 0x44, 0x45, 0x00], 0); // "UNICODE\0"
      const dv = new DataView(uc.buffer);
      for (let i = 0; i < str.length; i++) {
        dv.setUint16(8 + i * 2, str.charCodeAt(i), littleEndian);
      }
      return uc;
    }
    const clean = str.replace(/[^\x09\x0a\x0d\x20-\x7e]/g, " ");
    const uc = new Uint8Array(8 + clean.length);
    uc.set([0x41, 0x53, 0x43, 0x49, 0x49, 0x00, 0x00, 0x00], 0); // "ASCII\0\0\0"
    for (let i = 0; i < clean.length; i++) uc[8 + i] = clean.charCodeAt(i);
    return uc;
  }

  const u16LE = (arr) => {
    const b = new Uint8Array(arr.length * 2), dv = new DataView(b.buffer);
    arr.forEach((v, i) => dv.setUint16(i * 2, v, true));
    return b;
  };
  const ratLE = (n, d) => {
    const b = new Uint8Array(8), dv = new DataView(b.buffer);
    dv.setUint32(0, n >>> 0, true); dv.setUint32(4, d >>> 0, true);
    return b;
  };

  function fmtDateOptional(dt) {
    if (dt === null || dt === undefined || dt === "" || dt === 0) return "";
    if (typeof dt === "string") {
      const t = dt.trim();
      if (/^\d{4}:\d{2}:\d{2} \d{2}:\d{2}:\d{2}$/.test(t)) return t;
      const parsed = new Date(t);
      if (isNaN(parsed.getTime())) return "";
      dt = parsed;
    }
    const d = dt instanceof Date && !isNaN(dt.getTime())
      ? dt
      : (typeof dt === "number" && Number.isFinite(dt) && dt > 0 ? new Date(dt * 1000) : null);
    if (!d || isNaN(d.getTime())) return "";
    const p = (n) => String(n).padStart(2, "0");
    return `${d.getFullYear()}:${p(d.getMonth() + 1)}:${p(d.getDate())} ${p(d.getHours())}:${p(d.getMinutes())}:${p(d.getSeconds())}`;
  }

  function fmtDate(dt) {
    const explicit = fmtDateOptional(dt);
    if (explicit) return explicit;
    const d = new Date();
    const p = (n) => String(n).padStart(2, "0");
    return `${d.getFullYear()}:${p(d.getMonth() + 1)}:${p(d.getDate())} ${p(d.getHours())}:${p(d.getMinutes())}:${p(d.getSeconds())}`;
  }

  function normMeta(m) {
    m = m || {};
    const software = (m.software && String(m.software).trim()) || "Unmask Web";
    let make = m.make ? String(m.make).trim() : "", model = m.model ? String(m.model).trim() : "";
    if (!model && m.camera) {
      const c = String(m.camera).trim(), sp = c.indexOf(" ");
      if (!make && sp > 0) { make = c.slice(0, sp).trim(); model = c.slice(sp + 1).trim(); }
      else model = c;
    }
    const filmStock = m.filmStock ? String(m.filmStock).trim() : "";
    const lens = m.lens ? String(m.lens).trim() : "";
    const notes = m.notes ? String(m.notes).trim() : "";
    const isoMatch = m.iso != null ? String(m.iso).match(/\d+/) : null;
    const isoRaw = isoMatch ? parseInt(isoMatch[0], 10) : 0;
    const iso = Number.isFinite(isoRaw) && isoRaw >= 1 && isoRaw <= 65535 ? isoRaw : 0;
    const parts = [];
    if (filmStock) parts.push(`Film: ${filmStock}`);
    if (iso > 0) parts.push(`ISO ${iso}`);
    if (lens) parts.push(`Lens: ${lens}`);
    if (notes) parts.push(notes);
    const asciiParts = parts.map(transliterateAscii).filter(Boolean);
    // Analog capture time (DateTimeOriginal, tag 36867) is only written when explicitly provided
    // via dateTimeOriginal (or preserved from an existing JPEG); digital scan-camera timestamps
    // passed via dateTime / dateTimeDigitized record digitization time in DateTimeDigitized (36868).
    const dateTimeOriginal = Object.prototype.hasOwnProperty.call(m, "dateTimeOriginal")
      ? fmtDateOptional(m.dateTimeOriginal)
      : "";
    const dateTimeDigitized = Object.prototype.hasOwnProperty.call(m, "dateTimeDigitized")
      ? fmtDateOptional(m.dateTimeDigitized)
      : fmtDateOptional(m.dateTime);
    return {
      software,
      make,
      model,
      filmStock,
      lens,
      notes,
      iso,
      description: parts.join(" | "),
      asciiDescription: asciiParts.join(" | "),
      dateTime: fmtDate(m.dateTime),
      dateTimeOriginal,
      dateTimeDigitized,
    };
  }

  // Standard ICC v2.1 sRGB IEC61966-2.1 profile (cached)
  let srgbICC = null;
  function getSRGBICC() {
    if (srgbICC) return srgbICC;
    const putStr = (u, o, s) => { for (let i = 0; i < s.length; i++) u[o + i] = s.charCodeAt(i); };
    const s15 = (dv, o, v) => dv.setInt32(o, Math.round(v * 65536), false);
    const xyz = (x, y, z) => {
      const b = new Uint8Array(20), dv = new DataView(b.buffer);
      putStr(b, 0, "XYZ "); s15(dv, 8, x); s15(dv, 12, y); s15(dv, 16, z); return b;
    };
    const desc = (s) => {
      const b = new Uint8Array(((12 + s.length + 1 + 78) + 3) & ~3), dv = new DataView(b.buffer);
      putStr(b, 0, "desc"); dv.setUint32(8, s.length + 1, false); putStr(b, 12, s); return b;
    };
    const txt = (s) => {
      const b = new Uint8Array((8 + s.length + 1 + 3) & ~3);
      putStr(b, 0, "text"); putStr(b, 8, s); return b;
    };
    const curv = () => {
      const n = 1024, b = new Uint8Array(12 + n * 2), dv = new DataView(b.buffer);
      putStr(b, 0, "curv"); dv.setUint32(8, n, false);
      for (let i = 0; i < n; i++) {
        const x = i / (n - 1);
        const l = x <= 0.04045 ? x / 12.92 : Math.pow((x + 0.055) / 1.055, 2.4);
        dv.setUint16(12 + i * 2, Math.min(65535, Math.max(0, Math.round(l * 65535))), false);
      }
      return b;
    };
    const blobs = [
      desc("sRGB IEC61966-2.1"), txt("Public Domain"),
      xyz(0.950455, 1.0, 1.089050), xyz(0, 0, 0),
      xyz(0.436066, 0.222488, 0.013916), xyz(0.385147, 0.716873, 0.097076), xyz(0.143066, 0.060608, 0.714096),
      curv(),
    ];
    const tags = [["desc",0],["cprt",1],["wtpt",2],["bkpt",3],["rXYZ",4],["gXYZ",5],["bXYZ",6],["rTRC",7],["gTRC",7],["bTRC",7]];
    let cur = 132 + tags.length * 12;
    const offs = blobs.map((b) => { const o = cur; cur += (b.length + 3) & ~3; return o; });
    const out = new Uint8Array(cur), dv = new DataView(out.buffer);
    dv.setUint32(0, cur, false); putStr(out, 4, "appl"); dv.setUint32(8, 0x02100000, false);
    putStr(out, 12, "mntrRGB XYZ "); dv.setUint16(24, 2026, false); dv.setUint16(26, 1, false); dv.setUint16(28, 1, false);
    putStr(out, 36, "acspAPPL"); s15(dv, 68, 0.964203); s15(dv, 72, 1.0); s15(dv, 76, 0.824905);
    dv.setUint32(128, tags.length, false);
    tags.forEach(([k, bi], i) => {
      const p = 132 + i * 12; putStr(out, p, k); dv.setUint32(p + 4, offs[bi], false); dv.setUint32(p + 8, blobs[bi].length, false);
    });
    blobs.forEach((b, i) => out.set(b, offs[i]));
    return (srgbICC = out);
  }

  function writeIFDBlock(buf, base, dv, entries, off) {
    dv.setUint16(off, entries.length, true);
    for (let i = 0; i < entries.length; i++) {
      const e = entries[i], ep = off + 2 + i * 12;
      dv.setUint16(ep, e.tag, true); dv.setUint16(ep + 2, e.type, true); dv.setUint32(ep + 4, e.count, true);
      if (e.inline) {
        if (e.type === 3 && e.count === 1) dv.setUint16(ep + 8, e.val & 0xffff, true);
        else dv.setUint32(ep + 8, e.val >>> 0, true);
      } else if (e.bytes.length <= 4) {
        buf.set(e.bytes, base + ep + 8);
      } else {
        dv.setUint32(ep + 8, e.valOff >>> 0, true);
        buf.set(e.bytes, base + e.valOff);
      }
    }
    dv.setUint32(off + 2 + entries.length * 12, 0, true);
  }

  function pushAsciiTag(list, tag, s) {
    if (!s) return;
    const b = asciiZ(s);
    if (b.length <= 1) return; // omit empty ASCII tags
    list.push({ tag, type: 2, count: b.length, bytes: b });
  }

  function buildExifEntries(meta, fallbackDates) {
    const exif = [];
    const sh = (tag, val) => exif.push({ tag, type: 3, count: 1, inline: true, val });
    if (meta.iso > 0) sh(34855, meta.iso);
    exif.push({ tag: 36864, type: 7, count: 4, bytes: new Uint8Array([0x30, 0x32, 0x33, 0x32]) });
    const origDt = meta.dateTimeOriginal || (fallbackDates && fallbackDates.dateTimeOriginal) || "";
    const digDt = meta.dateTimeDigitized || (fallbackDates && fallbackDates.dateTimeDigitized) || "";
    if (origDt) pushAsciiTag(exif, 36867, origDt);
    if (digDt) pushAsciiTag(exif, 36868, digDt);
    const commentSource = meta.notes || meta.description;
    if (commentSource) {
      const uc = encodeUserComment(commentSource, true);
      if (uc) exif.push({ tag: 37510, type: 7, count: uc.length, bytes: uc });
    }
    sh(40961, 1);
    pushAsciiTag(exif, 42036, meta.lens);
    exif.sort((a, b) => a.tag - b.tag);
    return exif;
  }

  // Read existing EXIF DateTimeOriginal (36867) / DateTimeDigitized (36868) from a JPEG APP1 segment if present
  function extractExistingJpegExifDates(raw) {
    const res = { dateTimeOriginal: "", dateTimeDigitized: "" };
    let pos = 2;
    while (pos + 4 <= raw.length && raw[pos] === 0xff) {
      const mk = raw[pos + 1];
      if (mk === 0xda || mk === 0xd9) break;
      if (mk === 0x00 || (mk >= 0xd0 && mk <= 0xd8)) { pos += 2; continue; }
      const len = (raw[pos + 2] << 8) | raw[pos + 3];
      if (len < 2 || pos + 2 + len > raw.length) break;
      const end = pos + 2 + len;
      const isExif = mk === 0xe1 && len >= 14 &&
        raw[pos + 4] === 0x45 && raw[pos + 5] === 0x78 && raw[pos + 6] === 0x69 &&
        raw[pos + 7] === 0x66 && raw[pos + 8] === 0 && raw[pos + 9] === 0;
      if (isExif) {
        try {
          const base = pos + 10;
          const tlen = end - base;
          const dv = new DataView(raw.buffer, raw.byteOffset + base, tlen);
          const little = raw[base] === 0x49 && raw[base + 1] === 0x49;
          const big = raw[base] === 0x4d && raw[base + 1] === 0x4d;
          if ((little || big) && dv.getUint16(2, little) === 42) {
            const ifd0 = dv.getUint32(4, little);
            if (ifd0 + 2 <= tlen) {
              const n0 = dv.getUint16(ifd0, little);
              let exifOff = 0;
              for (let i = 0; i < n0; i++) {
                const ep = ifd0 + 2 + i * 12;
                if (ep + 12 > tlen) break;
                if (dv.getUint16(ep, little) === 34665) {
                  exifOff = dv.getUint32(ep + 8, little);
                  break;
                }
              }
              if (exifOff > 0 && exifOff + 2 <= tlen) {
                const ne = dv.getUint16(exifOff, little);
                const readAscii = (off, cnt) => {
                  if (cnt <= 4 || off + cnt > tlen) return "";
                  let s = "";
                  for (let k = 0; k < cnt; k++) {
                    const ch = raw[base + off + k];
                    if (ch === 0) break;
                    s += String.fromCharCode(ch);
                  }
                  return fmtDateOptional(s);
                };
                for (let i = 0; i < ne; i++) {
                  const ep = exifOff + 2 + i * 12;
                  if (ep + 12 > tlen) break;
                  const tag = dv.getUint16(ep, little);
                  const type = dv.getUint16(ep + 2, little);
                  const cnt = dv.getUint32(ep + 4, little);
                  if (type === 2 && (tag === 36867 || tag === 36868)) {
                    const val = readAscii(dv.getUint32(ep + 8, little), cnt);
                    if (tag === 36867 && val) res.dateTimeOriginal = val;
                    if (tag === 36868 && val) res.dateTimeDigitized = val;
                  }
                }
              }
            }
          }
        } catch (_) {}
        break;
      }
      pos = end;
      if (mk < 0xe0 || mk > 0xef) break;
    }
    return res;
  }

  // 1. Clean 48bpp 3-channel 16-bit RGB TIFF (+ sRGB ICC + structured ExifIFD)
  function encodeTIFF16(rgb16OrRgba16, width, height, metadata) {
    if (!(width > 0 && height > 0)) throw new Error("Invalid TIFF dimensions");
    const px = width * height;
    let rgb16;
    if (rgb16OrRgba16 instanceof Uint16Array && rgb16OrRgba16.length === px * 3) rgb16 = rgb16OrRgba16;
    else if (rgb16OrRgba16 instanceof Uint16Array && rgb16OrRgba16.length >= px * 4) {
      rgb16 = new Uint16Array(px * 3);
      for (let i = 0; i < px; i++) { rgb16[i*3] = rgb16OrRgba16[i*4]; rgb16[i*3+1] = rgb16OrRgba16[i*4+1]; rgb16[i*3+2] = rgb16OrRgba16[i*4+2]; }
    } else throw new Error("encodeTIFF16 expects Uint16Array of w*h*3 or w*h*4");

    const le = new Uint8Array(new Uint16Array([1]).buffer)[0] === 1;
    let pixBytes;
    if (le) pixBytes = new Uint8Array(rgb16.buffer, rgb16.byteOffset, px * 6);
    else {
      pixBytes = new Uint8Array(px * 6);
      const pdv = new DataView(pixBytes.buffer);
      for (let i = 0; i < px * 3; i++) pdv.setUint16(i * 2, rgb16[i], true);
    }

    const meta = normMeta(metadata), icc = getSRGBICC(), entries = [];
    const inl = (tag, type, val) => entries.push({ tag, type, count: 1, inline: true, val });
    const blb = (tag, type, count, bytes) => entries.push({ tag, type, count, bytes });

    inl(256, 4, width); inl(257, 4, height); blb(258, 3, 3, u16LE([16, 16, 16]));
    inl(259, 3, 1); inl(262, 3, 2);
    pushAsciiTag(entries, 270, meta.asciiDescription);
    pushAsciiTag(entries, 271, meta.make);
    pushAsciiTag(entries, 272, meta.model);
    const stripOff = { tag: 273, type: 4, count: 1, inline: true, val: 0 };
    entries.push(stripOff);
    inl(274, 3, 1); inl(277, 3, 3); inl(278, 4, height); inl(279, 4, px * 6);
    blb(282, 5, 1, ratLE(300, 1)); blb(283, 5, 1, ratLE(300, 1)); inl(284, 3, 1); inl(296, 3, 2);
    pushAsciiTag(entries, 305, meta.software);
    pushAsciiTag(entries, 306, meta.dateTime);
    blb(339, 3, 3, u16LE([1, 1, 1]));

    const exif = buildExifEntries(meta, null);
    const exifPtr = { tag: 34665, type: 4, count: 1, inline: true, val: 0 };
    entries.push(exifPtr);
    blb(34675, 7, icc.length, icc);
    entries.sort((a, b) => a.tag - b.tag);

    let cur = 8 + 2 + entries.length * 12 + 4;
    for (const e of entries) if (!e.inline && e.bytes.length > 4) { e.valOff = cur; cur += (e.bytes.length + 1) & ~1; }
    cur = (cur + 1) & ~1;
    exifPtr.val = cur;
    cur += 2 + exif.length * 12 + 4;
    for (const e of exif) if (!e.inline && e.bytes.length > 4) { e.valOff = cur; cur += (e.bytes.length + 1) & ~1; }
    cur = (cur + 3) & ~3;
    stripOff.val = cur;

    const hdr = new Uint8Array(cur), dv = new DataView(hdr.buffer);
    hdr[0] = 0x49; hdr[1] = 0x49; dv.setUint16(2, 42, true); dv.setUint32(4, 8, true);
    writeIFDBlock(hdr, 0, dv, entries, 8);
    writeIFDBlock(hdr, 0, dv, exif, exifPtr.val);
    return new Blob([hdr, pixBytes], { type: "image/tiff" });
  }

  // 2. Lossless JPEG APP1 EXIF Injector (Unicode UserComment + existing DateTimeOriginal preservation)
  async function injectJPEGExif(jpegBlob, metadata) {
    const raw = jpegBlob instanceof Uint8Array ? jpegBlob : new Uint8Array(await jpegBlob.arrayBuffer());
    if (raw.length < 4 || raw[0] !== 0xff || raw[1] !== 0xd8) {
      return jpegBlob instanceof Blob ? jpegBlob : new Blob([raw], { type: "image/jpeg" });
    }
    const existingDates = extractExistingJpegExifDates(raw);
    const meta = normMeta(metadata), ifd0 = [];
    const sh = (a, tag, val) => a.push({ tag, type: 3, count: 1, inline: true, val });

    pushAsciiTag(ifd0, 270, meta.asciiDescription);
    pushAsciiTag(ifd0, 271, meta.make);
    pushAsciiTag(ifd0, 272, meta.model);
    sh(ifd0, 274, 1);
    ifd0.push({ tag: 282, type: 5, count: 1, bytes: ratLE(300, 1) });
    ifd0.push({ tag: 283, type: 5, count: 1, bytes: ratLE(300, 1) });
    sh(ifd0, 296, 2);
    pushAsciiTag(ifd0, 305, meta.software);
    pushAsciiTag(ifd0, 306, meta.dateTime);
    const exifPtr = { tag: 34665, type: 4, count: 1, inline: true, val: 0 };
    ifd0.push(exifPtr);

    const exif = buildExifEntries(meta, existingDates);
    ifd0.sort((a, b) => a.tag - b.tag);

    let cur = 8 + 2 + ifd0.length * 12 + 4;
    for (const e of ifd0) if (!e.inline && e.bytes.length > 4) { e.valOff = cur; cur += (e.bytes.length + 1) & ~1; }
    exifPtr.val = cur;
    cur += 2 + exif.length * 12 + 4;
    for (const e of exif) if (!e.inline && e.bytes.length > 4) { e.valOff = cur; cur += (e.bytes.length + 1) & ~1; }
    if (cur + 8 > 65535) return jpegBlob instanceof Blob ? jpegBlob : new Blob([raw], { type: "image/jpeg" });

    const app1 = new Uint8Array(10 + cur), sdv = new DataView(app1.buffer);
    app1[0] = 0xff; app1[1] = 0xe1; sdv.setUint16(2, cur + 8, false);
    app1.set([0x45, 0x78, 0x69, 0x66, 0, 0, 0x49, 0x49], 4);
    const tdv = new DataView(app1.buffer, 10, cur);
    tdv.setUint16(2, 42, true); tdv.setUint32(4, 8, true);
    writeIFDBlock(app1, 10, tdv, ifd0, 8);
    writeIFDBlock(app1, 10, tdv, exif, exifPtr.val);

    const parts = [raw.subarray(0, 2)];
    let pos = 2, inserted = false;
    while (pos + 4 <= raw.length && raw[pos] === 0xff) {
      const mk = raw[pos + 1];
      if (mk === 0xda || mk === 0xd9) break;
      if (mk === 0x00 || (mk >= 0xd0 && mk <= 0xd8)) { pos += 2; continue; }
      const len = (raw[pos + 2] << 8) | raw[pos + 3];
      if (len < 2 || pos + 2 + len > raw.length) break;
      const end = pos + 2 + len;
      if (mk === 0xe0) { parts.push(raw.subarray(pos, end)); pos = end; continue; }
      if (!inserted) { parts.push(app1); inserted = true; }
      const isExif = mk === 0xe1 && len >= 8 && raw[pos+4]===0x45 && raw[pos+5]===0x78 && raw[pos+6]===0x69 && raw[pos+7]===0x66 && raw[pos+8]===0 && raw[pos+9]===0;
      if (!isExif) parts.push(raw.subarray(pos, end));
      pos = end;
      if (mk < 0xe0 || mk > 0xef) break;
    }
    if (!inserted) parts.push(app1);
    if (pos < raw.length) parts.push(raw.subarray(pos));
    return new Blob(parts, { type: "image/jpeg" });
  }

  // 3. Zero-Dependency Streaming Blob-Backed Store-Mode ZIP / ZIP64 Builder (CRC-32, UTF-8)
  let crcTbl = null;
  function getCrcTable() {
    if (!crcTbl) {
      crcTbl = new Uint32Array(256);
      for (let i = 0; i < 256; i++) {
        let c = i;
        for (let k = 0; k < 8; k++) c = (c & 1) ? (0xedb88320 ^ (c >>> 1)) : (c >>> 1);
        crcTbl[i] = c >>> 0;
      }
    }
    return crcTbl;
  }

  function crc32Update(crc, bytes) {
    const tbl = getCrcTable();
    const u8 = bytes instanceof Uint8Array
      ? bytes
      : bytes instanceof ArrayBuffer
        ? new Uint8Array(bytes)
        : ArrayBuffer.isView(bytes)
          ? new Uint8Array(bytes.buffer, bytes.byteOffset, bytes.byteLength)
          : new Uint8Array(0);
    let c = (crc === undefined ? 0xffffffff : crc) >>> 0;
    for (let i = 0; i < u8.length; i++) c = tbl[(c ^ u8[i]) & 0xff] ^ (c >>> 8);
    return c >>> 0;
  }

  function crc32Finish(crc) {
    return ((crc ^ 0xffffffff) >>> 0);
  }

  function crc32(bytes) {
    return crc32Finish(crc32Update(0xffffffff, bytes));
  }

  function writeU64LE(dv, offset, value) {
    const v = Math.max(0, Math.floor(value));
    const lo = v % 4294967296;
    const hi = Math.floor(v / 4294967296);
    dv.setUint32(offset, lo >>> 0, true);
    dv.setUint32(offset + 4, hi >>> 0, true);
  }

  const ZIP64_LIMIT_32 = 0xffffffff;
  const ZIP64_LIMIT_16 = 0xffff;

  function buildStoreZip(files) {
    const now = new Date();
    const dt = ((now.getHours() & 31) << 11) | ((now.getMinutes() & 63) << 5) | ((now.getSeconds() >> 1) & 31);
    const dd = (((Math.max(now.getFullYear(), 1980) - 1980) & 127) << 9) | (((now.getMonth() + 1) & 15) << 5) | (now.getDate() & 31);
    const parts = [], cds = [], seen = new Set();
    let off = 0;
    let anyZip64 = false;

    for (let i = 0; i < (files ? files.length : 0); i++) {
      const f = files[i]; if (!f) continue;
      let name = String(f.name || `file_${i + 1}`).replace(/\\/g, "/").replace(/^\/+/, "") || `file_${i + 1}`;
      if (seen.has(name.toLowerCase())) {
        const d = name.lastIndexOf("."), stem = d > 0 ? name.slice(0, d) : name, ext = d > 0 ? name.slice(d) : "";
        let n = 2; while (seen.has(`${stem}_${n}${ext}`.toLowerCase())) n++;
        name = `${stem}_${n}${ext}`;
      }
      seen.add(name.toLowerCase());
      const nb = utf8(name);

      let payload, sz, crc;
      if (f.blob !== undefined && f.blob !== null) {
        if (typeof f.crc !== "number" || !Number.isFinite(f.crc)) {
          throw new Error(`ZIP entry "${name}" with blob payload requires a finite numeric crc`);
        }
        payload = f.blob;
        sz = typeof f.size === "number" && Number.isFinite(f.size) && f.size >= 0
          ? Math.floor(f.size)
          : (typeof f.blob.size === "number" ? f.blob.size : (f.blob.byteLength || 0));
        crc = f.crc >>> 0;
      } else {
        const db = f.data instanceof Uint8Array ? f.data : f.data instanceof ArrayBuffer ? new Uint8Array(f.data)
          : ArrayBuffer.isView(f.data) ? new Uint8Array(f.data.buffer, f.data.byteOffset, f.data.byteLength) : new Uint8Array(0);
        payload = db;
        sz = typeof f.size === "number" && Number.isFinite(f.size) && f.size >= 0 ? Math.floor(f.size) : db.byteLength;
        crc = typeof f.crc === "number" && Number.isFinite(f.crc) ? (f.crc >>> 0) : crc32(db);
      }

      const entryOff = off;
      const needSize64 = sz >= ZIP64_LIMIT_32;
      const needOff64 = entryOff >= ZIP64_LIMIT_32;
      if (needSize64 || needOff64) anyZip64 = true;

      // Local File Header (with optional 20-byte ZIP64 0x0001 extra field when size >= 4 GiB)
      const lhExtraLen = needSize64 ? 20 : 0;
      const lh = new Uint8Array(30 + nb.length + lhExtraLen), ldv = new DataView(lh.buffer);
      ldv.setUint32(0, 0x04034b50, true);
      ldv.setUint16(4, needSize64 ? 45 : 20, true);
      ldv.setUint16(6, 0x0800, true);
      ldv.setUint16(10, dt, true);
      ldv.setUint16(12, dd, true);
      ldv.setUint32(14, crc, true);
      ldv.setUint32(18, needSize64 ? ZIP64_LIMIT_32 : (sz >>> 0), true);
      ldv.setUint32(22, needSize64 ? ZIP64_LIMIT_32 : (sz >>> 0), true);
      ldv.setUint16(26, nb.length, true);
      ldv.setUint16(28, lhExtraLen, true);
      lh.set(nb, 30);
      if (needSize64) {
        const ep = 30 + nb.length;
        ldv.setUint16(ep, 0x0001, true);
        ldv.setUint16(ep + 2, 16, true);
        writeU64LE(ldv, ep + 4, sz);
        writeU64LE(ldv, ep + 12, sz);
      }
      parts.push(lh, payload);

      // Central Directory Header (ZIP64 0x0001 extra field includes ONLY fields marked 0xFFFFFFFF per APPNOTE 4.5.3)
      const cdExtraDataLen = (needSize64 ? 16 : 0) + (needOff64 ? 8 : 0);
      const cdExtraLen = cdExtraDataLen > 0 ? (4 + cdExtraDataLen) : 0;
      const needCd64 = cdExtraLen > 0;
      const cd = new Uint8Array(46 + nb.length + cdExtraLen), cdv = new DataView(cd.buffer);
      cdv.setUint32(0, 0x02014b50, true);
      cdv.setUint16(4, needCd64 ? 45 : 20, true);
      cdv.setUint16(6, needCd64 ? 45 : 20, true);
      cdv.setUint16(8, 0x0800, true);
      cdv.setUint16(12, dt, true);
      cdv.setUint16(14, dd, true);
      cdv.setUint32(16, crc, true);
      cdv.setUint32(20, needSize64 ? ZIP64_LIMIT_32 : (sz >>> 0), true);
      cdv.setUint32(24, needSize64 ? ZIP64_LIMIT_32 : (sz >>> 0), true);
      cdv.setUint16(28, nb.length, true);
      cdv.setUint16(30, cdExtraLen, true);
      cdv.setUint32(42, needOff64 ? ZIP64_LIMIT_32 : (entryOff >>> 0), true);
      cd.set(nb, 46);
      if (needCd64) {
        let ep = 46 + nb.length;
        cdv.setUint16(ep, 0x0001, true);
        cdv.setUint16(ep + 2, cdExtraDataLen, true);
        ep += 4;
        if (needSize64) {
          writeU64LE(cdv, ep, sz);
          writeU64LE(cdv, ep + 8, sz);
          ep += 16;
        }
        if (needOff64) {
          writeU64LE(cdv, ep, entryOff);
        }
      }
      cds.push(cd);
      off += lh.byteLength + sz;
    }

    const cdOff = off;
    let cdSz = 0;
    for (const cd of cds) { parts.push(cd); cdSz += cd.byteLength; }

    const count = cds.length;
    const needZip64Eocd = anyZip64 || count >= ZIP64_LIMIT_16 || cdSz >= ZIP64_LIMIT_32 || cdOff >= ZIP64_LIMIT_32;

    if (needZip64Eocd) {
      const zip64EocdOff = cdOff + cdSz;
      // ZIP64 End of Central Directory Record (56 bytes)
      const z64 = new Uint8Array(56), zdv = new DataView(z64.buffer);
      zdv.setUint32(0, 0x06064b50, true);
      writeU64LE(zdv, 4, 44);
      zdv.setUint16(12, 45, true);
      zdv.setUint16(14, 45, true);
      zdv.setUint32(16, 0, true);
      zdv.setUint32(20, 0, true);
      writeU64LE(zdv, 24, count);
      writeU64LE(zdv, 32, count);
      writeU64LE(zdv, 40, cdSz);
      writeU64LE(zdv, 48, cdOff);
      parts.push(z64);

      // ZIP64 End of Central Directory Locator (20 bytes)
      const loc = new Uint8Array(20), ldv2 = new DataView(loc.buffer);
      ldv2.setUint32(0, 0x07064b50, true);
      ldv2.setUint32(4, 0, true);
      writeU64LE(ldv2, 8, zip64EocdOff);
      ldv2.setUint32(16, 1, true);
      parts.push(loc);
    }

    const eocd = new Uint8Array(22), edv = new DataView(eocd.buffer);
    edv.setUint32(0, 0x06054b50, true);
    edv.setUint16(8, count >= ZIP64_LIMIT_16 ? ZIP64_LIMIT_16 : count, true);
    edv.setUint16(10, count >= ZIP64_LIMIT_16 ? ZIP64_LIMIT_16 : count, true);
    edv.setUint32(12, cdSz >= ZIP64_LIMIT_32 ? ZIP64_LIMIT_32 : (cdSz >>> 0), true);
    edv.setUint32(16, cdOff >= ZIP64_LIMIT_32 ? ZIP64_LIMIT_32 : (cdOff >>> 0), true);
    parts.push(eocd);
    return new Blob(parts, { type: "application/zip" });
  }

  global.UnmaskEncoders = { encodeTIFF16, injectJPEGExif, crc32, crc32Update, crc32Finish, buildStoreZip };
})(typeof window !== "undefined" ? window : globalThis);
