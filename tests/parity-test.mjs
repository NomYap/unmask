import test from "node:test";
import assert from "node:assert/strict";
import fs from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";
import vm from "node:vm";
import zlib from "node:zlib";

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const ROOT = path.resolve(__dirname, "..");
const WEBSITE = path.join(ROOT, "website");

function loadWebModules(extraGlobals = {}) {
  const sandbox = {
    Math,
    Float32Array,
    Uint8Array,
    Uint8ClampedArray,
    Uint16Array,
    Uint32Array,
    Int8Array,
    Int16Array,
    Int32Array,
    DataView,
    ArrayBuffer,
    Blob,
    TextEncoder,
    TextDecoder,
    DecompressionStream,
    CompressionStream,
    ReadableStream,
    WritableStream,
    Date,
    Set,
    Map,
    Number,
    Array,
    Object,
    String,
    Boolean,
    RegExp,
    Error,
    TypeError,
    RangeError,
    Promise,
    console,
    ...extraGlobals,
  };
  sandbox.globalThis = sandbox;
  sandbox.window = sandbox;

  const converterSrc = fs.readFileSync(path.join(WEBSITE, "converter.js"), "utf8");
  const encodersSrc = fs.readFileSync(path.join(WEBSITE, "encoders.js"), "utf8");
  vm.runInNewContext(converterSrc, sandbox, { filename: "website/converter.js" });
  vm.runInNewContext(encodersSrc, sandbox, { filename: "website/encoders.js" });
  return { C: sandbox.UnmaskConverter, E: sandbox.UnmaskEncoders };
}

const GOLDEN = JSON.parse(
  fs.readFileSync(path.join(__dirname, "golden-fixtures.json"), "utf8")
);

function expandPalettePixels(width, height, palette, indices) {
  assert.equal(indices.length, width * height, "fixture indices length must equal width * height");
  const out = new Float32Array(width * height * 4);
  for (let i = 0; i < width * height; i++) {
    const rgb = palette[indices[i]];
    out[i * 4] = rgb[0];
    out[i * 4 + 1] = rgb[1];
    out[i * 4 + 2] = rgb[2];
    out[i * 4 + 3] = 1.0;
  }
  return out;
}

function assertClose(actual, expected, tol, label) {
  assert.ok(
    Number.isFinite(actual) && Math.abs(actual - expected) <= tol,
    `${label}: expected ${expected} ± ${tol}, got ${actual} (diff ${Math.abs(actual - expected)})`
  );
}

// Parse IFD tags from a little-endian or big-endian TIFF block (used for both TIFF16 & JPEG APP1 EXIF)
function parseTiffBlock(bytes, baseOffset = 0) {
  const len = bytes.byteLength - baseOffset;
  const dv = new DataView(bytes.buffer, bytes.byteOffset + baseOffset, len);
  const little = bytes[baseOffset] === 0x49 && bytes[baseOffset + 1] === 0x49;
  const big = bytes[baseOffset] === 0x4d && bytes[baseOffset + 1] === 0x4d;
  assert.ok(little || big, "TIFF header must start with II or MM");
  assert.equal(dv.getUint16(2, little), 42, "TIFF magic must be 42");

  const typeSizes = { 1: 1, 2: 1, 3: 2, 4: 4, 5: 8, 7: 1 };
  function readIFD(off) {
    const count = dv.getUint16(off, little);
    const out = {};
    for (let i = 0; i < count; i++) {
      const ep = off + 2 + i * 12;
      const tag = dv.getUint16(ep, little);
      const type = dv.getUint16(ep + 2, little);
      const cnt = dv.getUint32(ep + 4, little);
      const sz = (typeSizes[type] || 1) * cnt;
      const valOff = sz <= 4 ? ep + 8 : dv.getUint32(ep + 8, little);
      const raw = bytes.subarray(baseOffset + valOff, baseOffset + valOff + sz);
      if (type === 2) {
        let end = raw.length;
        while (end > 0 && raw[end - 1] === 0) end--;
        out[tag] = new TextDecoder("latin1").decode(raw.subarray(0, end));
      } else if (type === 3) {
        const vals = [];
        for (let k = 0; k < cnt; k++) vals.push(dv.getUint16(valOff + k * 2, little));
        out[tag] = cnt === 1 ? vals[0] : vals;
      } else if (type === 4) {
        const vals = [];
        for (let k = 0; k < cnt; k++) vals.push(dv.getUint32(valOff + k * 4, little));
        out[tag] = cnt === 1 ? vals[0] : vals;
      } else {
        out[tag] = raw;
      }
    }
    return out;
  }

  const ifd0 = readIFD(dv.getUint32(4, little));
  const exif = ifd0[34665] ? readIFD(ifd0[34665]) : null;
  return { little, ifd0, exif };
}

function decodeExifUserComment(bytes, little = true) {
  const prefix = new TextDecoder("latin1").decode(bytes.subarray(0, 8));
  if (prefix === "UNICODE\0") {
    const dv = new DataView(bytes.buffer, bytes.byteOffset + 8, bytes.byteLength - 8);
    let str = "";
    for (let i = 0; i + 1 < dv.byteLength; i += 2) {
      str += String.fromCharCode(dv.getUint16(i, little));
    }
    return { encoding: "UNICODE", text: str };
  }
  return {
    encoding: prefix.replace(/\0+$/, ""),
    text: new TextDecoder("latin1").decode(bytes.subarray(8)),
  };
}

// Build a minimal single-strip TIFF (uncompressed or zlib-deflated) for decoder & bomb testing
function buildSyntheticTiff({ width, height, bps = 16, spp = 3, compression = 1, stripBytes }) {
  const entries = [
    { tag: 256, type: 4, count: 1, val: width },
    { tag: 257, type: 4, count: 1, val: height },
    { tag: 258, type: 3, count: spp, bytes: (() => {
      const b = new Uint8Array(spp * 2);
      const dv = new DataView(b.buffer);
      for (let i = 0; i < spp; i++) dv.setUint16(i * 2, bps, true);
      return b;
    })() },
    { tag: 259, type: 3, count: 1, val: compression },
    { tag: 262, type: 3, count: 1, val: 2 },
    { tag: 273, type: 4, count: 1, val: 0 }, // strip offset patched below
    { tag: 277, type: 3, count: 1, val: spp },
    { tag: 278, type: 4, count: 1, val: height },
    { tag: 279, type: 4, count: 1, val: stripBytes.byteLength },
    { tag: 284, type: 3, count: 1, val: 1 },
  ];
  entries.sort((a, b) => a.tag - b.tag);
  let cur = 8 + 2 + entries.length * 12 + 4;
  for (const e of entries) {
    if (e.bytes && e.bytes.length > 4) {
      e.valOff = cur;
      cur += (e.bytes.length + 1) & ~1;
    }
  }
  cur = (cur + 3) & ~3;
  const stripOff = cur;
  entries.find((e) => e.tag === 273).val = stripOff;

  const out = new Uint8Array(stripOff + stripBytes.byteLength);
  const dv = new DataView(out.buffer);
  out[0] = 0x49; out[1] = 0x49;
  dv.setUint16(2, 42, true);
  dv.setUint32(4, 8, true);
  dv.setUint16(8, entries.length, true);
  for (let i = 0; i < entries.length; i++) {
    const e = entries[i];
    const ep = 10 + i * 12;
    dv.setUint16(ep, e.tag, true);
    dv.setUint16(ep + 2, e.type, true);
    dv.setUint32(ep + 4, e.count, true);
    if (e.bytes) {
      if (e.bytes.length <= 4) out.set(e.bytes, ep + 8);
      else {
        dv.setUint32(ep + 8, e.valOff, true);
        out.set(e.bytes, e.valOff);
      }
    } else if (e.type === 3) {
      dv.setUint16(ep + 8, e.val, true);
    } else {
      dv.setUint32(ep + 8, e.val >>> 0, true);
    }
  }
  dv.setUint32(10 + entries.length * 12, 0, true);
  out.set(stripBytes, stripOff);
  return out.buffer;
}

