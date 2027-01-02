/* Unmask v0.3.7 Web Studio · Viewport, Histogram, Focus Loupe, Crop, Pickers, Fullscreen & Filmstrip
   Renders onto WebGL2 / Canvas2D and keeps the inspector synchronized with active frame state. */

(function () {
  "use strict";

  const S = window.UnmaskStudio;
  const C = S.C;
  const state = S.state;
  const runtime = S.runtime;
  const consts = S.consts;

  let thumbCanvas = null;
  let cropPresetBase = null;

  function initRenderer() {
    state.renderer = new C.UnmaskRenderer(S.dom.previewCanvas);
    thumbCanvas = document.createElement("canvas");
    return state.renderer;
  }

  function formatTiltDegrees(deg) {
    const v = Number.isFinite(deg) ? Math.round(deg * 10) / 10 : 0;
    if (Math.abs(v) < 0.05) return "0.0°";
    return `${v > 0 ? "+" : ""}${v.toFixed(1)}°`;
  }

  function formatCropHudText(frame, crop, tiltDeg) {
    const draftDims = S.getOutputDimsForFrame(frame, Object.assign({}, frame.recipe, { crop }));
    const tiltPart = Math.abs(tiltDeg || 0) >= 0.05 ? ` · ${formatTiltDegrees(tiltDeg)}` : "";
    return `Crop · ${draftDims.width} × ${draftDims.height} px${tiltPart} · Enter to apply · Esc to cancel`;
  }

  // ---------- Thumbnails & Filmstrip (Amber Rebate Codes 01A, 02A...) ----------
  function renderThumbnailForFrame(frame) {
    if (!frame || !frame.thumbPixels || !frame.thumbWidth || !frame.thumbHeight) return;
    const stats = S.effectiveStatsFor(frame);
    if (!stats) return;
    const thumbRecipe = frame.recipe.isConverted
      ? frame.recipe
      : Object.assign({}, frame.recipe, { isConverted: true });
    const uniforms = C.buildUniforms(thumbRecipe, stats);
    const out = C.renderToImageDataCPU(frame.thumbPixels, frame.thumbWidth, frame.thumbHeight, uniforms);
    thumbCanvas.width = out.width;
    thumbCanvas.height = out.height;
    const ctx = thumbCanvas.getContext("2d");
    if (!ctx) return;
    const imgData = ctx.createImageData(out.width, out.height);
    imgData.data.set(out.data);
    ctx.putImageData(imgData, 0, 0);
    try {
      frame.thumbUrl = thumbCanvas.toDataURL("image/jpeg", 0.82);
    } catch {
      frame.thumbUrl = null;
    }
    const imgEl = S.dom.filmstripStrip.querySelector(`img[data-thumb-id="${frame.id}"]`);
    if (imgEl && frame.thumbUrl) {
      imgEl.src = frame.thumbUrl;
    }
  }

  function scheduleActiveThumbRefresh() {
    if (state.frames.length < 2) return;
    clearTimeout(runtime.thumbRefreshTimer);
    runtime.thumbRefreshTimer = setTimeout(() => {
      const active = S.getActiveFrame();
      if (active) renderThumbnailForFrame(active);
    }, 110);
  }

  function refreshAllThumbnails() {
    if (state.frames.length < 2) return;
    for (let i = 0; i < state.frames.length; i++) {
      renderThumbnailForFrame(state.frames[i]);
    }
  }

  function renderFilmstrip() {
    const dom = S.dom;
    const showRoll = state.frames.length >= 2;
    const activeElBefore = document.activeElement;
    const hadFilmstripFocus = !!(activeElBefore && dom.filmstripStrip.contains(activeElBefore));

    dom.rollBar.hidden = !showRoll;
    dom.filmstripBar.hidden = !showRoll;
    dom.batchExportRow.hidden = !showRoll;

    if (!showRoll) {
      dom.filmstripStrip.innerHTML = "";
      return;
    }

    const frag = document.createDocumentFragment();
    for (let i = 0; i < state.frames.length; i++) {
      const f = state.frames[i];
      const isActive = f.id === state.activeId;
      const isSelected = state.selectedIds.has(f.id);
      const rebateCode = `${String(i + 1).padStart(2, "0")}A`;
      const fmtTag = S.getFrameFormatTag(f);

      const wrap = document.createElement("div");
      wrap.className = "film-card-wrap" + (isActive ? " is-active" : "") + (isSelected && !isActive ? " is-selected" : "");
      wrap.setAttribute("role", "listitem");
      wrap.dataset.frameId = String(f.id);

      const card = document.createElement("button");
      card.type = "button";
      card.className = "film-card" + (isActive ? " is-active" : "") + (isSelected && !isActive ? " is-selected" : "");
      card.setAttribute("aria-current", isActive ? "true" : "false");
      card.setAttribute("aria-pressed", String(isSelected));
      card.setAttribute("tabindex", isActive ? "0" : "-1");
      card.dataset.frameId = String(f.id);

      const rebate = document.createElement("span");
      rebate.className = "film-rebate";

      const num = document.createElement("span");
      num.className = "film-num";
      num.textContent = rebateCode;
      rebate.appendChild(num);

      if (fmtTag) {
        const fmt = document.createElement("span");
        fmt.className = "film-fmt";
        fmt.textContent = fmtTag;
        rebate.appendChild(fmt);
      }

      const thumbWrap = document.createElement("span");
      thumbWrap.className = "film-thumb-wrap";

      if (f.thumbUrl) {
        const img = document.createElement("img");
        img.className = "film-thumb";
        img.src = f.thumbUrl;
        img.alt = f.title;
        img.dataset.thumbId = String(f.id);
        thumbWrap.appendChild(img);
      } else {
        const ph = document.createElement("span");
        ph.className = "film-thumb-placeholder";
        ph.textContent = rebateCode;
        thumbWrap.appendChild(ph);
      }

      const nameEl = document.createElement("span");
      nameEl.className = "film-name";
      nameEl.textContent = f.title;
      nameEl.title = f.fileName;

      card.appendChild(rebate);
      card.appendChild(thumbWrap);
      card.appendChild(nameEl);
      card.addEventListener("click", (ev) => S.handleFilmstripClick(f.id, ev));

      const rmBtn = document.createElement("button");
      rmBtn.type = "button";
      rmBtn.className = "film-remove";
      rmBtn.title = `Remove ${f.title}`;
      rmBtn.setAttribute("aria-label", `Remove ${f.title}`);
      rmBtn.textContent = "×";
      rmBtn.addEventListener("click", (ev) => {
        ev.stopPropagation();
        S.removeFramesByIds([f.id]);
      });

      wrap.appendChild(card);
      wrap.appendChild(rmBtn);
      frag.appendChild(wrap);
    }

    dom.filmstripStrip.innerHTML = "";
    dom.filmstripStrip.appendChild(frag);

    const activeEl = dom.filmstripStrip.querySelector(".film-card.is-active");
    if (hadFilmstripFocus && activeEl) {
      activeEl.focus({ preventScroll: true });
    }
    if (activeEl && typeof activeEl.scrollIntoView === "function") {
      const reduced = window.matchMedia && window.matchMedia("(prefers-reduced-motion: reduce)").matches;
      activeEl.scrollIntoView({ behavior: reduced ? "auto" : "smooth", block: "nearest", inline: "nearest" });
    }
  }

  // ---------- HUD Feedback & Focus Loupe (Z / 0 / Double-Click / Drag Pan) ----------
  function showHudFeedback(msg, durationMs = 2200) {
    state.hudFeedback = msg || "";
    clearTimeout(runtime.hudFeedbackTimer);
    if (state.hudFeedback) {
      runtime.hudFeedbackTimer = setTimeout(() => {
        state.hudFeedback = "";
        syncControlsFromRecipe();
      }, durationMs);
    }
    syncControlsFromRecipe();
  }

  function clearHudFeedback() {
    if (state.hudFeedback) {
      state.hudFeedback = "";
      clearTimeout(runtime.hudFeedbackTimer);
    }
  }

  function getZoomScaleForLevel(level) {
    if (level <= 0) return 1;
    const frame = S.getActiveFrame();
    const previewCanvas = S.dom.previewCanvas;
    const baseW = previewCanvas ? previewCanvas.offsetWidth : 0;
    const baseH = previewCanvas ? previewCanvas.offsetHeight : 0;
    let scale100 = 2.0;
    if (frame && baseW > 2 && baseH > 2) {
      const pw = previewCanvas.width || frame.previewWidth || baseW;
      const ph = previewCanvas.height || frame.previewHeight || baseH;
      const nativeRatio = Math.max(pw / baseW, ph / baseH);
      scale100 = Math.min(3.0, Math.max(2.0, nativeRatio));
    }
    return level === 1 ? scale100 : scale100 * 2.0;
  }

  function clampPan(px, py, scale) {
    const stageSurface = S.dom.stageSurface;
    const previewCanvas = S.dom.previewCanvas;
    if (!stageSurface || !previewCanvas || scale <= 1.001) return { x: 0, y: 0 };
    const baseW = previewCanvas.offsetWidth;
    const baseH = previewCanvas.offsetHeight;
    const stageW = stageSurface.clientWidth;
    const stageH = stageSurface.clientHeight;
    if (baseW <= 0 || baseH <= 0 || stageW <= 0 || stageH <= 0) return { x: 0, y: 0 };
    const maxX = Math.max(0, (baseW * scale - stageW) / 2);
    const maxY = Math.max(0, (baseH * scale - stageH) / 2);
    return {
      x: Math.max(-maxX, Math.min(maxX, px)),
      y: Math.max(-maxY, Math.min(maxY, py)),
    };
  }

  function applyZoomTransform() {
    const dom = S.dom;
    const loaded = !!S.getActiveFrame();
    const level = loaded && !state.isCropping ? state.zoomLevel : 0;
    const isPickingAny = loaded && (state.isPickingBase || state.isPickingNeutral);
    if (level <= 0) {
      state.panX = 0;
      state.panY = 0;
      state.panDrag = null;
      dom.previewCanvas.style.transform = "";
      dom.previewCanvas.classList.remove("is-zoomed", "is-panning");
    } else {
      const scale = getZoomScaleForLevel(level);
      const clamped = clampPan(state.panX, state.panY, scale);
      state.panX = clamped.x;
      state.panY = clamped.y;
      dom.previewCanvas.style.transform = `translate(${state.panX.toFixed(1)}px, ${state.panY.toFixed(1)}px) scale(${scale.toFixed(4)})`;
      dom.previewCanvas.classList.toggle("is-zoomed", !isPickingAny);
      if (isPickingAny) dom.previewCanvas.classList.remove("is-panning");
    }
    if (dom.btnZoom) {
      const label = level === 1 ? "100%" : (level === 2 ? "200%" : "Fit");
      if (dom.zoomLabel) dom.zoomLabel.textContent = label;
      dom.btnZoom.classList.toggle("btn-active-amber", level > 0);
      dom.btnZoom.setAttribute("aria-pressed", String(level > 0));
      dom.btnZoom.setAttribute("aria-label", `Zoom preview (currently ${label})`);
    }
  }

  function resetZoom(shouldSync = true) {
    state.zoomLevel = 0;
    state.panX = 0;
    state.panY = 0;
    state.panDrag = null;
    if (shouldSync) {
      applyZoomTransform();
    } else if (S.dom.previewCanvas) {
      S.dom.previewCanvas.style.transform = "";
      S.dom.previewCanvas.classList.remove("is-zoomed", "is-panning");
    }
  }

  function setZoomLevel(nextLevel, focusClientPt) {
    const frame = S.getActiveFrame();
    if (!frame || state.isBusy || state.isCropping) return;
    const target = ((nextLevel % 3) + 3) % 3;
    if (target === 0) {
      resetZoom(true);
      S.announce("Zoom reset to Fit.");
      return;
    }
    const prevScale = getZoomScaleForLevel(state.zoomLevel);
    const nextScale = getZoomScaleForLevel(target);
    if (focusClientPt && S.dom.previewCanvas) {
      const rect = S.dom.previewCanvas.getBoundingClientRect();
      const cx = rect.left + rect.width * 0.5;
      const cy = rect.top + rect.height * 0.5;
      const dx = (focusClientPt.x - cx) / Math.max(prevScale, 1e-4);
      const dy = (focusClientPt.y - cy) / Math.max(prevScale, 1e-4);
      state.panX = -dx * (nextScale - 1);
      state.panY = -dy * (nextScale - 1);
    } else if (state.zoomLevel > 0) {
      const ratio = nextScale / Math.max(prevScale, 1e-4);
      state.panX *= ratio;
      state.panY *= ratio;
    } else {
      state.panX = 0;
      state.panY = 0;
    }
    state.zoomLevel = target;
    applyZoomTransform();
    S.announce(target === 1 ? "Zoomed to 100%." : "Zoomed to 200%.");
  }

  function cycleZoom() {
    setZoomLevel((state.zoomLevel + 1) % 3);
  }

  // ---------- Controls & Inspector Synchronization ----------
  function setControlsEnabled(enabled) {
    const dom = S.dom;
    const dis = !enabled || state.isBusy;
    for (const btn of [
      dom.btnBeforeAfter, dom.btnFlipH, dom.btnRotateCCW, dom.btnRotate,
      dom.btnCrop, dom.btnPickBase, dom.btnZoom, dom.btnReset, dom.exportBtn,
    ]) {
      if (btn) btn.disabled = dis;
    }
    const frame = S.getActiveFrame();
    if (dom.btnPickNeutral) {
      dom.btnPickNeutral.disabled = dis || !frame || frame.recipe.conversionModel === 2;
    }
    if (dom.chkLinearInput) {
      dom.chkLinearInput.disabled = dis || !frame || !frame.isTIFFSource || Boolean(frame.autoLinearized);
    }
    for (const s of consts.SLIDERS) S.$(s.id).disabled = dis;
    document.querySelectorAll(".mode-seg-btn").forEach((b) => { b.disabled = dis; });
    document.querySelectorAll(".fmt-seg-btn").forEach((b) => { b.disabled = state.isBusy; });
    const slQualityEl = S.$("slQuality");
    const slScaleEl = S.$("slScale");
    if (slQualityEl) slQualityEl.disabled = state.isBusy;
    if (slScaleEl) slScaleEl.disabled = state.isBusy;
    S.updateUndoRedoButtons();
  }

  function syncDemoPills() {
    const dom = S.dom;
    const loaded = !!S.getActiveFrame();
    if (dom.demoRevealPill) {
      dom.demoRevealPill.hidden = !(loaded && state.demoPendingReveal && state.showingBefore && !state.isCropping);
    }
    if (dom.demoHintPill) {
      dom.demoHintPill.hidden = !(loaded && state.demoHintVisible && !state.showingBefore && !state.isCropping && !state.isPickingBase && !state.isPickingNeutral);
    }
  }

  function updateRollBarUI() {
    const dom = S.dom;
    const count = state.frames.length;
    const selCount = state.selectedIds.size;
    const activeIdx = state.frames.findIndex((f) => f.id === state.activeId);

    dom.rollBar.hidden = count < 2;
    dom.filmstripBar.hidden = count < 2;
    dom.batchExportRow.hidden = count < 2;

    if (count >= 2) {
      dom.btnRollAnalysis.classList.toggle("btn-active", state.useRollAnalysis);
      dom.btnRollAnalysis.setAttribute("aria-pressed", String(state.useRollAnalysis));
      dom.rollAnalysisLabel.textContent = state.useRollAnalysis
        ? "Roll Analysis: On"
        : "Roll Analysis: Off";

      dom.rollSelectionInfo.textContent = selCount > 1
        ? `${selCount} of ${count} selected`
        : `Frame ${String(activeIdx + 1).padStart(2, "0")}A / ${String(count).padStart(2, "0")}`;

      dom.btnPasteSettings.disabled = !state.copiedSettings || state.isBusy;
      dom.btnCopySettings.disabled = !S.getActiveFrame() || state.isBusy;
      dom.btnSyncRoll.disabled = !S.getActiveFrame() || state.isBusy;
      dom.btnSyncRoll.textContent = selCount > 1 ? `Sync Selected (${selCount})` : "Sync Roll";
      dom.btnRemoveFrame.disabled = selCount === 0 || state.isBusy;
      dom.btnClearRoll.disabled = state.isBusy;
      dom.btnRollAnalysis.disabled = state.isBusy;
    }
    if (dom.rollTip) {
      dom.rollTip.hidden = !(count >= 2 && !state.useRollAnalysis && !state.rollTipDismissed);
    }
  }

  function updateBaseSwatch() {
    const dom = S.dom;
    const frame = S.getActiveFrame();
    const stats = S.effectiveStatsFor(frame);
    if (!frame || !stats) {
      dom.baseModeLabel.textContent = "Auto Frame";
      dom.baseChip.classList.remove("is-custom");
      dom.baseSwatch.style.background = "";
      return;
    }
    const r = frame.recipe.hasCustomFilmBase ? frame.recipe.customFilmBaseR : stats.baseR;
    const g = frame.recipe.hasCustomFilmBase ? frame.recipe.customFilmBaseG : stats.baseG;
    const b = frame.recipe.hasCustomFilmBase ? frame.recipe.customFilmBaseB : stats.baseB;
    const sr = Math.round(C.linToSrgb(r) * 255);
    const sg = Math.round(C.linToSrgb(g) * 255);
    const sb = Math.round(C.linToSrgb(b) * 255);
    dom.baseSwatch.style.background = `rgb(${sr}, ${sg}, ${sb})`;
    dom.baseChip.classList.toggle("is-custom", frame.recipe.hasCustomFilmBase);

    if (frame.recipe.hasCustomFilmBase) {
      dom.baseModeLabel.textContent = "Custom Base";
    } else if (stats.rollBalanced) {
      dom.baseModeLabel.textContent = "Roll Balance";
    } else if (typeof C.isNeutralSilverBW === "function" && C.isNeutralSilverBW(stats)) {
      dom.baseModeLabel.textContent = "Silver B&W";
    } else if (stats.redUnclippedRatio < 0.95) {
      dom.baseModeLabel.textContent = "Clipped-Red 8-bit";
    } else {
      dom.baseModeLabel.textContent = "Auto Frame";
    }
  }

  function updateMetadataBadge() {
    const dom = S.dom;
    if (!dom.metaActiveBadge) return;
    const m = state.metadata;
    const stock = (m.filmStock || "").trim();
    const iso = (m.iso || "").trim();
    const camera = (m.camera || "").trim();
    const lens = (m.lens || "").trim();
    const notes = (m.notes || "").trim();
    const hasMeta = Boolean(stock || iso || camera || lens || notes);

    if (m.embed === false) {
      dom.metaActiveBadge.hidden = false;
      dom.metaActiveBadge.textContent = "Off";
      dom.metaActiveBadge.title = "Film details won’t be embedded";
      dom.metaActiveBadge.classList.remove("edit-badge-teal");
      dom.metaActiveBadge.classList.add("edit-badge-muted");
      return;
    }

    dom.metaActiveBadge.classList.remove("edit-badge-muted");
    dom.metaActiveBadge.classList.add("edit-badge-teal");

    if (!hasMeta) {
      dom.metaActiveBadge.hidden = true;
      dom.metaActiveBadge.textContent = "";
      dom.metaActiveBadge.title = "";
      return;
    }

    const parts = [];
    if (stock) parts.push(stock);
    if (iso) parts.push(`ISO ${iso}`);
    if (!parts.length && camera) parts.push(camera);
    if (!parts.length && lens) parts.push(lens);
    if (!parts.length && notes) parts.push("Notes");
    const summary = parts.join(" · ");
    dom.metaActiveBadge.hidden = false;
    dom.metaActiveBadge.textContent = summary;
    dom.metaActiveBadge.title = summary;
  }

  function scheduleExportSizeSample() {
    clearTimeout(runtime.sizeEstimateTimer);
    const frame = S.getActiveFrame();
    const previewCanvas = S.dom.previewCanvas;
    if (!frame || state.exportFormat === "tiff" || state.showingBefore || state.isCropping) return;
    if (!previewCanvas.width || !previewCanvas.height) return;

    const epoch = ++runtime.sizeEstimateEpoch;
    const fmt = state.exportFormat;
    const q = state.exportQuality;
    const cropKey = S.cropKeyFor(frame.recipe.crop);
    const exactKey = `${frame.id}|${fmt}|${fmt === "jpeg" ? q : 0}|${cropKey}`;
    const fallbackKey = `${frame.id}|${fmt}`;

    runtime.sizeEstimateTimer = setTimeout(() => {
      const current = S.getActiveFrame();
      if (
        epoch !== runtime.sizeEstimateEpoch ||
        !current ||
        current.id !== frame.id ||
        state.exportFormat !== fmt ||
        state.showingBefore ||
        state.isCropping ||
        !previewCanvas.width ||
        !previewCanvas.height
      ) {
        return;
      }
      const prevArea = previewCanvas.width * previewCanvas.height;
      const mime = fmt === "png" ? "image/png" : "image/jpeg";
      const qualityArg = fmt === "png" ? undefined : Math.min(Math.max(q / 100.0, 0.50), 1.0);
      try {
        previewCanvas.toBlob((blob) => {
          if (!blob || epoch !== runtime.sizeEstimateEpoch) return;
          const entry = { bytes: blob.size, prevArea, quality: q };
          state.sizeSamples.set(exactKey, entry);
          state.lastFormatSample.set(fallbackKey, entry);
          if (state.sizeSamples.size > 48) {
            const firstKey = state.sizeSamples.keys().next().value;
            state.sizeSamples.delete(firstKey);
          }
          if (S.getActiveFrame()?.id === frame.id && state.exportFormat === fmt) {
            updateExportUI();
          }
        }, mime, qualityArg);
      } catch {
        /* ignore canvas taint/toBlob issues */
      }
    }, 120);
  }

  function updateExportUI() {
    const dom = S.dom;
    const frame = S.getActiveFrame();
    const ext = state.exportFormat === "png" ? "png" : (state.exportFormat === "tiff" ? "tif" : "jpg");
    dom.qualityRow.hidden = state.exportFormat !== "jpeg";

    document.querySelectorAll(".fmt-seg-btn").forEach((b) => {
      const active = b.dataset.fmt === state.exportFormat;
      b.classList.toggle("active", active);
      b.setAttribute("aria-pressed", String(active));
    });

    if (!frame) {
      dom.exportBtn.textContent = "Export Photo";
      if (dom.exportFilename) {
        dom.exportFilename.hidden = true;
        dom.exportFilename.textContent = "";
        dom.exportFilename.title = "";
      }
      if (dom.exportMeta) dom.exportMeta.textContent = "Open a negative to export it";
      return;
    }

    const idx = state.frames.findIndex((f) => f.id === frame.id) + 1;
    const outName = S.formatExportFilename(frame, idx, ext);
    if (dom.exportFilename) {
      dom.exportFilename.hidden = false;
      dom.exportFilename.textContent = outName;
      dom.exportFilename.title = outName;
    }
    const fmtLabel =
      state.exportFormat === "tiff"
        ? "16-bit TIFF"
        : state.exportFormat === "png"
          ? "PNG"
          : "JPEG";
    dom.exportBtn.textContent = state.isBusy ? "Exporting…" : `Export ${fmtLabel}`;

    const estimate = S.computeLiveExportEstimate(frame);
    if (dom.exportMeta && estimate) {
      dom.exportMeta.textContent = estimate.label;
    }

    // Update adaptive batch export controls
    const targets = S.getBatchExportTargets();
    const isSelSubset = state.selectedIds.size > 1 && state.selectedIds.size < state.frames.length;
    const targetNoun = isSelSubset ? `Selected (${targets.length})` : `All (${targets.length})`;

    dom.btnBatchFolder.hidden = !consts.supportsDirPicker;
    dom.btnBatchFolder.disabled = state.isBusy;
    dom.btnBatchZip.disabled = state.isBusy;
    dom.btnBatchZip.classList.toggle("btn-zip-compact", consts.supportsDirPicker);
    const tipNoun = isSelSubset ? `${targets.length} selected frames` : `all ${targets.length} frames`;
    if (consts.supportsDirPicker) {
      dom.btnBatchFolder.textContent = `Save ${targetNoun} to Folder…`;
      dom.btnBatchFolder.title = `Save ${tipNoun} to a folder (⇧⌘E / Ctrl+Shift+E)`;
      dom.btnBatchZip.textContent = ".ZIP";
      dom.btnBatchZip.title = `Download ${tipNoun} as one .zip file`;
    } else {
      dom.btnBatchZip.textContent = `Export ${targetNoun} as .ZIP`;
      dom.btnBatchZip.title = `Download ${tipNoun} as one .zip file (⇧⌘E / Ctrl+Shift+E)`;
    }
  }

  function syncControlsFromRecipe() {
    const dom = S.dom;
    const frame = S.getActiveFrame();
    const loaded = !!frame;
    const recipe = frame ? frame.recipe : C.defaultRecipe();

    if (dom.studioShell) {
      dom.studioShell.classList.toggle("has-frame", state.frames.length > 0);
    }
    if (dom.btnTrySample) {
      dom.btnTrySample.hidden = state.frames.length === 0 || state.frames.some((f) => !f.isSample);
    }
    if (dom.btnNoticeSample && state.frames.length > 0) {
      dom.btnNoticeSample.hidden = true;
    }
    if (loaded && recipe.conversionModel === 2 && state.isPickingNeutral) {
      state.isPickingNeutral = false;
    }

    dom.emptyState.classList.toggle("hidden", loaded);
    dom.previewCanvas.classList.toggle("visible", loaded);

    let editedCount = 0;
    for (const s of consts.SLIDERS) {
      const input = S.$(s.id);
      const valEl = S.$(`${s.id}Val`);
      const v = recipe[s.key];
      input.value = String(v);
      valEl.textContent = s.fmt(v);
      const isMod = Math.abs(v - s.def) > 1e-3;
      valEl.classList.toggle("modified", isMod);
      if (isMod) editedCount += 1;
    }

    if (dom.editCountBadge) {
      dom.editCountBadge.hidden = editedCount === 0;
      dom.editCountBadge.textContent = `${editedCount} edited`;
    }

    document.querySelectorAll(".mode-seg-btn").forEach((btn) => {
      const isActive = Number(btn.dataset.mode) === recipe.conversionModel;
      btn.classList.toggle("active", isActive);
      btn.setAttribute("aria-pressed", String(isActive));
    });

    const isShowingNeg = loaded && state.showingBefore;
    dom.btnBeforeAfter.classList.toggle("btn-active-amber", isShowingNeg);
    dom.btnBeforeAfter.setAttribute("aria-pressed", String(isShowingNeg));
    const baSpan = dom.btnBeforeAfter.querySelector("span");
    if (baSpan) {
      baSpan.textContent = isShowingNeg ? "Viewing Negative" : "Before / After";
    }

    const isFlipped = loaded && recipe.flipHorizontal;
    dom.btnFlipH.classList.toggle("btn-active", isFlipped);
    dom.btnFlipH.setAttribute("aria-pressed", String(isFlipped));

    const deg = (((recipe.rotationQuarterTurns % 4) + 4) % 4) * 90;
    const isRotated = loaded && deg !== 0;
    if (dom.btnRotateCCW) {
      dom.btnRotateCCW.classList.toggle("btn-active", isRotated);
      dom.btnRotateCCW.setAttribute("aria-pressed", String(isRotated));
      dom.btnRotateCCW.title = deg
        ? `Rotate left 90° · now ${deg}° (⌘[ / Ctrl+[)`
        : "Rotate left 90° (⌘[ / Ctrl+[)";
      dom.btnRotateCCW.setAttribute(
        "aria-label",
        deg ? `Rotate 90 degrees counter-clockwise (currently ${deg} degrees)` : "Rotate 90 degrees counter-clockwise"
      );
    }
    dom.btnRotate.classList.toggle("btn-active", isRotated);
    dom.btnRotate.setAttribute("aria-pressed", String(isRotated));
    dom.btnRotate.title = deg
      ? `Rotate right 90° · now ${deg}° (⌘] / Ctrl+])`
      : "Rotate right 90° (⌘] / Ctrl+])";
    dom.btnRotate.setAttribute(
      "aria-label",
      deg ? `Rotate 90 degrees clockwise (currently ${deg} degrees)` : "Rotate 90 degrees clockwise"
    );

    const hasCrop = loaded && !!S.normalizeCropRect(recipe.crop);
    const savedTilt = Number.isFinite(recipe.straightenDegrees) ? recipe.straightenDegrees : 0;
    const hasTilt = loaded && Math.abs(savedTilt) >= 0.05;
    if (dom.btnCrop) {
      dom.btnCrop.classList.toggle("btn-active-amber", loaded && state.isCropping);
      dom.btnCrop.classList.toggle("btn-active", (hasCrop || hasTilt) && !state.isCropping);
      dom.btnCrop.classList.toggle("has-angle", hasTilt && !state.isCropping);
      dom.btnCrop.setAttribute("aria-pressed", String(loaded && state.isCropping));
      dom.btnCrop.title = hasTilt
        ? `Crop & straighten · now ${formatTiltDegrees(savedTilt)} (C)`
        : "Crop & straighten frame (C)";
    }
    if (dom.cropAngleBadge) {
      dom.cropAngleBadge.hidden = !(hasTilt && !state.isCropping);
      dom.cropAngleBadge.textContent = hasTilt ? formatTiltDegrees(savedTilt) : "";
    }
    if (dom.cropBar) {
      dom.cropBar.hidden = !(loaded && state.isCropping);
    }
    const activeTilt = state.isCropping ? state.straightenDraft : savedTilt;
    if (dom.slStraighten) {
      dom.slStraighten.value = (Number.isFinite(activeTilt) ? activeTilt : 0).toFixed(1);
      dom.slStraighten.disabled = !loaded || state.isBusy || !state.isCropping;
    }
    if (dom.btnStraightenVal) {
      dom.btnStraightenVal.textContent = formatTiltDegrees(activeTilt);
      dom.btnStraightenVal.classList.toggle("is-nonzero", Math.abs(activeTilt) >= 0.05);
      dom.btnStraightenVal.disabled = !loaded || state.isBusy || !state.isCropping;
    }
    if (dom.btnCropApplyRoll) {
      dom.btnCropApplyRoll.hidden = state.frames.length < 2;
      dom.btnCropApplyRoll.disabled = state.isBusy;
    }
    if (dom.cropOverlay) {
      dom.cropOverlay.hidden = !(loaded && state.isCropping);
      dom.cropOverlay.classList.toggle("is-levelling", loaded && state.isCropping && state.isAdjustingStraighten);
    }
    if (dom.linearInputRow) {
      const showLinear = loaded && Boolean(frame.isTIFFSource);
      dom.linearInputRow.hidden = !showLinear;
      if (showLinear) {
        const autoLin = Boolean(frame.autoLinearized);
        if (dom.chkLinearInput) {
          dom.chkLinearInput.checked = !autoLin && Boolean(recipe.linearInput);
          dom.chkLinearInput.disabled = state.isBusy || autoLin;
        }
        if (dom.linearAutoBadge) {
          dom.linearAutoBadge.hidden = !autoLin;
        }
      }
    }

    const isPickingBase = loaded && state.isPickingBase;
    const isPickingNeutral = loaded && state.isPickingNeutral && recipe.conversionModel !== 2;
    const isPickingAny = isPickingBase || isPickingNeutral;
    dom.btnPickBase.classList.toggle("btn-active-amber", isPickingBase);
    dom.btnPickBase.setAttribute("aria-pressed", String(isPickingBase));
    if (dom.btnPickNeutral) {
      dom.btnPickNeutral.classList.toggle("btn-active-amber", isPickingNeutral);
      dom.btnPickNeutral.setAttribute("aria-pressed", String(isPickingNeutral));
    }
    dom.previewCanvas.classList.toggle("picking", isPickingAny);
    dom.btnResetBase.hidden = !(loaded && recipe.hasCustomFilmBase);

    if (dom.stateBadge) {
      if (!loaded) {
        dom.stateBadge.hidden = true;
      } else {
        dom.stateBadge.hidden = false;
        const isNeg = state.showingBefore;
        dom.stateBadge.classList.toggle("is-negative", isNeg);
        dom.stateBadge.textContent = isNeg ? "Original Negative" : "Positive";
      }
    }

    if (!loaded) {
      dom.hudPill.classList.remove("visible", "amber");
      dom.stageInfo.textContent = "Ready · Drop RAW, TIFF, JPEG, PNG, or a whole folder";
    } else {
      const idx = state.frames.findIndex((f) => f.id === frame.id);
      const countPrefix = state.frames.length >= 2 ? `[${String(idx + 1).padStart(2, "0")}A/${String(state.frames.length).padStart(2, "0")}] ` : "";
      const rawTag = frame.isRaw ? "14-bit RAW · " : "";
      dom.stageInfo.textContent = `${countPrefix}${frame.title} · ${rawTag}${frame.nativeWidth} × ${frame.nativeHeight} px`;

      if (state.isCropping && state.cropDraft) {
        dom.hudPill.textContent = formatCropHudText(frame, state.cropDraft, state.straightenDraft);
        dom.hudPill.classList.add("visible", "amber");
      } else if (isPickingBase) {
        dom.hudPill.textContent = "Click the blank film border (the unexposed edge) · Esc to cancel";
        dom.hudPill.classList.add("visible", "amber");
      } else if (isPickingNeutral) {
        dom.hudPill.textContent = "Click a white or grey surface to balance colour (Esc to cancel)";
        dom.hudPill.classList.add("visible", "amber");
      } else if (state.hudFeedback) {
        dom.hudPill.textContent = state.hudFeedback;
        dom.hudPill.classList.add("visible");
        dom.hudPill.classList.remove("amber");
      } else {
        dom.hudPill.classList.remove("visible", "amber");
      }
    }

    syncDemoPills();
    setControlsEnabled(loaded);
    updateRollBarUI();
    updateBaseSwatch();
    updateExportUI();
    updateMetadataBadge();
    applyZoomTransform();
    if (loaded && state.isCropping) {
      syncCropOverlayGeometry();
    }
  }

  // ---------- Histogram & Render Loop ----------
  function drawHistogram(hist) {
    const histCanvas = S.dom.histCanvas;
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

    ctx.strokeStyle = "rgba(255,255,255,0.08)";
    ctx.lineWidth = 1;
    for (let i = 1; i < 4; i++) {
      const gx = (w * i) / 4;
      ctx.beginPath(); ctx.moveTo(gx, 0); ctx.lineTo(gx, h); ctx.stroke();
    }

    if (!hist) return;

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

    fillCurve(hist.lBins, "rgba(244, 244, 246, 0.14)", "rgba(244, 244, 246, 0.36)");
    ctx.globalCompositeOperation = "screen";
    fillCurve(hist.rBins, "rgba(239, 68, 68, 0.30)", "rgba(248, 113, 113, 0.72)");
    fillCurve(hist.gBins, "rgba(34, 197, 94, 0.28)", "rgba(74, 222, 128, 0.72)");
    fillCurve(hist.bBins, "rgba(59, 130, 246, 0.30)", "rgba(96, 165, 250, 0.72)");
    ctx.globalCompositeOperation = "source-over";
  }

  function scheduleRender() {
    const frame = S.getActiveFrame();
    if (!frame || !frame.previewPixels || runtime.renderScheduled) return;
    runtime.renderScheduled = true;
    requestAnimationFrame(() => {
      runtime.renderScheduled = false;
      const current = S.getActiveFrame();
      if (!current || !current.previewPixels) return;
      if (state.uploadedFrameId !== current.id) {
        state.renderer.uploadSource(current.previewPixels, current.previewWidth, current.previewHeight);
        state.uploadedFrameId = current.id;
      }
      const stats = S.effectiveStatsFor(current);
      let viewportRecipe = current.recipe;
      if (state.showingBefore || state.isCropping) {
        viewportRecipe = Object.assign({}, current.recipe);
        if (state.showingBefore) viewportRecipe.isConverted = false;
        if (state.isCropping) viewportRecipe.straightenDegrees = state.straightenDraft;
      }
      state.renderer.render(viewportRecipe, stats, state.isCropping ? { ignoreCrop: true } : undefined);
      const hist = state.renderer.computeHistogram();
      drawHistogram(hist);
      S.dom.statusPill.textContent = S.readyStatusLabel();
      if (state.isCropping) {
        syncCropOverlayGeometry();
      } else if (!state.showingBefore) {
        scheduleExportSizeSample();
      }
    });
  }

  // ---------- Interactive Non-Destructive Crop (Smart 3.5% Default Inset) ----------
  function getPostRotationDims(frame) {
    if (!frame) return { width: 3, height: 2 };
    const dims = S.getOutputDimsForFrame(frame, Object.assign({}, frame.recipe, { crop: null }));
    return {
      width: Math.max(dims.fullWidth, 1),
      height: Math.max(dims.fullHeight, 1),
    };
  }

  function getCropAspectTargetRatio(frame, aspectKey) {
    if (aspectKey === "1:1") return 1;
    const dims = getPostRotationDims(frame);
    const isLandscape = dims.width >= dims.height;
    if (aspectKey === "3:2") return isLandscape ? (3 / 2) : (2 / 3);
    if (aspectKey === "4:3") return isLandscape ? (4 / 3) : (3 / 4);
    if (aspectKey === "6:7") return isLandscape ? (7 / 6) : (6 / 7);
    if (aspectKey === "4:5") return isLandscape ? (5 / 4) : (4 / 5);
    if (aspectKey === "original" && frame) {
      return dims.width / dims.height;
    }
    return null;
  }

  function getPostRotationAspect(frame) {
    const dims = getPostRotationDims(frame);
    return dims.width / dims.height;
  }

  function fitAspectCrop(baseRect, targetRatio, imgAspect) {
    const cx = baseRect.x + baseRect.w * 0.5;
    const cy = baseRect.y + baseRect.h * 0.5;
    const normRatio = targetRatio / Math.max(imgAspect, 1e-4);
    let w = baseRect.w;
    let h = w / normRatio;
    if (h > baseRect.h) {
      h = baseRect.h;
      w = h * normRatio;
    }
    if (w > 1) { w = 1; h = w / normRatio; }
    if (h > 1) { h = 1; w = h * normRatio; }
    w = Math.max(0.05, Math.min(1, w));
    h = Math.max(0.05, Math.min(1, h));
    const x = Math.max(0, Math.min(1 - w, cx - w * 0.5));
    const y = Math.max(0, Math.min(1 - h, cy - h * 0.5));
    return { x, y, w, h };
  }

  function updateCropAspectButtons() {
    document.querySelectorAll(".crop-aspect-btn").forEach((b) => {
      const active = b.dataset.aspect === state.cropAspect;
      b.classList.toggle("active", active);
      b.setAttribute("aria-pressed", String(active));
    });
  }

  function syncCropOverlayGeometry() {
    const dom = S.dom;
    if (!state.isCropping || !state.cropDraft || !dom.cropOverlay || !dom.stageSurface) return;
    const sRect = dom.stageSurface.getBoundingClientRect();
    const cRect = dom.previewCanvas.getBoundingClientRect();
    if (cRect.width < 2 || cRect.height < 2) return;

    dom.cropOverlay.style.left = `${cRect.left - sRect.left}px`;
    dom.cropOverlay.style.top = `${cRect.top - sRect.top}px`;
    dom.cropOverlay.style.width = `${cRect.width}px`;
    dom.cropOverlay.style.height = `${cRect.height}px`;

    const { x, y, w, h } = state.cropDraft;
    const xPct = `${(x * 100).toFixed(3)}%`;
    const yPct = `${(y * 100).toFixed(3)}%`;
    const wPct = `${(w * 100).toFixed(3)}%`;
    const hPct = `${(h * 100).toFixed(3)}%`;
    const rPct = `${((1 - x - w) * 100).toFixed(3)}%`;
    const bPct = `${((1 - y - h) * 100).toFixed(3)}%`;
    const bTop = `${((y + h) * 100).toFixed(3)}%`;
    const rLeft = `${((x + w) * 100).toFixed(3)}%`;

    dom.cropBox.style.left = xPct;
    dom.cropBox.style.top = yPct;
    dom.cropBox.style.width = wPct;
    dom.cropBox.style.height = hPct;

    dom.cropMaskTop.style.left = "0%";
    dom.cropMaskTop.style.top = "0%";
    dom.cropMaskTop.style.width = "100%";
    dom.cropMaskTop.style.height = yPct;

    dom.cropMaskBottom.style.left = "0%";
    dom.cropMaskBottom.style.top = bTop;
    dom.cropMaskBottom.style.width = "100%";
    dom.cropMaskBottom.style.height = bPct;

    dom.cropMaskLeft.style.left = "0%";
    dom.cropMaskLeft.style.top = yPct;
    dom.cropMaskLeft.style.width = xPct;
    dom.cropMaskLeft.style.height = hPct;

    dom.cropMaskRight.style.left = rLeft;
    dom.cropMaskRight.style.top = yPct;
    dom.cropMaskRight.style.width = rPct;
    dom.cropMaskRight.style.height = hPct;
  }

  function enterCropMode() {
    const frame = S.getActiveFrame();
    if (!frame || state.isBusy) return;
    S.flushPendingSliderUndo();
    clearHudFeedback();
    resetZoom(false);
    state.isPickingBase = false;
    state.isPickingNeutral = false;
    state.showingBefore = false;
    state.demoPendingReveal = false;
    state.demoHintVisible = false;
    state.isCropping = true;
    state.cropAspect = "free";
    cropPresetBase = null;
    const savedTilt = Number.isFinite(frame.recipe.straightenDegrees) ? frame.recipe.straightenDegrees : 0;
    state.cropDraft = S.cloneCrop(frame.recipe.crop) || (
      Math.abs(savedTilt) >= 0.05 ? { x: 0, y: 0, w: 1, h: 1 } : { x: 0.035, y: 0.035, w: 0.93, h: 0.93 }
    );
    state.straightenDraft = savedTilt;
    state.isAdjustingStraighten = false;
    updateCropAspectButtons();
    syncControlsFromRecipe();
    scheduleRender();
  }

  function cancelCropMode() {
    if (!state.isCropping) return;
    state.isCropping = false;
    state.cropDraft = null;
    state.cropDrag = null;
    state.straightenDraft = 0;
    state.isAdjustingStraighten = false;
    cropPresetBase = null;
    syncControlsFromRecipe();
    scheduleRender();
  }

  function applyCropToTargets(targets, sourceFrame) {
    if (!state.isCropping || !state.cropDraft) return;
    const normalized = S.normalizeCropRect(state.cropDraft);
    const rawTilt = Number.isFinite(state.straightenDraft) ? Math.min(Math.max(state.straightenDraft, -10), 10) : 0;
    const committedTilt = Math.abs(rawTilt) >= 0.05 ? Math.round(rawTilt * 10) / 10 : 0;
    const src = sourceFrame || S.getActiveFrame();
    const srcRecipe = src ? S.cloneRecipe(src.recipe) : null;
    state.isCropping = false;
    state.cropDraft = null;
    state.cropDrag = null;
    state.straightenDraft = 0;
    state.isAdjustingStraighten = false;
    cropPresetBase = null;
    S.applyRecipeMutation(targets, (f) => {
      f.recipe.crop = srcRecipe && normalized
        ? S.transformCropBetweenOrientations(normalized, srcRecipe, f.recipe)
        : S.cloneCrop(normalized);
      const flipDiff = srcRecipe && Boolean(f.recipe.flipHorizontal) !== Boolean(srcRecipe.flipHorizontal);
      f.recipe.straightenDegrees = flipDiff ? (committedTilt === 0 ? 0 : -committedTilt) : committedTilt;
    });
    syncControlsFromRecipe();
    scheduleRender();
  }

  function applyCropDrag(action, start, dx, dy, frame) {
    const MIN = 0.05;
    if (action === "move") {
      return {
        x: Math.max(0, Math.min(1 - start.w, start.x + dx)),
        y: Math.max(0, Math.min(1 - start.h, start.y + dy)),
        w: start.w,
        h: start.h,
      };
    }

    const targetRatio = getCropAspectTargetRatio(frame, state.cropAspect);
    if (!targetRatio) {
      let left = start.x;
      let top = start.y;
      let right = start.x + start.w;
      let bottom = start.y + start.h;
      if (action.includes("w")) left = Math.max(0, Math.min(right - MIN, start.x + dx));
      if (action.includes("e")) right = Math.min(1, Math.max(left + MIN, start.x + start.w + dx));
      if (action.includes("n")) top = Math.max(0, Math.min(bottom - MIN, start.y + dy));
      if (action.includes("s")) bottom = Math.min(1, Math.max(top + MIN, start.y + start.h + dy));
      return { x: left, y: top, w: right - left, h: bottom - top };
    }

    const imgAspect = getPostRotationAspect(frame);
    const normRatio = targetRatio / Math.max(imgAspect, 1e-4);
    const minW = Math.max(MIN, MIN * normRatio);
    const minH = minW / normRatio;

    if (action.length === 2) {
      const anchorX = action.includes("w") ? start.x + start.w : start.x;
      const anchorY = action.includes("n") ? start.y + start.h : start.y;
      const signX = action.includes("w") ? -1 : 1;
      const signY = action.includes("n") ? -1 : 1;
      const maxW = signX < 0 ? anchorX : (1 - anchorX);
      const maxH = signY < 0 ? anchorY : (1 - anchorY);

      const propW = start.w + signX * dx;
      const propH = start.h + signY * dy;
      let w = Math.abs(dx) >= Math.abs(dy) ? propW : propH * normRatio;
      let h = w / normRatio;

      const capW = Math.min(maxW, maxH * normRatio);
      w = Math.max(minW, Math.min(capW, w));
      h = w / normRatio;
      if (h < minH) {
        h = minH;
        w = h * normRatio;
      }
      const x = signX < 0 ? anchorX - w : anchorX;
      const y = signY < 0 ? anchorY - h : anchorY;
      return {
        x: Math.max(0, Math.min(1 - w, x)),
        y: Math.max(0, Math.min(1 - h, y)),
        w,
        h,
      };
    }

    if (action === "w" || action === "e") {
      const anchorX = action === "w" ? start.x + start.w : start.x;
      const signX = action === "w" ? -1 : 1;
      const cy = start.y + start.h * 0.5;
      const maxW = signX < 0 ? anchorX : (1 - anchorX);
      const capW = Math.min(maxW, normRatio);
      const w = Math.max(minW, Math.min(capW, start.w + signX * dx));
      const h = w / normRatio;
      const x = signX < 0 ? anchorX - w : anchorX;
      const y = Math.max(0, Math.min(1 - h, cy - h * 0.5));
      return { x: Math.max(0, Math.min(1 - w, x)), y, w, h };
    }

    const anchorY = action === "n" ? start.y + start.h : start.y;
    const signY = action === "n" ? -1 : 1;
    const cx = start.x + start.w * 0.5;
    const maxH = signY < 0 ? anchorY : (1 - anchorY);
    const capH = Math.min(maxH, 1 / normRatio);
    const h = Math.max(minH, Math.min(capH, start.h + signY * dy));
    const w = h * normRatio;
    const y = signY < 0 ? anchorY - h : anchorY;
    const x = Math.max(0, Math.min(1 - w, cx - w * 0.5));
    return { x, y: Math.max(0, Math.min(1 - h, y)), w, h };
  }

  // ---------- Before / After, Sample Reveal, Pickers & Fullscreen ----------
  function revealDemoPositive(showHint = true) {
    if (!S.getActiveFrame() || state.isBusy) return;
    const wasDemo = state.demoPendingReveal;
    state.showingBefore = false;
    state.demoPendingReveal = false;
    if (wasDemo && showHint) {
      state.demoHintVisible = true;
      clearTimeout(runtime.demoHintTimer);
      runtime.demoHintTimer = setTimeout(() => {
        state.demoHintVisible = false;
        syncDemoPills();
      }, 7500);
    }
    syncControlsFromRecipe();
    scheduleRender();
    if (wasDemo) S.announce("Sample converted to a positive.");
  }

  function toggleBeforeAfter() {
    const frame = S.getActiveFrame();
    if (!frame || state.isBusy) return;
    if (state.demoPendingReveal && state.showingBefore) {
      revealDemoPositive(true);
      return;
    }
    state.showingBefore = !state.showingBefore;
    state.demoPendingReveal = false;
    state.demoHintVisible = false;
    syncControlsFromRecipe();
    scheduleRender();
  }

  function togglePickBase() {
    if (!S.getActiveFrame() || state.isBusy) return;
    if (state.isCropping) cancelCropMode();
    clearHudFeedback();
    state.showingBefore = false;
    state.demoPendingReveal = false;
    state.demoHintVisible = false;
    state.isPickingNeutral = false;
    state.isPickingBase = !state.isPickingBase;
    syncControlsFromRecipe();
    scheduleRender();
  }

  function togglePickNeutral() {
    const frame = S.getActiveFrame();
    if (!frame || state.isBusy || frame.recipe.conversionModel === 2) return;
    if (state.isCropping) cancelCropMode();
    clearHudFeedback();
    state.showingBefore = false;
    state.demoPendingReveal = false;
    state.demoHintVisible = false;
    state.isPickingBase = false;
    state.isPickingNeutral = !state.isPickingNeutral;
    syncControlsFromRecipe();
    scheduleRender();
  }

  function isNativeFullscreen() {
    const studioShell = S.dom.studioShell;
    return Boolean(
      studioShell &&
      (document.fullscreenElement === studioShell || document.webkitFullscreenElement === studioShell)
    );
  }

  function syncFullscreenUI() {
    const dom = S.dom;
    const active = state.isFullscreen || isNativeFullscreen();
    state.isFullscreen = active;
    if (dom.studioShell) {
      dom.studioShell.classList.toggle("is-fullscreen", active);
    }
    document.body.classList.toggle("studio-fullscreen-lock", active);
    if (dom.btnFullscreen) {
      dom.btnFullscreen.classList.toggle("btn-active-amber", active);
      dom.btnFullscreen.setAttribute("aria-pressed", String(active));
      const label = active ? "Exit fullscreen" : "Enter fullscreen";
      dom.btnFullscreen.setAttribute("aria-label", label);
      dom.btnFullscreen.title = active ? "Exit fullscreen darkroom (F or Esc)" : "Toggle fullscreen darkroom (F)";
    }
    if (state.isCropping) {
      requestAnimationFrame(() => syncCropOverlayGeometry());
    } else if (state.zoomLevel > 0) {
      requestAnimationFrame(() => applyZoomTransform());
    }
  }

  function enterFullscreen() {
    const studioShell = S.dom.studioShell;
    if (!studioShell) return;
    state.isFullscreen = true;
    syncFullscreenUI();
    try {
      const req = studioShell.requestFullscreen || studioShell.webkitRequestFullscreen;
      if (typeof req === "function") {
        const res = req.call(studioShell);
        if (res && typeof res.catch === "function") res.catch(() => {});
      }
    } catch {
      /* CSS fallback already active */
    }
  }

  function exitFullscreen() {
    state.isFullscreen = false;
    if (isNativeFullscreen()) {
      try {
        const exit = document.exitFullscreen || document.webkitExitFullscreen;
        if (typeof exit === "function") {
          const res = exit.call(document);
          if (res && typeof res.catch === "function") res.catch(() => {});
        }
      } catch {
        /* ignore */
      }
    }
    syncFullscreenUI();
  }

  function toggleFullscreen() {
    if (state.isFullscreen || isNativeFullscreen()) {
      exitFullscreen();
    } else {
      enterFullscreen();
    }
  }

  function handleNativeFullscreenChange() {
    if (isNativeFullscreen()) {
      state.isFullscreen = true;
    } else if (state.isFullscreen && !document.fullscreenElement && !document.webkitFullscreenElement) {
      state.isFullscreen = false;
    }
    syncFullscreenUI();
  }

  // ---------- Viewport Pointer / Canvas Interaction Wiring ----------
  function wireViewportInteractions() {
    const dom = S.dom;
    const previewCanvas = dom.previewCanvas;

    if (dom.btnDemoReveal) {
      dom.btnDemoReveal.addEventListener("click", () => revealDemoPositive(true));
    }
    if (dom.btnDismissDemoHint) {
      dom.btnDismissDemoHint.addEventListener("click", () => {
        state.demoHintVisible = false;
        clearTimeout(runtime.demoHintTimer);
        syncDemoPills();
      });
    }
    if (dom.btnFullscreen) {
      dom.btnFullscreen.addEventListener("click", toggleFullscreen);
    }
    document.addEventListener("fullscreenchange", handleNativeFullscreenChange);
    document.addEventListener("webkitfullscreenchange", handleNativeFullscreenChange);

    if (dom.btnZoom) {
      dom.btnZoom.addEventListener("click", cycleZoom);
    }
    if (dom.btnPickNeutral) {
      dom.btnPickNeutral.addEventListener("click", togglePickNeutral);
    }
    if (dom.btnPickBase) {
      dom.btnPickBase.addEventListener("click", togglePickBase);
    }
    if (dom.btnBeforeAfter) {
      dom.btnBeforeAfter.addEventListener("click", toggleBeforeAfter);
    }
    if (dom.btnCrop) {
      dom.btnCrop.addEventListener("click", () => {
        if (!S.getActiveFrame() || state.isBusy) return;
        if (state.isCropping) cancelCropMode();
        else enterCropMode();
      });
    }

    document.querySelectorAll(".crop-aspect-btn").forEach((btn) => {
      btn.addEventListener("click", () => {
        const frame = S.getActiveFrame();
        if (!frame || !state.isCropping || !state.cropDraft) return;
        state.cropAspect = btn.dataset.aspect || "free";
        updateCropAspectButtons();
        const targetRatio = getCropAspectTargetRatio(frame, state.cropAspect);
        if (targetRatio) {
          if (!cropPresetBase) {
            cropPresetBase = S.cloneCrop(state.cropDraft);
          }
          state.cropDraft = fitAspectCrop(cropPresetBase, targetRatio, getPostRotationAspect(frame));
        } else {
          cropPresetBase = null;
        }
        syncControlsFromRecipe();
        syncCropOverlayGeometry();
      });
    });

    if (dom.slStraighten) {
      const beginStraighten = () => {
        if (!state.isCropping || state.isBusy) return;
        state.isAdjustingStraighten = true;
        if (dom.cropOverlay) dom.cropOverlay.classList.add("is-levelling");
      };
      const endStraighten = () => {
        if (!state.isAdjustingStraighten) return;
        state.isAdjustingStraighten = false;
        if (dom.cropOverlay) dom.cropOverlay.classList.remove("is-levelling");
      };
      const resetDraftTilt = () => {
        if (!state.isCropping || state.isBusy) return;
        state.straightenDraft = 0;
        state.isAdjustingStraighten = false;
        syncControlsFromRecipe();
        scheduleRender();
      };

      dom.slStraighten.addEventListener("pointerdown", beginStraighten);
      dom.slStraighten.addEventListener("mousedown", beginStraighten);
      dom.slStraighten.addEventListener("touchstart", beginStraighten, { passive: true });
      dom.slStraighten.addEventListener("input", () => {
        const frame = S.getActiveFrame();
        if (!frame || !state.isCropping || state.isBusy) return;
        const val = parseFloat(dom.slStraighten.value);
        state.straightenDraft = Number.isFinite(val) ? Math.min(Math.max(Math.round(val * 10) / 10, -10), 10) : 0;
        if (dom.btnStraightenVal) {
          dom.btnStraightenVal.textContent = formatTiltDegrees(state.straightenDraft);
          dom.btnStraightenVal.classList.toggle("is-nonzero", Math.abs(state.straightenDraft) >= 0.05);
        }
        if (state.cropDraft) {
          dom.hudPill.textContent = formatCropHudText(frame, state.cropDraft, state.straightenDraft);
        }
        scheduleRender();
      });
      dom.slStraighten.addEventListener("change", endStraighten);
      dom.slStraighten.addEventListener("blur", endStraighten);
      dom.slStraighten.addEventListener("dblclick", resetDraftTilt);
      window.addEventListener("pointerup", endStraighten);
      window.addEventListener("pointercancel", endStraighten);

      if (dom.btnStraightenVal) {
        dom.btnStraightenVal.addEventListener("click", resetDraftTilt);
      }
    }

    if (dom.btnCropApply) {
      dom.btnCropApply.addEventListener("click", () => {
        const frame = S.getActiveFrame();
        if (frame) applyCropToTargets(frame);
      });
    }
    if (dom.btnCropApplyRoll) {
      dom.btnCropApplyRoll.addEventListener("click", () => {
        if (state.frames.length >= 2) {
          applyCropToTargets(state.frames, S.getActiveFrame());
          S.announce(`Applied crop and tilt to all ${state.frames.length} frames.`);
        }
      });
    }
    if (dom.btnCropReset) {
      dom.btnCropReset.addEventListener("click", () => {
        if (!state.isCropping) return;
        state.cropAspect = "free";
        cropPresetBase = null;
        state.cropDraft = { x: 0, y: 0, w: 1, h: 1 };
        state.straightenDraft = 0;
        state.isAdjustingStraighten = false;
        updateCropAspectButtons();
        syncControlsFromRecipe();
        syncCropOverlayGeometry();
        scheduleRender();
      });
    }
    if (dom.btnCropCancel) {
      dom.btnCropCancel.addEventListener("click", cancelCropMode);
    }

    if (dom.cropOverlay) {
      dom.cropOverlay.addEventListener("pointerdown", (e) => {
        const frame = S.getActiveFrame();
        if (!frame || !state.isCropping || !state.cropDraft) return;
        const handleEl = e.target instanceof Element ? e.target.closest("[data-crop-action]") : null;
        if (!handleEl) return;
        const action = handleEl.dataset.cropAction;
        const rect = dom.cropOverlay.getBoundingClientRect();
        if (rect.width < 2 || rect.height < 2) return;
        e.preventDefault();
        cropPresetBase = null;
        state.cropDrag = {
          action,
          pointerId: e.pointerId,
          startX: e.clientX,
          startY: e.clientY,
          rectW: rect.width,
          rectH: rect.height,
          startCrop: S.cloneCrop(state.cropDraft),
        };
        try { dom.cropOverlay.setPointerCapture(e.pointerId); } catch { /* ignore */ }
      });

      dom.cropOverlay.addEventListener("pointermove", (e) => {
        if (!state.cropDrag || e.pointerId !== state.cropDrag.pointerId) return;
        const frame = S.getActiveFrame();
        if (!frame || !state.isCropping) return;
        const d = state.cropDrag;
        const dx = (e.clientX - d.startX) / d.rectW;
        const dy = (e.clientY - d.startY) / d.rectH;
        state.cropDraft = applyCropDrag(d.action, d.startCrop, dx, dy, frame);
        syncCropOverlayGeometry();
        dom.hudPill.textContent = formatCropHudText(frame, state.cropDraft, state.straightenDraft);
        updateExportUI();
      });

      const endCropDrag = (e) => {
        if (!state.cropDrag || e.pointerId !== state.cropDrag.pointerId) return;
        try { dom.cropOverlay.releasePointerCapture(e.pointerId); } catch { /* ignore */ }
        state.cropDrag = null;
      };
      dom.cropOverlay.addEventListener("pointerup", endCropDrag);
      dom.cropOverlay.addEventListener("pointercancel", endCropDrag);
    }

    if (typeof ResizeObserver === "function" && dom.stageSurface) {
      const ro = new ResizeObserver(() => {
        if (state.isCropping) syncCropOverlayGeometry();
        else if (state.zoomLevel > 0) applyZoomTransform();
      });
      ro.observe(dom.stageSurface);
      ro.observe(previewCanvas);
    }
    window.addEventListener("resize", () => {
      if (state.isCropping) syncCropOverlayGeometry();
      else if (state.zoomLevel > 0) applyZoomTransform();
    });

    // Click-drag panning when zoomed
    previewCanvas.addEventListener("pointerdown", (e) => {
      if (e.button !== 0) return;
      if (state.zoomLevel <= 0 || state.isCropping || state.isPickingBase || state.isPickingNeutral) return;
      if (!S.getActiveFrame() || state.isBusy) return;
      e.preventDefault();
      state.panDrag = {
        pointerId: e.pointerId,
        startX: e.clientX,
        startY: e.clientY,
        startPanX: state.panX,
        startPanY: state.panY,
      };
      previewCanvas.classList.add("is-panning");
      try { previewCanvas.setPointerCapture(e.pointerId); } catch { /* ignore */ }
    });

    previewCanvas.addEventListener("pointermove", (e) => {
      if (!state.panDrag || e.pointerId !== state.panDrag.pointerId) return;
      const dx = e.clientX - state.panDrag.startX;
      const dy = e.clientY - state.panDrag.startY;
      const scale = getZoomScaleForLevel(state.zoomLevel);
      const clamped = clampPan(state.panDrag.startPanX + dx, state.panDrag.startPanY + dy, scale);
      state.panX = clamped.x;
      state.panY = clamped.y;
      previewCanvas.style.transform = `translate(${state.panX.toFixed(1)}px, ${state.panY.toFixed(1)}px) scale(${scale.toFixed(4)})`;
    });

    const endPanDrag = (e) => {
      if (!state.panDrag || e.pointerId !== state.panDrag.pointerId) return;
      try { previewCanvas.releasePointerCapture(e.pointerId); } catch { /* ignore */ }
      state.panDrag = null;
      previewCanvas.classList.remove("is-panning");
    };
    previewCanvas.addEventListener("pointerup", endPanDrag);
    previewCanvas.addEventListener("pointercancel", endPanDrag);

    // Double-click loupe toggle centered on click
    previewCanvas.addEventListener("dblclick", (e) => {
      if (!S.getActiveFrame() || state.isBusy || state.isCropping || state.isPickingBase || state.isPickingNeutral) return;
      e.preventDefault();
      if (state.zoomLevel > 0) {
        resetZoom(true);
        S.announce("Zoom reset to Fit.");
      } else {
        setZoomLevel(1, { x: e.clientX, y: e.clientY });
      }
    });

    // Pick Base & Pick Neutral sampling (works accurately even while zoomed via live bounding rect)
    previewCanvas.addEventListener("click", (e) => {
      const frame = S.getActiveFrame();
      if (!frame || !frame.previewPixels || state.isBusy) return;
      if (!state.isPickingBase && !state.isPickingNeutral) return;
      const rect = previewCanvas.getBoundingClientRect();
      const u = (e.clientX - rect.left) / Math.max(rect.width, 1);
      const v = (e.clientY - rect.top) / Math.max(rect.height, 1);
      const src = typeof C.displayUVToSourceUV === "function"
        ? C.displayUVToSourceUV(u, v, frame.previewWidth, frame.previewHeight, frame.recipe)
        : C.sourceCoordinates(u, v, frame.recipe, { srcW: frame.previewWidth, srcH: frame.previewHeight });
      const sampleOpts = { linearInput: Boolean(frame.recipe.linearInput) };

      if (state.isPickingNeutral) {
        state.isPickingNeutral = false;
        const sample = typeof C.sampleSourcePatchMedian === "function"
          ? C.sampleSourcePatchMedian(frame.previewPixels, frame.previewWidth, frame.previewHeight, src.u, src.v, 4, sampleOpts)
          : C.sampleFilmBase(frame.previewPixels, frame.previewWidth, frame.previewHeight, src.u, src.v, sampleOpts);
        const activeStats = S.effectiveStatsFor(frame);
        const res = typeof C.solveNeutralWhiteBalance === "function"
          ? C.solveNeutralWhiteBalance(sample, activeStats, frame.recipe)
          : { ok: false, reason: "unavailable" };

        if (!res || !res.ok) {
          syncControlsFromRecipe();
          if (res && res.reason === "too-dark") {
            S.showNotice("<strong>That spot is too dark to balance.</strong> Click a grey or white surface.");
            S.announce("That spot is too dark to balance. Click a grey or white surface.");
          } else if (res && res.reason === "too-bright") {
            S.showNotice("<strong>That spot is too bright to balance.</strong> Click a mid-grey or shaded white surface.");
            S.announce("That spot is too bright to balance. Click a mid-grey or shaded white surface.");
          } else if (res && res.reason === "bw-mode") {
            S.showNotice("<strong>Neutral white balance isn’t used in B&amp;W mode.</strong> Switch to Colour or Soft first.");
            S.announce("Neutral white balance isn't used in black and white mode.");
          } else {
            S.showNotice("<strong>Couldn’t balance from that spot.</strong> Click a neutral white or grey surface.");
            S.announce("Couldn't balance from that spot. Click a neutral white or grey surface.");
          }
          return;
        }

        S.hideNotice();
        S.applyRecipeMutation(frame, (f) => {
          f.recipe.temperature = res.temperature;
          f.recipe.tint = res.tint;
        });
        showHudFeedback("White balance matched");
        S.announce("White balance matched.");
        return;
      }

      const sampled = C.sampleFilmBase(frame.previewPixels, frame.previewWidth, frame.previewHeight, src.u, src.v, sampleOpts);
      const [linR, linG, linB] = sampled;
      const isDeadHolder = Math.max(linR, linG, linB) < 0.02;
      const isWhiteBacklight =
        (linR > 0.95 && linG > 0.95 && linB > 0.95) ||
        (Math.min(linR, linG, linB) > 0.85 && Math.max(linR, linG, linB) > 0.95);
      state.isPickingBase = false;

      if (isDeadHolder || isWhiteBacklight) {
        syncControlsFromRecipe();
        S.showNotice(
          "<strong>That spot doesn’t look like film base.</strong> It looks like the film holder or backlight. Click the blank strip of film just outside the picture, or click <strong>Auto Base</strong>."
        );
        S.announce("That spot isn’t film base. Click the blank film border, or choose Auto Base.");
        return;
      }

      S.hideNotice();
      S.applyRecipeMutation(frame, (f) => {
        f.recipe.hasCustomFilmBase = true;
        f.recipe.customFilmBaseR = linR;
        f.recipe.customFilmBaseG = linG;
        f.recipe.customFilmBaseB = linB;
        S.recomputeFrameStatsForRecipe(f);
      });
    });
  }

  Object.assign(S, {
    initRenderer,
    renderThumbnailForFrame,
    scheduleActiveThumbRefresh,
    refreshAllThumbnails,
    renderFilmstrip,
    showHudFeedback,
    clearHudFeedback,
    getZoomScaleForLevel,
    clampPan,
    applyZoomTransform,
    resetZoom,
    setZoomLevel,
    cycleZoom,
    setControlsEnabled,
    syncDemoPills,
    updateRollBarUI,
    updateBaseSwatch,
    updateMetadataBadge,
    scheduleExportSizeSample,
    updateExportUI,
    syncControlsFromRecipe,
    drawHistogram,
    scheduleRender,
    getCropAspectTargetRatio,
    getPostRotationAspect,
    fitAspectCrop,
    updateCropAspectButtons,
    syncCropOverlayGeometry,
    enterCropMode,
    cancelCropMode,
    applyCropToTargets,
    applyCropDrag,
    revealDemoPositive,
    toggleBeforeAfter,
    togglePickBase,
    togglePickNeutral,
    isNativeFullscreen,
    syncFullscreenUI,
    enterFullscreen,
    exitFullscreen,
    toggleFullscreen,
    handleNativeFullscreenChange,
    wireViewportInteractions,
  });
})();
