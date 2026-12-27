/* Unmask Pure-JS Encoders (Zero Dependencies, < 12 KB)
   encodeTIFF16 (48bpp 16-bit RGB + sRGB ICC), injectJPEGExif (lossless APP1), buildStoreZip */
(function (global) {
  "use strict";

  const te = typeof TextEncoder !== "undefined" ? new TextEncoder() : null;
  const utf8 = (s) => te ? te.encode(String(s || "")) : Uint8Array.from(String(s || ""), (c) => c.charCodeAt(0) & 0x7f);
  const asciiZ = (s) => {
    const t = String(s || "").replace(/[^\x20-\x7e]/g, " ").trim();
    const b = new Uint8Array(t.length + 1);
    for (let i = 0; i < t.length; i++) b[i] = t.charCodeAt(i);
    return b;
  };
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

  function fmtDate(dt) {
    if (typeof dt === "string" && /^\d{4}:\d{2}:\d{2} \d{2}:\d{2}:\d{2}$/.test(dt.trim())) return dt.trim();
    const d = dt instanceof Date && !isNaN(dt) ? dt : (typeof dt === "number" && dt > 0 ? new Date(dt * 1000) : new Date());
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
    const isoRaw = m.iso != null && String(m.iso).trim() !== "" ? parseInt(String(m.iso).replace(/[^\d]/g, ""), 10) : 0;
    const iso = Number.isFinite(isoRaw) && isoRaw >= 1 && isoRaw <= 65535 ? isoRaw : 0;
    const parts = [];
    if (filmStock) parts.push(`Film: ${filmStock}`);
    if (iso > 0) parts.push(`ISO ${iso}`);
    if (lens) parts.push(`Lens: ${lens}`);
    if (notes) parts.push(notes);
    return { software, make, model, filmStock, lens, notes, iso, description: parts.join(" | "), dateTime: fmtDate(m.dateTime) };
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

  // 1. Clean 48bpp 3-channel 16-bit RGB TIFF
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
    const asc = (tag, s) => { if (s) { const b = asciiZ(s); blb(tag, 2, b.length, b); } };

    inl(256, 4, width); inl(257, 4, height); blb(258, 3, 3, u16LE([16, 16, 16]));
    inl(259, 3, 1); inl(262, 3, 2);
    asc(270, meta.description); asc(271, meta.make); asc(272, meta.model);
    const stripOff = { tag: 273, type: 4, count: 1, inline: true, val: 0 };
    entries.push(stripOff);
    inl(274, 3, 1); inl(277, 3, 3); inl(278, 4, height); inl(279, 4, px * 6);
    blb(282, 5, 1, ratLE(300, 1)); blb(283, 5, 1, ratLE(300, 1)); inl(284, 3, 1); inl(296, 3, 2);
    asc(305, meta.software); asc(306, meta.dateTime);
    blb(339, 3, 3, u16LE([1, 1, 1])); blb(34675, 7, icc.length, icc);
    entries.sort((a, b) => a.tag - b.tag);

    let cur = 8 + 2 + entries.length * 12 + 4;
    for (const e of entries) if (!e.inline && e.bytes.length > 4) { e.valOff = cur; cur += (e.bytes.length + 1) & ~1; }
    cur = (cur + 3) & ~3;
    stripOff.val = cur;

    const hdr = new Uint8Array(cur), dv = new DataView(hdr.buffer);
    hdr[0] = 0x49; hdr[1] = 0x49; dv.setUint16(2, 42, true); dv.setUint32(4, 8, true);
    writeIFDBlock(hdr, 0, dv, entries, 8);
    return new Blob([hdr, pixBytes], { type: "image/tiff" });
  }

  // 2. Lossless JPEG APP1 EXIF Injector
  async function injectJPEGExif(jpegBlob, metadata) {
    const raw = jpegBlob instanceof Uint8Array ? jpegBlob : new Uint8Array(await jpegBlob.arrayBuffer());
    if (raw.length < 4 || raw[0] !== 0xff || raw[1] !== 0xd8) {
      return jpegBlob instanceof Blob ? jpegBlob : new Blob([raw], { type: "image/jpeg" });
    }
    const meta = normMeta(metadata), ifd0 = [], exif = [];
    const asc = (a, tag, s) => { if (s) { const b = asciiZ(s); a.push({ tag, type: 2, count: b.length, bytes: b }); } };
    const sh = (a, tag, val) => a.push({ tag, type: 3, count: 1, inline: true, val });

    asc(ifd0, 270, meta.description); asc(ifd0, 271, meta.make); asc(ifd0, 272, meta.model);
    sh(ifd0, 274, 1);
    ifd0.push({ tag: 282, type: 5, count: 1, bytes: ratLE(300, 1) });
    ifd0.push({ tag: 283, type: 5, count: 1, bytes: ratLE(300, 1) });
    sh(ifd0, 296, 2); asc(ifd0, 305, meta.software); asc(ifd0, 306, meta.dateTime);
    const exifPtr = { tag: 34665, type: 4, count: 1, inline: true, val: 0 };
    ifd0.push(exifPtr);

    if (meta.iso > 0) sh(exif, 34855, meta.iso);
    exif.push({ tag: 36864, type: 7, count: 4, bytes: new Uint8Array([0x30, 0x32, 0x33, 0x32]) });
    asc(exif, 36867, meta.dateTime); asc(exif, 36868, meta.dateTime);
    if (meta.notes || meta.description) {
      const t = asciiZ(meta.notes || meta.description), uc = new Uint8Array(8 + t.length - 1);
      uc.set([0x41, 0x53, 0x43, 0x49, 0x49, 0, 0, 0], 0); uc.set(t.subarray(0, t.length - 1), 8);
      exif.push({ tag: 37510, type: 7, count: uc.length, bytes: uc });
    }
    sh(exif, 40961, 1); asc(exif, 42036, meta.lens);
    ifd0.sort((a, b) => a.tag - b.tag); exif.sort((a, b) => a.tag - b.tag);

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

  // 3. Zero-Dependency Store-Mode ZIP Builder (CRC-32, UTF-8)
  let crcTbl = null;
  function crc32(bytes) {
    if (!crcTbl) {
      crcTbl = new Uint32Array(256);
      for (let i = 0; i < 256; i++) {
        let c = i;
        for (let k = 0; k < 8; k++) c = (c & 1) ? (0xedb88320 ^ (c >>> 1)) : (c >>> 1);
        crcTbl[i] = c >>> 0;
      }
    }
    let c = 0xffffffff;
    for (let i = 0; i < bytes.length; i++) c = crcTbl[(c ^ bytes[i]) & 0xff] ^ (c >>> 8);
    return (c ^ 0xffffffff) >>> 0;
  }

  function buildStoreZip(files) {
    const now = new Date();
    const dt = ((now.getHours() & 31) << 11) | ((now.getMinutes() & 63) << 5) | ((now.getSeconds() >> 1) & 31);
    const dd = (((Math.max(now.getFullYear(), 1980) - 1980) & 127) << 9) | (((now.getMonth() + 1) & 15) << 5) | (now.getDate() & 31);
    const parts = [], cds = [], seen = new Set();
    let off = 0;

    for (let i = 0; i < (files ? files.length : 0); i++) {
      const f = files[i]; if (!f) continue;
      let name = String(f.name || `file_${i + 1}`).replace(/\\/g, "/").replace(/^\/+/, "") || `file_${i + 1}`;
      if (seen.has(name)) {
        const d = name.lastIndexOf("."), stem = d > 0 ? name.slice(0, d) : name, ext = d > 0 ? name.slice(d) : "";
        let n = 2; while (seen.has(`${stem}_${n}${ext}`)) n++;
        name = `${stem}_${n}${ext}`;
      }
      seen.add(name);
      const nb = utf8(name);
      const db = f.data instanceof Uint8Array ? f.data : f.data instanceof ArrayBuffer ? new Uint8Array(f.data)
        : ArrayBuffer.isView(f.data) ? new Uint8Array(f.data.buffer, f.data.byteOffset, f.data.byteLength) : new Uint8Array(0);
      const crc = crc32(db), sz = db.byteLength >>> 0;

      const lh = new Uint8Array(30 + nb.length), ldv = new DataView(lh.buffer);
      ldv.setUint32(0, 0x04034b50, true); ldv.setUint16(4, 20, true); ldv.setUint16(6, 0x0800, true);
      ldv.setUint16(10, dt, true); ldv.setUint16(12, dd, true); ldv.setUint32(14, crc, true);
      ldv.setUint32(18, sz, true); ldv.setUint32(22, sz, true); ldv.setUint16(26, nb.length, true);
      lh.set(nb, 30);
      parts.push(lh, db);

      const cd = new Uint8Array(46 + nb.length), cdv = new DataView(cd.buffer);
      cdv.setUint32(0, 0x02014b50, true); cdv.setUint16(4, 20, true); cdv.setUint16(6, 20, true);
      cdv.setUint16(8, 0x0800, true); cdv.setUint16(12, dt, true); cdv.setUint16(14, dd, true);
      cdv.setUint32(16, crc, true); cdv.setUint32(20, sz, true); cdv.setUint32(24, sz, true);
      cdv.setUint16(28, nb.length, true); cdv.setUint32(42, off >>> 0, true);
      cd.set(nb, 46);
      cds.push(cd);
      off += lh.byteLength + sz;
    }

    let cdSz = 0;
    for (const cd of cds) { parts.push(cd); cdSz += cd.byteLength; }
    const eocd = new Uint8Array(22), edv = new DataView(eocd.buffer);
    edv.setUint32(0, 0x06054b50, true); edv.setUint16(8, cds.length, true); edv.setUint16(10, cds.length, true);
    edv.setUint32(12, cdSz >>> 0, true); edv.setUint32(16, off >>> 0, true);
    parts.push(eocd);
    return new Blob(parts, { type: "application/zip" });
  }

  global.UnmaskEncoders = { encodeTIFF16, injectJPEGExif, buildStoreZip };
})(typeof window !== "undefined" ? window : globalThis);