// ---------- 1. Golden-Fixture Frame Parity (converter.js) ----------

test("Golden fixtures: analyzeFrame, buildUniforms & CPU 8-bit/16-bit render parity", () => {
  const { C } = loadWebModules();
  const statTol = GOLDEN.tolerances.stats;
  const pxTol = GOLDEN.tolerances.pixelU8;

  for (const fc of GOLDEN.frameCases) {
    const pixels = expandPalettePixels(fc.width, fc.height, fc.palette, fc.indices);
    const stats = fc.customBase
      ? C.analyzeFrame(pixels, fc.width, fc.height, { customBase: fc.customBase })
      : C.analyzeFrame(pixels, fc.width, fc.height);

    for (const key of [
      "baseR", "baseG", "baseB",
      "medianR", "medianG", "medianB",
      "spanR", "spanG", "spanB",
      "redUnclippedRatio",
    ]) {
      assertClose(stats[key], fc.expectedStats[key], statTol, `${fc.id}.stats.${key}`);
    }
    assert.equal(
      C.isNeutralSilverBW(stats),
      fc.expectedStats.isNeutralSilverBW,
      `${fc.id}: isNeutralSilverBW mismatch`
    );

    const uniforms = C.buildUniforms(fc.recipe, stats);
    for (let c = 0; c < 3; c++) {
      assertClose(uniforms.exps[c], fc.expectedUniformExps[c], statTol, `${fc.id}.exps[${c}]`);
    }

    const img8 = C.renderToImageDataCPU(pixels, fc.width, fc.height, uniforms);
    assert.equal(img8.width, fc.expectedOutputWidth, `${fc.id}: 8-bit output width`);
    assert.equal(img8.height, fc.expectedOutputHeight, `${fc.id}: 8-bit output height`);

    const img16 = C.renderToRGBA16(pixels, fc.width, fc.height, fc.recipe, stats, {
      forceCPU: true,
      channels: 3,
    });
    assert.equal(img16.width, fc.expectedOutputWidth, `${fc.id}: 16-bit output width`);
    assert.equal(img16.height, fc.expectedOutputHeight, `${fc.id}: 16-bit output height`);

    for (const s of fc.expectedSamplesU8) {
      const o8 = (s.y * img8.width + s.x) * 4;
      assertClose(img8.data[o8], s.r, pxTol, `${fc.id} (${s.x},${s.y}) u8.r`);
      assertClose(img8.data[o8 + 1], s.g, pxTol, `${fc.id} (${s.x},${s.y}) u8.g`);
      assertClose(img8.data[o8 + 2], s.b, pxTol, `${fc.id} (${s.x},${s.y}) u8.b`);
      assert.equal(img8.data[o8 + 3], 255, `${fc.id} (${s.x},${s.y}) alpha`);

      const o16 = (s.y * img16.width + s.x) * 3;
      assertClose(Math.round(img16.data[o16] / 257), s.r, pxTol, `${fc.id} (${s.x},${s.y}) u16.r`);
      assertClose(Math.round(img16.data[o16 + 1] / 257), s.g, pxTol, `${fc.id} (${s.x},${s.y}) u16.g`);
      assertClose(Math.round(img16.data[o16 + 2] / 257), s.b, pxTol, `${fc.id} (${s.x},${s.y}) u16.b`);
    }

    // Explicit B&W mode must yield strictly neutral R === G === B pixels
    if (fc.recipe.conversionModel === 2) {
      for (let i = 0; i < img8.width * img8.height; i++) {
        const k = i * 4;
        assert.equal(img8.data[k], img8.data[k + 1], `${fc.id}: B&W pixel ${i} R !== G`);
        assert.equal(img8.data[k + 1], img8.data[k + 2], `${fc.id}: B&W pixel ${i} G !== B`);
      }
    }
  }
});

// ---------- 2. Golden-Fixture Roll Analysis Parity ----------

test("Golden fixtures: analyzeRoll and applyRoll on mixed C-41 + Silver B&W roll", () => {
  const { C } = loadWebModules();
  const tol = GOLDEN.tolerances.stats;

  for (const rc of GOLDEN.rollCases) {
    const items = rc.frames.map((f) => ({
      frameStats: f.stats,
      recipe: { conversionModel: f.conversionModel },
    }));
    const rollFromItems = C.analyzeRoll(items);
    const rollFromStats = C.analyzeRoll(rc.frames.map((f) => f.stats));

    for (const [label, roll] of [["items", rollFromItems], ["stats", rollFromStats]]) {
      assert.equal(roll.frameCount, rc.expectedRoll.frameCount, `${rc.id} (${label}) frameCount`);
      for (const k of ["logBalanceR", "logBalanceB", "baseR", "baseG", "baseB"]) {
        assertClose(roll[k], rc.expectedRoll[k], tol, `${rc.id} (${label}).${k}`);
      }
    }

    for (let i = 0; i < rc.frames.length; i++) {
      const f = rc.frames[i];
      const exp = rc.expectedApplied[i];
      const applied = C.applyRoll(rollFromItems, f.stats);
      assert.equal(Boolean(applied.rollBalanced), exp.rollBalanced, `${rc.id}.${f.id}.rollBalanced`);
      for (const k of ["baseR", "baseG", "baseB", "medianR", "medianG", "medianB"]) {
        assertClose(applied[k], exp[k], tol, `${rc.id}.${f.id}.${k}`);
      }
    }
  }
});

// ---------- 3. Live RGB Histogram White-Border Exclusion ----------

