/* Unmask Archival Editorial Studio Controller
   Uses ./converter.js & ./sample-data.js — 100% client-side, zero uploads. */

(function () {
  "use strict";

  const C = window.UnmaskConverter;
  const RAW_EXTENSIONS = new Set([
    "nef", "nrw", "cr2", "cr3", "arw", "dng", "raf", "orf",
    "rw2", "pef", "srw", "erf", "3fr", "fff", "iiq", "mos", "rwl",
  ]);
  const PREVIEW_MAX_DIM = 1800;

  const state = {
    loaded: false,
    title: "Mediterranean_C41",
    fullPixels: null,
    fullWidth: 0,
    fullHeight: 0,
    previewPixels: null,
    previewWidth: 0,
    previewHeight: 0,
    stats: null,
    recipe: C.defaultRecipe(),
    isPickingBase: false,
    exportFormat: "jpeg",
    exportQuality: 98,
    exportScale: 100,
    isExporting: false,
  };

  const $ = (id) => document.getElementById(id);
  const previewCanvas = $("previewCanvas");
  const histCanvas = $("histogramCanvas");
  const stageCol = $("stageCol");
  const emptyState = $("emptyState");
  const rawNotice = $("rawNotice");
  const rawNoticeText = $("rawNoticeText");
  const hudPill = $("hudPill");
  const stateBadge = $("stateBadge");
  const statusPill = $("statusPill");
  const stageInfo = $("stageInfo");
  const fileInput = $("fileInput");
  const baseChip = $("baseChip");
  const baseSwatch = $("baseSwatch");
  const baseModeLabel = $("baseModeLabel");
  const exportBtn = $("exportBtn");
  const exportDims = $("exportDims");
  const qualityRow = $("qualityRow");
  const editCountBadge = $("editCountBadge");
  const liveAnnounce = $("liveAnnounce");

  const btnBeforeAfter = $("btnBeforeAfter");
  const btnFlipH = $("btnFlipH");
  const btnRotate = $("btnRotate");
  const btnPickBase = $("btnPickBase");
  const btnReset = $("btnReset");
  const btnResetBase = $("btnResetBase");

  const renderer = new C.UnmaskRenderer(previewCanvas);
  let renderScheduled = false;

  const SLIDERS = [
    { id: "slDensity",    key: "refExponent", def: 1.0, fmt: (v) => v.toFixed(2) },
    { id: "slExposure",   key: "exposure",    def: 0,   fmt: (v) => (v > 0 ? `+${v}` : `${v}`) },
    { id: "slContrast",   key: "contrast",    def: 0,   fmt: (v) => (v > 0 ? `+${v}` : `${v}`) },
    { id: "slHighlights", key: "highlights",  def: 0,   fmt: (v) => (v > 0 ? `+${v}` : `${v}`) },
    { id: "slShadows",    key: "shadows",     def: 0,   fmt: (v) => (v > 0 ? `+${v}` : `${v}`) },
    { id: "slBlacks",     key: "blacks",      def: 0,   fmt: (v) => (v > 0 ? `+${v}` : `${v}`) },
    { id: "slSharpness",  key: "sharpness",   def: 0,   fmt: (v) => (v > 0 ? `+${v}` : `${v}`) },
    { id: "slWarmth",     key: "temperature", def: 0,   fmt: (v) => (v > 0 ? `+${v}` : `${v}`) },
    { id: "slTint",       key: "tint",        def: 0,   fmt: (v) => (v > 0 ? `+${v}` : `${v}`) },
    { id: "slSaturation", key: "saturation",  def: 0,   fmt: (v) => (v > 0 ? `+${v}` : `${v}`) },
  ];

  function escapeHtml(str) {
    return String(str).replace(/[&<>"']/g, (ch) => ({
      "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;",
    }[ch]));
  }

  function showNotice(html) {
    rawNoticeText.innerHTML = html;
    rawNotice.classList.add("visible");
  }

  function hideNotice() {
    rawNotice.classList.remove("visible");
  }

  function setControlsEnabled(enabled) {
    for (const btn of [btnBeforeAfter, btnFlipH, btnRotate, btnPickBase, btnReset, exportBtn]) {
      btn.disabled = !enabled;
    }
    for (const s of SLIDERS) $(s.id).disabled = !enabled;
    document.querySelectorAll(".mode-seg-btn").forEach((b) => { b.disabled = !enabled; });
  }

  function syncControlsFromRecipe() {
    let editedCount = 0;
    for (const s of SLIDERS) {
      const input = $(s.id);
      const valEl = $(`${s.id}Val`);
      const v = state.recipe[s.key];
      input.value = String(v);
      valEl.textContent = s.fmt(v);
      const isMod = Math.abs(v - s.def) > 1e-3;
      valEl.classList.toggle("modified", isMod);
      if (isMod) editedCount += 1;
    }

    if (editCountBadge) {
      editCountBadge.hidden = editedCount === 0;
      editCountBadge.textContent = `${editedCount} edited`;
    }

    document.querySelectorAll(".mode-seg-btn").forEach((btn) => {
      btn.classList.toggle("active", Number(btn.dataset.mode) === state.recipe.conversionModel);
    });

    btnBeforeAfter.classList.toggle("btn-active-amber", !state.recipe.isConverted);
    const baSpan = btnBeforeAfter.querySelector("span");
    if (baSpan) {
      baSpan.textContent = state.recipe.isConverted ? "Before / After" : "Viewing Negative";
    }
    btnFlipH.classList.toggle("btn-active", state.recipe.flipHorizontal);
    btnRotate.classList.toggle("btn-active", state.recipe.rotationQuarterTurns !== 0);
    const deg = (((state.recipe.rotationQuarterTurns % 4) + 4) % 4) * 90;
    btnRotate.title = deg ? `Rotate 90° Clockwise (${deg}°)` : "Rotate 90° Clockwise";
    btnPickBase.classList.toggle("btn-active-amber", state.isPickingBase);
    previewCanvas.classList.toggle("picking", state.isPickingBase && state.loaded);
    btnResetBase.style.display = state.recipe.hasCustomFilmBase ? "inline-flex" : "none";

    if (stateBadge) {
      if (!state.loaded) {
        stateBadge.hidden = true;
      } else {
        stateBadge.hidden = false;
        const isNeg = !state.recipe.isConverted;
        stateBadge.classList.toggle("is-negative", isNeg);
        stateBadge.textContent = isNeg ? "Original Negative" : "Unmasked · Positive";
      }
    }

    if (!state.loaded) {
      hudPill.classList.remove("visible", "amber");
    } else if (state.isPickingBase) {
      hudPill.textContent = "Click film rebate or neutral tone to sample base · Esc cancels";
      hudPill.classList.add("visible", "amber");
    } else if (!state.recipe.isConverted) {
      hudPill.textContent = "Before — Original Negative Scan";
      hudPill.classList.add("visible");
      hudPill.classList.remove("amber");
    } else {
      hudPill.classList.remove("visible", "amber");
    }

    updateBaseSwatch();
    updateExportUI();
  }

  function updateBaseSwatch() {
    if (!state.stats) {
      baseModeLabel.textContent = "Auto Rec.2020";
      baseChip.classList.remove("is-custom");
      return;
    }
    const r = state.recipe.hasCustomFilmBase ? state.recipe.customFilmBaseR : state.stats.baseR;
    const g = state.recipe.hasCustomFilmBase ? state.recipe.customFilmBaseG : state.stats.baseG;
    const b = state.recipe.hasCustomFilmBase ? state.recipe.customFilmBaseB : state.stats.baseB;
    const sr = Math.round(C.linToSrgb(r) * 255);
    const sg = Math.round(C.linToSrgb(g) * 255);
    const sb = Math.round(C.linToSrgb(b) * 255);
    baseSwatch.style.background = `rgb(${sr}, ${sg}, ${sb})`;
    baseChip.classList.toggle("is-custom", state.recipe.hasCustomFilmBase);

    if (state.recipe.hasCustomFilmBase) {
      baseModeLabel.textContent = "Custom Base";
    } else if (state.stats.redUnclippedRatio < 0.95) {
      baseModeLabel.textContent = "Clipped-Red 8-bit";
    } else {
      baseModeLabel.textContent = "Auto Rec.2020";
    }
  }

  function updateExportUI() {
    const ext = state.exportFormat === "png" ? "png" : "jpg";
    const safeStem = (state.title || "film").replace(/[\\/:*?"<>|]+/g, "_").replace(/^\.+/, "") || "film";
    qualityRow.style.display = state.exportFormat === "jpeg" ? "flex" : "none";

    if (!state.loaded) {
      exportBtn.textContent = "Export Converted Positive";
      exportDims.textContent = "Load a negative to export locally";
      return;
    }
    exportBtn.textContent = state.isExporting ? "Exporting…" : `Export ${safeStem}_Unmask.${ext}`;
    const turns = ((state.recipe.rotationQuarterTurns % 4) + 4) % 4;
    const baseW = turns % 2 === 1 ? state.fullHeight : state.fullWidth;
    const baseH = turns % 2 === 1 ? state.fullWidth : state.fullHeight;
    const scale = state.exportScale / 100.0;
    const outW = Math.max(1, Math.round(baseW * scale));
    const outH = Math.max(1, Math.round(baseH * scale));
    const fmtText = state.exportFormat === "png" ? "Lossless PNG" : `JPEG ${state.exportQuality}%`;
    exportDims.textContent = `${outW} × ${outH} px · ${fmtText} · 100% Local`;
  }

  function drawHistogram(hist) {
    const ctx = histCanvas.getContext("2d");
    if (!ctx) return;
    const dpr = Math.min(window.devicePixelRatio || 1, 2);
    const cssW = histCanvas.clientWidth || 260;
    const cssH = histCanvas.clientHeight || 70;
    if (histCanvas.width !== Math.round(cssW * dpr) || histCanvas.height !== Math.round(cssH * dpr)) {
      histCanvas.width = Math.round(cssW * dpr);
      histCanvas.height = Math.round(cssH * dpr);
    }
    const w = histCanvas.width, h = histCanvas.height;
    ctx.clearRect(0, 0, w, h);

    ctx.strokeStyle = "rgba(255,255,255,0.07)";
    ctx.lineWidth = 1;
    for (let i = 1; i < 4; i++) {
      const gx = (w * i) / 4;
      ctx.beginPath(); ctx.moveTo(gx, 0); ctx.lineTo(gx, h); ctx.stroke();
    }

    function fillCurve(bins, fillStyle, strokeStyle) {
      ctx.beginPath();
      ctx.moveTo(0, h);
      for (let i = 0; i < 64; i++) {
        const x = (i / 63) * w;
        const y = h - bins[i] * (h - 6 * dpr);
        ctx.lineTo(x, y);
      }
      ctx.lineTo(w, h);
      ctx.closePath();
      ctx.fillStyle = fillStyle;
      ctx.fill();
      ctx.strokeStyle = strokeStyle;
      ctx.lineWidth = 1.2 * dpr;
      ctx.stroke();
    }

    if (!hist) return;

    fillCurve(hist.lBins, "rgba(244, 244, 246, 0.14)", "rgba(244, 244, 246, 0.36)");
    ctx.globalCompositeOperation = "screen";
    fillCurve(hist.rBins, "rgba(239, 68, 68, 0.30)", "rgba(248, 113, 113, 0.72)");
    fillCurve(hist.gBins, "rgba(34, 197, 94, 0.28)", "rgba(74, 222, 128, 0.72)");
    fillCurve(hist.bBins, "rgba(59, 130, 246, 0.30)", "rgba(96, 165, 250, 0.72)");
    ctx.globalCompositeOperation = "source-over";
  }

  function scheduleRender() {
    if (!state.loaded || renderScheduled) return;
    renderScheduled = true;
    requestAnimationFrame(() => {
      renderScheduled = false;
      const t0 = performance.now();
      renderer.render(state.recipe, state.stats);
      const dt = performance.now() - t0;
      const hist = renderer.computeHistogram();
      drawHistogram(hist);
      statusPill.textContent = `${renderer.backend} · ${state.fullWidth}×${state.fullHeight} · ${dt.toFixed(1)} ms`;
    });
  }

  function applyDecodedImage(decoded, title) {
    hideNotice();
    state.fullPixels = decoded.pixels;
    state.fullWidth = decoded.width;
    state.fullHeight = decoded.height;
    state.title = title;

    const prev = C.downsampleFloatRGBA(decoded.pixels, decoded.width, decoded.height, PREVIEW_MAX_DIM);
    state.previewPixels = prev.pixels;
    state.previewWidth = prev.width;
    state.previewHeight = prev.height;

    state.stats = C.analyzeFrame(state.previewPixels, state.previewWidth, state.previewHeight);
    state.recipe = C.defaultRecipe();
    state.isPickingBase = false;
    state.loaded = true;

    renderer.uploadSource(state.previewPixels, state.previewWidth, state.previewHeight);
    emptyState.classList.add("hidden");
    previewCanvas.classList.add("visible");
    setControlsEnabled(true);
    syncControlsFromRecipe();
    scheduleRender();

    stageInfo.textContent = `${title} · ${decoded.width} × ${decoded.height} px · Processed 100% locally`;
  }

  async function loadSampleNegative() {
    hideNotice();
    statusPill.textContent = "Loading sample negative…";
    const embeddedUrl = window.UNMASK_SAMPLE_DATA_URL;
    const isFileProtocol = typeof window !== "undefined" && window.location && window.location.protocol === "file:";
    try {
      let decoded;
      if (isFileProtocol && embeddedUrl) {
        decoded = await C.decodeViaBrowserImage(embeddedUrl);
      } else {
        try {
          decoded = await C.decodeViaBrowserImage("./assets/sample-negative.jpg");
        } catch (primaryErr) {
          if (embeddedUrl) {
            decoded = await C.decodeViaBrowserImage(embeddedUrl);
          } else {
            throw primaryErr;
          }
        }
      }
      applyDecodedImage(decoded, "Mediterranean_C41");
    } catch {
      showNotice(`<strong>Could not load sample negative.</strong> Drop any local JPEG, PNG, WebP, or 8/16-bit TIFF directly onto the canvas.`);
      statusPill.textContent = `${renderer.backend} · Ready`;
    }
  }

  async function handleFile(file) {
    if (!file) return;
    const ext = (file.name.split(".").pop() || "").toLowerCase();
    const stem = file.name.replace(/\.[^.]+$/, "") || "negative";

    if (RAW_EXTENSIONS.has(ext)) {
      showNotice(
        `<strong>Camera RAW (.${escapeHtml(ext.toUpperCase())}) detected:</strong> Browser RAW decoding via LibRaw WASM is planned for production. For full 14-bit camera RAW rolls (24 MP in 0.35s on Metal GPU, Roll Analysis &amp; 16-bit TIFF), grab the free native Mac app — or try our sample C-41 scan right here.`
      );
      return;
    }

    statusPill.textContent = `Decoding ${file.name}…`;
    try {
      const decoded = await C.decodeFile(file);
      applyDecodedImage(decoded, stem);
    } catch {
      showNotice(
        `<strong>Could not decode ${escapeHtml(file.name)}.</strong> Supported in-browser formats: JPEG, PNG, WebP, and 8/16-bit uncompressed or PackBits TIFF. For compressed 16-bit TIFFs or camera RAWs, use the free native Mac app.`
      );
      statusPill.textContent = `${renderer.backend} · Ready`;
    }
  }

  // ---------- Event Wiring ----------
  $("btnOpenFile").addEventListener("click", () => fileInput.click());
  $("btnEmptyOpen").addEventListener("click", () => fileInput.click());
  $("btnTrySample").addEventListener("click", loadSampleNegative);
  $("btnEmptySample").addEventListener("click", loadSampleNegative);
  $("btnNoticeSample").addEventListener("click", loadSampleNegative);
  $("btnDismissNotice").addEventListener("click", hideNotice);

  fileInput.addEventListener("change", (e) => {
    const file = e.target.files && e.target.files[0];
    if (file) handleFile(file);
    fileInput.value = "";
  });

  ["dragenter", "dragover"].forEach((ev) => {
    stageCol.addEventListener(ev, (e) => {
      e.preventDefault();
      e.stopPropagation();
      stageCol.classList.add("drag-over");
    });
  });
  ["dragleave", "drop"].forEach((ev) => {
    stageCol.addEventListener(ev, (e) => {
      e.preventDefault();
      e.stopPropagation();
      stageCol.classList.remove("drag-over");
    });
  });
  stageCol.addEventListener("drop", (e) => {
    const file = e.dataTransfer && e.dataTransfer.files && e.dataTransfer.files[0];
    if (file) handleFile(file);
  });

  btnBeforeAfter.addEventListener("click", () => {
    if (!state.loaded) return;
    state.recipe.isConverted = !state.recipe.isConverted;
    syncControlsFromRecipe();
    scheduleRender();
  });

  btnFlipH.addEventListener("click", () => {
    if (!state.loaded) return;
    state.recipe.flipHorizontal = !state.recipe.flipHorizontal;
    syncControlsFromRecipe();
    scheduleRender();
  });

  btnRotate.addEventListener("click", () => {
    if (!state.loaded) return;
    state.recipe.rotationQuarterTurns = (state.recipe.rotationQuarterTurns + 1) % 4;
    syncControlsFromRecipe();
    scheduleRender();
  });

  btnPickBase.addEventListener("click", () => {
    if (!state.loaded) return;
    state.isPickingBase = !state.isPickingBase;
    syncControlsFromRecipe();
  });

  btnResetBase.addEventListener("click", () => {
    if (!state.loaded) return;
    state.recipe.hasCustomFilmBase = false;
    state.isPickingBase = false;
    syncControlsFromRecipe();
    scheduleRender();
  });

  btnReset.addEventListener("click", () => {
    if (!state.loaded) return;
    const model = state.recipe.conversionModel;
    state.recipe = C.defaultRecipe();
    state.recipe.conversionModel = model;
    state.isPickingBase = false;
    syncControlsFromRecipe();
    scheduleRender();
  });

  previewCanvas.addEventListener("click", (e) => {
    if (!state.loaded || !state.isPickingBase) return;
    const rect = previewCanvas.getBoundingClientRect();
    const u = (e.clientX - rect.left) / Math.max(rect.width, 1);
    const v = (e.clientY - rect.top) / Math.max(rect.height, 1);
    const src = C.sourceCoordinates(u, v, state.recipe);
    const sampled = C.sampleFilmBase(state.previewPixels, state.previewWidth, state.previewHeight, src.u, src.v);
    state.recipe.hasCustomFilmBase = true;
    state.recipe.customFilmBaseR = sampled[0];
    state.recipe.customFilmBaseG = sampled[1];
    state.recipe.customFilmBaseB = sampled[2];
    state.isPickingBase = false;
    syncControlsFromRecipe();
    scheduleRender();
  });

  document.querySelectorAll(".mode-seg-btn").forEach((btn) => {
    btn.addEventListener("click", () => {
      if (!state.loaded) return;
      state.recipe.conversionModel = Number(btn.dataset.mode);
      syncControlsFromRecipe();
      scheduleRender();
    });
  });

  // Tone / Colour tabs inside the fine-tune drawer
  const tuneTabs = Array.from(document.querySelectorAll(".tune-tab"));
  const tabTone = $("tabTone");
  const tabColour = $("tabColour");
  tuneTabs.forEach((tab) => {
    tab.addEventListener("click", () => {
      const target = tab.dataset.tab;
      tuneTabs.forEach((t) => {
        const active = t.dataset.tab === target;
        t.classList.toggle("is-active", active);
        t.setAttribute("aria-selected", String(active));
      });
      if (tabTone) tabTone.hidden = target !== "tone";
      if (tabColour) tabColour.hidden = target !== "colour";
    });
  });

  // Real-time sliders + double-click to reset
  for (const s of SLIDERS) {
    const input = $(s.id);
    const meta = input.previousElementSibling;
    input.addEventListener("input", () => {
      state.recipe[s.key] = parseFloat(input.value);
      syncControlsFromRecipe();
      scheduleRender();
    });
    const resetSlider = () => {
      if (!state.loaded) return;
      state.recipe[s.key] = s.def;
      syncControlsFromRecipe();
      scheduleRender();
    };
    input.addEventListener("dblclick", resetSlider);
    if (meta) meta.addEventListener("dblclick", resetSlider);
  }

  // Export controls
  document.querySelectorAll(".fmt-seg-btn").forEach((btn) => {
    btn.addEventListener("click", () => {
      state.exportFormat = btn.dataset.fmt;
      document.querySelectorAll(".fmt-seg-btn").forEach((b) => b.classList.toggle("active", b === btn));
      updateExportUI();
    });
  });

  $("slQuality").addEventListener("input", (e) => {
    state.exportQuality = parseInt(e.target.value, 10);
    $("slQualityVal").textContent = `${state.exportQuality}%`;
    updateExportUI();
  });

  $("slScale").addEventListener("input", (e) => {
    state.exportScale = parseInt(e.target.value, 10);
    $("slScaleVal").textContent = `${state.exportScale}%`;
    updateExportUI();
  });

  exportBtn.addEventListener("click", async () => {
    if (!state.loaded || state.isExporting) return;
    state.isExporting = true;
    exportBtn.disabled = true;
    updateExportUI();
    try {
      const { blob } = await C.exportProcessedBlob(
        state.fullPixels,
        state.fullWidth,
        state.fullHeight,
        state.recipe,
        state.stats,
        state.exportFormat,
        state.exportQuality / 100.0,
        state.exportScale / 100.0
      );
      const ext = state.exportFormat === "png" ? "png" : "jpg";
      const safeStem = (state.title || "film").replace(/[\\/:*?"<>|]+/g, "_").replace(/^\.+/, "") || "film";
      const a = document.createElement("a");
      const url = URL.createObjectURL(blob);
      a.href = url;
      a.download = `${safeStem}_Unmask.${ext}`;
      document.body.appendChild(a);
      a.click();
      a.remove();
      setTimeout(() => URL.revokeObjectURL(url), 4000);
    } catch (err) {
      showNotice(`<strong>Export error:</strong> ${escapeHtml(err && err.message ? err.message : err)}`);
    } finally {
      state.isExporting = false;
      exportBtn.disabled = !state.loaded;
      updateExportUI();
    }
  });

  // Copy Gatekeeper command button (paymon.co.uk tactile pattern)
  const copyBtn = $("copyGatekeeperBtn");
  if (copyBtn) {
    let timer = null;
    copyBtn.addEventListener("click", async () => {
      const text = copyBtn.getAttribute("data-copy") || "";
      const label = copyBtn.querySelector(".copy-label");
      const markCopied = () => {
        copyBtn.setAttribute("data-copied", "true");
        if (label) label.textContent = "Copied";
        if (liveAnnounce) liveAnnounce.textContent = `Copied ${text} to clipboard.`;
        clearTimeout(timer);
        timer = setTimeout(() => {
          copyBtn.removeAttribute("data-copied");
          if (label) label.textContent = "Copy";
          if (liveAnnounce) liveAnnounce.textContent = "";
        }, 1800);
      };
      try {
        await navigator.clipboard.writeText(text);
        markCopied();
      } catch {
        const ta = document.createElement("textarea");
        ta.value = text;
        ta.setAttribute("readonly", "");
        ta.style.position = "fixed";
        ta.style.opacity = "0";
        document.body.appendChild(ta);
        ta.select();
        try { document.execCommand("copy"); } catch { /* no-op */ }
        document.body.removeChild(ta);
        markCopied();
      }
    });
  }

  // Keyboard shortcuts: "\" toggles Before/After, Esc cancels Eyedropper
  window.addEventListener("keydown", (e) => {
    const tag = (e.target && e.target.tagName) || "";
    if (tag === "INPUT" && e.target.type !== "range") return;
    if (tag === "TEXTAREA") return;
    if (e.key === "\\" && state.loaded && !e.metaKey && !e.ctrlKey && !e.altKey) {
      e.preventDefault();
      state.recipe.isConverted = !state.recipe.isConverted;
      syncControlsFromRecipe();
      scheduleRender();
    } else if (e.key === "Escape" && state.isPickingBase) {
      state.isPickingBase = false;
      syncControlsFromRecipe();
    }
  });

  // Initial state
  statusPill.textContent = `${renderer.backend} · Ready`;
  drawHistogram(null);
  setControlsEnabled(false);
  syncControlsFromRecipe();
})();
