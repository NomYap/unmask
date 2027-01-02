/* Unmask In-Browser Conversion Engine (100% Client-Side, Zero Network Calls)
   Exact JavaScript + WebGL2 port of Unmask's Rec.2020 film-negative engine
   (Sources/Unmask/Engine/RollAnalyzer.swift + MetalFilmProcessor.swift). */

(function (global) {
  "use strict";

  const EXP_R = 2.04;
  const EXP_G = 1.50;
  const EXP_B = 1.29;
  const TONE_CURVE1_WHITE = 0.8854460194;

  // ---------- Exact sRGB / Rec.2020 / Spline Math (matches RollAnalyzer.swift & MetalFilmProcessor.swift) ----------

  function srgbToLin(c) {
    if (!Number.isFinite(c)) return 0.0;
    const a = Math.min(Math.abs(c), 1e4);
    const v = a <= 0.04045 ? (a / 12.92) : Math.pow((a + 0.055) / 1.055, 2.4);
    return c < 0 ? -v : v;
  }

  function linToSrgb(c) {
    if (!Number.isFinite(c)) return 0.0;
    const x = c < 0 ? 0 : (c > 1 ? 1 : c);
    return x <= 0.0031308 ? (12.92 * x) : (1.055 * Math.pow(x, 1.0 / 2.4) - 0.055);
  }

  function linToSrgbOpen(c) {
    if (!Number.isFinite(c) || c <= 0.0) return 0.0;
    return c <= 0.0031308 ? (12.92 * c) : (1.055 * Math.pow(c, 1.0 / 2.4) - 0.055);
  }

  function softSubtractScalar(x, d, e) {
    if (d <= 1e-6) return x > 0.0 ? x : 0.0;
    const u = x - d;
    return 0.5 * (u + Math.sqrt(u * u + e * e));
  }

  function softShoulderScalar(v, knee, ceiling) {
    if (v <= knee) return v;
    const over = v - knee;
    const head = ceiling - knee;
    return knee + head * (over / (over + head));
  }

  function linToExtendedSrgb(c) {
    if (!Number.isFinite(c)) return 0.0;
    const a = Math.abs(c);
    const v = a <= 0.0031308 ? (12.92 * a) : (1.055 * Math.pow(a, 1.0 / 2.4) - 0.055);
    return c < 0 ? -v : v;
  }

  function srgbLinToRec2020(r, g, b) {
    return [
      0.6274040 * r + 0.3292820 * g + 0.0433136 * b,
      0.0690970 * r + 0.9195400 * g + 0.0113612 * b,
      0.0163916 * r + 0.0880132 * g + 0.8955950 * b,
    ];
  }

  function rec2020ToSrgbLin(r, g, b) {
    return [
       1.6604910 * r - 0.5876411 * g - 0.0728499 * b,
      -0.1245505 * r + 1.1328999 * g - 0.0083494 * b,
      -0.0181508 * r - 0.1005789 * g + 1.1187297 * b,
    ];
  }

  function printToneSpline(t) {
    const x = t < 0 ? 0 : (t > 1 ? 1 : t);
    let x0, x1, y0, y1, m0, m1;
    if (x <= 0.0397505754) {
      x0 = 0.0;          x1 = 0.0397505754;
      y0 = 0.0;          y1 = 0.0201717714;
      m0 = 0.0;          m1 = 6.2215828455;
    } else if (x <= 0.5466974543) {
      x0 = 0.0397505754; x1 = 0.5466974543;
      y0 = 0.0201717714; y1 = 0.6941997473;
      m0 = 6.2215828455; m1 = -3.6885610019;
    } else {
      x0 = 0.5466974543; x1 = 1.0;
      y0 = 0.6941997473; y1 = 1.0;
      m0 = -3.6885610019; m1 = 0.0;
    }
    const h = x1 - x0;
    const a = (x1 - x) / h;
    const b = (x - x0) / h;
    const val = a * y0 + b * y1 + ((a * a * a - a) * m0 + (b * b * b - b) * m1) * (h * h / 6.0);
    return val < 0 ? 0 : (val > 1 ? 1 : val);
  }

  function percentile(arr, p) {
    if (!arr || arr.length === 0) return 0.5;
    const s = Float32Array.from(arr);
    s.sort();
    const clampedP = Math.min(Math.max(p / 100.0, 0.0), 1.0);
    const idx = clampedP * (s.length - 1);
    const lo = Math.floor(idx);
    const hi = Math.ceil(idx);
    if (lo === hi) return s[lo];
    const w = idx - lo;
    return s[lo] * (1.0 - w) + s[hi] * w;
  }

  // ---------- Frame Analysis (Exact port of RollAnalyzer.analyzeFrame) ----------

  function analyzeFrame(pixelsSRGBA, width, height, options) {
    const stats = {
      baseR: 1.0, baseG: 0.913, baseB: 0.503,
      medianR: 0.30, medianG: 0.13, medianB: 0.045,
      spanR: 0.20, spanG: 1.35, spanB: 1.80,
      redUnclippedRatio: 1.0,
    };
    if (width < 1 || height < 1 || pixelsSRGBA.length < width * height * 4) return stats;

    const linearInput = Boolean(options && !Array.isArray(options) && options.linearInput);
    const toLin = linearInput
      ? (c) => (Number.isFinite(c) && c > 0.0 ? c : 0.0)
      : srgbToLin;

    const step = Math.max(1, Math.floor(Math.min(width, height) / 240));

    // Pass 1: Central 60% Rec.2020 medians (scale-invariant holder & backlight exclusion)
    const mx0 = Math.min(width - 1, Math.floor(width * 0.20));
    const mx1 = Math.min(width, Math.max(mx0 + 1, Math.floor(width * 0.80)));
    const my0 = Math.min(height - 1, Math.floor(height * 0.20));
    const my1 = Math.min(height, Math.max(my0 + 1, Math.floor(height * 0.80)));

    const rawR = [], rawG = [], rawB = [], rawMaxCh = [];
    const medRawR = [], medRawG = [], medRawB = [];

    for (let y = my0; y < my1; y += step) {
      const rowOff = y * width;
      for (let x = mx0; x < mx1; x += step) {
        const idx = (rowOff + x) * 4;
        const r = toLin(pixelsSRGBA[idx]);
        const g = toLin(pixelsSRGBA[idx + 1]);
        const b = toLin(pixelsSRGBA[idx + 2]);
        rawR.push(r); rawG.push(g); rawB.push(b);
        rawMaxCh.push(Math.max(r, g, b));
        const v2020 = srgbLinToRec2020(r, g, b);
        medRawR.push(v2020[0]);
        medRawG.push(v2020[1]);
        medRawB.push(v2020[2]);
      }
    }

    const cMax95 = Math.max(percentile(rawMaxCh, 95.0), 1e-4);
    const deadFloor = Math.min(0.003, cMax95 * 0.015);

    // Probe outer 4% perimeter to detect actual black film holder (including flare-lifted holders)
    const borderMaxs = [], borderMins = [];
    const bStep = Math.max(step * 2, 1);
    const bxL = Math.max(1, Math.floor(width * 0.04));
    const bxR = Math.min(width - 1, Math.floor(width * 0.96));
    const byT = Math.max(1, Math.floor(height * 0.04));
    const byB = Math.min(height - 1, Math.floor(height * 0.96));
    for (let y = 0; y < height; y += bStep) {
      const isTopOrBot = (y < byT || y >= byB);
      const rowOff = y * width;
      for (let x = 0; x < width; x += bStep) {
        if (!isTopOrBot && x >= bxL && x < bxR) continue;
        const idx = (rowOff + x) * 4;
        const r = toLin(pixelsSRGBA[idx]);
        const g = toLin(pixelsSRGBA[idx + 1]);
        const b = toLin(pixelsSRGBA[idx + 2]);
        borderMaxs.push(Math.max(r, g, b));
        borderMins.push(Math.min(r, g, b));
      }
    }
    const borderP50Max = borderMaxs.length ? percentile(borderMaxs, 50.0) : 1.0;
    const borderP50Min = borderMins.length ? percentile(borderMins, 50.0) : 0.0;
    const hasDarkBorderHolder = borderMaxs.length > 0
      && borderP50Max < Math.min(0.035, Math.max(cMax95 * 0.06, 0.005))
      && (borderP50Max < 0.004 || borderP50Min > borderP50Max * 0.40);
    const holderCeiling = hasDarkBorderHolder
      ? Math.max(deadFloor, borderP50Max * 1.35 + 0.002)
      : deadFloor;

    const nonDarkR = [], nonDarkG = [], nonDarkB = [];
    const ndFloor = Math.max(holderCeiling, cMax95 * 0.05);
    for (let i = 0; i < rawR.length; i++) {
      if (rawMaxCh[i] > ndFloor) {
        nonDarkR.push(rawR[i]); nonDarkG.push(rawG[i]); nonDarkB.push(rawB[i]);
      }
    }
    let c41Central = false;
    if (nonDarkR.length >= 32) {
      const ndMR = percentile(nonDarkR, 50.0);
      const ndMG = percentile(nonDarkG, 50.0);
      const ndMB = percentile(nonDarkB, 50.0);
      c41Central = (ndMR > ndMB * 1.6 && ndMR > ndMG * 1.15);
    }

    const medFilR = [], medFilG = [], medFilB = [];
    const useFlareHolderFilter = hasDarkBorderHolder && (c41Central || borderP50Max < 0.004);
    const backlightFloor = Math.max(cMax95 * 0.35, 0.05);
    for (let i = 0; i < rawR.length; i++) {
      const r = rawR[i], g = rawG[i], b = rawB[i];
      const maxCh = rawMaxCh[i];
      const minCh = Math.min(r, g, b);
      const isDeadHolder = (maxCh < deadFloor)
        || (useFlareHolderFilter && maxCh <= holderCeiling && (maxCh < 0.004 || minCh > maxCh * 0.50));
      const isWhiteBacklight = c41Central
        ? (b > r * 0.72 && g > r * 0.72 && maxCh > backlightFloor)
        : (r > 0.96 && g > 0.96 && b > 0.96 && minCh > maxCh * 0.90);
      if (!isDeadHolder && !isWhiteBacklight) {
        medFilR.push(medRawR[i]);
        medFilG.push(medRawG[i]);
        medFilB.push(medRawB[i]);
      }
    }

    const useFiltered = medFilR.length >= Math.max(32, Math.floor(medRawR.length / 12));
    stats.medianR = Math.max(percentile(useFiltered ? medFilR : medRawR, 50.0), 1e-5);
    stats.medianG = Math.max(percentile(useFiltered ? medFilG : medRawG, 50.0), 1e-5);
    stats.medianB = Math.max(percentile(useFiltered ? medFilB : medRawB, 50.0), 1e-5);

    // Pass 2: Full-frame rebate detection + inner-frame density spans
    const fx0 = Math.min(width - 1, Math.floor(width * 0.02));
    const fx1 = Math.min(width, Math.max(fx0 + 1, Math.floor(width * 0.98)));
    const fy0 = Math.min(height - 1, Math.floor(height * 0.02));
    const fy1 = Math.min(height, Math.max(fy0 + 1, Math.floor(height * 0.98)));

    const ix0 = Math.min(width - 1, Math.floor(width * 0.14));
    const ix1 = Math.min(width, Math.max(ix0 + 1, Math.floor(width * 0.86)));
    const iy0 = Math.min(height - 1, Math.floor(height * 0.10));
    const iy1 = Math.min(height, Math.max(iy0 + 1, Math.floor(height * 0.80)));

    let rebateR = [], rebateG = [], rebateB = [];
    let innerR = [], innerG = [], innerB = [];
    let innerCount = 0;
    let redAtCeilingCount = 0;

    const rOrangeFloor = Math.min(0.12, Math.max(cMax95 * 0.12, 0.005));
    const gOrangeFloor = rOrangeFloor * 0.08;
    const bOrangeFloor = rOrangeFloor * 0.008;
    const nonOrangeSumFloor = Math.min(0.06, Math.max(cMax95 * 0.06, 0.003));

    for (let y = fy0; y < fy1; y += step) {
      const inInnerY = (y >= iy0 && y < iy1);
      const rowOff = y * width;
      for (let x = fx0; x < fx1; x += step) {
        const idx = (rowOff + x) * 4;
        const sr = pixelsSRGBA[idx];
        const r = toLin(sr);
        const g = toLin(pixelsSRGBA[idx + 1]);
        const b = toLin(pixelsSRGBA[idx + 2]);

        const isOrangeFilm = (r > rOrangeFloor && g > gOrangeFloor && b > bOrangeFloor && b < g * 0.85 && g < r * 0.95);
        if (isOrangeFilm) {
          rebateR.push(r);
          rebateG.push(g);
          rebateB.push(b);
        }
        if (inInnerY && x >= ix0 && x < ix1) {
          innerCount++;
          if (Number.isFinite(sr) && sr >= 0.985 && sr <= 1.005) redAtCeilingCount++;
          if (isOrangeFilm) {
            innerR.push(r);
            innerG.push(g);
            innerB.push(b);
          }
        }
      }
    }

    if (rebateR.length < 64) {
      rebateR = []; rebateG = []; rebateB = [];
      for (let y = fy0; y < fy1; y += step) {
        for (let x = fx0; x < fx1; x += step) {
          const idx = (y * width + x) * 4;
          const r = toLin(pixelsSRGBA[idx]);
          const g = toLin(pixelsSRGBA[idx + 1]);
          const b = toLin(pixelsSRGBA[idx + 2]);
          if ((r + g + b) > nonOrangeSumFloor && !(r > 0.96 && g > 0.96 && b > 0.96)) {
            rebateR.push(r); rebateG.push(g); rebateB.push(b);
          }
        }
      }
    }

    if (innerR.length < 64) {
      innerR = []; innerG = []; innerB = [];
      for (let y = iy0; y < iy1; y += step) {
        for (let x = ix0; x < ix1; x += step) {
          const idx = (y * width + x) * 4;
          const r = toLin(pixelsSRGBA[idx]);
          const g = toLin(pixelsSRGBA[idx + 1]);
          const b = toLin(pixelsSRGBA[idx + 2]);
          if ((r + g + b) > nonOrangeSumFloor && !(r > 0.96 && g > 0.96 && b > 0.96)) {
            innerR.push(r); innerG.push(g); innerB.push(b);
          }
        }
      }
    }

    if (innerR.length < 16) {
      const strideStep = Math.max(4, Math.floor((width * height) / 256) * 4);
      const limit = width * height * 4;
      for (let i = 0; i < limit; i += strideStep) {
        innerR.push(Math.max(toLin(pixelsSRGBA[i]), 1e-4));
        innerG.push(Math.max(toLin(pixelsSRGBA[i + 1]), 1e-4));
        innerB.push(Math.max(toLin(pixelsSRGBA[i + 2]), 1e-4));
      }
    }
    if (rebateR.length < 16) {
      rebateR = innerR; rebateG = innerG; rebateB = innerB;
    }

    const cb = options && Array.isArray(options.customBase)
      ? options.customBase
      : (Array.isArray(options) ? options : null);
    if (cb && cb.length >= 3) {
      stats.baseR = Math.max(Number.isFinite(cb[0]) ? cb[0] : 1.0, 0.001);
      stats.baseG = Math.max(Number.isFinite(cb[1]) ? cb[1] : 0.913, 0.001);
      stats.baseB = Math.max(Number.isFinite(cb[2]) ? cb[2] : 0.503, 0.001);
    } else {
      stats.baseR = Math.max(percentile(rebateR, 99.5), 0.001);
      stats.baseG = Math.max(percentile(rebateG, 99.5), 0.001);
      stats.baseB = Math.max(percentile(rebateB, 99.5), 0.001);
    }

    const dR = innerR.map((v) => -Math.log(Math.min(Math.max(v / stats.baseR, 1e-4), 1.0)));
    const dG = innerG.map((v) => -Math.log(Math.min(Math.max(v / stats.baseG, 1e-4), 1.0)));
    const dB = innerB.map((v) => -Math.log(Math.min(Math.max(v / stats.baseB, 1e-4), 1.0)));

    const span96R = Math.max(percentile(dR, 96.0) - percentile(dR, 2.0), 0.02);
    const span96G = Math.max(percentile(dG, 96.0) - percentile(dG, 2.0), 0.10);
    const span96B = Math.max(percentile(dB, 96.0) - percentile(dB, 2.0), 0.10);

    const rgRatio = span96R / span96G;
    const redCeilingFrac = innerCount > 0 ? (redAtCeilingCount / innerCount) : 0.0;

    if (rgRatio > 0.30 || redCeilingFrac < 0.20) {
      stats.redUnclippedRatio = 1.0;
      stats.spanR = Math.max(percentile(dR, 99.8) - percentile(dR, 0.5), 0.10);
      stats.spanG = Math.max(percentile(dG, 99.8) - percentile(dG, 0.5), 0.10);
      stats.spanB = Math.max(percentile(dB, 99.8) - percentile(dB, 0.5), 0.10);
    } else {
      const redClipped = Math.min(Math.max((0.25 - rgRatio) / 0.15, 0.0), 1.0);
      stats.redUnclippedRatio = 1.0 - redClipped;
      stats.spanR = Math.max(span96R, 0.04);
      stats.spanG = span96G;
      stats.spanB = span96B;
    }

    return stats;
  }

  function normalizeCrop(crop) {
    if (!crop || typeof crop !== "object") return null;
    let x = Number(crop.x);
    let y = Number(crop.y);
    let w = Number(crop.w);
    let h = Number(crop.h);
    if (!Number.isFinite(x) || !Number.isFinite(y) || !Number.isFinite(w) || !Number.isFinite(h)) {
      return null;
    }
    x = Math.min(Math.max(x, 0.0), 0.95);
    y = Math.min(Math.max(y, 0.0), 0.95);
    w = Math.min(Math.max(w, 0.05), 1.0 - x);
    h = Math.min(Math.max(h, 0.05), 1.0 - y);
    if (x + w > 1.0) w = Math.max(0.05, 1.0 - x);
    if (y + h > 1.0) h = Math.max(0.05, 1.0 - y);
    if (x <= 0.001 && y <= 0.001 && w >= 0.999 && h >= 0.999) {
      return null;
    }
    return { x, y, w, h };
  }

  function getCroppedDimensions(nativeW, nativeH, recipe, scale, options) {
    const w0 = Math.max(1, Math.round(nativeW || 0));
    const h0 = Math.max(1, Math.round(nativeH || 0));
    const turns = recipe ? (((recipe.rotationQuarterTurns | 0) % 4) + 4) % 4 : 0;
    const rotW = (turns % 2 === 1) ? h0 : w0;
    const rotH = (turns % 2 === 1) ? w0 : h0;
    const s = (typeof scale === "number" && Number.isFinite(scale) && scale > 0) ? scale : 1.0;
    const fullWidth = (s >= 0.995 && s <= 1.005) ? rotW : Math.max(1, Math.round(rotW * s));
    const fullHeight = (s >= 0.995 && s <= 1.005) ? rotH : Math.max(1, Math.round(rotH * s));
    const crop = (options && options.ignoreCrop) ? null : normalizeCrop(recipe && recipe.crop);
    const width = crop ? Math.max(1, Math.round(fullWidth * crop.w)) : fullWidth;
    const height = crop ? Math.max(1, Math.round(fullHeight * crop.h)) : fullHeight;
    return { width, height, fullWidth, fullHeight };
  }

  function computeStraightenInscribeScale(dispW, dispH, straightenDegrees) {
    const deg = finiteClamp(Number(straightenDegrees), 0.0, -10.0, 10.0);
    if (Math.abs(deg) <= 1e-4) return 1.0;
    const w = Math.max(Number(dispW) || 1, 1);
    const h = Math.max(Number(dispH) || 1, 1);
    const A = w / h;
    const theta = deg * (Math.PI / 180.0);
    const absCos = Math.abs(Math.cos(theta));
    const absSin = Math.abs(Math.sin(theta));
    return Math.max(absCos + A * absSin, absCos + (1.0 / A) * absSin);
  }

  function displayUVToSourceUV(u, v, srcW, srcH, recipe, options) {
    const clampU = Math.min(Math.max(Number.isFinite(u) ? u : 0.5, 0), 1);
    const clampV = Math.min(Math.max(Number.isFinite(v) ? v : 0.5, 0), 1);
    const crop = (options && options.ignoreCrop) ? null : normalizeCrop(recipe && recipe.crop);
    let preU = crop ? (crop.x + clampU * crop.w) : clampU;
    let preV = crop ? (crop.y + clampV * crop.h) : clampV;

    const turns = recipe ? ((((recipe.rotationQuarterTurns | 0) % 4) + 4) % 4) : 0;
    const deg = finiteClamp(Number(recipe && recipe.straightenDegrees), 0.0, -10.0, 10.0);
    if (Math.abs(deg) > 1e-4) {
      const w0 = Math.max(Number(srcW) || 1, 1);
      const h0 = Math.max(Number(srcH) || 1, 1);
      const dispW = (turns === 1 || turns === 3) ? h0 : w0;
      const dispH = (turns === 1 || turns === 3) ? w0 : h0;
      const theta = deg * (Math.PI / 180.0);
      const cosT = Math.cos(theta);
      const sinT = Math.sin(theta);
      const inscribeScale = computeStraightenInscribeScale(dispW, dispH, deg);
      const dx = (preU - 0.5) * dispW / inscribeScale;
      const dy = (preV - 0.5) * dispH / inscribeScale;
      const rx = dx * cosT + dy * sinT;
      const ry = -dx * sinT + dy * cosT;
      preU = Math.min(Math.max(0.5 + rx / dispW, 0.0), 1.0);
      preV = Math.min(Math.max(0.5 + ry / dispH, 0.0), 1.0);
    }

    const fu = recipe && recipe.flipHorizontal ? (1.0 - preU) : preU;
    const fv = preV;
    let su = fu, sv = fv;
    if (turns === 1) { su = fv; sv = 1.0 - fu; }
    else if (turns === 2) { su = 1.0 - fu; sv = 1.0 - fv; }
    else if (turns === 3) { su = 1.0 - fv; sv = fu; }
    return { u: Math.min(Math.max(su, 0), 1), v: Math.min(Math.max(sv, 0), 1) };
  }

  function sourceCoordinates(u, v, recipe, options) {
    if (options && options.srcW > 0 && options.srcH > 0) {
      return displayUVToSourceUV(u, v, options.srcW, options.srcH, recipe, options);
    }
    const clampU = Math.min(Math.max(u, 0), 1);
    const clampV = Math.min(Math.max(v, 0), 1);
    const crop = (options && options.ignoreCrop) ? null : normalizeCrop(recipe && recipe.crop);
    const cu = crop ? (crop.x + clampU * crop.w) : clampU;
    const cv = crop ? (crop.y + clampV * crop.h) : clampV;
    const fu = recipe && recipe.flipHorizontal ? (1.0 - cu) : cu;
    const fv = cv;
    const turns = recipe ? (((recipe.rotationQuarterTurns % 4) + 4) % 4) : 0;
    let su = fu, sv = fv;
    if (turns === 1) { su = fv; sv = 1.0 - fu; }
    else if (turns === 2) { su = 1.0 - fu; sv = 1.0 - fv; }
    else if (turns === 3) { su = 1.0 - fv; sv = fu; }
    return { u: Math.min(Math.max(su, 0), 1), v: Math.min(Math.max(sv, 0), 1) };
  }

  function sampleFilmBase(pixelsSRGBA, width, height, u, v, options) {
    if (width < 1 || height < 1 || !Number.isFinite(u) || !Number.isFinite(v)) {
      return [1.0, 0.67, 0.14];
    }
    const linearInput = Boolean(options && options.linearInput);
    const toLin = linearInput
      ? (c) => (Number.isFinite(c) && c > 0.0 ? c : 0.0)
      : srgbToLin;
    const cx = Math.min(Math.max(Math.floor(Math.min(Math.max(u, 0), 1) * width), 0), width - 1);
    const cy = Math.min(Math.max(Math.floor(Math.min(Math.max(v, 0), 1) * height), 0), height - 1);
    let sr = 0, sg = 0, sb = 0, cnt = 0;
    for (let dy = -2; dy <= 2; dy++) {
      for (let dx = -2; dx <= 2; dx++) {
        const x = Math.min(Math.max(cx + dx, 0), width - 1);
        const y = Math.min(Math.max(cy + dy, 0), height - 1);
        const idx = (y * width + x) * 4;
        sr += toLin(pixelsSRGBA[idx]);
        sg += toLin(pixelsSRGBA[idx + 1]);
        sb += toLin(pixelsSRGBA[idx + 2]);
        cnt++;
      }
    }
    return [
      Math.max(sr / cnt, 1e-4),
      Math.max(sg / cnt, 1e-4),
      Math.max(sb / cnt, 1e-4),
    ];
  }

  // Sample a (2*radius+1)x(2*radius+1) patch in source normalized coords [0,1]^2 and return
  // per-channel median linear sRGB [r, g, b] (grain- and dust-resistant for neutral WB clicks).
  function sampleSourcePatchMedian(pixelsSRGBA, width, height, normX, normY, radius = 4, options) {
    if (!pixelsSRGBA || width < 1 || height < 1 || !Number.isFinite(normX) || !Number.isFinite(normY)) {
      return null;
    }
    const linearInput = Boolean(options && options.linearInput);
    const toLin = linearInput
      ? (c) => (Number.isFinite(c) && c > 0.0 ? c : 0.0)
      : srgbToLin;
    const rad = Math.min(Math.max(Math.round(Number.isFinite(radius) ? radius : 4), 0), 16);
    const cx = Math.min(Math.max(Math.floor(Math.min(Math.max(normX, 0), 1) * width), 0), width - 1);
    const cy = Math.min(Math.max(Math.floor(Math.min(Math.max(normY, 0), 1) * height), 0), height - 1);
    const rs = [], gs = [], bs = [];
    for (let dy = -rad; dy <= rad; dy++) {
      const y = Math.min(Math.max(cy + dy, 0), height - 1);
      const rowOff = y * width;
      for (let dx = -rad; dx <= rad; dx++) {
        const x = Math.min(Math.max(cx + dx, 0), width - 1);
        const idx = (rowOff + x) * 4;
        rs.push(toLin(pixelsSRGBA[idx]));
        gs.push(toLin(pixelsSRGBA[idx + 1]));
        bs.push(toLin(pixelsSRGBA[idx + 2]));
      }
    }
    return [percentile(rs, 50.0), percentile(gs, 50.0), percentile(bs, 50.0)];
  }

  // 1-Click Neutral White Balance solver: finds integer (temperature, tint) in [-100, 100]^2
  // that renders the sampled negative patch neutral through the exact 1x1 CPU pipeline.
  function solveNeutralWhiteBalance(sampleRgbLin, stats, recipe, options) {
    if (!sampleRgbLin || sampleRgbLin.length < 3 ||
        !Number.isFinite(sampleRgbLin[0]) || !Number.isFinite(sampleRgbLin[1]) || !Number.isFinite(sampleRgbLin[2])) {
      return { ok: false, reason: "invalid-sample" };
    }
    if (!stats) {
      return { ok: false, reason: "invalid-stats" };
    }
    const baseRec = Object.assign(defaultRecipe(), recipe || {});
    if ((baseRec.conversionModel | 0) === 2) {
      return { ok: false, reason: "bw-mode" };
    }

    const px1 = baseRec.linearInput
      ? new Float32Array([
          Math.max(0.0, sampleRgbLin[0]),
          Math.max(0.0, sampleRgbLin[1]),
          Math.max(0.0, sampleRgbLin[2]),
          1.0,
        ])
      : new Float32Array([
          linToExtendedSrgb(sampleRgbLin[0]),
          linToExtendedSrgb(sampleRgbLin[1]),
          linToExtendedSrgb(sampleRgbLin[2]),
          1.0,
        ]);
    const out1 = new Uint16Array(4);
    const evalRec = Object.assign({}, baseRec, {
      isConverted: true,
      sharpness: 0.0,
      flipHorizontal: false,
      rotationQuarterTurns: 0,
      straightenDegrees: 0.0,
      crop: null,
    });

    const u = buildUniforms(evalRec, stats, options);
    function evalOne(tempVal, tintVal) {
      u.color[1] = finiteClamp(tempVal / 100.0, 0.0, -2.0, 2.0);
      u.color[2] = finiteClamp(tintVal / 100.0, 0.0, -2.0, 2.0);
      renderPixelsCPUCore(px1, 1, 1, u, out1, 65535, 3);
      return [out1[0] / 65535.0, out1[1] / 65535.0, out1[2] / 65535.0];
    }

    const startTemp = Math.round(finiteClamp(baseRec.temperature, 0.0, -100.0, 100.0));
    const startTint = Math.round(finiteClamp(baseRec.tint, 0.0, -100.0, 100.0));
    const beforeRgb = evalOne(startTemp, startTint);

    if (Math.max(beforeRgb[0], beforeRgb[1], beforeRgb[2]) < 0.04) {
      return { ok: false, reason: "too-dark", beforeRgb };
    }
    if (Math.min(beforeRgb[0], beforeRgb[1], beforeRgb[2]) > 0.96) {
      return { ok: false, reason: "too-bright", beforeRgb };
    }

    function evalLoss(tempVal, tintVal) {
      const rgb = evalOne(tempVal, tintVal);
      const dr = rgb[0] - rgb[1];
      const db = rgb[2] - rgb[1];
      const tN = tempVal / 100.0;
      const nN = tintVal / 100.0;
      return {
        err: dr * dr + db * db + 1e-6 * (tN * tN + nN * nN),
        rgb,
      };
    }

    const STEPS = [32, 16, 8, 4, 2, 1];
    const DIRS = [
      [-1, -1], [0, -1], [1, -1],
      [-1,  0],          [1,  0],
      [-1,  1], [0,  1], [1,  1],
    ];

    function descendFrom(seedTemp, seedTint) {
      let curT = seedTemp;
      let curN = seedTint;
      let cur = evalLoss(curT, curN);
      for (let si = 0; si < STEPS.length; si++) {
        const step = STEPS[si];
        for (let iter = 0; iter < 6; iter++) {
          let bestT = curT;
          let bestN = curN;
          let best = cur;
          for (let di = 0; di < DIRS.length; di++) {
            const nt = Math.min(Math.max(curT + DIRS[di][0] * step, -100), 100);
            const nn = Math.min(Math.max(curN + DIRS[di][1] * step, -100), 100);
            if (nt === curT && nn === curN) continue;
            const cand = evalLoss(nt, nn);
            if (cand.err < best.err) {
              bestT = nt;
              bestN = nn;
              best = cand;
            }
          }
          if (bestT === curT && bestN === curN) break;
          curT = bestT;
          curN = bestN;
          cur = best;
        }
      }
      return { temp: curT, tint: curN, err: cur.err, rgb: cur.rgb };
    }

    let bestSol = descendFrom(startTemp, startTint);
    if (startTemp !== 0 || startTint !== 0) {
      const zeroSol = descendFrom(0, 0);
      if (zeroSol.err < bestSol.err) bestSol = zeroSol;
    }

    const finalTemp = Math.round(bestSol.temp);
    const finalTint = Math.round(bestSol.tint);
    const afterRgb = evalOne(finalTemp, finalTint);
    return {
      ok: true,
      temperature: finalTemp,
      tint: finalTint,
      beforeRgb,
      afterRgb,
      clamped: Math.abs(finalTemp) >= 100 || Math.abs(finalTint) >= 100,
    };
  }

  function defaultRecipe() {
    return {
      isConverted: true,
      conversionModel: 0, // 0 = Colour, 1 = Colour (Soft), 2 = Black & White
      hasCustomFilmBase: false,
      customFilmBaseR: 1.0,
      customFilmBaseG: 0.913,
      customFilmBaseB: 0.503,
      refExponent: 1.0,
      exposure: 0.0,
      contrast: 0.0,
      highlights: 0.0,
      shadows: 0.0,
      blacks: 0.0,
      sharpness: 0.0,
      temperature: 0.0,
      tint: 0.0,
      saturation: 0.0,
      flipHorizontal: false,
      rotationQuarterTurns: 0,
      straightenDegrees: 0.0,
      linearInput: false,
      crop: null,
    };
  }

  function isLikelyOrangeC41(s) {
    return !!s && s.baseR > s.baseB * 1.6 && s.baseR > s.baseG * 1.05;
  }

  function isLikelyNeutralBW(s) {
    return !!s && s.baseR < s.baseB * 1.35 && s.baseG < s.baseB * 1.25 && s.medianR < s.medianB * 1.35;
  }

  // Exact port of RollAnalyzer.analyzeRoll (accepts stats[] or { frameStats, recipe }[])
  function analyzeRoll(statsOrItems) {
    const empty = { logBalanceR: 0, logBalanceB: 0, baseR: 1.0, baseG: 0.913, baseB: 0.503, frameCount: 0 };
    if (!Array.isArray(statsOrItems) || statsOrItems.length === 0) return empty;

    let allStats;
    if (statsOrItems[0] && statsOrItems[0].frameStats) {
      const colorItems = statsOrItems.filter((it) => it && it.frameStats && (!it.recipe || it.recipe.conversionModel !== 2));
      const src = colorItems.length >= 2 ? colorItems : statsOrItems;
      allStats = src.map((it) => it && it.frameStats).filter(Boolean);
    } else {
      allStats = statsOrItems.filter(Boolean);
    }

    const validAll = allStats.filter((s) =>
      Number.isFinite(s.medianR) && Number.isFinite(s.medianG) && Number.isFinite(s.medianB) &&
      Number.isFinite(s.baseR) && Number.isFinite(s.baseG) && Number.isFinite(s.baseB) &&
      s.medianR > 1e-5 && s.medianG > 1e-5 && s.medianB > 1e-5
    );
    const unclipped = validAll.filter((s) => s.redUnclippedRatio > 0.5);
    const basePool = unclipped.length ? unclipped : validAll;
    const c41Only = basePool.filter(isLikelyOrangeC41);
    const pool = c41Only.length >= 2 ? c41Only : basePool;

    if (pool.length === 0) return empty;

    const poolIsNeutralBW = c41Only.length === 0 && pool.every(isNeutralSilverBW);
    const eR = poolIsNeutralBW ? EXP_G : EXP_R;
    const eB = poolIsNeutralBW ? EXP_G : EXP_B;

    const uR = [], uB = [], bR = [], bG = [], bB = [];
    for (let i = 0; i < pool.length; i++) {
      const s = pool[i];
      const lg = Math.log(s.medianG);
      uR.push(eR * Math.log(s.medianR) - EXP_G * lg);
      uB.push(eB * Math.log(s.medianB) - EXP_G * lg);
      bR.push(s.baseR);
      bG.push(s.baseG);
      bB.push(s.baseB);
    }

    return {
      logBalanceR: percentile(uR, 50.0),
      logBalanceB: percentile(uB, 50.0),
      baseR: Math.max(percentile(bR, 50.0), 0.001),
      baseG: Math.max(percentile(bG, 50.0), 0.001),
      baseB: Math.max(percentile(bB, 50.0), 0.001),
      frameCount: pool.length,
    };
  }

  // Exact port of RollAnalyzer.applyRoll
  function applyRoll(roll, stats) {
    if (!roll || !stats || roll.frameCount < 2 ||
        !Number.isFinite(stats.medianG) || !(stats.medianG > 1e-5) ||
        !Number.isFinite(roll.logBalanceR) || !Number.isFinite(roll.logBalanceB)) {
      return stats;
    }
    const rollIsOrangeC41 = roll.baseR > roll.baseB * 1.6 && roll.baseR > roll.baseG * 1.05;
    if (rollIsOrangeC41 && isLikelyNeutralBW(stats)) {
      return stats;
    }

    const rbMax = Math.max(roll.baseR, roll.baseG, roll.baseB);
    const rbMin = Math.max(Math.min(roll.baseR, roll.baseG, roll.baseB), 1e-5);
    const useNeutralExps = !rollIsOrangeC41 && (rbMax / rbMin < 1.35) && isNeutralSilverBW(stats);
    const eR = useNeutralExps ? EXP_G : EXP_R;
    const eB = useNeutralExps ? EXP_G : EXP_B;

    const lg = Math.log(stats.medianG);
    const mr = Math.exp((EXP_G * lg + roll.logBalanceR) / eR);
    const mb = Math.exp((EXP_G * lg + roll.logBalanceB) / eB);
    return {
      baseR: roll.baseR,
      baseG: roll.baseG,
      baseB: roll.baseB,
      medianR: Number.isFinite(mr) ? Math.max(mr, 1e-5) : stats.medianR,
      medianG: stats.medianG,
      medianB: Number.isFinite(mb) ? Math.max(mb, 1e-5) : stats.medianB,
      spanR: stats.spanR,
      spanG: stats.spanG,
      spanB: stats.spanB,
      redUnclippedRatio: stats.redUnclippedRatio,
      rollBalanced: true,
    };
  }

  function isNeutralSilverBW(s) {
    if (!s || !(s.redUnclippedRatio > 0.95)) return false;
    const vals = [s.baseR, s.baseG, s.baseB, s.medianR, s.medianG, s.medianB, s.spanR, s.spanG, s.spanB];
    for (let i = 0; i < vals.length; i++) if (!Number.isFinite(vals[i])) return false;
    const bMax = Math.max(s.baseR, s.baseG, s.baseB);
    const bMin = Math.max(Math.min(s.baseR, s.baseG, s.baseB), 1e-5);
    const mMax = Math.max(s.medianR, s.medianG, s.medianB);
    const mMin = Math.max(Math.min(s.medianR, s.medianG, s.medianB), 1e-5);
    const sMax = Math.max(s.spanR, s.spanG, s.spanB);
    const sMin = Math.max(Math.min(s.spanR, s.spanG, s.spanB), 1e-3);
    return (bMax / bMin < 1.35) && (mMax / mMin < 1.35) && (sMax / sMin < 1.35);
  }

  function finiteClamp(v, fallback, lo, hi) {
    return Number.isFinite(v) ? Math.min(Math.max(v, lo), hi) : fallback;
  }

  function buildUniforms(recipe, stats, options) {
    const rawBR = recipe.hasCustomFilmBase ? recipe.customFilmBaseR : stats.baseR;
    const rawBG = recipe.hasCustomFilmBase ? recipe.customFilmBaseG : stats.baseG;
    const rawBB = recipe.hasCustomFilmBase ? recipe.customFilmBaseB : stats.baseB;
    const bR = finiteClamp(rawBR, 1.0, 1e-4, 1e3);
    const bG = finiteClamp(rawBG, 0.913, 1e-4, 1e3);
    const bB = finiteClamp(rawBB, 0.503, 1e-4, 1e3);

    const explicitTintedBW = (recipe.conversionModel | 0) === 2 && (bR / Math.max(bB, 1e-4) < 1.65);
    const neutralBW = isNeutralSilverBW(stats) || explicitTintedBW;
    const effExpR = neutralBW ? EXP_G : EXP_R;
    const effExpG = EXP_G;
    const effExpB = neutralBW ? EXP_G : EXP_B;

    const medG = finiteClamp(stats.medianG, 0.13, 1e-5, 1e3);
    let medR = finiteClamp(stats.medianR, 0.30, 1e-5, 1e3);
    let medB = finiteClamp(stats.medianB, 0.045, 1e-5, 1e3);
    if (recipe.hasCustomFilmBase) {
      const b2020 = srgbLinToRec2020(bR, bG, bB);
      const bx = Math.max(b2020[0], 1e-5);
      const by = Math.max(b2020[1], 1e-5);
      const bz = Math.max(b2020[2], 1e-5);
      const ratioG = medG / by;
      medR = finiteClamp(bx * Math.pow(ratioG, effExpG / effExpR), medR, 1e-5, 1e3);
      medB = finiteClamp(bz * Math.pow(ratioG, effExpG / effExpB), medB, 1e-5, 1e3);
    }

    const normCrop = (options && options.ignoreCrop) ? null : normalizeCrop(recipe && recipe.crop);
    const cropRect = normCrop
      ? [normCrop.x, normCrop.y, normCrop.w, normCrop.h]
      : [0.0, 0.0, 1.0, 1.0];

    return {
      baseRGB: [Math.max(bR, 0.01), Math.max(bG, 0.01), Math.max(bB, 0.01), 0.0],
      medianRGB: [medR, medG, medB, recipe.hasCustomFilmBase ? 1.0 : 0.0],
      spanRGB: [
        finiteClamp(stats.spanR, 0.2, 1e-3, 50.0),
        finiteClamp(stats.spanG, 1.35, 1e-3, 50.0),
        finiteClamp(stats.spanB, 1.80, 1e-3, 50.0),
        finiteClamp(stats.redUnclippedRatio, 1.0, 0.0, 1.0),
      ],
      exps: [effExpR, effExpG, effExpB, finiteClamp(recipe.refExponent, 1.0, 0.2, 3.0)],
      tonal: [
        finiteClamp(recipe.exposure / 100.0, 0.0, -2.0, 2.0),
        finiteClamp(recipe.contrast / 100.0, 0.0, -2.0, 2.0),
        finiteClamp(recipe.highlights / 100.0, 0.0, -2.0, 2.0),
        finiteClamp(recipe.shadows / 100.0, 0.0, -2.0, 2.0),
      ],
      color: [
        finiteClamp(recipe.blacks / 100.0, 0.0, -2.0, 2.0),
        finiteClamp(recipe.temperature / 100.0, 0.0, -2.0, 2.0),
        finiteClamp(recipe.tint / 100.0, 0.0, -2.0, 2.0),
        finiteClamp(recipe.saturation / 100.0, 0.0, -2.0, 2.0),
      ],
      sharpness: finiteClamp(recipe.sharpness / 100.0, 0.0, -2.0, 2.0),
      modes: [
        recipe.conversionModel | 0,
        recipe.isConverted ? 1 : 0,
        recipe.flipHorizontal ? 1 : 0,
        (((recipe.rotationQuarterTurns | 0) % 4) + 4) % 4,
      ],
      cropRect,
      straightenDegrees: finiteClamp(Number(recipe.straightenDegrees), 0.0, -10.0, 10.0),
      linearInput: recipe.linearInput ? 1 : 0,
    };
  }

  // ---------- WebGL2 GLSL ES 3.00 Shader (Line-for-line match with MetalFilmProcessor.swift) ----------

  const VERT_SRC = `#version 300 es
  precision highp float;
  const vec2 POS[3] = vec2[3](vec2(-1.0, -1.0), vec2(3.0, -1.0), vec2(-1.0, 3.0));
  void main() {
    gl_Position = vec4(POS[gl_VertexID], 0.0, 1.0);
  }`;

  function buildFragSrc(is16BitFBO) {
    const outDecl = is16BitFBO ? "out uvec4 fragColor;" : "out vec4 fragColor;";
    // Canvas display flips Y so row 0 of source appears at top of canvas;
    // 16-bit FBO readPixels reads from gl_FragCoord.y=0 upward, so gidY = int(gl_FragCoord.y)
    // matches renderPixelsCPUCore top-to-bottom pixel-for-pixel without a post-readback flip.
    const gidYExpr = is16BitFBO
      ? "int gidY = int(gl_FragCoord.y);"
      : "int gidY = (uOutSize.y - 1) - int(gl_FragCoord.y);";
    const emitRaw = is16BitFBO
      ? "fragColor = uvec4(uvec3(floor(clamp(rawDisp, 0.0, 1.0) * 65535.0 + 0.5)), 65535u);"
      : "fragColor = vec4(clamp(rawDisp, 0.0, 1.0), 1.0);";
    const emitFinal = is16BitFBO
      ? "fragColor = uvec4(uvec3(floor(clamp(safeFinite(rgb), 0.0, 1.0) * 65535.0 + 0.5)), 65535u);"
      : "fragColor = vec4(clamp(safeFinite(rgb), 0.0, 1.0), 1.0);";

    return `#version 300 es
  precision highp float;
  precision highp int;

  uniform sampler2D uTex;
  uniform ivec2 uSrcSize;
  uniform ivec2 uOutSize;
  uniform vec4 uBaseRGB;
  uniform vec4 uMedianRGB;
  uniform vec4 uSpanRGB;
  uniform vec4 uExps;
  uniform vec4 uTonal;
  uniform vec4 uColor;
  uniform float uSharpness;
  uniform ivec4 uModes;
  uniform vec4 u_cropRect;
  uniform vec4 u_straighten;
  uniform vec2 u_dispSize;
  uniform float uLinearInput;

  ${outDecl}

  vec3 safeFinite(vec3 x) {
    return vec3(
      (isnan(x.x) || isinf(x.x)) ? 0.0 : x.x,
      (isnan(x.y) || isinf(x.y)) ? 0.0 : x.y,
      (isnan(x.z) || isinf(x.z)) ? 0.0 : x.z
    );
  }

  vec3 srgbToLin(vec3 x) {
    vec3 c = clamp(safeFinite(x), 0.0, 1.0);
    vec3 lo = c / 12.92;
    vec3 hi = pow((c + 0.055) / 1.055, vec3(2.4));
    return mix(hi, lo, vec3(lessThanEqual(c, vec3(0.04045))));
  }

  vec3 srgbToLinExtended(vec3 x) {
    vec3 fx = safeFinite(x);
    vec3 a = min(abs(fx), vec3(1e4));
    vec3 lo = a / 12.92;
    vec3 hi = pow((a + 0.055) / 1.055, vec3(2.4));
    vec3 mag = mix(hi, lo, vec3(lessThanEqual(a, vec3(0.04045))));
    return sign(fx) * mag;
  }

  vec3 linToSrgb(vec3 x) {
    vec3 c = clamp(safeFinite(x), 0.0, 1.0);
    vec3 lo = 12.92 * c;
    vec3 hi = 1.055 * pow(max(c, vec3(1e-7)), vec3(1.0 / 2.4)) - 0.055;
    return mix(hi, lo, vec3(lessThanEqual(c, vec3(0.0031308))));
  }

  vec3 linToSrgbOpen(vec3 x) {
    vec3 c = max(safeFinite(x), vec3(0.0));
    vec3 lo = 12.92 * c;
    vec3 hi = 1.055 * pow(max(c, vec3(1e-7)), vec3(1.0 / 2.4)) - 0.055;
    return mix(hi, lo, vec3(lessThanEqual(c, vec3(0.0031308))));
  }

  vec3 softSubtract(vec3 x, vec3 d, vec3 e) {
    vec3 u = x - d;
    vec3 ss = 0.5 * (u + sqrt(u * u + e * e));
    return mix(ss, max(x, vec3(0.0)), vec3(lessThanEqual(d, vec3(1e-6))));
  }

  vec3 softShoulder(vec3 v, float knee, float ceiling) {
    vec3 over = max(v - vec3(knee), vec3(0.0));
    float head = ceiling - knee;
    return min(v, vec3(knee)) + head * (over / (over + vec3(head)));
  }

  float softShoulderScalar(float v, float knee, float ceiling) {
    if (v <= knee) return v;
    float over = v - knee;
    float head = ceiling - knee;
    return knee + head * (over / (over + head));
  }

  vec3 softSrgbHighlightRoll(vec3 c, float knee) {
    vec3 p = max(c, vec3(0.0));
    float maxC = max(p.r, max(p.g, p.b));
    if (maxC <= knee) return p;
    float Y = dot(p, vec3(0.2126, 0.7152, 0.0722));
    float desat = smoothstep(0.90, 1.75, maxC) * 0.35;
    p = mix(p, vec3(Y), desat);
    return softShoulder(p, knee, 0.996);
  }

  vec3 srgbLinToRec2020(vec3 s) {
    return vec3(
      dot(s, vec3(0.6274040, 0.3292820, 0.0433136)),
      dot(s, vec3(0.0690970, 0.9195400, 0.0113612)),
      dot(s, vec3(0.0163916, 0.0880132, 0.8955950))
    );
  }

  vec3 rec2020ToSrgbLin(vec3 w) {
    return vec3(
      dot(w, vec3( 1.6604910, -0.5876411, -0.0728499)),
      dot(w, vec3(-0.1245505,  1.1328999, -0.0083494)),
      dot(w, vec3(-0.0181508, -0.1005789,  1.1187297))
    );
  }

  vec3 applyScurve(vec3 x, float strength, float inflection) {
    vec3 low = inflection * pow(clamp(x / max(inflection, 0.001), 1e-7, 1.0), vec3(1.0 + strength));
    vec3 high = 1.0 - (1.0 - inflection) * pow(clamp((1.0 - x) / max(1.0 - inflection, 0.001), 1e-7, 1.0), vec3(1.0 + strength));
    return mix(low, high, vec3(greaterThan(x, vec3(inflection))));
  }

  float printToneSpline(float t) {
    float x = clamp(t, 0.0, 1.0);
    float x0, x1, y0, y1, m0, m1;
    if (x <= 0.0397505754) {
      x0 = 0.0;          x1 = 0.0397505754;
      y0 = 0.0;          y1 = 0.0201717714;
      m0 = 0.0;          m1 = 6.2215828455;
    } else if (x <= 0.5466974543) {
      x0 = 0.0397505754; x1 = 0.5466974543;
      y0 = 0.0201717714; y1 = 0.6941997473;
      m0 = 6.2215828455; m1 = -3.6885610019;
    } else {
      x0 = 0.5466974543; x1 = 1.0;
      y0 = 0.6941997473; y1 = 1.0;
      m0 = -3.6885610019; m1 = 0.0;
    }
    float h = x1 - x0;
    float a = (x1 - x) / h;
    float b = (x - x0) / h;
    float val = a * y0 + b * y1 + ((a * a * a - a) * m0 + (b * b * b - b) * m1) * (h * h / 6.0);
    return clamp(val, 0.0, 1.0);
  }

  vec3 printToneCurve(vec3 g) {
    return vec3(printToneSpline(g.x), printToneSpline(g.y), printToneSpline(g.z));
  }

  vec3 applyHighlightsShadows(vec3 lin, float hAdj, float sAdj, vec3 lumaW) {
    vec3 c = min(max(safeFinite(lin), vec3(0.0)), vec3(1e4));
    if (abs(hAdj) > 1e-5) {
      if (hAdj < 0.0) {
        vec3 excess = max(c - vec3(0.06), vec3(0.0));
        c = min(c, vec3(0.06)) + excess / (vec3(1.0) + (-hAdj * 4.5) * excess);
      } else {
        float Y = max(dot(c, lumaW), 1e-6);
        float hw = smoothstep(0.06, 0.35, Y);
        c *= exp2(hAdj * 1.15 * hw);
      }
    }
    if (abs(sAdj) > 1e-5) {
      float Y = max(dot(c, lumaW), 1e-6);
      float sw = pow(max(1.0 - clamp(Y / (Y + 0.07), 0.0, 1.0), 1e-7), 1.7);
      c *= exp2(sAdj * 1.6 * sw);
    }
    return min(safeFinite(c), vec3(1e4));
  }

  vec3 decodeNeg(vec3 raw) {
    return (uLinearInput > 0.5) ? max(safeFinite(raw), vec3(0.0)) : srgbToLinExtended(raw);
  }

  vec3 fetchBilinear(float texU, float texV, int inW, int inH) {
    float px = clamp(texU * float(inW) - 0.5, 0.0, float(inW - 1));
    float py = clamp(texV * float(inH) - 0.5, 0.0, float(inH - 1));
    int x0 = int(floor(px));
    int y0 = int(floor(py));
    int x1 = min(x0 + 1, inW - 1);
    int y1 = min(y0 + 1, inH - 1);
    float fx = px - float(x0);
    float fy = py - float(y0);
    vec3 c00 = safeFinite(texelFetch(uTex, ivec2(x0, y0), 0).rgb);
    vec3 c10 = safeFinite(texelFetch(uTex, ivec2(x1, y0), 0).rgb);
    vec3 c01 = safeFinite(texelFetch(uTex, ivec2(x0, y1), 0).rgb);
    vec3 c11 = safeFinite(texelFetch(uTex, ivec2(x1, y1), 0).rgb);
    return mix(mix(c00, c10, fx), mix(c01, c11, fx), fy);
  }

  void main() {
    int gidX = int(gl_FragCoord.x);
    ${gidYExpr}

    int turns = uModes.w;
    int inW = uSrcSize.x;
    int inH = uSrcSize.y;
    int rotW = (turns == 1 || turns == 3) ? inH : inW;
    int rotH = (turns == 1 || turns == 3) ? inW : inH;

    // Map cropped output UV into full post-rotation/flip pixel grid
    float outU = (float(gidX) + 0.5) / float(uOutSize.x);
    float outV = (float(gidY) + 0.5) / float(uOutSize.y);
    float fullU = u_cropRect.x + outU * u_cropRect.z;
    float fullV = u_cropRect.y + outV * u_cropRect.w;

    vec3 rawPixel;
    int sx;
    int sy;
    if (u_straighten.w > 0.5) {
      float dispW = max(u_dispSize.x, 1.0);
      float dispH = max(u_dispSize.y, 1.0);
      float invScale = 1.0 / max(u_straighten.z, 1e-6);
      float dx = (fullU - 0.5) * dispW * invScale;
      float dy = (fullV - 0.5) * dispH * invScale;
      float rx = dx * u_straighten.x + dy * u_straighten.y;
      float ry = -dx * u_straighten.y + dy * u_straighten.x;
      float preU = clamp(0.5 + rx / dispW, 0.0, 1.0);
      float preV = clamp(0.5 + ry / dispH, 0.0, 1.0);
      float fu = (uModes.z == 1) ? (1.0 - preU) : preU;
      float fv = preV;
      float texU = fu;
      float texV = fv;
      if (turns == 1) { texU = fv; texV = 1.0 - fu; }
      else if (turns == 2) { texU = 1.0 - fu; texV = 1.0 - fv; }
      else if (turns == 3) { texU = 1.0 - fv; texV = fu; }
      rawPixel = fetchBilinear(texU, texV, inW, inH);
      sx = clamp(int(floor(texU * float(inW))), 0, inW - 1);
      sy = clamp(int(floor(texV * float(inH))), 0, inH - 1);
    } else {
      int fullX = clamp(int(floor(fullU * float(rotW))), 0, rotW - 1);
      int fullY = clamp(int(floor(fullV * float(rotH))), 0, rotH - 1);

      // Flip display-horizontally FIRST, then rotate (matches MetalFilmProcessor.swift)
      int gx = (uModes.z == 1) ? ((rotW - 1) - fullX) : fullX;
      int gy = fullY;

      sx = gx;
      sy = gy;
      if (turns == 1) {
        sx = gy;
        sy = (inH - 1) - gx;
      } else if (turns == 2) {
        sx = (inW - 1) - gx;
        sy = (inH - 1) - gy;
      } else if (turns == 3) {
        sx = (inW - 1) - gy;
        sy = gx;
      }
      sx = clamp(sx, 0, inW - 1);
      sy = clamp(sy, 0, inH - 1);
      rawPixel = texelFetch(uTex, ivec2(sx, sy), 0).rgb;
    }

    if (uModes.y == 0) {
      vec3 safeRaw = clamp(safeFinite(rawPixel), 0.0, 1.0);
      vec3 rawDisp = (uLinearInput > 0.5) ? linToSrgb(safeRaw) : safeRaw;
      ${emitRaw}
      return;
    }

    vec3 negLin = decodeNeg(rawPixel);

    // Halo-controlled luminance-weighted capture sharpening
    float sharpGain = clamp(uSharpness * 0.55, -0.55, 1.10);
    float sharpenFactor = 1.0;
    if (abs(sharpGain) > 1e-4) {
      const vec3 lw = vec3(0.35, 0.55, 0.10);
      float cL = max(dot(max(negLin, vec3(0.0)), lw), 1e-4);
      vec3 nL = decodeNeg(texelFetch(uTex, ivec2(max(sx - 1, 0), sy), 0).rgb);
      vec3 nR = decodeNeg(texelFetch(uTex, ivec2(min(sx + 1, inW - 1), sy), 0).rgb);
      vec3 nU = decodeNeg(texelFetch(uTex, ivec2(sx, max(sy - 1, 0)), 0).rgb);
      vec3 nD = decodeNeg(texelFetch(uTex, ivec2(sx, min(sy + 1, inH - 1)), 0).rgb);
      float bL = max(0.25 * dot(max(nL + nR + nU + nD, vec3(0.0)), lw), 1e-4);
      float logDetail = log(bL / cL);
      sharpenFactor = exp(0.22 * tanh(logDetail / 0.22) * sharpGain);
    }

    const vec3 r2020Luma  = vec3(0.2627, 0.6780, 0.0593);
    const vec3 srgbLuma   = vec3(0.2126, 0.7152, 0.0722);
    const vec3 panchroLuma = vec3(0.30, 0.60, 0.10);
    bool isNeutralBW = abs(uExps.x - uExps.z) < 0.01;
    float temp = uColor.y * 0.35;
    float tint = uColor.z * 0.30;
    bool doWB = (abs(temp) > 1e-5 || abs(tint) > 1e-5);
    vec3 wbNorm = vec3(1.0);
    if (doWB) {
      vec3 wb = vec3(exp(temp + tint * 0.30), exp(-tint * 0.65), exp(-temp + tint * 0.30));
      wbNorm = wb / max(dot(wb, r2020Luma), 1e-4);
    }
    float expGain = (abs(uTonal.x) > 1e-5) ? exp2(uTonal.x * 2.0) : 1.0;

    float refExp = max(uExps.w, 0.2);
    float hAdj = uTonal.z;
    float sAdj = uTonal.w;

    vec3 neg2020 = max(srgbLinToRec2020(negLin), vec3(1e-6));
    vec3 refMed  = max(uMedianRGB.xyz, vec3(1e-5));
    vec3 powerExps = uExps.xyz * refExp;
    vec3 inv2020 = ((1.0 / 24.0) * sharpenFactor) * pow(neg2020 / refMed, -powerExps);
    inv2020 = min(safeFinite(inv2020), vec3(1e4));

    // Shared Dmin-aware soft-toe shadow floor subtraction (preserves flat pastel crops via spanG gating)
    vec3 base2020 = max(srgbLinToRec2020(max(uBaseRGB.xyz, vec3(0.01))), vec3(1e-5));
    vec3 baseFloor = min(safeFinite((1.0 / 24.0) * pow(base2020 / refMed, -powerExps)), vec3(1e4));
    float targetFloor = (uModes.x == 2) ? 0.0032 : 0.0042;
    float drWeight = smoothstep(0.50, 1.15, uSpanRGB.y);
    vec3 floorSub = clamp(max(baseFloor - vec3(targetFloor), vec3(0.0)) * (0.92 * drWeight), vec3(0.0), vec3(0.032));
    vec3 toeE = min(floorSub * 0.45, vec3(0.0045));
    float avgSub = dot(floorSub, r2020Luma);
    float compGain = 1.0 / max(1.0 - avgSub * 1.1, 0.92);
    inv2020 = min(safeFinite(softSubtract(inv2020, floorSub, toeE) * compGain), vec3(1e4));

    if (doWB) inv2020 *= wbNorm;
    inv2020 *= expGain;
    inv2020 = applyHighlightsShadows(inv2020, hAdj, sAdj, r2020Luma);

    vec3 outPrimary;
    if (uModes.x == 1) {
      vec3 gSoft = softShoulder(linToSrgbOpen(inv2020) / 0.8854460194, 0.58, 1.0);
      vec3 lifted = mix(pow(max(gSoft, vec3(1e-7)), vec3(0.88)), vec3(0.0), vec3(lessThanEqual(gSoft, vec3(0.0))));
      gSoft = clamp(0.55 * lifted + 0.45 * printToneCurve(gSoft), 0.0, 1.0);
      outPrimary = softSrgbHighlightRoll(rec2020ToSrgbLin(srgbToLin(gSoft)), 0.85);
    } else {
      vec3 g2020 = softShoulder(linToSrgbOpen(inv2020) / 0.8854460194, 0.90, 1.0);
      g2020 = printToneCurve(g2020);
      outPrimary = softSrgbHighlightRoll(rec2020ToSrgbLin(srgbToLin(g2020)), 0.85);
    }

    vec3 outLin;
    float unclippedW = clamp(uSpanRGB.w, 0.0, 1.0);
    if (unclippedW < 0.999) {
      vec3 t = clamp(negLin / max(uBaseRGB.xyz, vec3(0.01)), 1e-4, 1.0);
      vec3 d = -log(t);
      float nr = min(d.r / max(uSpanRGB.x, 1e-3), 2.5);
      float ng = min(d.g / max(uSpanRGB.y, 1e-3), 2.5);
      float nb = min(d.b / max(uSpanRGB.z, 1e-3), 2.5);
      vec3 outClipped = exp(min(vec3(
        -4.22 + 1.28 * ng + 1.92 * nb + 0.25 * nr,
        -3.58 + 1.32 * ng + 0.98 * nb,
        -3.72 - 0.25 * ng + 2.52 * nb
      ) * refExp, vec3(12.0))) * sharpenFactor;
      if (doWB) outClipped *= wbNorm;
      outClipped *= expGain;
      outClipped = applyHighlightsShadows(outClipped, hAdj, sAdj, srgbLuma);
      outClipped = clamp(outClipped, 0.0, 1.0);
      outLin = mix(outClipped, outPrimary, unclippedW);
    } else {
      outLin = outPrimary;
    }

    // Black point
    float bAdj = uColor.x;
    if (bAdj < -1e-5) {
      float bp = -bAdj * 0.035;
      outLin = max(outLin - vec3(bp), vec3(0.0)) / max(1.0 - bp, 0.5);
    } else if (bAdj > 1e-5) {
      outLin = outLin + bAdj * 0.025 * (vec3(1.0) - clamp(outLin * 4.0, 0.0, 1.0));
    }

    // B&W panchromatic/neutral luminance or linear saturation
    if (uModes.x == 2) {
      vec3 bwWeights = isNeutralBW ? srgbLuma : panchroLuma;
      float lumaLin = dot(clamp(outLin, 0.0, 1.0), bwWeights);
      outLin = vec3(lumaLin);
    } else if (abs(uColor.w) > 1e-5) {
      float lumaLin = dot(clamp(outLin, 0.0, 1.0), srgbLuma);
      float satFactor = max(0.0, 1.0 + uColor.w);
      outLin = max(mix(vec3(lumaLin), outLin, satFactor), vec3(0.0));
    }

    // Display sRGB + silver-gelatin Grade 2.5 print curve (B&W) + user contrast S-curve
    vec3 rgb = linToSrgb(clamp(outLin, 0.0, 1.0));
    if (uModes.x == 2) {
      float l = applyScurve(vec3(rgb.x), 0.12, 0.38).x;
      l = softShoulderScalar(l, 0.92, 0.996);
      rgb = vec3(l);
    }
    float contrast = uTonal.y;
    if (abs(contrast) > 1e-5) {
      if (contrast > 0.0) {
        vec3 rgbS = applyScurve(rgb, contrast * 0.65, 0.48);
        float l0 = max(dot(rgb, srgbLuma), 1e-4);
        float l1 = applyScurve(vec3(l0), contrast * 0.65, 0.48).x;
        vec3 rgbL = clamp(rgb * (l1 / l0), 0.0, 1.0);
        rgb = mix(rgbL, rgbS, 0.30);
      } else {
        rgb = mix(rgb, vec3(0.48), -contrast * 0.45);
      }
    }

    if (uModes.x == 2) {
      rgb = vec3(dot(rgb, srgbLuma));
    }

    ${emitFinal}
  }`;
  }

  const FRAG_SRC = buildFragSrc(false);
  const FRAG16_SRC = buildFragSrc(true);

  // ---------- CPU Fallback Renderer (Exact parity with WebGL2 & MetalFilmProcessor) ----------

  function smoothstep(e0, e1, x) {
    const t = Math.min(Math.max((x - e0) / (e1 - e0), 0.0), 1.0);
    return t * t * (3.0 - 2.0 * t);
  }

  function applyScurveScalar(v, strength, inflection) {
    if (v > inflection) {
      const d = Math.min(Math.max((1.0 - v) / Math.max(1.0 - inflection, 0.001), 0.0), 1.0);
      return 1.0 - (1.0 - inflection) * Math.pow(d, 1.0 + strength);
    }
    const d = Math.min(Math.max(v / Math.max(inflection, 0.001), 0.0), 1.0);
    return inflection * Math.pow(d, 1.0 + strength);
  }

  function applyHighlightsShadowsCPU(r, g, b, hAdj, sAdj, lwR, lwG, lwB) {
    r = Math.min(Math.max(r, 0.0), 1e4);
    g = Math.min(Math.max(g, 0.0), 1e4);
    b = Math.min(Math.max(b, 0.0), 1e4);
    if (Math.abs(hAdj) > 1e-5) {
      if (hAdj < 0.0) {
        const k = -hAdj * 4.5;
        if (r > 0.06) { const ex = r - 0.06; r = 0.06 + ex / (1.0 + k * ex); }
        if (g > 0.06) { const ex = g - 0.06; g = 0.06 + ex / (1.0 + k * ex); }
        if (b > 0.06) { const ex = b - 0.06; b = 0.06 + ex / (1.0 + k * ex); }
      } else {
        const Y = Math.max(r * lwR + g * lwG + b * lwB, 1e-6);
        const gain = Math.pow(2.0, hAdj * 1.15 * smoothstep(0.06, 0.35, Y));
        r *= gain; g *= gain; b *= gain;
      }
    }
    if (Math.abs(sAdj) > 1e-5) {
      const Y = Math.max(r * lwR + g * lwG + b * lwB, 1e-6);
      const sw = Math.pow(1.0 - Math.min(Math.max(Y / (Y + 0.07), 0.0), 1.0), 1.7);
      const gain = Math.pow(2.0, sAdj * 1.6 * sw);
      r *= gain; g *= gain; b *= gain;
    }
    return [Math.min(r, 1e4), Math.min(g, 1e4), Math.min(b, 1e4)];
  }

  function resolveCropOutputSize(srcW, srcH, u) {
    const turns = u.modes[3];
    const rotW = (turns % 2 === 1) ? srcH : srcW;
    const rotH = (turns % 2 === 1) ? srcW : srcH;
    const cr = (u && u.cropRect && u.cropRect.length === 4) ? u.cropRect : [0.0, 0.0, 1.0, 1.0];
    const isCropped = !(cr[0] <= 0.001 && cr[1] <= 0.001 && cr[2] >= 0.999 && cr[3] >= 0.999);
    const outW = isCropped ? Math.max(1, Math.round(rotW * cr[2])) : rotW;
    const outH = isCropped ? Math.max(1, Math.round(rotH * cr[3])) : rotH;
    return { rotW, rotH, outW, outH, cropRect: cr, isCropped };
  }

  function renderPixelsCPUCore(srcFloats, srcW, srcH, u, out, maxInt, outChannels) {
    const turns = u.modes[3];
    const flip = u.modes[2] === 1;
    const isConverted = u.modes[1] !== 0;
    const model = u.modes[0];
    const geom = resolveCropOutputSize(srcW, srcH, u);
    const rotW = geom.rotW, rotH = geom.rotH;
    const outW = geom.outW, outH = geom.outH;
    const isCropped = geom.isCropped;
    const cx = Math.fround(geom.cropRect[0]), cy = Math.fround(geom.cropRect[1]);
    const cw = Math.fround(geom.cropRect[2]), ch = Math.fround(geom.cropRect[3]);

    const sharpGain = Math.min(Math.max(u.sharpness * 0.55, -0.55), 1.10);
    const doSharp = Math.abs(sharpGain) > 1e-4;
    const refExp = Math.max(u.exps[3], 0.2);
    const eR = u.exps[0] * refExp, eG = u.exps[1] * refExp, eB = u.exps[2] * refExp;
    const mR = Math.max(u.medianRGB[0], 1e-5), mG = Math.max(u.medianRGB[1], 1e-5), mB = Math.max(u.medianRGB[2], 1e-5);
    const baseR = Math.max(u.baseRGB[0], 0.01), baseG = Math.max(u.baseRGB[1], 0.01), baseB = Math.max(u.baseRGB[2], 0.01);
    const unclippedW = Math.min(Math.max(u.spanRGB[3], 0.0), 1.0);
    const doClipped = unclippedW < 0.999;

    const temp = u.color[1] * 0.35, tint = u.color[2] * 0.30;
    const doWB = Math.abs(temp) > 1e-5 || Math.abs(tint) > 1e-5;
    let wbR = 1, wbG = 1, wbB = 1;
    if (doWB) {
      const wr = Math.exp(temp + tint * 0.30), wg = Math.exp(-tint * 0.65), wb = Math.exp(-temp + tint * 0.30);
      const wl = Math.max(wr * 0.2627 + wg * 0.6780 + wb * 0.0593, 1e-4);
      wbR = wr / wl; wbG = wg / wl; wbB = wb / wl;
    }
    const expGain = Math.abs(u.tonal[0]) > 1e-5 ? Math.pow(2.0, u.tonal[0] * 2.0) : 1.0;
    const contrast = u.tonal[1], hAdj = u.tonal[2], sAdj = u.tonal[3];
    const doH = Math.abs(hAdj) > 1e-5, doS = Math.abs(sAdj) > 1e-5;
    const doC = Math.abs(contrast) > 1e-5;
    const bAdj = u.color[0], satAdj = u.color[3];
    const doSat = Math.abs(satAdj) > 1e-5;
    const invTC1 = 1.0 / TONE_CURVE1_WHITE;

    const isNeutralBW = Math.abs(u.exps[0] - u.exps[2]) < 0.01;
    const bwW_R = isNeutralBW ? 0.2126 : 0.30;
    const bwW_G = isNeutralBW ? 0.7152 : 0.60;
    const bwW_B = isNeutralBW ? 0.0722 : 0.10;

    const linearInput = Boolean(u.linearInput);
    const toLin = linearInput
      ? (c) => (Number.isFinite(c) && c > 0.0 ? c : 0.0)
      : srgbToLin;

    const straightDeg = finiteClamp(Number(u.straightenDegrees), 0.0, -10.0, 10.0);
    const straightenActive = Math.abs(straightDeg) > 1e-4;
    const straightTheta = straightDeg * (Math.PI / 180.0);
    const straightCos = Math.cos(straightTheta);
    const straightSin = Math.sin(straightTheta);
    const straightInvScale = straightenActive ? (1.0 / computeStraightenInscribeScale(rotW, rotH, straightDeg)) : 1.0;

    // Shared Dmin-aware soft-toe shadow floor subtraction (hoisted per-frame)
    const b20 = srgbLinToRec2020(baseR, baseG, baseB);
    const bfR = Math.min((1.0 / 24.0) * Math.pow(Math.max(b20[0], 1e-5) / mR, -eR), 1e4);
    const bfG = Math.min((1.0 / 24.0) * Math.pow(Math.max(b20[1], 1e-5) / mG, -eG), 1e4);
    const bfB = Math.min((1.0 / 24.0) * Math.pow(Math.max(b20[2], 1e-5) / mB, -eB), 1e4);
    const targetFloor = (model === 2) ? 0.0032 : 0.0042;
    const drWeight = smoothstep(0.50, 1.15, u.spanRGB[1]);
    const floorScale = 0.92 * drWeight;
    const subR = Math.min(Math.max(bfR - targetFloor, 0.0) * floorScale, 0.032);
    const subG = Math.min(Math.max(bfG - targetFloor, 0.0) * floorScale, 0.032);
    const subB = Math.min(Math.max(bfB - targetFloor, 0.0) * floorScale, 0.032);
    const toeER = Math.min(subR * 0.45, 0.0045);
    const toeEG = Math.min(subG * 0.45, 0.0045);
    const toeEB = Math.min(subB * 0.45, 0.0045);
    const avgSub = subR * 0.2627 + subG * 0.6780 + subB * 0.0593;
    const compGain = 1.0 / Math.max(1.0 - avgSub * 1.1, 0.92);

    for (let gidY = 0; gidY < outH; gidY++) {
      let fullY = gidY;
      let fullV = (gidY + 0.5) / outH;
      if (isCropped) {
        const outV = Math.fround((gidY + 0.5) / outH);
        fullV = Math.fround(cy + Math.fround(outV * ch));
        fullY = Math.floor(Math.fround(fullV * rotH));
        if (fullY < 0) fullY = 0; else if (fullY >= rotH) fullY = rotH - 1;
      }
      const gy = fullY;
      const straightDy = straightenActive ? ((fullV - 0.5) * rotH * straightInvScale) : 0.0;
      for (let gidX = 0; gidX < outW; gidX++) {
        let sx, sy;
        let rawR, rawG, rawB;
        if (straightenActive) {
          let fullU = (gidX + 0.5) / outW;
          if (isCropped) {
            const outU = Math.fround((gidX + 0.5) / outW);
            fullU = Math.fround(cx + Math.fround(outU * cw));
          }
          const dx = (fullU - 0.5) * rotW * straightInvScale;
          const rx = dx * straightCos + straightDy * straightSin;
          const ry = -dx * straightSin + straightDy * straightCos;
          let preU = 0.5 + rx / rotW;
          let preV = 0.5 + ry / rotH;
          if (preU < 0.0) preU = 0.0; else if (preU > 1.0) preU = 1.0;
          if (preV < 0.0) preV = 0.0; else if (preV > 1.0) preV = 1.0;
          const fu = flip ? (1.0 - preU) : preU;
          const fv = preV;
          let texU = fu, texV = fv;
          if (turns === 1) { texU = fv; texV = 1.0 - fu; }
          else if (turns === 2) { texU = 1.0 - fu; texV = 1.0 - fv; }
          else if (turns === 3) { texU = 1.0 - fv; texV = fu; }

          let px = texU * srcW - 0.5;
          let py = texV * srcH - 0.5;
          if (px < 0.0) px = 0.0; else if (px > srcW - 1) px = srcW - 1;
          if (py < 0.0) py = 0.0; else if (py > srcH - 1) py = srcH - 1;
          const x0 = Math.floor(px);
          const y0 = Math.floor(py);
          const x1 = x0 + 1 < srcW ? x0 + 1 : srcW - 1;
          const y1 = y0 + 1 < srcH ? y0 + 1 : srcH - 1;
          const fx = px - x0;
          const fy = py - y0;
          const i00 = (y0 * srcW + x0) * 4;
          const i10 = (y0 * srcW + x1) * 4;
          const i01 = (y1 * srcW + x0) * 4;
          const i11 = (y1 * srcW + x1) * 4;
          const r00 = Number.isFinite(srcFloats[i00]) ? srcFloats[i00] : 0.0;
          const g00 = Number.isFinite(srcFloats[i00 + 1]) ? srcFloats[i00 + 1] : 0.0;
          const b00 = Number.isFinite(srcFloats[i00 + 2]) ? srcFloats[i00 + 2] : 0.0;
          const r10 = Number.isFinite(srcFloats[i10]) ? srcFloats[i10] : 0.0;
          const g10 = Number.isFinite(srcFloats[i10 + 1]) ? srcFloats[i10 + 1] : 0.0;
          const b10 = Number.isFinite(srcFloats[i10 + 2]) ? srcFloats[i10 + 2] : 0.0;
          const r01 = Number.isFinite(srcFloats[i01]) ? srcFloats[i01] : 0.0;
          const g01 = Number.isFinite(srcFloats[i01 + 1]) ? srcFloats[i01 + 1] : 0.0;
          const b01 = Number.isFinite(srcFloats[i01 + 2]) ? srcFloats[i01 + 2] : 0.0;
          const r11 = Number.isFinite(srcFloats[i11]) ? srcFloats[i11] : 0.0;
          const g11 = Number.isFinite(srcFloats[i11 + 1]) ? srcFloats[i11 + 1] : 0.0;
          const b11 = Number.isFinite(srcFloats[i11 + 2]) ? srcFloats[i11 + 2] : 0.0;
          const topR = r00 + (r10 - r00) * fx, botR = r01 + (r11 - r01) * fx;
          const topG = g00 + (g10 - g00) * fx, botG = g01 + (g11 - g01) * fx;
          const topB = b00 + (b10 - b00) * fx, botB = b01 + (b11 - b01) * fx;
          rawR = topR + (botR - topR) * fy;
          rawG = topG + (botG - topG) * fy;
          rawB = topB + (botB - topB) * fy;
          sx = Math.floor(texU * srcW); if (sx < 0) sx = 0; else if (sx >= srcW) sx = srcW - 1;
          sy = Math.floor(texV * srcH); if (sy < 0) sy = 0; else if (sy >= srcH) sy = srcH - 1;
        } else {
          let fullX = gidX;
          if (isCropped) {
            const outU = Math.fround((gidX + 0.5) / outW);
            const fullU = Math.fround(cx + Math.fround(outU * cw));
            fullX = Math.floor(Math.fround(fullU * rotW));
            if (fullX < 0) fullX = 0; else if (fullX >= rotW) fullX = rotW - 1;
          }
          const gx = flip ? ((rotW - 1) - fullX) : fullX;
          sx = gx; sy = gy;
          if (turns === 1) { sx = gy; sy = (srcH - 1) - gx; }
          else if (turns === 2) { sx = (srcW - 1) - gx; sy = (srcH - 1) - gy; }
          else if (turns === 3) { sx = (srcW - 1) - gy; sy = gx; }
          if (sx < 0) sx = 0; else if (sx >= srcW) sx = srcW - 1;
          if (sy < 0) sy = 0; else if (sy >= srcH) sy = srcH - 1;
          const sIdx = (sy * srcW + sx) * 4;
          rawR = srcFloats[sIdx];
          rawG = srcFloats[sIdx + 1];
          rawB = srcFloats[sIdx + 2];
        }

        const oIdx = (gidY * outW + gidX) * outChannels;
        if (!isConverted) {
          let cr = Number.isFinite(rawR) ? rawR : 0.0;
          let cg = Number.isFinite(rawG) ? rawG : 0.0;
          let cb = Number.isFinite(rawB) ? rawB : 0.0;
          if (linearInput) {
            cr = linToSrgb(cr); cg = linToSrgb(cg); cb = linToSrgb(cb);
          }
          out[oIdx]     = Math.round((cr < 0 ? 0 : (cr > 1 ? 1 : cr)) * maxInt);
          out[oIdx + 1] = Math.round((cg < 0 ? 0 : (cg > 1 ? 1 : cg)) * maxInt);
          out[oIdx + 2] = Math.round((cb < 0 ? 0 : (cb > 1 ? 1 : cb)) * maxInt);
          if (outChannels === 4) out[oIdx + 3] = maxInt;
          continue;
        }

        const nlR = toLin(rawR);
        const nlG = toLin(rawG);
        const nlB = toLin(rawB);

        let sharpenFactor = 1.0;
        if (doSharp) {
          const cL = Math.max((nlR > 0 ? nlR : 0) * 0.35 + (nlG > 0 ? nlG : 0) * 0.55 + (nlB > 0 ? nlB : 0) * 0.10, 1e-4);
          const iL = (sy * srcW + (sx > 0 ? sx - 1 : 0)) * 4;
          const iR2 = (sy * srcW + (sx + 1 < srcW ? sx + 1 : srcW - 1)) * 4;
          const iU = ((sy > 0 ? sy - 1 : 0) * srcW + sx) * 4;
          const iD = ((sy + 1 < srcH ? sy + 1 : srcH - 1) * srcW + sx) * 4;
          const sumR = toLin(srcFloats[iL]) + toLin(srcFloats[iR2]) + toLin(srcFloats[iU]) + toLin(srcFloats[iD]);
          const sumG = toLin(srcFloats[iL + 1]) + toLin(srcFloats[iR2 + 1]) + toLin(srcFloats[iU + 1]) + toLin(srcFloats[iD + 1]);
          const sumB = toLin(srcFloats[iL + 2]) + toLin(srcFloats[iR2 + 2]) + toLin(srcFloats[iU + 2]) + toLin(srcFloats[iD + 2]);
          const bL = Math.max(0.25 * ((sumR > 0 ? sumR : 0) * 0.35 + (sumG > 0 ? sumG : 0) * 0.55 + (sumB > 0 ? sumB : 0) * 0.10), 1e-4);
          sharpenFactor = Math.exp(0.22 * Math.tanh(Math.log(bL / cL) / 0.22) * sharpGain);
        }

        let n20R = 0.6274040 * nlR + 0.3292820 * nlG + 0.0433136 * nlB;
        let n20G = 0.0690970 * nlR + 0.9195400 * nlG + 0.0113612 * nlB;
        let n20B = 0.0163916 * nlR + 0.0880132 * nlG + 0.8955950 * nlB;
        if (n20R < 1e-6) n20R = 1e-6;
        if (n20G < 1e-6) n20G = 1e-6;
        if (n20B < 1e-6) n20B = 1e-6;

        const scale = (1.0 / 24.0) * sharpenFactor;
        let iR = scale * Math.pow(n20R / mR, -eR); if (iR > 1e4) iR = 1e4;
        let iG = scale * Math.pow(n20G / mG, -eG); if (iG > 1e4) iG = 1e4;
        let iB = scale * Math.pow(n20B / mB, -eB); if (iB > 1e4) iB = 1e4;

        iR = softSubtractScalar(iR, subR, toeER) * compGain; if (iR > 1e4) iR = 1e4;
        iG = softSubtractScalar(iG, subG, toeEG) * compGain; if (iG > 1e4) iG = 1e4;
        iB = softSubtractScalar(iB, subB, toeEB) * compGain; if (iB > 1e4) iB = 1e4;

        if (doWB) { iR *= wbR; iG *= wbG; iB *= wbB; }
        iR *= expGain; iG *= expGain; iB *= expGain;
        if (!Number.isFinite(iR) || iR < 0) iR = 0; else if (iR > 1e4) iR = 1e4;
        if (!Number.isFinite(iG) || iG < 0) iG = 0; else if (iG > 1e4) iG = 1e4;
        if (!Number.isFinite(iB) || iB < 0) iB = 0; else if (iB > 1e4) iB = 1e4;

        if (doH || doS) {
          if (doH) {
            if (hAdj < 0) {
              const k = -hAdj * 4.5;
              if (iR > 0.06) { const ex = iR - 0.06; iR = 0.06 + ex / (1.0 + k * ex); }
              if (iG > 0.06) { const ex = iG - 0.06; iG = 0.06 + ex / (1.0 + k * ex); }
              if (iB > 0.06) { const ex = iB - 0.06; iB = 0.06 + ex / (1.0 + k * ex); }
            } else {
              const Y = Math.max(iR * 0.2627 + iG * 0.6780 + iB * 0.0593, 1e-6);
              const gain = Math.pow(2.0, hAdj * 1.15 * smoothstep(0.06, 0.35, Y));
              iR *= gain; iG *= gain; iB *= gain;
            }
          }
          if (doS) {
            const Y = Math.max(iR * 0.2627 + iG * 0.6780 + iB * 0.0593, 1e-6);
            const sw = Math.pow(1.0 - Math.min(Math.max(Y / (Y + 0.07), 0.0), 1.0), 1.7);
            const gain = Math.pow(2.0, sAdj * 1.6 * sw);
            iR *= gain; iG *= gain; iB *= gain;
          }
          if (!Number.isFinite(iR) || iR < 0) iR = 0; else if (iR > 1e4) iR = 1e4;
          if (!Number.isFinite(iG) || iG < 0) iG = 0; else if (iG > 1e4) iG = 1e4;
          if (!Number.isFinite(iB) || iB < 0) iB = 0; else if (iB > 1e4) iB = 1e4;
        }

        let wR, wG, wB;
        if (model === 1) {
          const gR = softShoulderScalar(linToSrgbOpen(iR) * invTC1, 0.58, 1.0);
          const gG = softShoulderScalar(linToSrgbOpen(iG) * invTC1, 0.58, 1.0);
          const gB = softShoulderScalar(linToSrgbOpen(iB) * invTC1, 0.58, 1.0);
          const sR = 0.55 * (gR > 0.0 ? Math.pow(gR, 0.88) : 0.0) + 0.45 * printToneSpline(gR);
          const sG = 0.55 * (gG > 0.0 ? Math.pow(gG, 0.88) : 0.0) + 0.45 * printToneSpline(gG);
          const sB = 0.55 * (gB > 0.0 ? Math.pow(gB, 0.88) : 0.0) + 0.45 * printToneSpline(gB);
          wR = srgbToLin(sR < 0 ? 0 : (sR > 1 ? 1 : sR));
          wG = srgbToLin(sG < 0 ? 0 : (sG > 1 ? 1 : sG));
          wB = srgbToLin(sB < 0 ? 0 : (sB > 1 ? 1 : sB));
        } else {
          const gR = softShoulderScalar(linToSrgbOpen(iR) * invTC1, 0.90, 1.0);
          const gG = softShoulderScalar(linToSrgbOpen(iG) * invTC1, 0.90, 1.0);
          const gB = softShoulderScalar(linToSrgbOpen(iB) * invTC1, 0.90, 1.0);
          wR = srgbToLin(printToneSpline(gR));
          wG = srgbToLin(printToneSpline(gG));
          wB = srgbToLin(printToneSpline(gB));
        }

        let pR =  1.6604910 * wR - 0.5876411 * wG - 0.0728499 * wB;
        let pG = -0.1245505 * wR + 1.1328999 * wG - 0.0083494 * wB;
        let pB = -0.0181508 * wR - 0.1005789 * wG + 1.1187297 * wB;
        if (pR < 0) pR = 0;
        if (pG < 0) pG = 0;
        if (pB < 0) pB = 0;
        const maxP = pR > pG ? (pR > pB ? pR : pB) : (pG > pB ? pG : pB);
        if (maxP > 0.85) {
          const Yp = pR * 0.2126 + pG * 0.7152 + pB * 0.0722;
          const desat = smoothstep(0.90, 1.75, maxP) * 0.35;
          pR = softShoulderScalar(pR + (Yp - pR) * desat, 0.85, 0.996);
          pG = softShoulderScalar(pG + (Yp - pG) * desat, 0.85, 0.996);
          pB = softShoulderScalar(pB + (Yp - pB) * desat, 0.85, 0.996);
        }

        let oR = pR, oG = pG, oB = pB;
        if (doClipped) {
          const dR = -Math.log(Math.min(Math.max(nlR / baseR, 1e-4), 1.0));
          const dG = -Math.log(Math.min(Math.max(nlG / baseG, 1e-4), 1.0));
          const dB = -Math.log(Math.min(Math.max(nlB / baseB, 1e-4), 1.0));
          const nr = Math.min(dR / u.spanRGB[0], 2.5);
          const ng = Math.min(dG / u.spanRGB[1], 2.5);
          const nb = Math.min(dB / u.spanRGB[2], 2.5);
          let cR = Math.exp(Math.min((-4.22 + 1.28 * ng + 1.92 * nb + 0.25 * nr) * refExp, 12.0)) * sharpenFactor;
          let cG = Math.exp(Math.min((-3.58 + 1.32 * ng + 0.98 * nb) * refExp, 12.0)) * sharpenFactor;
          let cB = Math.exp(Math.min((-3.72 - 0.25 * ng + 2.52 * nb) * refExp, 12.0)) * sharpenFactor;
          if (doWB) { cR *= wbR; cG *= wbG; cB *= wbB; }
          cR *= expGain; cG *= expGain; cB *= expGain;
          if (doH || doS) {
            [cR, cG, cB] = applyHighlightsShadowsCPU(cR, cG, cB, hAdj, sAdj, 0.2126, 0.7152, 0.0722);
          }
          if (cR < 0) cR = 0; else if (cR > 1) cR = 1;
          if (cG < 0) cG = 0; else if (cG > 1) cG = 1;
          if (cB < 0) cB = 0; else if (cB > 1) cB = 1;
          oR = cR + (pR - cR) * unclippedW;
          oG = cG + (pG - cG) * unclippedW;
          oB = cB + (pB - cB) * unclippedW;
        }

        if (bAdj < -1e-5) {
          const bp = -bAdj * 0.035;
          const inv = 1.0 / Math.max(1.0 - bp, 0.5);
          oR = (oR > bp ? oR - bp : 0) * inv;
          oG = (oG > bp ? oG - bp : 0) * inv;
          oB = (oB > bp ? oB - bp : 0) * inv;
        } else if (bAdj > 1e-5) {
          oR += bAdj * 0.025 * (1.0 - Math.min(Math.max(oR * 4.0, 0), 1));
          oG += bAdj * 0.025 * (1.0 - Math.min(Math.max(oG * 4.0, 0), 1));
          oB += bAdj * 0.025 * (1.0 - Math.min(Math.max(oB * 4.0, 0), 1));
        }

        if (model === 2) {
          const l = Math.min(Math.max(oR, 0), 1) * bwW_R
                  + Math.min(Math.max(oG, 0), 1) * bwW_G
                  + Math.min(Math.max(oB, 0), 1) * bwW_B;
          oR = oG = oB = l;
        } else if (doSat) {
          const l = Math.min(Math.max(oR, 0), 1) * 0.2126 + Math.min(Math.max(oG, 0), 1) * 0.7152 + Math.min(Math.max(oB, 0), 1) * 0.0722;
          const sf = Math.max(0.0, 1.0 + satAdj);
          oR = Math.max(l + (oR - l) * sf, 0);
          oG = Math.max(l + (oG - l) * sf, 0);
          oB = Math.max(l + (oB - l) * sf, 0);
        }

        let r = linToSrgb(oR), g = linToSrgb(oG), b = linToSrgb(oB);
        if (model === 2) {
          let l = applyScurveScalar(r, 0.12, 0.38);
          l = softShoulderScalar(l, 0.92, 0.996);
          r = g = b = l;
        }
        if (doC) {
          if (contrast > 0) {
            const st = contrast * 0.65;
            const rS = applyScurveScalar(r, st, 0.48);
            const gS = applyScurveScalar(g, st, 0.48);
            const bS = applyScurveScalar(b, st, 0.48);
            const l0 = Math.max(r * 0.2126 + g * 0.7152 + b * 0.0722, 1e-4);
            const ratio = applyScurveScalar(l0, st, 0.48) / l0;
            r = Math.min(Math.max(r * ratio, 0), 1) * 0.70 + rS * 0.30;
            g = Math.min(Math.max(g * ratio, 0), 1) * 0.70 + gS * 0.30;
            b = Math.min(Math.max(b * ratio, 0), 1) * 0.70 + bS * 0.30;
          } else {
            const f = -contrast * 0.45;
            r = r + (0.48 - r) * f; g = g + (0.48 - g) * f; b = b + (0.48 - b) * f;
          }
        }
        if (model === 2) {
          const l = r * 0.2126 + g * 0.7152 + b * 0.0722;
          r = g = b = l;
        }

        out[oIdx]     = Math.round((r < 0 ? 0 : (r > 1 ? 1 : r)) * maxInt);
        out[oIdx + 1] = Math.round((g < 0 ? 0 : (g > 1 ? 1 : g)) * maxInt);
        out[oIdx + 2] = Math.round((b < 0 ? 0 : (b > 1 ? 1 : b)) * maxInt);
        if (outChannels === 4) out[oIdx + 3] = maxInt;
      }
    }
    return { data: out, width: outW, height: outH, channels: outChannels };
  }

  function renderToImageDataCPU(srcFloats, srcW, srcH, u) {
    const { outW, outH } = resolveCropOutputSize(srcW, srcH, u);
    const out = new Uint8ClampedArray(outW * outH * 4);
    const res = renderPixelsCPUCore(srcFloats, srcW, srcH, u, out, 255, 4);
    return { data: res.data, width: res.width, height: res.height };
  }

  // Full-precision floating-point pipeline directly to 16-bit Uint16Array (zero 8-bit quantization).
  // Uses WebGL2 RGBA16UI integer FBO on the shared offscreen context when available (<30ms at 24MP),
  // automatically falling back to renderPixelsCPUCore if WebGL2 is unavailable, oversized, or fails.
  function renderToRGBA16(srcFloats, srcW, srcH, recipe, stats, options = {}) {
    const scale = options && options.scale !== undefined ? Math.min(Math.max(options.scale, 0.25), 1.0) : 1.0;
    const channels = options && options.channels === 4 ? 4 : 3;
    const forceCPU = Boolean(options && options.forceCPU);
    const maxDim = Math.max(16, Math.round(Math.max(srcW, srcH) * scale));
    const scaled = scale >= 0.995
      ? { pixels: srcFloats, width: srcW, height: srcH }
      : downsampleFloatRGBA(srcFloats, srcW, srcH, maxDim, { linearInput: Boolean(recipe && recipe.linearInput) });
    const u = buildUniforms(recipe, stats, options);
    const { outW, outH } = resolveCropOutputSize(scaled.width, scaled.height, u);

    if (!forceCPU) {
      const shared = getSharedExportRenderer();
      if (shared) {
        const gpuRes = shared.renderToRGBA16GPU(scaled.pixels, scaled.width, scaled.height, u, outW, outH, channels);
        if (gpuRes) {
          if (scaled.pixels !== srcFloats) scaled.pixels = null;
          return gpuRes;
        }
      }
    }

    const out = new Uint16Array(outW * outH * channels);
    const cpuRes = renderPixelsCPUCore(scaled.pixels, scaled.width, scaled.height, u, out, 65535, channels);
    if (scaled.pixels !== srcFloats) scaled.pixels = null;
    cpuRes.backend = "CPU";
    return cpuRes;
  }

  // ---------- WebGL2 Engine Wrapper (with transparent Canvas2D fallback & context-loss recovery) ----------

  const ZERO_PIXEL_U8 = new Uint8Array(4);
  const ZERO_PIXEL_U16 = new Uint16Array(4);

  let _probedMaxWebGL2Tex = null;
  let _sharedExportRenderer = null;

  function compileProgram(gl, vertSrc, fragSrc, label) {
    const vs = gl.createShader(gl.VERTEX_SHADER);
    gl.shaderSource(vs, vertSrc);
    gl.compileShader(vs);
    if (!gl.getShaderParameter(vs, gl.COMPILE_STATUS)) {
      console.warn(`Unmask ${label} VS error:`, gl.getShaderInfoLog(vs));
      gl.deleteShader(vs);
      return null;
    }

    const fs = gl.createShader(gl.FRAGMENT_SHADER);
    gl.shaderSource(fs, fragSrc);
    gl.compileShader(fs);
    if (!gl.getShaderParameter(fs, gl.COMPILE_STATUS)) {
      console.warn(`Unmask ${label} FS error:`, gl.getShaderInfoLog(fs));
      gl.deleteShader(vs);
      gl.deleteShader(fs);
      return null;
    }

    const prog = gl.createProgram();
    gl.attachShader(prog, vs);
    gl.attachShader(prog, fs);
    gl.linkProgram(prog);
    gl.deleteShader(vs);
    gl.deleteShader(fs);
    if (!gl.getProgramParameter(prog, gl.LINK_STATUS)) {
      console.warn(`Unmask ${label} link error:`, gl.getProgramInfoLog(prog));
      gl.deleteProgram(prog);
      return null;
    }
    return prog;
  }

  function queryUniformLocations(gl, prog) {
    return {
      uTex: gl.getUniformLocation(prog, "uTex"),
      uSrcSize: gl.getUniformLocation(prog, "uSrcSize"),
      uOutSize: gl.getUniformLocation(prog, "uOutSize"),
      uBaseRGB: gl.getUniformLocation(prog, "uBaseRGB"),
      uMedianRGB: gl.getUniformLocation(prog, "uMedianRGB"),
      uSpanRGB: gl.getUniformLocation(prog, "uSpanRGB"),
      uExps: gl.getUniformLocation(prog, "uExps"),
      uTonal: gl.getUniformLocation(prog, "uTonal"),
      uColor: gl.getUniformLocation(prog, "uColor"),
      uSharpness: gl.getUniformLocation(prog, "uSharpness"),
      uModes: gl.getUniformLocation(prog, "uModes"),
      u_cropRect: gl.getUniformLocation(prog, "u_cropRect"),
      u_straighten: gl.getUniformLocation(prog, "u_straighten"),
      u_dispSize: gl.getUniformLocation(prog, "u_dispSize"),
      uLinearInput: gl.getUniformLocation(prog, "uLinearInput"),
    };
  }

  function bindUniforms(gl, locs, srcW, srcH, outW, outH, u) {
    gl.uniform1i(locs.uTex, 0);
    gl.uniform2i(locs.uSrcSize, srcW, srcH);
    gl.uniform2i(locs.uOutSize, outW, outH);
    gl.uniform4fv(locs.uBaseRGB, u.baseRGB);
    gl.uniform4fv(locs.uMedianRGB, u.medianRGB);
    gl.uniform4fv(locs.uSpanRGB, u.spanRGB);
    gl.uniform4fv(locs.uExps, u.exps);
    gl.uniform4fv(locs.uTonal, u.tonal);
    gl.uniform4fv(locs.uColor, u.color);
    gl.uniform1f(locs.uSharpness, u.sharpness);
    gl.uniform4iv(locs.uModes, u.modes);
    if (locs.u_cropRect !== null && locs.u_cropRect !== undefined) {
      gl.uniform4fv(locs.u_cropRect, u.cropRect || [0.0, 0.0, 1.0, 1.0]);
    }
    const turns = (u && u.modes && u.modes.length >= 4) ? (u.modes[3] | 0) : 0;
    const rotW = (turns === 1 || turns === 3) ? srcH : srcW;
    const rotH = (turns === 1 || turns === 3) ? srcW : srcH;
    const deg = finiteClamp(Number(u && u.straightenDegrees), 0.0, -10.0, 10.0);
    const active = Math.abs(deg) > 1e-4 ? 1.0 : 0.0;
    const theta = deg * (Math.PI / 180.0);
    const inscribeScale = active > 0.5 ? computeStraightenInscribeScale(rotW, rotH, deg) : 1.0;
    if (locs.u_straighten !== null && locs.u_straighten !== undefined) {
      gl.uniform4f(locs.u_straighten, Math.cos(theta), Math.sin(theta), inscribeScale, active);
    }
    if (locs.u_dispSize !== null && locs.u_dispSize !== undefined) {
      gl.uniform2f(locs.u_dispSize, rotW, rotH);
    }
    if (locs.uLinearInput !== null && locs.uLinearInput !== undefined) {
      gl.uniform1f(locs.uLinearInput, u && u.linearInput ? 1.0 : 0.0);
    }
  }

  function drainGLErrors(gl) {
    let guard = 0;
    while (gl.getError() !== gl.NO_ERROR && guard++ < 16) {}
  }

  function probeWebGL2MaxTextureSize() {
    if (_probedMaxWebGL2Tex !== null) return _probedMaxWebGL2Tex;
    if (typeof document === "undefined" || typeof document.createElement !== "function") {
      return 0;
    }
    try {
      const c = document.createElement("canvas");
      c.width = 1;
      c.height = 1;
      const gl = c.getContext("webgl2", { alpha: false, antialias: false, depth: false, stencil: false });
      if (!gl) {
        _probedMaxWebGL2Tex = 0;
        return 0;
      }
      const prog = compileProgram(gl, VERT_SRC, FRAG_SRC, "probe");
      const linkOk = Boolean(prog);
      if (prog) gl.deleteProgram(prog);

      const maxTex = linkOk ? (gl.getParameter(gl.MAX_TEXTURE_SIZE) || 4096) : 0;
      const lose = gl.getExtension && gl.getExtension("WEBGL_lose_context");
      if (lose) lose.loseContext();
      _probedMaxWebGL2Tex = maxTex;
      return maxTex;
    } catch (_) {
      _probedMaxWebGL2Tex = 0;
      return 0;
    }
  }

  function getSharedExportRenderer() {
    if (typeof document === "undefined" || typeof document.createElement !== "function") {
      return null;
    }
    if (_sharedExportRenderer) {
      if (_sharedExportRenderer.gl && !_sharedExportRenderer.contextLost && !_sharedExportRenderer.gl.isContextLost()) {
        return _sharedExportRenderer;
      }
      _sharedExportRenderer = null;
    }
    if (probeWebGL2MaxTextureSize() <= 0) return null;
    try {
      const c = document.createElement("canvas");
      c.width = 1;
      c.height = 1;
      const r = new UnmaskRenderer(c);
      if (!r.gl || r.gl.isContextLost()) return null;
      _sharedExportRenderer = r;
      return r;
    } catch (_) {
      return null;
    }
  }

  class UnmaskRenderer {
    constructor(canvas, options = {}) {
      this.canvas = canvas;
      this.gl = null;
      this.program = null;
      this.vao = null;
      this.tex = null;
      this.uniforms = null;
      this.program16 = null;
      this.uniforms16 = null;
      this.fbo16 = null;
      this.fboTex16 = null;
      this._gpu16Failed = false;
      this.contextLost = false;
      this._contextListenersAttached = false;
      this.srcWidth = 0;
      this.srcHeight = 0;
      this.gpuWidth = 0;
      this.gpuHeight = 0;
      this.maxTexSize = 0;
      this.srcFloats = null;
      this.lastParams = null;
      this.backend = "Canvas2D";

      this._onContextLost = (e) => {
        if (e && typeof e.preventDefault === "function") e.preventDefault();
        this.contextLost = true;
        this.program = null;
        this.vao = null;
        this.tex = null;
        this.uniforms = null;
        this.program16 = null;
        this.uniforms16 = null;
        this.fbo16 = null;
        this.fboTex16 = null;
        this.gpuWidth = 0;
        this.gpuHeight = 0;
      };

      this._onContextRestored = () => {
        this.contextLost = false;
        this._initWebGL2();
        if (this.gl && !this.gl.isContextLost() && this.srcFloats && this.srcWidth > 0 && this.srcHeight > 0) {
          this.uploadSource(this.srcFloats, this.srcWidth, this.srcHeight);
          if (this.lastParams) {
            this.render(this.lastParams.recipe, this.lastParams.stats, this.lastParams.options);
          }
        }
      };

      if (!options.forceCPU) {
        // For real DOM canvases, probe shader compilation on a throwaway 1x1 canvas first
        // so this.canvas is never locked to a failing WebGL2 context.
        const isDomCanvas = typeof HTMLCanvasElement !== "undefined" && canvas instanceof HTMLCanvasElement;
        if (!isDomCanvas || probeWebGL2MaxTextureSize() > 0) {
          this._initWebGL2();
        }
      }
    }

    get srcW() { return this.srcWidth; }
    set srcW(v) { this.srcWidth = v; }
    get srcH() { return this.srcHeight; }
    set srcH(v) { this.srcHeight = v; }

    _initWebGL2() {
      try {
        const gl = this.canvas.getContext("webgl2", {
          alpha: false,
          antialias: false,
          depth: false,
          stencil: false,
          preserveDrawingBuffer: true,
        });
        if (!gl || gl.isContextLost()) return;

        const prog = compileProgram(gl, VERT_SRC, FRAG_SRC, "8bit");
        if (!prog) return;

        this.gl = gl;
        this.program = prog;
        this.vao = gl.createVertexArray ? gl.createVertexArray() : null;
        this.tex = gl.createTexture();
        this.program16 = null;
        this.uniforms16 = null;
        this.fbo16 = null;
        this.fboTex16 = null;
        this._gpu16Failed = false;
        this.maxTexSize = gl.getParameter(gl.MAX_TEXTURE_SIZE) || 4096;
        this.uniforms = queryUniformLocations(gl, prog);
        this.backend = "WebGL2 GPU";

        if (!this._contextListenersAttached && this.canvas && typeof this.canvas.addEventListener === "function") {
          this.canvas.addEventListener("webglcontextlost", this._onContextLost, false);
          this.canvas.addEventListener("webglcontextrestored", this._onContextRestored, false);
          this._contextListenersAttached = true;
        }
      } catch (err) {
        console.warn("WebGL2 unavailable, falling back to Canvas2D:", err);
        this.gl = null;
        this.backend = "Canvas2D";
      }
    }

    _ensure16BitResources() {
      if (!this.gl || this.contextLost || this.gl.isContextLost() || this._gpu16Failed) return false;
      if (this.program16 && this.fbo16 && this.fboTex16) return true;
      const gl = this.gl;
      const prog16 = compileProgram(gl, VERT_SRC, FRAG16_SRC, "16bit");
      if (!prog16) {
        this._gpu16Failed = true;
        return false;
      }
      const fbo = gl.createFramebuffer();
      const fboTex = gl.createTexture();
      if (!fbo || !fboTex) {
        gl.deleteProgram(prog16);
        if (fbo) gl.deleteFramebuffer(fbo);
        if (fboTex) gl.deleteTexture(fboTex);
        this._gpu16Failed = true;
        return false;
      }
      this.program16 = prog16;
      this.uniforms16 = queryUniformLocations(gl, prog16);
      this.fbo16 = fbo;
      this.fboTex16 = fboTex;
      return true;
    }

    shrinkSourceTexture() {
      this.srcFloats = null;
      this.srcWidth = 0;
      this.srcHeight = 0;
      this.gpuWidth = 0;
      this.gpuHeight = 0;
      this.lastParams = null;
      if (this.gl && !this.contextLost && !this.gl.isContextLost()) {
        const gl = this.gl;
        if (this.tex) {
          gl.bindTexture(gl.TEXTURE_2D, this.tex);
          gl.pixelStorei(gl.UNPACK_ALIGNMENT, 1);
          gl.texImage2D(gl.TEXTURE_2D, 0, gl.RGBA8, 1, 1, 0, gl.RGBA, gl.UNSIGNED_BYTE, ZERO_PIXEL_U8);
        }
        if (this.fboTex16) {
          gl.bindTexture(gl.TEXTURE_2D, this.fboTex16);
          gl.pixelStorei(gl.UNPACK_ALIGNMENT, 1);
          gl.texImage2D(gl.TEXTURE_2D, 0, gl.RGBA16UI, 1, 1, 0, gl.RGBA_INTEGER, gl.UNSIGNED_SHORT, ZERO_PIXEL_U16);
        }
      }
    }

    clearSource() {
      this.shrinkSourceTexture();
      if (this.gl && !this.contextLost && !this.gl.isContextLost()) {
        const gl = this.gl;
        gl.bindFramebuffer(gl.FRAMEBUFFER, null);
        gl.viewport(0, 0, this.canvas.width || 1, this.canvas.height || 1);
        gl.clearColor(0, 0, 0, 1);
        gl.clear(gl.COLOR_BUFFER_BIT);
      } else if (!this.gl && this.canvas && typeof this.canvas.getContext === "function") {
        const ctx = this.canvas.getContext("2d");
        if (ctx) ctx.clearRect(0, 0, this.canvas.width || 1, this.canvas.height || 1);
      }
    }

    uploadSource(pixelsFloat32, width, height) {
      this.srcFloats = pixelsFloat32;
      this.srcWidth = width;
      this.srcHeight = height;

      if (this.gl && this.tex && !this.contextLost && !this.gl.isContextLost()) {
        const gl = this.gl;
        const maxTex = this.maxTexSize || gl.getParameter(gl.MAX_TEXTURE_SIZE) || 4096;
        let uploadPixels = pixelsFloat32;
        let uploadW = width;
        let uploadH = height;
        if (width > maxTex || height > maxTex) {
          // A WebGL2-bound canvas cannot fall back to getContext("2d") per Canvas spec,
          // so fit the GPU texture cleanly within MAX_TEXTURE_SIZE.
          const fitted = downsampleFloatRGBA(pixelsFloat32, width, height, maxTex);
          uploadPixels = fitted.pixels;
          uploadW = fitted.width;
          uploadH = fitted.height;
        }
        this.gpuWidth = uploadW;
        this.gpuHeight = uploadH;

        drainGLErrors(gl);
        gl.bindTexture(gl.TEXTURE_2D, this.tex);
        gl.pixelStorei(gl.UNPACK_ALIGNMENT, 1);
        gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_MIN_FILTER, gl.NEAREST);
        gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_MAG_FILTER, gl.NEAREST);
        gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_S, gl.CLAMP_TO_EDGE);
        gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_T, gl.CLAMP_TO_EDGE);
        gl.texImage2D(gl.TEXTURE_2D, 0, gl.RGBA32F, uploadW, uploadH, 0, gl.RGBA, gl.FLOAT, uploadPixels);
        if (gl.getError() !== gl.NO_ERROR) {
          // Fallback to normalized RGBA8 texture if a driver rejects RGBA32F
          const u8 = new Uint8Array(uploadW * uploadH * 4);
          for (let i = 0; i < u8.length; i++) u8[i] = Math.round(Math.min(Math.max(uploadPixels[i], 0), 1) * 255);
          gl.texImage2D(gl.TEXTURE_2D, 0, gl.RGBA8, uploadW, uploadH, 0, gl.RGBA, gl.UNSIGNED_BYTE, u8);
        }
      }
    }

    render(recipe, stats, options) {
      if (!this.srcFloats || this.srcWidth < 1 || this.srcHeight < 1) return { width: 0, height: 0 };
      this.lastParams = {
        recipe: Object.assign({}, recipe, {
          crop: recipe && recipe.crop ? Object.assign({}, recipe.crop) : null,
        }),
        stats: Object.assign({}, stats),
        options: options ? Object.assign({}, options) : null,
      };
      if (this.contextLost || (this.gl && this.gl.isContextLost())) {
        return { width: 0, height: 0 };
      }
      const u = buildUniforms(recipe, stats, options);

      if (this.gl && this.program && this.gpuWidth > 0 && this.gpuHeight > 0) {
        const { outW, outH } = resolveCropOutputSize(this.gpuWidth, this.gpuHeight, u);
        if (this.canvas.width !== outW) this.canvas.width = outW;
        if (this.canvas.height !== outH) this.canvas.height = outH;

        const gl = this.gl;
        gl.bindFramebuffer(gl.FRAMEBUFFER, null);
        gl.viewport(0, 0, outW, outH);
        gl.useProgram(this.program);
        if (this.vao) gl.bindVertexArray(this.vao);
        gl.activeTexture(gl.TEXTURE0);
        gl.bindTexture(gl.TEXTURE_2D, this.tex);
        bindUniforms(gl, this.uniforms, this.gpuWidth, this.gpuHeight, outW, outH, u);
        gl.drawArrays(gl.TRIANGLES, 0, 3);
        return { width: outW, height: outH };
      }

      const { outW, outH } = resolveCropOutputSize(this.srcWidth, this.srcHeight, u);
      if (this.canvas.width !== outW) this.canvas.width = outW;
      if (this.canvas.height !== outH) this.canvas.height = outH;

      const ctx = this.canvas.getContext("2d");
      if (!ctx) {
        throw new Error("Canvas2D context unavailable on target canvas");
      }
      const res = renderToImageDataCPU(this.srcFloats, this.srcWidth, this.srcHeight, u);
      ctx.putImageData(new ImageData(res.data, res.width, res.height), 0, 0);
      return { width: outW, height: outH };
    }

    renderToRGBA16GPU(srcFloats, srcW, srcH, u, outW, outH, channels) {
      if (!this.gl || this.contextLost || this.gl.isContextLost() || this._gpu16Failed) return null;
      const gl = this.gl;
      const maxTex = this.maxTexSize || gl.getParameter(gl.MAX_TEXTURE_SIZE) || 4096;
      const maxVP = gl.getParameter(gl.MAX_VIEWPORT_DIMS);
      const maxVPW = maxVP ? maxVP[0] : maxTex;
      const maxVPH = maxVP ? maxVP[1] : maxTex;
      if (srcW < 1 || srcH < 1 || outW < 1 || outH < 1) return null;
      if (srcW > maxTex || srcH > maxTex || outW > maxTex || outH > maxTex || outW > maxVPW || outH > maxVPH) {
        return null;
      }
      if (!this._ensure16BitResources()) return null;

      try {
        drainGLErrors(gl);

        // Upload 32-bit float source strictly as RGBA32F (never degrade 16-bit export to RGBA8)
        gl.bindTexture(gl.TEXTURE_2D, this.tex);
        gl.pixelStorei(gl.UNPACK_ALIGNMENT, 1);
        gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_MIN_FILTER, gl.NEAREST);
        gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_MAG_FILTER, gl.NEAREST);
        gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_S, gl.CLAMP_TO_EDGE);
        gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_T, gl.CLAMP_TO_EDGE);
        gl.texImage2D(gl.TEXTURE_2D, 0, gl.RGBA32F, srcW, srcH, 0, gl.RGBA, gl.FLOAT, srcFloats);
        if (gl.getError() !== gl.NO_ERROR) return null;

        // Allocate core WebGL2 RGBA16UI integer FBO attachment (zero extensions required)
        gl.bindTexture(gl.TEXTURE_2D, this.fboTex16);
        gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_MIN_FILTER, gl.NEAREST);
        gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_MAG_FILTER, gl.NEAREST);
        gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_S, gl.CLAMP_TO_EDGE);
        gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_T, gl.CLAMP_TO_EDGE);
        gl.texImage2D(gl.TEXTURE_2D, 0, gl.RGBA16UI, outW, outH, 0, gl.RGBA_INTEGER, gl.UNSIGNED_SHORT, null);
        if (gl.getError() !== gl.NO_ERROR) return null;

        gl.bindFramebuffer(gl.FRAMEBUFFER, this.fbo16);
        gl.framebufferTexture2D(gl.FRAMEBUFFER, gl.COLOR_ATTACHMENT0, gl.TEXTURE_2D, this.fboTex16, 0);
        if (gl.checkFramebufferStatus(gl.FRAMEBUFFER) !== gl.FRAMEBUFFER_COMPLETE) return null;

        gl.viewport(0, 0, outW, outH);
        gl.useProgram(this.program16);
        if (this.vao) gl.bindVertexArray(this.vao);
        gl.activeTexture(gl.TEXTURE0);
        gl.bindTexture(gl.TEXTURE_2D, this.tex);
        bindUniforms(gl, this.uniforms16, srcW, srcH, outW, outH, u);
        gl.drawArrays(gl.TRIANGLES, 0, 3);
        if (gl.getError() !== gl.NO_ERROR) return null;

        gl.pixelStorei(gl.PACK_ALIGNMENT, 1);
        const out = new Uint16Array(outW * outH * channels);

        // Per WebGL2 / OpenGL ES 3.0 spec: (RGBA_INTEGER, UNSIGNED_INT) is always valid for RGBA16UI;
        // (RGBA_INTEGER, UNSIGNED_SHORT) is valid when reported as the implementation read format/type.
        const implFmt = gl.getParameter(gl.IMPLEMENTATION_COLOR_READ_FORMAT);
        const implType = gl.getParameter(gl.IMPLEMENTATION_COLOR_READ_TYPE);
        let readOk = false;

        if (implFmt === gl.RGBA_INTEGER && implType === gl.UNSIGNED_SHORT) {
          drainGLErrors(gl);
          if (channels === 4) {
            gl.readPixels(0, 0, outW, outH, gl.RGBA_INTEGER, gl.UNSIGNED_SHORT, out);
            readOk = gl.getError() === gl.NO_ERROR;
          } else {
            const stripH = Math.min(outH, Math.max(1, Math.floor((8 * 1024 * 1024) / (outW * 4))));
            const strip = new Uint16Array(outW * stripH * 4);
            readOk = true;
            for (let y = 0; y < outH; y += stripH) {
              const h = Math.min(stripH, outH - y);
              gl.readPixels(0, y, outW, h, gl.RGBA_INTEGER, gl.UNSIGNED_SHORT, strip);
              if (gl.getError() !== gl.NO_ERROR) { readOk = false; break; }
              const pxCount = outW * h;
              let di = y * outW * 3;
              for (let p = 0; p < pxCount; p++) {
                const si = p * 4;
                out[di] = strip[si];
                out[di + 1] = strip[si + 1];
                out[di + 2] = strip[si + 2];
                di += 3;
              }
            }
          }
        }

        if (!readOk) {
          drainGLErrors(gl);
          const stripH = Math.min(outH, Math.max(1, Math.floor((8 * 1024 * 1024) / (outW * 4))));
          const strip = new Uint32Array(outW * stripH * 4);
          for (let y = 0; y < outH; y += stripH) {
            const h = Math.min(stripH, outH - y);
            gl.readPixels(0, y, outW, h, gl.RGBA_INTEGER, gl.UNSIGNED_INT, strip);
            if (gl.getError() !== gl.NO_ERROR) return null;
            const pxCount = outW * h;
            if (channels === 3) {
              let di = y * outW * 3;
              for (let p = 0; p < pxCount; p++) {
                const si = p * 4;
                out[di] = strip[si];
                out[di + 1] = strip[si + 1];
                out[di + 2] = strip[si + 2];
                di += 3;
              }
            } else {
              let di = y * outW * 4;
              const n = pxCount * 4;
              for (let p = 0; p < n; p++) out[di + p] = strip[p];
            }
          }
        }

        return { data: out, width: outW, height: outH, channels, backend: "WebGL2 GPU" };
      } catch (_) {
        return null;
      } finally {
        try {
          gl.bindFramebuffer(gl.FRAMEBUFFER, null);
          this.shrinkSourceTexture();
        } catch (_) {}
      }
    }

    computeHistogram() {
      const hw = 160, hh = 120;
      if (this.contextLost || (this.gl && this.gl.isContextLost()) || !this.canvas || this.canvas.width < 1 || this.canvas.height < 1) {
        return {
          rBins: new Float32Array(64),
          gBins: new Float32Array(64),
          bBins: new Float32Array(64),
          lBins: new Float32Array(64),
        };
      }
      if (!this._histCanvas) {
        this._histCanvas = document.createElement("canvas");
        this._histCanvas.width = hw;
        this._histCanvas.height = hh;
        this._histCtx = this._histCanvas.getContext("2d", { willReadFrequently: true });
      }
      this._histCtx.drawImage(this.canvas, 0, 0, hw, hh);
      const data = this._histCtx.getImageData(0, 0, hw, hh).data;
      return computeHistogramFromRGBA(data, hw, hh);
    }
  }

  function computeHistogramFromRGBA(data, width, height) {
    const rBins = new Float32Array(64);
    const gBins = new Float32Array(64);
    const bBins = new Float32Array(64);
    const lBins = new Float32Array(64);
    if (!data || width < 1 || height < 1 || data.length < width * height * 4) {
      return { rBins, gBins, bBins, lBins };
    }

    const x0 = Math.floor(width * 0.06), x1 = Math.floor(width * 0.94);
    const y0 = Math.floor(height * 0.06), y1 = Math.floor(height * 0.94);
    // Exclude near-white inverted film-holder pixels in the outer 18% perimeter band,
    // while keeping true interior highlights inside the central 64%.
    const inX0 = Math.floor(width * 0.18), inX1 = Math.ceil(width * 0.82);
    const inY0 = Math.floor(height * 0.18), inY1 = Math.ceil(height * 0.82);

    for (let y = y0; y < y1; y++) {
      const outerY = y < inY0 || y >= inY1;
      for (let x = x0; x < x1; x++) {
        const i = (y * width + x) * 4;
        const rv = data[i];
        const gv = data[i + 1];
        const bv = data[i + 2];
        if ((outerY || x < inX0 || x >= inX1) && rv >= 250 && gv >= 250 && bv >= 250) {
          continue;
        }
        const r = rv >> 2;
        const g = gv >> 2;
        const b = bv >> 2;
        const l = Math.min(63, Math.max(0, Math.floor((r * 30 + g * 59 + b * 11) / 100)));
        rBins[r]++; gBins[g]++; bBins[b]++; lBins[l]++;
      }
    }
    let mx = 1.0;
    for (let i = 0; i < 64; i++) {
      if (rBins[i] > mx) mx = rBins[i];
      if (gBins[i] > mx) mx = gBins[i];
      if (bBins[i] > mx) mx = bBins[i];
      if (lBins[i] > mx) mx = lBins[i];
    }
    for (let i = 0; i < 64; i++) {
      rBins[i] /= mx; gBins[i] /= mx; bBins[i] /= mx; lBins[i] /= mx;
    }
    return { rBins, gBins, bBins, lBins };
  }

  // ---------- Pure-JS 8-bit / 16-bit / 32-bit TIFF Decoder (Uncompressed, PackBits, LZW, Deflate, Predictor, Strips & Tiles) ----------

  function decodePackBits(src, offset, byteCount, expectedBytes) {
    const out = new Uint8Array(expectedBytes);
    let sp = offset;
    const end = Math.min(src.length, offset + byteCount);
    let dp = 0;
    while (sp < end && dp < expectedBytes) {
      let n = src[sp++];
      if (n > 127) n -= 256;
      if (n >= 0) {
        const count = n + 1;
        for (let k = 0; k < count && sp < end && dp < expectedBytes; k++) out[dp++] = src[sp++];
      } else if (n !== -128) {
        const count = -n + 1;
        const val = src[sp++];
        for (let k = 0; k < count && dp < expectedBytes; k++) out[dp++] = val;
      }
    }
    return out;
  }

  // TIFF 6.0 §13 LZW (MSB-first bit order, 9..12-bit early-change table growth)
  function decodeTIFFLZW(src, offset, byteCount, expectedBytes) {
    const out = new Uint8Array(expectedBytes);
    const end = Math.min(src.length, offset + byteCount);
    let sp = offset;
    let bitBuf = 0;
    let bitCount = 0;

    function readCode(bits) {
      while (bitCount < bits) {
        if (sp >= end) return -1;
        bitBuf = (bitBuf << 8) | src[sp++];
        bitCount += 8;
      }
      bitCount -= bits;
      const code = (bitBuf >>> bitCount) & ((1 << bits) - 1);
      bitBuf &= (1 << bitCount) - 1;
      return code;
    }

    const prefix = new Int32Array(4096);
    const suffix = new Uint8Array(4096);
    const firstByte = new Uint8Array(4096);
    const stack = new Uint8Array(4096);
    for (let i = 0; i < 256; i++) {
      prefix[i] = -1;
      suffix[i] = i;
      firstByte[i] = i;
    }

    let nextCode = 258;
    let codeSize = 9;
    let prevCode = -1;
    let dp = 0;

    while (dp < expectedBytes) {
      const code = readCode(codeSize);
      if (code < 0 || code === 257) break; // EOF or EOI
      if (code === 256) { // CLEAR
        nextCode = 258;
        codeSize = 9;
        prevCode = -1;
        continue;
      }

      if (prevCode === -1) {
        if (code >= 256) break;
        out[dp++] = code;
        prevCode = code;
        continue;
      }

      let cur = code;
      let spStack = 0;
      let first;
      if (code < nextCode) {
        first = firstByte[code];
        while (cur >= 0 && spStack < 4096) {
          stack[spStack++] = suffix[cur];
          cur = prefix[cur];
        }
      } else if (code === nextCode) {
        first = firstByte[prevCode];
        stack[spStack++] = first;
        cur = prevCode;
        while (cur >= 0 && spStack < 4096) {
          stack[spStack++] = suffix[cur];
          cur = prefix[cur];
        }
      } else {
        break; // Corrupt LZW stream
      }

      while (spStack > 0 && dp < expectedBytes) {
        out[dp++] = stack[--spStack];
      }

      if (nextCode < 4096) {
        prefix[nextCode] = prevCode;
        suffix[nextCode] = first;
        firstByte[nextCode] = firstByte[prevCode];
        nextCode++;
        // TIFF early-change: widen bit width at 511, 1023, 2047
        if (codeSize < 12 && nextCode === ((1 << codeSize) - 1)) {
          codeSize++;
        }
      }
      prevCode = code;
    }

    return out;
  }

  const MAX_TIFF_DIM = 32768;
  const MAX_TIFF_PIXELS = 120_000_000;

  async function inflateStream(slice, format, maxBytes) {
    if (typeof DecompressionStream === "undefined") {
      throw new Error("DecompressionStream unavailable");
    }
    const limit = typeof maxBytes === "number" && Number.isFinite(maxBytes) && maxBytes > 0 ? maxBytes : Infinity;
    const ds = new DecompressionStream(format);
    const writer = ds.writable.getWriter();
    const writeDone = writer.write(slice).then(() => writer.close()).catch(() => {});
    const reader = ds.readable.getReader();
    const chunks = [];
    let total = 0;
    try {
      while (true) {
        const { value, done } = await reader.read();
        if (done) break;
        if (value && value.byteLength) {
          total += value.byteLength;
          if (total > limit) {
            try { await reader.cancel("Decompressed TIFF strip exceeds maximum allowed size"); } catch (_) {}
            try { writer.abort("Decompressed TIFF strip exceeds maximum allowed size").catch(() => {}); } catch (_) {}
            const bombErr = new Error(`TIFF decompression limit exceeded (${total} > ${limit} bytes)`);
            bombErr.isDecompressionBomb = true;
            throw bombErr;
          }
          chunks.push(value);
        }
      }
      await writeDone;
    } finally {
      try { reader.releaseLock(); } catch (_) {}
      try { writer.releaseLock(); } catch (_) {}
    }
    const out = new Uint8Array(total);
    let pos = 0;
    for (let i = 0; i < chunks.length; i++) {
      out.set(chunks[i], pos);
      pos += chunks[i].byteLength;
    }
    return out;
  }

  async function decodeTIFFDeflate(src, offset, byteCount, expectedBytes) {
    const slice = src.subarray(offset, Math.min(src.length, offset + byteCount));
    const maxBytes = expectedBytes + 4096;
    let inflated;
    try {
      inflated = await inflateStream(slice, "deflate", maxBytes);
    } catch (err) {
      if (err && err.isDecompressionBomb) throw err;
      inflated = await inflateStream(slice, "deflate-raw", maxBytes);
    }
    if (inflated.byteLength >= expectedBytes) {
      return inflated.subarray(0, expectedBytes);
    }
    const padded = new Uint8Array(expectedBytes);
    padded.set(inflated, 0);
    return padded;
  }

  function undoTIFFPredictor(buf, rowWidth, numRows, spp, bps, predictor, little, sampleFormat) {
    if (predictor === 1) return buf;
    const bytesPerSample = bps / 8;
    const rowBytes = rowWidth * spp * bytesPerSample;

    if (predictor === 2) {
      if (bps === 8) {
        for (let ry = 0; ry < numRows; ry++) {
          const rowStart = ry * rowBytes;
          const rowEnd = Math.min(rowStart + rowBytes, buf.byteLength);
          for (let i = rowStart + spp; i < rowEnd; i++) {
            buf[i] = (buf[i] + buf[i - spp]) & 0xff;
          }
        }
        return buf;
      }
      if (bps === 16) {
        const sdv = new DataView(buf.buffer, buf.byteOffset, buf.byteLength);
        const samplesPerRow = rowWidth * spp;
        for (let ry = 0; ry < numRows; ry++) {
          const rowStart = ry * rowBytes;
          for (let s = spp; s < samplesPerRow; s++) {
            const p = rowStart + s * 2;
            if (p + 2 > buf.byteLength) break;
            const prev = sdv.getUint16(p - spp * 2, little);
            const diff = sdv.getUint16(p, little);
            sdv.setUint16(p, (prev + diff) & 0xffff, little);
          }
        }
        return buf;
      }
    }

    if (predictor === 3 && bps === 32 && sampleFormat === 3) {
      // Adobe TIFF Technical Note 3 floating-point horizontal differencing
      const samplesPerRow = rowWidth * spp;
      const out = new Uint8Array(buf.byteLength);
      const tmp = new Uint8Array(rowBytes);
      for (let ry = 0; ry < numRows; ry++) {
        const rowStart = ry * rowBytes;
        if (rowStart + rowBytes > buf.byteLength) break;
        tmp.set(buf.subarray(rowStart, rowStart + rowBytes), 0);
        for (let i = spp; i < rowBytes; i++) {
          tmp[i] = (tmp[i] + tmp[i - spp]) & 0xff;
        }
        for (let k = 0; k < samplesPerRow; k++) {
          const b0 = tmp[k];
          const b1 = tmp[samplesPerRow + k];
          const b2 = tmp[samplesPerRow * 2 + k];
          const b3 = tmp[samplesPerRow * 3 + k];
          const dst = rowStart + k * 4;
          if (little) {
            out[dst] = b3; out[dst + 1] = b2; out[dst + 2] = b1; out[dst + 3] = b0;
          } else {
            out[dst] = b0; out[dst + 1] = b1; out[dst + 2] = b2; out[dst + 3] = b3;
          }
        }
      }
      return out;
    }

    return null;
  }

  function applyEXIFOrientationFloats(src, w, h, orient) {
    if (!orient || orient === 1) return { pixels: src, width: w, height: h };
    const swapped = (orient >= 5 && orient <= 8);
    const outW = swapped ? h : w;
    const outH = swapped ? w : h;
    const dst = new Float32Array(outW * outH * 4);
    for (let y = 0; y < h; y++) {
      for (let x = 0; x < w; x++) {
        let dx = x, dy = y;
        if (orient === 2) { dx = w - 1 - x; }
        else if (orient === 3) { dx = w - 1 - x; dy = h - 1 - y; }
        else if (orient === 4) { dy = h - 1 - y; }
        else if (orient === 5) { dx = y; dy = x; }
        else if (orient === 6) { dx = h - 1 - y; dy = x; }
        else if (orient === 7) { dx = h - 1 - y; dy = w - 1 - x; }
        else if (orient === 8) { dx = y; dy = w - 1 - x; }
        const si = (y * w + x) * 4;
        const di = (dy * outW + dx) * 4;
        dst[di] = src[si]; dst[di + 1] = src[si + 1]; dst[di + 2] = src[si + 2]; dst[di + 3] = 1.0;
      }
    }
    return { pixels: dst, width: outW, height: outH };
  }

  // Safe bounds-checked ICC v2/v4 TRC parser: returns true if embedded profile specifies
  // linear (gamma ~1.0) TRC on rTRC/gTRC/bTRC (or grayscale kTRC), e.g. SilverFast HDR linear TIFFs.
  function isLinearICCProfile(bytes) {
    if (!bytes || !(bytes instanceof Uint8Array) || bytes.byteLength < 132) return false;
    const dv = new DataView(bytes.buffer, bytes.byteOffset, bytes.byteLength);
    const rawCount = dv.getUint32(128, false);
    const tagCount = Math.min(rawCount, 256);
    if (132 + tagCount * 12 > bytes.byteLength) return false;

    function readSig(off) {
      return String.fromCharCode(bytes[off], bytes[off + 1], bytes[off + 2], bytes[off + 3]);
    }

    function isLinearTRC(off, size) {
      if (off < 0 || size < 12 || off + size > bytes.byteLength) return false;
      const typeSig = readSig(off);
      if (typeSig === "curv") {
        const cnt = dv.getUint32(off + 8, false);
        if (cnt === 0) return true;
        if (cnt === 1 && size >= 14) {
          const gamma = dv.getUint16(off + 12, false) / 256.0;
          return gamma >= 0.98 && gamma <= 1.05;
        }
        if (cnt === 2 && size >= 16) {
          return dv.getUint16(off + 12, false) === 0 && dv.getUint16(off + 14, false) === 65535;
        }
        return false;
      }
      if (typeSig === "para") {
        const funcType = dv.getUint16(off + 8, false);
        if (funcType === 0 && size >= 16) {
          const g = dv.getInt32(off + 12, false) / 65536.0;
          return g >= 0.98 && g <= 1.05;
        }
        return false;
      }
      return false;
    }

    const found = {};
    for (let i = 0; i < tagCount; i++) {
      const ep = 132 + i * 12;
      const sig = readSig(ep);
      if (sig === "rTRC" || sig === "gTRC" || sig === "bTRC" || sig === "kTRC") {
        const off = dv.getUint32(ep + 4, false);
        const size = dv.getUint32(ep + 8, false);
        found[sig] = isLinearTRC(off, size);
      }
    }
    if (found.rTRC !== undefined && found.gTRC !== undefined && found.bTRC !== undefined) {
      return Boolean(found.rTRC && found.gTRC && found.bTRC);
    }
    if (found.kTRC !== undefined && found.rTRC === undefined && found.gTRC === undefined && found.bTRC === undefined) {
      return Boolean(found.kTRC);
    }
    return false;
  }

  const UNSUPPORTED_COMPRESSED_DNG_MSG =
    "This compressed DNG variant is not supported in the browser yet. Try saving as an uncompressed DNG or use the native Mac app.";

  async function decodeTIFF(arrayBuffer, options) {
    const allowLinearDNG = Boolean(options && options.allowLinearDNG);
    const dv = new DataView(arrayBuffer);
    const u8 = new Uint8Array(arrayBuffer);
    if (dv.byteLength < 8) return null;

    const b0 = dv.getUint8(0), b1 = dv.getUint8(1);
    const little = (b0 === 0x49 && b1 === 0x49);
    const big = (b0 === 0x4d && b1 === 0x4d);
    if (!little && !big) return null;
    if (dv.getUint16(2, little) !== 42) return null;

    const ifd0Off = dv.getUint32(4, little);
    if (ifd0Off + 2 > dv.byteLength) return null;

    const neededTags = new Set([
      254, 256, 257, 258, 259, 262, 273, 274, 277, 278, 279,
      284, 317, 322, 323, 324, 325, 330, 339, 34675, 50714, 50717,
    ]);
    const typeSizes = { 1: 1, 2: 1, 3: 2, 4: 4, 5: 8, 6: 1, 7: 1, 8: 2, 9: 4, 10: 8, 11: 4, 12: 8, 13: 4 };

    const firstVal = (arr, def) =>
      (Array.isArray(arr) && arr.length > 0 && Number.isFinite(arr[0]) ? arr[0] : def);

    function readValues(type, count, valOff) {
      if (!(count >= 1 && count <= 131072)) return [];
      const sz = typeSizes[type] || 1;
      const total = sz * count;
      if (!(total > 0)) return [];
      const base = total <= 4 ? valOff : dv.getUint32(valOff, little);
      if (base < 0 || base + total > dv.byteLength) return [];
      const arr = [];
      for (let i = 0; i < count; i++) {
        const p = base + i * sz;
        if (p + sz > dv.byteLength) break;
        const v =
          (type === 1 || type === 2 || type === 7) ? dv.getUint8(p) :
          (type === 6) ? dv.getInt8(p) :
          (type === 3) ? dv.getUint16(p, little) :
          (type === 8) ? dv.getInt16(p, little) :
          (type === 4 || type === 13) ? dv.getUint32(p, little) :
          (type === 9) ? dv.getInt32(p, little) :
          (type === 5) ? (dv.getUint32(p, little) / (dv.getUint32(p + 4, little) || 1)) :
          (type === 10) ? (dv.getInt32(p, little) / (dv.getUint32(p + 4, little) || 1)) :
          (type === 11) ? dv.getFloat32(p, little) :
          (type === 12) ? dv.getFloat64(p, little) :
          dv.getUint8(p);
        arr.push(Number.isFinite(v) ? v : 0);
      }
      return arr;
    }

    function readRawBytes(type, count, valOff) {
      if (!(count >= 1 && count <= 16777216)) return null;
      const sz = typeSizes[type] || 1;
      const total = sz * count;
      if (!(total > 0 && total <= 16777216)) return null;
      const base = total <= 4 ? valOff : dv.getUint32(valOff, little);
      if (base < 0 || base + total > dv.byteLength) return null;
      return u8.subarray(base, base + total);
    }

    function parseIFD(off) {
      if (off < 8 || off + 2 > dv.byteLength) return null;
      const numEntries = dv.getUint16(off, little);
      if (off + 2 + numEntries * 12 > dv.byteLength) return null;
      const outTags = {};
      for (let i = 0; i < numEntries; i++) {
        const ep = off + 2 + i * 12;
        const tag = dv.getUint16(ep, little);
        if (!neededTags.has(tag)) continue;
        const type = dv.getUint16(ep + 2, little);
        const count = dv.getUint32(ep + 4, little);
        if (tag === 34675) {
          outTags[34675] = readRawBytes(type, count, ep + 8);
        } else {
          outTags[tag] = readValues(type, count, ep + 8);
        }
      }
      const nextPos = off + 2 + numEntries * 12;
      const nextIFD = nextPos + 4 <= dv.byteLength ? dv.getUint32(nextPos, little) : 0;
      return { tags: outTags, nextIFD };
    }

    const ifd0 = parseIFD(ifd0Off);
    if (!ifd0) return null;
    const ifd0Tags = ifd0.tags;
    let tags = ifd0Tags;

    if (allowLinearDNG) {
      const candidates = [];
      const visited = new Set([ifd0Off]);
      candidates.push(ifd0Tags);

      const subList = Array.isArray(ifd0Tags[330]) ? ifd0Tags[330] : [];
      for (let i = 0; i < subList.length && candidates.length < 16; i++) {
        const subOff = subList[i];
        if (!subOff || visited.has(subOff)) continue;
        visited.add(subOff);
        const sub = parseIFD(subOff);
        if (sub) candidates.push(sub.tags);
      }
      let chainOff = ifd0.nextIFD;
      while (chainOff && !visited.has(chainOff) && candidates.length < 16) {
        visited.add(chainOff);
        const next = parseIFD(chainOff);
        if (!next) break;
        candidates.push(next.tags);
        chainOff = next.nextIFD;
      }

      // Inspect highest-resolution / primary (NewSubfileType == 0) image first so Bayer CFA
      // compressed DNGs do not silently decode an embedded IFD0 thumbnail.
      const sized = candidates
        .map((t) => {
          const w = firstVal(t[256], 0);
          const h = firstVal(t[257], 0);
          const subType = firstVal(t[254], 0);
          const photoVal = firstVal(t[262], 2);
          const bpsLen = Array.isArray(t[258]) && t[258].length > 0 ? t[258].length : 1;
          const sppVal = firstVal(t[277], bpsLen);
          return { t, w, h, area: w * h, subType, photoVal, sppVal };
        })
        .filter((c) => Number.isInteger(c.w) && c.w >= 1 && Number.isInteger(c.h) && c.h >= 1);

      if (sized.length === 0) {
        throw new Error(UNSUPPORTED_COMPRESSED_DNG_MSG);
      }

      // Prefer full-res primary images (NewSubfileType === 0), ordered by pixel area descending
      sized.sort((a, b) => {
        const aPrim = a.subType === 0 ? 1 : 0;
        const bPrim = b.subType === 0 ? 1 : 0;
        if (aPrim !== bPrim) return bPrim - aPrim;
        return b.area - a.area;
      });

      const primary = sized[0];
      if ((primary.photoVal !== 34892 && primary.photoVal !== 2) || !(Number.isInteger(primary.sppVal) && primary.sppVal >= 3)) {
        throw new Error(UNSUPPORTED_COMPRESSED_DNG_MSG);
      }
      tags = primary.t;
    }

    const coreTags = [256, 257, 258, 259, 262, 273, 277, 278, 279, 284, 317, 322, 323, 324, 325, 339];
    for (let i = 0; i < coreTags.length; i++) {
      const tv = tags[coreTags[i]];
      if (tv !== undefined && (!Array.isArray(tv) || tv.length === 0)) {
        return null;
      }
    }

    const width = firstVal(tags[256], 0);
    const height = firstVal(tags[257], 0);
    const bpsArr = (Array.isArray(tags[258]) && tags[258].length > 0) ? tags[258] : [8];
    const bps = firstVal(bpsArr, 8);
    const compression = firstVal(tags[259], 1);
    const photo = firstVal(tags[262], 2);
    const stripOffsets = Array.isArray(tags[273]) ? tags[273] : [];
    const orientation = firstVal(tags[274], firstVal(ifd0Tags[274], 1));
    const spp = firstVal(tags[277], photo === 2 ? Math.max(bpsArr.length, 3) : bpsArr.length);
    const rawRowsPerStrip = firstVal(tags[278], 0);
    const rowsPerStrip = (Number.isInteger(rawRowsPerStrip) && rawRowsPerStrip >= 1) ? rawRowsPerStrip : height;
    const stripByteCounts = Array.isArray(tags[279]) ? tags[279] : [];
    const planar = firstVal(tags[284], 1);
    const predictor = firstVal(tags[317], 1);
    const tileWidth = firstVal(tags[322], 0);
    const tileLength = firstVal(tags[323], 0);
    const tileOffsets = Array.isArray(tags[324]) ? tags[324] : [];
    const tileByteCounts = Array.isArray(tags[325]) ? tags[325] : [];
    const sampleFormat = firstVal(tags[339], 1); // 1 = uint, 3 = IEEE float
    const iccBytes = tags[34675] || ifd0Tags[34675] || null;

    const isTiled = tileOffsets.length > 0;
    const isLinearDNG = allowLinearDNG && (photo === 34892 || (photo === 2 && spp >= 3));

    if (!(Number.isInteger(width) && width >= 1 && width <= MAX_TIFF_DIM)) return null;
    if (!(Number.isInteger(height) && height >= 1 && height <= MAX_TIFF_DIM)) return null;
    if (!(width * height <= MAX_TIFF_PIXELS)) return null;
    if (!isTiled && stripOffsets.length === 0) {
      if (allowLinearDNG) throw new Error(UNSUPPORTED_COMPRESSED_DNG_MSG);
      return null;
    }
    if (isTiled) {
      if (!(Number.isInteger(tileWidth) && tileWidth >= 1 && tileWidth <= MAX_TIFF_DIM &&
            Number.isInteger(tileLength) && tileLength >= 1 && tileLength <= MAX_TIFF_DIM &&
            tileWidth * tileLength <= MAX_TIFF_PIXELS)) {
        return null;
      }
    }
    if (!(Number.isInteger(spp) && spp >= 1 && spp <= 16)) return null;
    if (photo === 2 && spp < 3) return null;
    if (planar !== 1) {
      if (allowLinearDNG) throw new Error(UNSUPPORTED_COMPRESSED_DNG_MSG);
      return null;
    }
    if (compression !== 1 && compression !== 5 && compression !== 8 && compression !== 32946 && compression !== 32773) {
      if (allowLinearDNG) throw new Error(UNSUPPORTED_COMPRESSED_DNG_MSG);
      return null;
    }
    if (bps !== 8 && bps !== 16 && !(bps === 32 && sampleFormat === 3)) {
      if (allowLinearDNG) throw new Error(UNSUPPORTED_COMPRESSED_DNG_MSG);
      return null;
    }
    for (let i = 1; i < bpsArr.length; i++) if (bpsArr[i] !== bps) return null;
    if (allowLinearDNG) {
      if ((photo !== 34892 && photo !== 2) || spp < 3) {
        throw new Error(UNSUPPORTED_COMPRESSED_DNG_MSG);
      }
    } else if (photo !== 1 && photo !== 2 && photo !== 0) {
      return null;
    }
    if (predictor !== 1 && !(predictor === 2 && (bps === 8 || bps === 16)) && !(predictor === 3 && bps === 32 && sampleFormat === 3)) {
      if (allowLinearDNG) throw new Error(UNSUPPORTED_COMPRESSED_DNG_MSG);
      return null;
    }

    const bytesPerSample = bps / 8;
    const defaultWhite = (bps === 32 && sampleFormat === 3) ? 1.0 : ((1 << bps) - 1);
    const blTag = tags[50714] || ifd0Tags[50714] || null;
    const wlTag = tags[50717] || ifd0Tags[50717] || null;
    const dngBlack = [0.0, 0.0, 0.0];
    const dngInvRange = [1.0 / defaultWhite, 1.0 / defaultWhite, 1.0 / defaultWhite];
    if (isLinearDNG) {
      for (let c = 0; c < 3; c++) {
        const bl = (blTag && blTag.length > 0) ? (blTag.length >= 3 ? blTag[c] : blTag[0]) : 0.0;
        const wl = (wlTag && wlTag.length > 0) ? (wlTag.length >= 3 ? wlTag[c] : wlTag[0]) : defaultWhite;
        dngBlack[c] = Number.isFinite(bl) ? bl : 0.0;
        const range = (Number.isFinite(wl) ? wl : defaultWhite) - dngBlack[c];
        dngInvRange[c] = 1.0 / Math.max(range, 1e-6);
      }
    }

    async function decompressBlock(off, cnt, expected, blockW, blockH) {
      if (off < 0 || off >= u8.length) return null;
      const avail = Math.min(u8.length - off, cnt > 0 ? cnt : (compression === 1 ? expected : u8.length - off));
      let raw;
      if (compression === 1) {
        const sub = u8.subarray(off, Math.min(u8.length, off + expected));
        raw = predictor !== 1 ? sub.slice() : sub;
      } else if (compression === 32773) {
        raw = decodePackBits(u8, off, avail, expected);
      } else if (compression === 5) {
        raw = decodeTIFFLZW(u8, off, avail, expected);
      } else {
        raw = await decodeTIFFDeflate(u8, off, avail, expected);
      }
      if (!raw) return null;
      return undoTIFFPredictor(raw, blockW, blockH, spp, bps, predictor, little, sampleFormat);
    }

    function writeBlockToPixels(blockBuf, blockW, dstX0, dstY0, copyW, copyH, pixels) {
      const blockRowBytes = blockW * spp * bytesPerSample;
      const sdv = new DataView(blockBuf.buffer, blockBuf.byteOffset, blockBuf.byteLength);
      for (let ry = 0; ry < copyH; ry++) {
        const y = dstY0 + ry;
        const rowOff = ry * blockRowBytes;
        for (let rx = 0; rx < copyW; rx++) {
          const base = rowOff + rx * spp * bytesPerSample;
          const readRaw = (ch) => {
            const p = base + ch * bytesPerSample;
            if (p + bytesPerSample > blockBuf.byteLength) return 0;
            if (bps === 8) return blockBuf[p];
            if (bps === 16) return sdv.getUint16(p, little);
            const f = sdv.getFloat32(p, little);
            return Number.isFinite(f) ? f : 0.0;
          };
          let r, g, b;
          if (isLinearDNG) {
            const lr = (readRaw(0) - dngBlack[0]) * dngInvRange[0];
            const lg = (readRaw(1) - dngBlack[1]) * dngInvRange[1];
            const lb = (readRaw(2) - dngBlack[2]) * dngInvRange[2];
            r = linToSrgb(lr < 0 ? 0 : (lr > 1 ? 1 : lr));
            g = linToSrgb(lg < 0 ? 0 : (lg > 1 ? 1 : lg));
            b = linToSrgb(lb < 0 ? 0 : (lb > 1 ? 1 : lb));
          } else if (spp === 1 || photo === 0 || photo === 1) {
            let v = readRaw(0) / defaultWhite;
            if (photo === 0) v = 1.0 - v;
            r = g = b = v;
          } else {
            r = readRaw(0) / defaultWhite;
            g = readRaw(1) / defaultWhite;
            b = readRaw(2) / defaultWhite;
          }
          const oi = (y * width + (dstX0 + rx)) * 4;
          pixels[oi] = r; pixels[oi + 1] = g; pixels[oi + 2] = b; pixels[oi + 3] = 1.0;
        }
      }
    }

    const pixels = new Float32Array(width * height * 4);

    try {
      if (isTiled) {
        const tilesAcross = Math.ceil(width / tileWidth);
        const tilesDown = Math.ceil(height / tileLength);
        const tileRowBytes = tileWidth * spp * bytesPerSample;
        const expectedTile = tileLength * tileRowBytes;
        for (let ty = 0; ty < tilesDown; ty++) {
          const y0 = ty * tileLength;
          const validH = Math.min(tileLength, height - y0);
          for (let tx = 0; tx < tilesAcross; tx++) {
            const tIdx = ty * tilesAcross + tx;
            if (tIdx >= tileOffsets.length) break;
            const x0 = tx * tileWidth;
            const validW = Math.min(tileWidth, width - x0);
            const blockBuf = await decompressBlock(tileOffsets[tIdx], tileByteCounts[tIdx] || 0, expectedTile, tileWidth, tileLength);
            if (!blockBuf) return null;
            writeBlockToPixels(blockBuf, tileWidth, x0, y0, validW, validH, pixels);
          }
        }
      } else {
        const rowBytes = width * spp * bytesPerSample;
        let curY = 0;
        for (let s = 0; s < stripOffsets.length && curY < height; s++) {
          const stripRows = Math.min(rowsPerStrip, height - curY);
          const expected = stripRows * rowBytes;
          const blockBuf = await decompressBlock(stripOffsets[s], stripByteCounts[s] || 0, expected, width, stripRows);
          if (!blockBuf) return null;
          writeBlockToPixels(blockBuf, width, 0, curY, width, stripRows, pixels);
          curY += stripRows;
        }
      }
    } catch (_) {
      return null;
    }

    let autoLinearized = false;
    if (!isLinearDNG && iccBytes && isLinearICCProfile(iccBytes)) {
      const pxCount = width * height;
      for (let i = 0; i < pxCount; i++) {
        const oi = i * 4;
        pixels[oi]     = linToSrgb(pixels[oi]);
        pixels[oi + 1] = linToSrgb(pixels[oi + 1]);
        pixels[oi + 2] = linToSrgb(pixels[oi + 2]);
      }
      autoLinearized = true;
    }

    const oriented = applyEXIFOrientationFloats(pixels, width, height, orientation);
    oriented.bitDepth = bps;
    oriented.autoLinearized = autoLinearized || isLinearDNG;
    oriented.isLinearDNG = isLinearDNG;
    return oriented;
  }

  // ---------- Image Loader (JPEG / PNG / WebP / 8-, 16- & 32-bit TIFF) ----------

  function downsampleFloatRGBA(src, srcW, srcH, maxDim, options) {
    const scale = Math.min(1.0, maxDim / Math.max(srcW, srcH));
    if (scale >= 0.999) return { pixels: src, width: srcW, height: srcH };
    const linearInput = Boolean(options && options.linearInput);
    const dstW = Math.max(1, Math.round(srcW * scale));
    const dstH = Math.max(1, Math.round(srcH * scale));
    const dst = new Float32Array(dstW * dstH * 4);
    for (let dy = 0; dy < dstH; dy++) {
      const y0 = Math.floor((dy * srcH) / dstH);
      const y1 = Math.min(srcH, Math.max(y0 + 1, Math.floor(((dy + 1) * srcH) / dstH)));
      for (let dx = 0; dx < dstW; dx++) {
        const x0 = Math.floor((dx * srcW) / dstW);
        const x1 = Math.min(srcW, Math.max(x0 + 1, Math.floor(((dx + 1) * srcW) / dstW)));
        let sr = 0, sg = 0, sb = 0, n = 0;
        for (let sy = y0; sy < y1; sy++) {
          const ro = sy * srcW;
          for (let sx = x0; sx < x1; sx++) {
            const si = (ro + sx) * 4;
            if (linearInput) {
              sr += Number.isFinite(src[si]) && src[si] > 0 ? src[si] : 0;
              sg += Number.isFinite(src[si + 1]) && src[si + 1] > 0 ? src[si + 1] : 0;
              sb += Number.isFinite(src[si + 2]) && src[si + 2] > 0 ? src[si + 2] : 0;
            } else {
              sr += srgbToLin(src[si]);
              sg += srgbToLin(src[si + 1]);
              sb += srgbToLin(src[si + 2]);
            }
            n++;
          }
        }
        const di = (dy * dstW + dx) * 4;
        if (linearInput) {
          dst[di]     = sr / n;
          dst[di + 1] = sg / n;
          dst[di + 2] = sb / n;
        } else {
          dst[di]     = linToExtendedSrgb(sr / n);
          dst[di + 1] = linToExtendedSrgb(sg / n);
          dst[di + 2] = linToExtendedSrgb(sb / n);
        }
        dst[di + 3] = 1.0;
      }
    }
    return { pixels: dst, width: dstW, height: dstH };
  }

  async function decodeViaBrowserImage(blobOrUrl) {
    let url = typeof blobOrUrl === "string" ? blobOrUrl : URL.createObjectURL(blobOrUrl);
    const shouldRevoke = typeof blobOrUrl !== "string";
    let c = null;
    try {
      const img = await new Promise((resolve, reject) => {
        const el = new Image();
        el.onload = () => resolve(el);
        el.onerror = () => reject(new Error("Browser could not decode image"));
        el.src = url;
      });
      const w = img.naturalWidth;
      const h = img.naturalHeight;
      if (w < 1 || h < 1) throw new Error("Empty image dimensions");
      c = document.createElement("canvas");
      c.width = w; c.height = h;
      const ctx = c.getContext("2d", { willReadFrequently: true });
      if (!ctx) throw new Error("Canvas2D context unavailable");
      // Composite transparent PNGs over opaque black so borders invert cleanly to white
      ctx.fillStyle = "#000000";
      ctx.fillRect(0, 0, w, h);
      ctx.drawImage(img, 0, 0, w, h);
      const imgData = ctx.getImageData(0, 0, w, h).data;
      const floats = new Float32Array(w * h * 4);
      const inv255 = 1.0 / 255.0;
      for (let i = 0; i < w * h; i++) {
        const k = i * 4;
        floats[k]     = imgData[k] * inv255;
        floats[k + 1] = imgData[k + 1] * inv255;
        floats[k + 2] = imgData[k + 2] * inv255;
        floats[k + 3] = 1.0;
      }
      return { pixels: floats, width: w, height: h, nativeWidth: w, nativeHeight: h, bitDepth: 8 };
    } finally {
      if (c) { c.width = 1; c.height = 1; }
      if (shouldRevoke) URL.revokeObjectURL(url);
    }
  }

  async function decodeFile(file, options) {
    if (global.UnmaskRawDecoder && global.UnmaskRawDecoder.isRawFile(file)) {
      try {
        return await global.UnmaskRawDecoder.decodeRawFile(file, options);
      } catch (err) {
        const rawExt = (file.name.split(".").pop() || "").toLowerCase();
        if (rawExt === "dng" && (!err || err.name !== "AbortError")) {
          const buf = await file.arrayBuffer();
          const dng = await decodeTIFF(buf, { allowLinearDNG: true });
          if (dng) {
            return {
              pixels: dng.pixels,
              width: dng.width,
              height: dng.height,
              nativeWidth: dng.width,
              nativeHeight: dng.height,
              bitDepth: dng.bitDepth || 16,
              autoLinearized: Boolean(dng.autoLinearized),
              isLinearDNG: Boolean(dng.isLinearDNG),
            };
          }
        }
        throw err;
      }
    }
    const ext = (file.name.split(".").pop() || "").toLowerCase();
    if (ext === "tif" || ext === "tiff") {
      const buf = await file.arrayBuffer();
      const tiff = await decodeTIFF(buf);
      if (tiff) {
        return {
          pixels: tiff.pixels,
          width: tiff.width,
          height: tiff.height,
          nativeWidth: tiff.width,
          nativeHeight: tiff.height,
          bitDepth: tiff.bitDepth || 16,
          autoLinearized: Boolean(tiff.autoLinearized),
        };
      }
      // Fallback to native browser TIFF decoding
      return decodeViaBrowserImage(file);
    }
    return decodeViaBrowserImage(file);
  }

  async function exportProcessedBlob(fullFloats, fullW, fullH, recipe, stats, format, quality, scaleFactor, metadata) {
    const clampedScale = Math.min(Math.max(scaleFactor, 0.25), 1.0);

    if (format === "tiff") {
      if (!global.UnmaskEncoders || typeof global.UnmaskEncoders.encodeTIFF16 !== "function") {
        throw new Error("16-bit TIFF encoder not loaded");
      }
      const res16 = renderToRGBA16(fullFloats, fullW, fullH, recipe, stats, { scale: clampedScale, channels: 3 });
      const blob = global.UnmaskEncoders.encodeTIFF16(res16.data, res16.width, res16.height, metadata);
      return { blob, width: res16.width, height: res16.height };
    }

    const maxDim = Math.max(16, Math.round(Math.max(fullW, fullH) * clampedScale));
    const scaled = clampedScale >= 0.995
      ? { pixels: fullFloats, width: fullW, height: fullH }
      : downsampleFloatRGBA(fullFloats, fullW, fullH, maxDim, { linearInput: Boolean(recipe && recipe.linearInput) });

    const mime = format === "png" ? "image/png" : "image/jpeg";
    const q = format === "png" ? undefined : Math.min(Math.max(quality, 0.50), 1.0);

    const shared = getSharedExportRenderer();
    let useGPU = false;
    if (shared && shared.gl && !shared.contextLost && !shared.gl.isContextLost()) {
      const gl = shared.gl;
      const maxTex = shared.maxTexSize || gl.getParameter(gl.MAX_TEXTURE_SIZE) || 4096;
      const maxVP = gl.getParameter(gl.MAX_VIEWPORT_DIMS);
      const maxVPW = maxVP ? maxVP[0] : maxTex;
      const maxVPH = maxVP ? maxVP[1] : maxTex;
      const expDims = getCroppedDimensions(scaled.width, scaled.height, recipe, 1.0);
      useGPU = (
        scaled.width <= maxTex && scaled.height <= maxTex &&
        expDims.width <= maxTex && expDims.height <= maxTex &&
        expDims.width <= maxVPW && expDims.height <= maxVPH
      );
    }

    let dims;
    let blob;
    let gpuDone = false;
    if (useGPU) {
      try {
        shared.uploadSource(scaled.pixels, scaled.width, scaled.height);
        dims = shared.render(recipe, stats);
        const dbW = shared.gl ? shared.gl.drawingBufferWidth : 0;
        const dbH = shared.gl ? shared.gl.drawingBufferHeight : 0;
        if (dims.width > 0 && dims.height > 0 && dbW === dims.width && dbH === dims.height) {
          if (scaled.pixels !== fullFloats) scaled.pixels = null;
          // Immediately shrink source RGBA32F VRAM texture back to 1x1 before async toBlob()
          shared.shrinkSourceTexture();
          blob = await new Promise((resolve, reject) => {
            shared.canvas.toBlob((b) => (b ? resolve(b) : reject(new Error("Export failed"))), mime, q);
          });
          gpuDone = true;
        }
      } finally {
        shared.shrinkSourceTexture();
        shared.canvas.width = 1;
        shared.canvas.height = 1;
      }
    }
    if (!gpuDone) {
      const offscreen = document.createElement("canvas");
      const cpuRenderer = new UnmaskRenderer(offscreen, { forceCPU: true });
      try {
        cpuRenderer.uploadSource(scaled.pixels, scaled.width, scaled.height);
        if (scaled.pixels !== fullFloats) scaled.pixels = null;
        dims = cpuRenderer.render(recipe, stats);
        cpuRenderer.srcFloats = null;
        blob = await new Promise((resolve, reject) => {
          offscreen.toBlob((b) => (b ? resolve(b) : reject(new Error("Export failed"))), mime, q);
        });
      } finally {
        cpuRenderer.srcFloats = null;
        offscreen.width = 1;
        offscreen.height = 1;
      }
    }

    if (format !== "png" && metadata && global.UnmaskEncoders && typeof global.UnmaskEncoders.injectJPEGExif === "function") {
      blob = await global.UnmaskEncoders.injectJPEGExif(blob, metadata);
    }
    return { blob, width: dims.width, height: dims.height };
  }

  global.UnmaskConverter = {
    EXP_R, EXP_G, EXP_B,
    MAX_TIFF_DIM, MAX_TIFF_PIXELS,
    srgbToLin,
    linToSrgb,
    linToExtendedSrgb,
    srgbLinToRec2020,
    rec2020ToSrgbLin,
    printToneSpline,
    analyzeFrame,
    analyzeRoll,
    applyRoll,
    isNeutralSilverBW,
    computeStraightenInscribeScale,
    displayUVToSourceUV,
    sourceCoordinates,
    sampleFilmBase,
    sampleSourcePatchMedian,
    solveNeutralWhiteBalance,
    normalizeCrop,
    getCroppedDimensions,
    defaultRecipe,
    buildUniforms,
    renderPixelsCPUCore,
    renderToImageDataCPU,
    renderToRGBA16,
    computeHistogramFromRGBA,
    UnmaskRenderer,
    isLinearICCProfile,
    decodeTIFF,
    decodeFile,
    decodeViaBrowserImage,
    downsampleFloatRGBA,
    exportProcessedBlob,
  };
})(typeof window !== "undefined" ? window : globalThis);