test("UnmaskRenderer.computeHistogram excludes inverted white film-holder perimeter while keeping interior highlights", () => {
  const hw = 160, hh = 120;
  let currentRGBA = new Uint8ClampedArray(hw * hh * 4);

  const mockDocument = {
    createElement(tag) {
      assert.equal(tag, "canvas");
      return {
        width: hw,
        height: hh,
        getContext() {
          return {
            drawImage() {},
            getImageData() {
              return { data: currentRGBA };
            },
          };
        },
      };
    },
  };

  const { C } = loadWebModules({ document: mockDocument });
  const viewportCanvas = { width: hw, height: hh, getContext: () => null };
  const renderer = new C.UnmaskRenderer(viewportCanvas, { forceCPU: true });

  // Case A: Outer 18% perimeter is pure #FFFFFF (inverted black film holder), central 64% is midtone (120,120,120) -> bin 30
  const px0 = Math.floor(hw * 0.18), px1 = Math.ceil(hw * 0.82);
  const py0 = Math.floor(hh * 0.18), py1 = Math.ceil(hh * 0.82);
  for (let y = 0; y < hh; y++) {
    for (let x = 0; x < hw; x++) {
      const i = (y * hw + x) * 4;
      const inInterior = x >= px0 && x < px1 && y >= py0 && y < py1;
      const v = inInterior ? 120 : 255;
      currentRGBA[i] = v; currentRGBA[i + 1] = v; currentRGBA[i + 2] = v; currentRGBA[i + 3] = 255;
    }
  }
  const histBorderOnly = renderer.computeHistogram();
  assert.equal(histBorderOnly.lBins[63], 0, "white film-holder perimeter must NOT spike bin 63");
  assert.equal(histBorderOnly.rBins[63], 0, "white film-holder perimeter must NOT spike R bin 63");
  assertClose(histBorderOnly.lBins[30], 1.0, 1e-6, "interior midtone peak bin 30");

  // Case B: Keep white perimeter, plus add true interior highlights (255,255,255) in central 30%
  for (let y = Math.floor(hh * 0.35); y < Math.floor(hh * 0.65); y++) {
    for (let x = Math.floor(hw * 0.35); x < Math.floor(hw * 0.65); x++) {
      const i = (y * hw + x) * 4;
      currentRGBA[i] = 255; currentRGBA[i + 1] = 255; currentRGBA[i + 2] = 255; currentRGBA[i + 3] = 255;
    }
  }
  const histWithHighlight = renderer.computeHistogram();
  assert.ok(
    histWithHighlight.lBins[63] > 0.15,
    `true interior highlights must be preserved in bin 63 (got ${histWithHighlight.lBins[63]})`
  );
  assertClose(histWithHighlight.lBins[30], 1.0, 1e-6, "interior midtone remains peak");
});

// ---------- 4. TIFF Decoder & Bomb Protection ----------

test("decodeTIFF round-trips 16-bit uncompressed & Deflate TIFFs and rejects dimension/decompression bombs", async () => {
  const { C, E } = loadWebModules();

  // Valid 4x3 16-bit uncompressed TIFF round-trip via encodeTIFF16
  const w = 4, h = 3;
  const rgb16 = new Uint16Array(w * h * 3);
  for (let i = 0; i < rgb16.length; i++) rgb16[i] = (i * 1973) & 0xffff;
  const tiffBlob = E.encodeTIFF16(rgb16, w, h, { filmStock: "Gold 200" });
  const decoded = await C.decodeTIFF(await tiffBlob.arrayBuffer());
  assert.ok(decoded, "valid 16-bit uncompressed TIFF must decode");
  assert.equal(decoded.width, w);
  assert.equal(decoded.height, h);
  assert.equal(decoded.bitDepth, 16);
  for (let p = 0; p < w * h; p++) {
    assertClose(decoded.pixels[p * 4], rgb16[p * 3] / 65535, 1e-5, `tiff16 px ${p} R`);
    assertClose(decoded.pixels[p * 4 + 1], rgb16[p * 3 + 1] / 65535, 1e-5, `tiff16 px ${p} G`);
    assertClose(decoded.pixels[p * 4 + 2], rgb16[p * 3 + 2] / 65535, 1e-5, `tiff16 px ${p} B`);
  }

  // Valid 4x3 16-bit Deflate-compressed TIFF round-trip
  const rawBytes = new Uint8Array(rgb16.buffer.slice(0));
  const deflated = new Uint8Array(zlib.deflateSync(rawBytes));
  const deflateBuf = buildSyntheticTiff({ width: w, height: h, bps: 16, spp: 3, compression: 8, stripBytes: deflated });
  const decodedDeflate = await C.decodeTIFF(deflateBuf);
  assert.ok(decodedDeflate, "valid Deflate 16-bit TIFF must decode");
  assert.equal(decodedDeflate.width, w);
  assert.equal(decodedDeflate.height, h);
  assertClose(decodedDeflate.pixels[0], rgb16[0] / 65535, 1e-5, "deflate px 0 R");

  // Bomb 1: width > MAX_TIFF_DIM (32768)
  const dimBomb = buildSyntheticTiff({ width: 40000, height: 10, bps: 16, spp: 3, compression: 1, stripBytes: new Uint8Array(16) });
  const resDim = await C.decodeTIFF(dimBomb).catch(() => null);
  assert.equal(resDim, null, "TIFF exceeding 32768 width must be rejected");

  // Bomb 2: width * height > MAX_TIFF_PIXELS (120 MP)
  const pxBomb = buildSyntheticTiff({ width: 15000, height: 10000, bps: 16, spp: 3, compression: 1, stripBytes: new Uint8Array(16) });
  const resPx = await C.decodeTIFF(pxBomb).catch(() => null);
  assert.equal(resPx, null, "TIFF exceeding 120 MP total pixels must be rejected");

  // Bomb 3: Deflate decompression bomb (4x4x6 = 96 B expected, 512 KiB deflated zeros)
  const bombPayload = new Uint8Array(zlib.deflateSync(new Uint8Array(512 * 1024)));
  const deflateBomb = buildSyntheticTiff({ width: 4, height: 4, bps: 16, spp: 3, compression: 8, stripBytes: bombPayload });
  const resBomb = await C.decodeTIFF(deflateBomb).catch(() => null);
  assert.equal(resBomb, null, "Deflate decompression bomb exceeding expectedStripBytes + 4096 must be rejected");
});

// ---------- 5. Encoders: CRC32, Streaming CRC32, TIFF16, Unicode EXIF, DateTimeDigitized & ZIP64 ----------

test("encoders.js: crc32 and streaming crc32Update/crc32Finish parity", () => {
  const { E } = loadWebModules();
  const check = new TextEncoder().encode("123456789");
  assert.equal(E.crc32(check), 0xcbf43926, "IEEE CRC-32 test vector");

  assert.equal(typeof E.crc32Update, "function", "crc32Update must be exported");
  assert.equal(typeof E.crc32Finish, "function", "crc32Finish must be exported");

  // Verify streaming CRC across empty + varied chunk sizes on a 65,537-byte buffer
  const big = new Uint8Array(65537);
  for (let i = 0; i < big.length; i++) big[i] = (i * 131 + 17) & 0xff;
  const expected = E.crc32(big);

  let state = 0xffffffff;
  const splits = [0, 1, 7, 13, 4096, 16384, 32768, 65537];
  for (let i = 0; i + 1 < splits.length; i++) {
    state = E.crc32Update(state, big.subarray(splits[i], splits[i + 1]));
  }
  assert.equal(E.crc32Finish(state), expected, "streaming CRC-32 must match one-shot crc32 bit-for-bit");
  assert.equal(E.crc32Finish(E.crc32Update(0xffffffff, new Uint8Array(0))), E.crc32(new Uint8Array(0)), "empty streaming CRC");
});

test("encoders.js: encodeTIFF16 (48bpp + sRGB ICC + ExifIFD) & injectJPEGExif (Unicode UserComment + DateTimeDigitized)", async () => {
  const { E } = loadWebModules();
  const unicodeNotes = "Café — München °C — 東京";
  const scanTs = "2026:12:30 14:22:10";

  // 1. 48bpp 16-bit RGB TIFF with ICC + ExifIFD
  const rgb16 = new Uint16Array([65535, 32768, 0, 12345, 54321, 11111]);
  const tiffBlob = E.encodeTIFF16(rgb16, 2, 1, {
    filmStock: "Kodak Portra 400",
    iso: "400",
    camera: "Nikon FM2n",
    lens: "Nikkor 50mm f/1.4",
    notes: unicodeNotes,
    dateTime: scanTs,
  });
  assert.equal(tiffBlob.type, "image/tiff");
  const tiffBytes = new Uint8Array(await tiffBlob.arrayBuffer());
  const parsedTiff = parseTiffBlock(tiffBytes, 0);

  assert.equal(parsedTiff.ifd0[256], 2, "TIFF width");
  assert.equal(parsedTiff.ifd0[257], 1, "TIFF height");
  assert.deepEqual(parsedTiff.ifd0[258], [16, 16, 16], "TIFF 16-bit per channel");
  assert.equal(parsedTiff.ifd0[277], 3, "TIFF 3 samples per pixel (48bpp)");
  assert.equal(parsedTiff.ifd0[271], "Nikon", "TIFF Make");
  assert.equal(parsedTiff.ifd0[272], "FM2n", "TIFF Model");
  const iccText = new TextDecoder("latin1").decode(parsedTiff.ifd0[34675]);
  assert.ok(iccText.includes("sRGB IEC61966-2.1"), "TIFF must embed sRGB IEC61966-2.1 ICC profile");

  assert.ok(parsedTiff.exif, "TIFF must contain ExifIFD (34665)");
  assert.equal(parsedTiff.exif[34855], 400, "TIFF Exif ISO");
  assert.equal(parsedTiff.exif[36867], undefined, "TIFF scan timestamp must NOT fabricate analog DateTimeOriginal (36867)");
  assert.equal(parsedTiff.exif[36868], scanTs, "TIFF scan timestamp must be written to DateTimeDigitized (36868)");
  const tiffComment = decodeExifUserComment(parsedTiff.exif[37510], parsedTiff.little);
  assert.equal(tiffComment.encoding, "UNICODE");
  assert.equal(tiffComment.text, unicodeNotes);

  // 2. injectJPEGExif on a minimal dateless JPEG
  const minJpeg = new Uint8Array([0xff, 0xd8, 0xff, 0xd9]);
  const outJpeg = await E.injectJPEGExif(minJpeg, {
    filmStock: "Kodak Portra 400",
    iso: "400",
    camera: "Leica M6",
    lens: "Summicron 35mm",
    notes: unicodeNotes,
    dateTime: scanTs,
  });
  const jBytes = new Uint8Array(await outJpeg.arrayBuffer());
  assert.equal(jBytes[0], 0xff);
  assert.equal(jBytes[1], 0xd8);
  assert.equal(jBytes[2], 0xff);
  assert.equal(jBytes[3], 0xe1); // APP1
  const parsedJpeg = parseTiffBlock(jBytes, 12);
  assert.ok(parsedJpeg.ifd0[270].includes("Cafe - Munchen degC"), `ASCII ImageDescription transliteration: ${parsedJpeg.ifd0[270]}`);
  assert.equal(parsedJpeg.exif[36867], undefined, "JPEG scan timestamp must NOT fabricate DateTimeOriginal (36867)");
  assert.equal(parsedJpeg.exif[36868], scanTs, "JPEG scan timestamp must write DateTimeDigitized (36868)");
  const jpegComment = decodeExifUserComment(parsedJpeg.exif[37510], parsedJpeg.little);
  assert.equal(jpegComment.encoding, "UNICODE");
  assert.equal(jpegComment.text, unicodeNotes);

  // 3. injectJPEGExif preserves an existing analog DateTimeOriginal on non-RAW JPEGs while updating DateTimeDigitized
  const analogShot = "2024:06:15 14:30:00";
  const jpegWithOrig = await E.injectJPEGExif(minJpeg, { dateTimeOriginal: analogShot });
  const reinjected = await E.injectJPEGExif(jpegWithOrig, {
    filmStock: "Ilford HP5",
    dateTime: scanTs,
  });
  const reBytes = new Uint8Array(await reinjected.arrayBuffer());
  const parsedRe = parseTiffBlock(reBytes, 12);
  assert.equal(parsedRe.exif[36867], analogShot, "existing JPEG DateTimeOriginal must be preserved");
  assert.equal(parsedRe.exif[36868], scanTs, "new scan timestamp must populate DateTimeDigitized");
});

test("encoders.js: buildStoreZip multi-file, ZIP64 >4 GiB headers, and explicit throw on missing Blob crc", async () => {
  const { E } = loadWebModules();
  const enc = new TextEncoder();

  // 1. Standard multi-file archive with Blob entry + Uint8Array entry + duplicate name
  const d1 = enc.encode("hello unmask roll 1");
  const d2 = enc.encode("frame two payload");
  const zipBlob = E.buildStoreZip([
    { name: "frame.txt", blob: new Blob([d1]), size: d1.byteLength, crc: E.crc32(d1) },
    { name: "frame.txt", data: d2 },
  ]);
  assert.ok(zipBlob instanceof Blob);
  assert.equal(zipBlob.type, "application/zip");
  const zb = new Uint8Array(await zipBlob.arrayBuffer());
  const zdv = new DataView(zb.buffer);
  assert.equal(zdv.getUint32(0, true), 0x04034b50, "LFH signature");
  assert.equal(zdv.getUint32(14, true), E.crc32(d1), "entry 1 CRC32");
  // EOCD at end (22 bytes)
  const eocdOff = zb.byteLength - 22;
  assert.equal(zdv.getUint32(eocdOff, true), 0x06054b50, "EOCD signature");
  assert.equal(zdv.getUint16(eocdOff + 8, true), 2, "2 entries in archive");
  const zipText = new TextDecoder("utf-8", { fatal: false }).decode(zb);
  assert.ok(zipText.includes("frame.txt") && zipText.includes("frame_2.txt"), "duplicate filenames disambiguated");

  // 2. ZIP64 >4 GiB size + >4 GiB offset headers (fast synthetic check using declared size)
  const hugeSize = 4_500_000_000;
  const tailBytes = enc.encode("tail-after-4gib");
  const zip64Blob = E.buildStoreZip([
    { name: "huge.tif", blob: new Uint8Array(0), size: hugeSize, crc: 0x12345678 },
    { name: "tail.txt", blob: new Blob([tailBytes]), size: tailBytes.byteLength, crc: E.crc32(tailBytes) },
  ]);
  const z64 = new Uint8Array(await zip64Blob.arrayBuffer());
  const z64dv = new DataView(z64.buffer);
  // First LFH must request version 45 and 0xFFFFFFFF size sentinel + 20-byte 0x0001 extra
  assert.equal(z64dv.getUint32(0, true), 0x04034b50, "ZIP64 LFH signature");
  assert.equal(z64dv.getUint16(4, true), 45, "ZIP64 LFH versionNeeded === 45");
  assert.equal(z64dv.getUint32(18, true), 0xffffffff, "ZIP64 LFH compSize sentinel");
  assert.equal(z64dv.getUint32(22, true), 0xffffffff, "ZIP64 LFH uncompSize sentinel");
  assert.equal(z64dv.getUint16(28, true), 20, "ZIP64 LFH extra field length === 20");
  const extraPos = 30 + "huge.tif".length;
  assert.equal(z64dv.getUint16(extraPos, true), 0x0001, "ZIP64 extra header ID 0x0001");
  // End layout: ZIP64 EOCD (56) + ZIP64 Locator (20) + EOCD (22) = 98 bytes from end
  const z64EocdPos = z64.byteLength - 98;
  const z64LocPos = z64.byteLength - 42;
  const stdEocdPos = z64.byteLength - 22;
  assert.equal(z64dv.getUint32(z64EocdPos, true), 0x06064b50, "ZIP64 EOCD signature");
  assert.equal(z64dv.getUint16(z64EocdPos + 12, true), 45, "ZIP64 EOCD versionMadeBy 45");
  assert.equal(z64dv.getUint32(z64LocPos, true), 0x07064b50, "ZIP64 EOCD Locator signature");
  assert.equal(z64dv.getUint32(z64LocPos + 16, true), 1, "ZIP64 Locator totalDisks === 1");
  assert.equal(z64dv.getUint32(stdEocdPos, true), 0x06054b50, "Standard EOCD signature");
  assert.equal(z64dv.getUint32(stdEocdPos + 16, true), 0xffffffff, "Standard EOCD cdOffset sentinel for >4 GiB");

  // 3. Explicit throw when a Blob entry omits a finite numeric crc
  assert.throws(
    () => E.buildStoreZip([{ name: "missing-crc.tif", blob: new Blob([d1]), size: d1.byteLength }]),
    /crc/i,
    "buildStoreZip must throw an explicit Error when a Blob entry omits finite numeric crc"
  );
  assert.throws(
    () => E.buildStoreZip([{ name: "nan-crc.tif", blob: new Blob([d1]), size: d1.byteLength, crc: NaN }]),
    /crc/i,
    "buildStoreZip must throw when crc is NaN"
  );
});

// ---------- 6. Non-Destructive Crop Helpers & Cropped CPU/16-Bit Rendering ----------

test("converter.js: normalizeCrop, getCroppedDimensions & cropped renderPixelsCPUCore across rotations and flips", () => {
  const { C } = loadWebModules();

  // normalizeCrop edge cases
  assert.equal(C.normalizeCrop(null), null);
  assert.equal(C.normalizeCrop(undefined), null);
  assert.equal(C.normalizeCrop({ x: 0, y: 0, w: 1, h: 1 }), null, "full-frame crop normalizes to null");
  assert.equal(C.normalizeCrop({ x: 0.0005, y: 0.0005, w: 0.9995, h: 0.9995 }), null, "near-full crop normalizes to null");
  assert.equal(C.normalizeCrop({ x: NaN, y: 0, w: 0.5, h: 0.5 }), null, "NaN crop returns null");

  const clamped = C.normalizeCrop({ x: -0.2, y: 0.98, w: 0.01, h: 0.5 });
  assert.ok(clamped, "clamped crop returns object");
  assert.ok(clamped.x >= 0 && clamped.y >= 0, "x/y non-negative");
  assert.ok(clamped.w >= 0.05 && clamped.h >= 0.05, "w/h >= 0.05");
  assert.ok(clamped.x + clamped.w <= 1.0 + 1e-9 && clamped.y + clamped.h <= 1.0 + 1e-9, "crop stays within [0,1]");

  const crop = C.normalizeCrop({ x: 0.1, y: 0.1, w: 0.8, h: 0.8 });
  assert.deepEqual({ ...crop }, { x: 0.1, y: 0.1, w: 0.8, h: 0.8 });

  // getCroppedDimensions (rotation, scale, crop, ignoreCrop)
  assert.deepEqual(
    { ...C.getCroppedDimensions(6000, 4000, { rotationQuarterTurns: 0, crop: null }, 1.0) },
    { width: 6000, height: 4000, fullWidth: 6000, fullHeight: 4000 }
  );
  assert.deepEqual(
    { ...C.getCroppedDimensions(6000, 4000, { rotationQuarterTurns: 1, crop }, 0.5) },
    { width: 1600, height: 2400, fullWidth: 2000, fullHeight: 3000 }
  );
  assert.deepEqual(
    { ...C.getCroppedDimensions(6000, 4000, { rotationQuarterTurns: 1, crop }, 0.5, { ignoreCrop: true }) },
    { width: 2000, height: 3000, fullWidth: 2000, fullHeight: 3000 }
  );

  // Cropped renderPixelsCPUCore & renderToRGBA16 parity across all 4 rotations x flipHorizontal
  const fc = GOLDEN.frameCases.find((c) => c.id === "standard_c41");
  const w = fc.width, h = fc.height;
  const pixels = expandPalettePixels(w, h, fc.palette, fc.indices);
  const stats = C.analyzeFrame(pixels, w, h);

  for (const turns of [0, 1, 2, 3]) {
    for (const flipHorizontal of [false, true]) {
      const fullRecipe = Object.assign(C.defaultRecipe(), {
        rotationQuarterTurns: turns,
        flipHorizontal,
        crop: null,
      });
      const cropRecipe = Object.assign(C.defaultRecipe(), {
        rotationQuarterTurns: turns,
        flipHorizontal,
        crop: { x: 0.1, y: 0.1, w: 0.8, h: 0.8 },
      });

      const uFull = C.buildUniforms(fullRecipe, stats);
      const uCrop = C.buildUniforms(cropRecipe, stats);
      const uIgnored = C.buildUniforms(cropRecipe, stats, { ignoreCrop: true });
      assert.deepEqual([...uIgnored.cropRect], [0, 0, 1, 1], "ignoreCrop must reset cropRect to full frame");

      const rotW = (turns % 2 === 1) ? h : w;
      const rotH = (turns % 2 === 1) ? w : h;
      const expDims = C.getCroppedDimensions(w, h, cropRecipe, 1.0);
      assert.equal(expDims.fullWidth, rotW);
      assert.equal(expDims.fullHeight, rotH);

      const fullOut = new Uint8ClampedArray(rotW * rotH * 4);
      C.renderPixelsCPUCore(pixels, w, h, uFull, fullOut, 255, 4);

      const cropOut = new Uint8ClampedArray(expDims.width * expDims.height * 4);
      C.renderPixelsCPUCore(pixels, w, h, uCrop, cropOut, 255, 4);

      const crop16 = C.renderToRGBA16(pixels, w, h, cropRecipe, stats, { forceCPU: true, channels: 3 });
      assert.equal(crop16.width, expDims.width, `rot=${turns} flip=${flipHorizontal} 16-bit crop width`);
      assert.equal(crop16.height, expDims.height, `rot=${turns} flip=${flipHorizontal} 16-bit crop height`);

      const cx = Math.fround(0.1), cy = Math.fround(0.1), cw = Math.fround(0.8), ch = Math.fround(0.8);
      for (let gy = 0; gy < expDims.height; gy++) {
        const fullY = Math.min(rotH - 1, Math.max(0, Math.floor(Math.fround(Math.fround(cy + Math.fround(Math.fround((gy + 0.5) / expDims.height) * ch)) * rotH))));
        for (let gx = 0; gx < expDims.width; gx++) {
          const fullX = Math.min(rotW - 1, Math.max(0, Math.floor(Math.fround(Math.fround(cx + Math.fround(Math.fround((gx + 0.5) / expDims.width) * cw)) * rotW))));
          const ci = (gy * expDims.width + gx) * 4;
          const fi = (fullY * rotW + fullX) * 4;
          const ci16 = (gy * expDims.width + gx) * 3;
          for (let k = 0; k < 3; k++) {
            assert.equal(cropOut[ci + k], fullOut[fi + k], `rot=${turns} flip=${flipHorizontal} (${gx},${gy}) ch${k}`);
            assertClose(Math.round(crop16.data[ci16 + k] / 257), fullOut[fi + k], 1, `rot=${turns} flip=${flipHorizontal} u16 (${gx},${gy}) ch${k}`);
          }
        }
      }
    }
  }
});

// ---------- 7. Cross-File Version Lockstep (v0.3.6) & Zero-Em-Dash Editorial Check ----------

test("Version lockstep: sw.js, index.html, 404.html, app-state.js, JSON-LD, build_app.sh, and sample-barbican.jpg all match 0.3.6", () => {
  const EXPECTED_VERSION = "0.3.6";

  assert.ok(
    fs.existsSync(path.join(WEBSITE, "assets", "sample-barbican.jpg")),
    "website/assets/sample-barbican.jpg must exist"
  );

  // 1. website/sw.js
  const swSrc = fs.readFileSync(path.join(WEBSITE, "sw.js"), "utf8");
  const swVerMatch = swSrc.match(/const\s+APP_VERSION\s*=\s*"([^"]+)"/);
  assert.ok(swVerMatch, "sw.js must define APP_VERSION");
  assert.equal(swVerMatch[1], EXPECTED_VERSION, "sw.js APP_VERSION");
  assert.ok(!/["']\/index\.html["']/.test(swSrc), "sw.js SHELL_URLS must not pre-cache /index.html (avoids 307 offline nav failure)");

  const wasmCacheMatch = swSrc.match(/const\s+WASM_CACHE\s*=\s*"([^"]+)"/);
  assert.ok(wasmCacheMatch, "sw.js must define decoupled string WASM_CACHE");
  assert.equal(wasmCacheMatch[1], "unmask-wasm-libraw-0.22.1", "sw.js WASM_CACHE must be decoupled from APP_VERSION");

  // 2. website/index.html (?v= query strings & JSON-LD softwareVersion) + sw.js SHELL_URLS
  const indexHtml = fs.readFileSync(path.join(WEBSITE, "index.html"), "utf8");
  const expectedVersionedAssets = [
    "styles.css",
    "converter.js",
    "encoders.js",
    "raw-decoder.js",
    "app-state.js",
    "app-viewport.js",
    "app-export.js",
    "app.js",
  ];
  for (const asset of expectedVersionedAssets) {
    const re = new RegExp(`${asset.replace(".", "\\.")}\\?v=([^"'\\s>]+)`);
    const m = indexHtml.match(re);
    assert.ok(m, `index.html must reference ${asset}?v=${EXPECTED_VERSION}`);
    assert.equal(m[1], EXPECTED_VERSION, `index.html ${asset} query version`);
    assert.ok(swSrc.includes(`/${asset}?v=\${APP_VERSION}`), `sw.js SHELL_URLS must include /${asset}?v=\${APP_VERSION}`);
  }
  const allIndexQ = [...indexHtml.matchAll(/\?v=([^"'\s>]+)/g)].map((m) => m[1]);
  assert.ok(allIndexQ.length >= expectedVersionedAssets.length);
  for (const v of allIndexQ) {
    assert.equal(v, EXPECTED_VERSION, `unexpected ?v=${v} in index.html`);
  }

  const ldMatch = indexHtml.match(/<script\s+type="application\/ld\+json">([\s\S]*?)<\/script>/);
  assert.ok(ldMatch, "index.html must include JSON-LD block");
  const ld = JSON.parse(ldMatch[1]);
  assert.equal(ld.softwareVersion, EXPECTED_VERSION, "index.html JSON-LD softwareVersion");

  // 3. website/404.html & website/app-state.js SAMPLE_URL
  const html404 = fs.readFileSync(path.join(WEBSITE, "404.html"), "utf8");
  const m404 = html404.match(/\/styles\.css\?v=([^"'\s>]+)/);
  assert.ok(m404, "404.html must reference /styles.css?v=...");
  assert.equal(m404[1], EXPECTED_VERSION, "404.html styles.css query version");

  const appStateJs = fs.readFileSync(path.join(WEBSITE, "app-state.js"), "utf8");
  const mSample = appStateJs.match(/sample-barbican\.jpg\?v=([^"'\s>]+)/);
  assert.ok(mSample, "app-state.js must reference sample-barbican.jpg?v=...");
  assert.equal(mSample[1], EXPECTED_VERSION, "app-state.js sample-barbican.jpg query version");

  // 4. Direction B hardware hygiene: zero newsreader references & zero 999px curved pills
  const stylesCss = fs.readFileSync(path.join(WEBSITE, "styles.css"), "utf8");
  assert.ok(!/999px/i.test(stylesCss), "styles.css must contain zero 999px curved pill radii");
  for (const [name, txt] of [["styles.css", stylesCss], ["sw.js", swSrc], ["index.html", indexHtml], ["404.html", html404]]) {
    assert.ok(!/newsreader/i.test(txt), `${name} must contain zero Newsreader references`);
  }
  assert.ok(!fs.existsSync(path.join(WEBSITE, "assets", "fonts", "newsreader-400-latin.woff2")), "newsreader-400-latin.woff2 must be removed");
  assert.ok(!fs.existsSync(path.join(WEBSITE, "assets", "fonts", "newsreader-500-latin.woff2")), "newsreader-500-latin.woff2 must be removed");

  // 5. build_app.sh CFBundleShortVersionString
  const buildSh = fs.readFileSync(path.join(ROOT, "build_app.sh"), "utf8");
  const plistMatch = buildSh.match(
    /<key>CFBundleShortVersionString<\/key>\s*<string>([^<]+)<\/string>/
  );
  assert.ok(plistMatch, "build_app.sh must set CFBundleShortVersionString");
  assert.equal(plistMatch[1], EXPECTED_VERSION, "build_app.sh CFBundleShortVersionString");
});

// Strip JS comments while preserving single/double/template string literals for UI string checks
function extractJsStringLiterals(src) {
  const literals = [];
  let i = 0;
  const n = src.length;
  while (i < n) {
    const ch = src[i];
    if (ch === "/" && src[i + 1] === "/") {
      i += 2;
      while (i < n && src[i] !== "\n") i++;
    } else if (ch === "/" && src[i + 1] === "*") {
      i += 2;
      while (i + 1 < n && !(src[i] === "*" && src[i + 1] === "/")) i++;
      i += 2;
    } else if (ch === "'" || ch === '"' || ch === "`") {
      const quote = ch;
      const start = i;
      i++;
      while (i < n) {
        if (src[i] === "\\") {
          i += 2;
          continue;
        }
        if (src[i] === quote) {
          i++;
          break;
        }
        i++;
      }
      literals.push(src.slice(start, i));
    } else {
      i++;
    }
  }
  return literals;
}

test("Editorial copy hygiene: zero em dashes in index.html, 404.html, styles.css, app*.js, and README.md", () => {
  const emDashRe = /\u2014|&mdash;|&#8212;|&#x2014;/i;

  const targets = [
    ["website/index.html", path.join(WEBSITE, "index.html")],
    ["website/404.html", path.join(WEBSITE, "404.html")],
    ["website/styles.css", path.join(WEBSITE, "styles.css")],
    ["website/app-state.js", path.join(WEBSITE, "app-state.js")],
    ["website/app-viewport.js", path.join(WEBSITE, "app-viewport.js")],
    ["website/app-export.js", path.join(WEBSITE, "app-export.js")],
    ["website/app.js", path.join(WEBSITE, "app.js")],
    ["README.md", path.join(ROOT, "README.md")],
  ];

  for (const [label, fullPath] of targets) {
    const content = fs.readFileSync(fullPath, "utf8");
    const match = content.match(emDashRe);
    assert.equal(
      match ? match[0] : null,
      null,
      `${label} must contain zero em dashes (found "${match && match[0]}" at index ${match && match.index})`
    );
  }

  let totalLiterals = 0;
  for (const appFile of ["app-state.js", "app-viewport.js", "app-export.js", "app.js"]) {
    const src = fs.readFileSync(path.join(WEBSITE, appFile), "utf8");
    const strings = extractJsStringLiterals(src);
    totalLiterals += strings.length;
    for (const lit of strings) {
      const match = lit.match(emDashRe);
      assert.equal(
        match ? match[0] : null,
        null,
        `website/${appFile} UI string must contain zero em dashes (found in ${lit.slice(0, 80)})`
      );
    }
  }
  assert.ok(totalLiterals > 50, "expected to scan app*.js string literals");
});

// Recursively collect text files for clean-room hygiene scanning
function collectTextFiles(entryPath, out) {
  if (!fs.existsSync(entryPath)) return;
  const st = fs.statSync(entryPath);
  if (st.isFile()) {
    out.push(entryPath);
    return;
  }
  if (!st.isDirectory()) return;
  const skipDirs = new Set([".cloudflare", ".git", ".build", "node_modules", "Unmask.app"]);
  const binaryExts = new Set([".png", ".jpg", ".jpeg", ".webp", ".woff2", ".wasm", ".icns", ".dmg", ".zip", ".tif", ".tiff", ".nef"]);
  for (const ent of fs.readdirSync(entryPath, { withFileTypes: true })) {
    if (skipDirs.has(ent.name)) continue;
    const full = path.join(entryPath, ent.name);
    if (ent.isDirectory()) {
      collectTextFiles(full, out);
    } else if (ent.isFile()) {
      const ext = path.extname(ent.name).toLowerCase();
      if (binaryExts.has(ext)) continue;
      if (full.endsWith(path.join("wasm", "THIRD_PARTY_LICENSES.txt"))) continue;
      out.push(full);
    }
  }
}

test("Clean-room hygiene: zero legacy external-converter identifiers across repo", () => {
  const forbiddenTerms = [
    ["raw", "therapee"].join(""),
    ["rt", "Norm"].join(""),
    ["rt", "Samples"].join(""),
    ["rt", "Tone"].join(""),
    ["rt", "Exps"].join(""),
    ["rt", "Curve"].join(""),
    ["DCT", "_Spline"].join(""),
    ["Ref", "Input"].join(""),
    ["Ref", "Output"].join(""),
    ["nega", "doctor"].join(""),
    ["dark", "table"].join(""),
  ];
  const forbiddenRe = new RegExp(forbiddenTerms.join("|"), "i");

  const scanRoots = [
    path.join(ROOT, "Sources"),
    WEBSITE,
    path.join(ROOT, "tests"),
    path.join(ROOT, ".github"),
    path.join(ROOT, "README.md"),
    path.join(ROOT, "build_app.sh"),
  ];
  const files = [];
  for (const root of scanRoots) collectTextFiles(root, files);
  assert.ok(files.length >= 20, `expected to scan >= 20 repo text files, scanned ${files.length}`);

  const hits = [];
  for (const filePath of files) {
    const rel = path.relative(ROOT, filePath);
    const lines = fs.readFileSync(filePath, "utf8").split(/\r?\n/);
    for (let idx = 0; idx < lines.length; idx++) {
      const m = lines[idx].match(forbiddenRe);
      if (m) hits.push(`${rel}:${idx + 1} (${m[0]})`);
    }
  }
  assert.deepEqual(hits, [], `Unexpected legacy external-converter references:\n${hits.join("\n")}`);
});

test("Export & geometry regressions: ISO 400/27deg parsing, $ template safety, Flip+Rotate crop parity & orientation-aware Apply to Roll", async () => {
  const { C, E } = loadWebModules();

  // 1. ISO notation parsing ("400/27°" and "400 pushed 1600" must extract 400, not 40027 or undefined)
  const rgb16 = new Uint16Array([32768, 32768, 32768]);
  for (const isoInput of ["400/27°", "400 pushed 1600", "ISO 400"]) {
    const tiffBlob = E.encodeTIFF16(rgb16, 1, 1, { filmStock: "Ilford HP5", iso: isoInput });
    const parsed = parseTiffBlock(new Uint8Array(await tiffBlob.arrayBuffer()), 0);
    assert.equal(parsed.exif[34855], 400, `EXIF ISO for "${isoInput}" must parse as 400`);
  }

  // 2. $ filename template safety in website/app-state.js (callback replacers prevent $&, $', $$ corruption)
  const appStateSrc = fs.readFileSync(path.join(WEBSITE, "app-state.js"), "utf8");
  assert.ok(
    appStateSrc.includes(".replace(/\\{name\\}/gi, () => stem)") &&
      appStateSrc.includes(".replace(/\\{stock\\}/gi, () => stock)"),
    "app-state.js formatExportFilename must use callback replacers to protect $ characters"
  );
  const copyKeysMatch = appStateSrc.match(/const COPYABLE_ADJUSTMENT_KEYS = \[([\s\S]*?)\];/);
  assert.ok(copyKeysMatch && !/["']crop["']/.test(copyKeysMatch[1]), "COPYABLE_ADJUSTMENT_KEYS must exclude crop");

  // Verify callback replacement preserves literal $ patterns without substitution
  const applyTemplate = (tpl, stem, stock, num, date) =>
    tpl
      .replace(/\{name\}/gi, () => stem)
      .replace(/\{n\}/gi, () => num)
      .replace(/\{stock\}/gi, () => stock)
      .replace(/\{date\}/gi, () => date);
  assert.equal(applyTemplate("{name}_Unmask", "Trip$'s", "", "01", "2027-01-01"), "Trip$'s_Unmask");
  assert.equal(applyTemplate("{name}_{stock}", "A$&B", "Portra$$400", "01", "2027-01-01"), "A$&B_Portra$$400");

  // 3. Flip + Rotate crop parity across all 8 D4 orientations (CW & CCW)
  const flipCropH = (c) => ({ x: 1 - c.x - c.w, y: c.y, w: c.w, h: c.h });
  const rotCrop = (c, d) => {
    const k = ((d % 4) + 4) % 4;
    if (k === 1) return { x: 1 - c.y - c.h, y: c.x, w: c.h, h: c.w };
    if (k === 3) return { x: c.y, y: 1 - c.x - c.w, w: c.h, h: c.w };
    if (k === 2) return { x: 1 - c.x - c.w, y: 1 - c.y - c.h, w: c.w, h: c.h };
    return { ...c };
  };
  const mapCropBetween = (crop, srcR, dstR) => {
    let c = { ...crop };
    const sf = Boolean(srcR.flipHorizontal);
    const df = Boolean(dstR.flipHorizontal);
    const st = ((srcR.rotationQuarterTurns % 4) + 4) % 4;
    const dt = ((dstR.rotationQuarterTurns % 4) + 4) % 4;
    if (sf) c = flipCropH(c);
    if (st) c = rotCrop(c, -st);
    if (dt) c = rotCrop(c, dt);
    if (df) c = flipCropH(c);
    return c;
  };

  const cropA = { x: 0.12, y: 0.22, w: 0.31, h: 0.43 };
  for (const flipHorizontal of [false, true]) {
    for (let turns = 0; turns < 4; turns++) {
      for (const delta of [1, -1]) {
        const before = { rotationQuarterTurns: turns, flipHorizontal, crop: cropA };
        const effectiveDelta = flipHorizontal ? -delta : delta;
        const after = {
          rotationQuarterTurns: (((turns + effectiveDelta) % 4) + 4) % 4,
          flipHorizontal,
          crop: rotCrop(cropA, delta),
        };
        // Center of crop must map to the exact same source coordinate before and after rotating
        const sBefore = C.sourceCoordinates(0.5, 0.5, before);
        const sAfter = C.sourceCoordinates(0.5, 0.5, after);
        assertClose(sAfter.u, sBefore.u, 1e-6, `flip=${flipHorizontal} t=${turns} d=${delta} center u`);
        assertClose(sAfter.v, sBefore.v, 1e-6, `flip=${flipHorizontal} t=${turns} d=${delta} center v`);
      }
    }
  }

  // 4. Orientation-aware Apply to Roll across all 64 (src -> dst) orientation pairs
  for (const sf of [false, true]) {
    for (let st = 0; st < 4; st++) {
      const srcR = { flipHorizontal: sf, rotationQuarterTurns: st, crop: cropA };
      const sSrc = C.sourceCoordinates(0.5, 0.5, srcR);
      for (const df of [false, true]) {
        for (let dt = 0; dt < 4; dt++) {
          const dstCrop = mapCropBetween(cropA, srcR, { flipHorizontal: df, rotationQuarterTurns: dt });
          const dstR = { flipHorizontal: df, rotationQuarterTurns: dt, crop: dstCrop };
          const sDst = C.sourceCoordinates(0.5, 0.5, dstR);
          assertClose(sDst.u, sSrc.u, 1e-6, `applyRoll (${sf},${st})->(${df},${dt}) center u`);
          assertClose(sDst.v, sSrc.v, 1e-6, `applyRoll (${sf},${st})->(${df},${dt}) center v`);
        }
      }
    }
  }
});

test("Pick Neutral solver: neutralizes cyan cast, rejects dark/bright/B&W, and sampleSourcePatchMedian ignores dust outliers", () => {
  const { C } = loadWebModules();
  assert.equal(typeof C.solveNeutralWhiteBalance, "function", "solveNeutralWhiteBalance must be exported");
  assert.equal(typeof C.sampleSourcePatchMedian, "function", "sampleSourcePatchMedian must be exported");

  // 1. sampleSourcePatchMedian ignores a single bright dust pixel in a 9x9 patch
  const pw = 16, ph = 16;
  const patchPixels = new Float32Array(pw * ph * 4);
  for (let i = 0; i < pw * ph; i++) {
    patchPixels[i * 4] = 0.5;
    patchPixels[i * 4 + 1] = 0.3;
    patchPixels[i * 4 + 2] = 0.2;
    patchPixels[i * 4 + 3] = 1.0;
  }
  const centerIdx = (8 * pw + 8) * 4;
  patchPixels[centerIdx] = 1.0;
  patchPixels[centerIdx + 1] = 1.0;
  patchPixels[centerIdx + 2] = 1.0;
  const med = C.sampleSourcePatchMedian(patchPixels, pw, ph, 0.5, 0.5, 4);
  assertClose(med[0], C.srgbToLin(0.5), 1e-5, "median R ignores dust spike");
  assertClose(med[1], C.srgbToLin(0.3), 1e-5, "median G ignores dust spike");
  assertClose(med[2], C.srgbToLin(0.2), 1e-5, "median B ignores dust spike");

  // 2. Typical C-41 frame stats with a cyan-cast positive spot (higher negative R transmittance => lower positive R)
  const stats = {
    baseR: 0.72, baseG: 0.32, baseB: 0.12,
    medR: 0.28, medG: 0.11, medB: 0.04,
    spanR: 1.5, spanG: 1.4, spanB: 1.3,
    isMonochromeNegative: false,
    redUnclippedRatio: 1.0,
  };
  const baseRecipe = C.defaultRecipe();
  // Negative sample with higher R density ratio -> cyan-tinted positive
  const cyanNegSample = [0.22, 0.062, 0.022];
  const solved = C.solveNeutralWhiteBalance(cyanNegSample, stats, baseRecipe);
  assert.equal(solved.ok, true, "valid midtone neutral click must succeed");
  assert.ok(Number.isInteger(solved.temperature) && solved.temperature >= -100 && solved.temperature <= 100);
  assert.ok(Number.isInteger(solved.tint) && solved.tint >= -100 && solved.tint <= 100);
  const spread = (rgb) => Math.max(...rgb) - Math.min(...rgb);
  const beforeSpread = spread(solved.beforeRgb);
  const afterSpread = spread(solved.afterRgb);
  assert.ok(beforeSpread > 0.08, `expected noticeable initial cyan cast (got ${beforeSpread})`);
  assert.ok(afterSpread < beforeSpread * 0.25, `expected strong neutralization (${beforeSpread} -> ${afterSpread})`);

  // 3. Rejections: B&W mode, dead black (too-dark), blown white (too-bright)
  const bwRecipe = Object.assign(C.defaultRecipe(), { conversionModel: 2 });
  assert.deepEqual(C.solveNeutralWhiteBalance(cyanNegSample, stats, bwRecipe).reason, "bw-mode");

  // Near film-base clear negative -> renders dead dark in positive (< 0.04)
  const darkRes = C.solveNeutralWhiteBalance([0.95, 0.45, 0.18], stats, baseRecipe);
  assert.equal(darkRes.ok, false);
  assert.equal(darkRes.reason, "too-dark");

  // Very dense negative -> renders blown bright in positive (> 0.96)
  const brightRes = C.solveNeutralWhiteBalance([0.005, 0.002, 0.0005], stats, baseRecipe);
  assert.equal(brightRes.ok, false);
  assert.equal(brightRes.reason, "too-bright");
});
