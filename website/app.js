/* Unmask v0.3.7 Web Studio · Bootstrap, Roll Actions, File Import, Metadata & Keyboard Shortcuts
   Coordinates app-state.js, app-viewport.js, and app-export.js via window.UnmaskStudio. */

(function () {
  "use strict";

  const S = window.UnmaskStudio;
  const C = S.C;
  const R = S.R;
  const state = S.state;
  const runtime = S.runtime;
  const consts = S.consts;

  // ---------- Abortable Preview Reload ----------
  function abortPendingPreviewLoad() {
    if (runtime.previewLoadController) {
      try { runtime.previewLoadController.abort(); } catch { /* ignore */ }
      runtime.previewLoadController = null;
    }
  }

  async function ensureFramePreviewLoaded(frame) {
    if (!frame) return;
    abortPendingPreviewLoad();
    if (frame.previewPixels) {
      frame.lastUsedAt = ++runtime.lruClock;
      if (frame.statsDirty) {
        S.recomputeFrameStatsForRecipe(frame);
        S.recomputeRollStats();
      }
      if (state.uploadedFrameId !== frame.id) {
        state.renderer.uploadSource(frame.previewPixels, frame.previewWidth, frame.previewHeight);
        state.uploadedFrameId = frame.id;
      }
      S.scheduleRender();
      return;
    }

    const epoch = ++runtime.reloadEpoch;
    const ac = new AbortController();
    runtime.previewLoadController = ac;
    S.dom.statusPill.textContent = `Reloading ${frame.title}…`;
    try {
      let decoded;
      if (frame.isSample) {
        if (state.sampleBlob) {
          decoded = await C.decodeViaBrowserImage(state.sampleBlob);
        } else {
          decoded = await C.decodeViaBrowserImage(consts.SAMPLE_URL);
        }
      } else {
        decoded = await S.decodeSourceFile(frame.file, {
          halfSize: true,
          maxDim: consts.PREVIEW_MAX_DIM,
          signal: ac.signal,
        });
      }
      if (ac.signal.aborted || epoch !== runtime.reloadEpoch || state.activeId !== frame.id) return;

      const prev = C.downsampleFloatRGBA(decoded.pixels, decoded.width, decoded.height, consts.PREVIEW_MAX_DIM, {
        linearInput: Boolean(frame.recipe.linearInput),
      });
      frame.previewPixels = prev.pixels;
      frame.previewWidth = prev.width;
      frame.previewHeight = prev.height;
      frame.lastUsedAt = ++runtime.lruClock;
      S.enforcePreviewBudget(frame.id);

      if (frame.statsDirty || frame.recipe.hasCustomFilmBase || frame.recipe.linearInput) {
        S.recomputeFrameStatsForRecipe(frame);
        S.recomputeRollStats();
      }

      state.renderer.uploadSource(frame.previewPixels, frame.previewWidth, frame.previewHeight);
      state.uploadedFrameId = frame.id;
      S.syncControlsFromRecipe();
      S.scheduleRender();
    } catch (err) {
      if ((err && err.name === "AbortError") || ac.signal.aborted || epoch !== runtime.reloadEpoch) return;
      S.showNotice(
        `<strong>Couldn’t reload ${S.escapeHtml(frame.fileName)}.</strong> ${S.escapeHtml(err && err.message ? err.message : err)}`,
        { suggestMac: frame.isRaw }
      );
      S.dom.statusPill.textContent = `${S.statusPrefix()} · Error`;
    } finally {
      if (runtime.previewLoadController === ac) {
        runtime.previewLoadController = null;
      }
      if (frame.isRaw) {
        window.UnmaskRawDecoder?.releaseMemory?.();
      }
    }
  }

  // ---------- Frame Selection, Orientation & Roll Actions ----------
  function selectFrame(frameId, opts = {}) {
    if (state.isBusy) return;
    const frame = S.getFrameById(frameId);
    if (!frame) return;
    S.flushPendingSliderUndo();
    S.clearHudFeedback();
    S.resetZoom(false);
    state.activeId = frame.id;
    state.showingBefore = false;
    state.demoPendingReveal = false;
    state.demoHintVisible = false;
    state.isCropping = false;
    state.cropDraft = null;
    state.cropDrag = null;
    state.straightenDraft = 0;
    state.isAdjustingStraighten = false;
    if (!opts.keepSelection) {
      state.selectedIds = new Set([frame.id]);
      state.selectionAnchorId = frame.id;
    } else if (!state.selectedIds.has(frame.id)) {
      state.selectedIds.add(frame.id);
    }
    state.isPickingBase = false;
    state.isPickingNeutral = false;
    S.renderFilmstrip();
    S.syncControlsFromRecipe();
    ensureFramePreviewLoaded(frame);
  }

  function handleFilmstripClick(frameId, ev) {
    if (state.isBusy) return;
    const isMeta = ev.metaKey || ev.ctrlKey;
    const isShift = ev.shiftKey;

    if (isShift && state.selectionAnchorId !== null) {
      const aIdx = state.frames.findIndex((f) => f.id === state.selectionAnchorId);
      const bIdx = state.frames.findIndex((f) => f.id === frameId);
      if (aIdx >= 0 && bIdx >= 0) {
        const lo = Math.min(aIdx, bIdx);
        const hi = Math.max(aIdx, bIdx);
        state.selectedIds = new Set(state.frames.slice(lo, hi + 1).map((f) => f.id));
        selectFrame(frameId, { keepSelection: true });
        return;
      }
    }

    if (isMeta) {
      if (state.selectedIds.has(frameId) && state.selectedIds.size > 1) {
        state.selectedIds.delete(frameId);
        if (state.activeId === frameId) {
          const next = state.frames.find((f) => state.selectedIds.has(f.id));
          if (next) state.activeId = next.id;
        }
        S.renderFilmstrip();
        S.syncControlsFromRecipe();
        const active = S.getActiveFrame();
        if (active) ensureFramePreviewLoaded(active);
      } else {
        state.selectedIds.add(frameId);
        state.selectionAnchorId = frameId;
        selectFrame(frameId, { keepSelection: true });
      }
      return;
    }

    selectFrame(frameId);
  }

  function navigateFrame(delta, extendSelection) {
    if (state.isBusy || state.frames.length < 2) return;
    const idx = state.frames.findIndex((f) => f.id === state.activeId);
    if (idx < 0) return;
    const nextIdx = Math.max(0, Math.min(state.frames.length - 1, idx + delta));
    if (nextIdx === idx) return;
    const nextFrame = state.frames[nextIdx];

    if (extendSelection) {
      if (state.selectionAnchorId === null) state.selectionAnchorId = state.activeId;
      const aIdx = state.frames.findIndex((f) => f.id === state.selectionAnchorId);
      const lo = Math.min(aIdx >= 0 ? aIdx : idx, nextIdx);
      const hi = Math.max(aIdx >= 0 ? aIdx : idx, nextIdx);
      state.selectedIds = new Set(state.frames.slice(lo, hi + 1).map((f) => f.id));
      selectFrame(nextFrame.id, { keepSelection: true });
    } else {
      selectFrame(nextFrame.id);
    }
  }

  function removeFramesByIds(ids) {
    if (!ids || !ids.length || state.isBusy) return;
    abortPendingPreviewLoad();
    S.flushPendingSliderUndo();
    const removeSet = new Set(ids);
    const oldActiveIdx = state.frames.findIndex((f) => f.id === state.activeId);

    for (let i = 0; i < state.frames.length; i++) {
      const f = state.frames[i];
      if (removeSet.has(f.id)) {
        f.previewPixels = null;
        f.thumbPixels = null;
        f.thumbUrl = null;
        f.file = null;
      }
    }

    state.frames = state.frames.filter((f) => !removeSet.has(f.id));
    state.selectedIds = new Set([...state.selectedIds].filter((id) => !removeSet.has(id)));
    if (removeSet.has(state.uploadedFrameId)) state.uploadedFrameId = null;

    S.recomputeRollStats();

    if (state.frames.length === 0) {
      state.activeId = null;
      state.selectionAnchorId = null;
      state.showingBefore = false;
      state.demoPendingReveal = false;
      state.demoHintVisible = false;
      state.isPickingBase = false;
      state.isPickingNeutral = false;
      state.isCropping = false;
      S.clearHudFeedback();
      S.resetZoom(false);
      state.cropDraft = null;
      state.cropDrag = null;
      state.straightenDraft = 0;
      state.isAdjustingStraighten = false;
      state.sizeSamples.clear();
      state.lastFormatSample.clear();
      state.undoStack.length = 0;
      state.redoStack.length = 0;
      state.renderer?.clearSource?.();
      window.UnmaskRawDecoder?.releaseMemory?.();
      S.drawHistogram(null);
      S.dom.statusPill.textContent = S.readyStatusLabel();
      S.renderFilmstrip();
      S.syncControlsFromRecipe();
      return;
    }

    if (removeSet.has(state.activeId) || !S.getActiveFrame()) {
      const nextIdx = Math.min(Math.max(0, oldActiveIdx), state.frames.length - 1);
      const next = state.frames[nextIdx];
      state.activeId = next.id;
      state.showingBefore = false;
      state.demoPendingReveal = false;
      state.demoHintVisible = false;
      state.isCropping = false;
      state.cropDraft = null;
      state.cropDrag = null;
      state.straightenDraft = 0;
      state.isAdjustingStraighten = false;
      if (state.selectedIds.size === 0) state.selectedIds.add(next.id);
      state.selectionAnchorId = next.id;
    }

    S.renderFilmstrip();
    if (state.useRollAnalysis) S.refreshAllThumbnails();
    S.syncControlsFromRecipe();
    ensureFramePreviewLoaded(S.getActiveFrame());
  }

  function clearAllFrames() {
    if (state.isBusy) return;
    state.showingBefore = false;
    state.demoPendingReveal = false;
    state.demoHintVisible = false;
    state.isPickingBase = false;
    state.isPickingNeutral = false;
    state.isCropping = false;
    state.cropDraft = null;
    state.cropDrag = null;
    state.straightenDraft = 0;
    state.isAdjustingStraighten = false;
    S.clearHudFeedback();
    S.resetZoom(false);
    if (state.frames.length > 0) {
      removeFramesByIds(state.frames.map((f) => f.id));
    } else {
      state.renderer?.clearSource?.();
      window.UnmaskRawDecoder?.releaseMemory?.();
    }
  }

  function applySharedSettings(src, frame) {
    for (const k of consts.COPYABLE_ADJUSTMENT_KEYS) {
      frame.recipe[k] = src[k];
    }
    // Match macOS Sync Roll parity: only overwrite custom film base when source has one
    if (src.hasCustomFilmBase) {
      const baseChanged =
        !frame.recipe.hasCustomFilmBase ||
        Math.abs(frame.recipe.customFilmBaseR - src.customFilmBaseR) > 1e-5 ||
        Math.abs(frame.recipe.customFilmBaseG - src.customFilmBaseG) > 1e-5 ||
        Math.abs(frame.recipe.customFilmBaseB - src.customFilmBaseB) > 1e-5;
      frame.recipe.hasCustomFilmBase = true;
      frame.recipe.customFilmBaseR = src.customFilmBaseR;
      frame.recipe.customFilmBaseG = src.customFilmBaseG;
      frame.recipe.customFilmBaseB = src.customFilmBaseB;
      if (baseChanged) {
        S.recomputeFrameStatsForRecipe(frame);
      }
    }
    // Copy linearInput ONLY onto toggleable TIFF frames (never RAW/DNG/JPEG/auto-linearized ICC)
    if (typeof src.linearInput === "boolean" && frame.isTIFFSource && !frame.autoLinearized) {
      if (Boolean(frame.recipe.linearInput) !== src.linearInput) {
        frame.recipe.linearInput = src.linearInput;
        S.recomputeFrameStatsForRecipe(frame);
      }
    }
  }

  function copySettings() {
    if (state.isBusy) return;
    const active = S.getActiveFrame();
    if (!active) return;
    const copied = {};
    for (const k of consts.COPYABLE_KEYS) {
      copied[k] = active.recipe[k];
    }
    copied.linearInput = active.isTIFFSource && !active.autoLinearized
      ? Boolean(active.recipe.linearInput)
      : null;
    state.copiedSettings = copied;
    S.updateRollBarUI();
    S.announce(`Copied settings from ${active.title}.`);
    const orig = S.dom.btnCopySettings.textContent;
    S.dom.btnCopySettings.textContent = "Copied";
    setTimeout(() => { S.dom.btnCopySettings.textContent = orig; }, 1100);
  }

  function pasteSettings() {
    if (state.isBusy || !state.copiedSettings) return;
    const targets = S.getSelectedFramesInOrder();
    if (!targets.length) return;
    S.applyRecipeMutation(targets, (frame) => {
      applySharedSettings(state.copiedSettings, frame);
    });
    S.announce(`Pasted settings to ${targets.length} frame${targets.length > 1 ? "s" : ""}.`);
  }

  function syncSettings() {
    if (state.isBusy) return;
    const active = S.getActiveFrame();
    if (!active || state.frames.length < 2) return;
    const targets = state.selectedIds.size > 1 ? S.getSelectedFramesInOrder() : state.frames;
    const src = {};
    for (const k of consts.COPYABLE_KEYS) {
      src[k] = active.recipe[k];
    }
    src.linearInput = active.isTIFFSource && !active.autoLinearized
      ? Boolean(active.recipe.linearInput)
      : null;
    S.applyRecipeMutation(targets, (frame) => {
      if (frame.id === active.id) return;
      applySharedSettings(src, frame);
    });
    S.announce(`Synced settings from ${active.title} to ${targets.length} frames.`);
    S.dom.btnSyncRoll.textContent = "Synced ✓";
    setTimeout(() => { S.updateRollBarUI(); }, 1100);
  }

  function rotateActiveFrame(deltaTurns) {
    const frame = S.getActiveFrame();
    if (!frame || state.isBusy) return;
    if (state.isCropping) S.cancelCropMode();
    S.applyRecipeMutation(frame, (f) => {
      // Pipeline applies rotation then display-horizontal flip (R*F = F*R^-1)
      const effectiveDelta = f.recipe.flipHorizontal ? -deltaTurns : deltaTurns;
      f.recipe.rotationQuarterTurns = (((f.recipe.rotationQuarterTurns + effectiveDelta) % 4) + 4) % 4;
      if (f.recipe.crop) {
        f.recipe.crop = S.transformCropForRotate(f.recipe.crop, deltaTurns);
      }
    });
  }

  function flipActiveFrameHorizontal() {
    const frame = S.getActiveFrame();
    if (!frame || state.isBusy) return;
    if (state.isCropping) S.cancelCropMode();
    S.applyRecipeMutation(frame, (f) => {
      f.recipe.flipHorizontal = !f.recipe.flipHorizontal;
      if (f.recipe.crop) {
        f.recipe.crop = S.transformCropForFlipH(f.recipe.crop);
      }
      if (Math.abs(f.recipe.straightenDegrees || 0) > 1e-4) {
        f.recipe.straightenDegrees = -f.recipe.straightenDegrees;
      }
    });
  }

  // ---------- Sample & Multi-File / Folder Import ----------
  function createFrameFromDecoded(decoded, { title, fileName, file, isSample, isRaw }) {
    const nativeW = decoded.nativeWidth || decoded.width;
    const nativeH = decoded.nativeHeight || decoded.height;

    const prev = C.downsampleFloatRGBA(decoded.pixels, decoded.width, decoded.height, consts.PREVIEW_MAX_DIM);
    const thumb = C.downsampleFloatRGBA(prev.pixels, prev.width, prev.height, consts.THUMB_MAX_DIM);
    const stats = C.analyzeFrame(prev.pixels, prev.width, prev.height);

    const isTiff = !isSample && !isRaw && S.isTiffFileName(fileName || title);
    const autoLinearized = Boolean(decoded && decoded.autoLinearized);

    return {
      id: runtime.nextFrameId++,
      title,
      fileName: fileName || title,
      file: file || null,
      isSample: Boolean(isSample),
      isRaw: Boolean(isRaw),
      isTIFFSource: isTiff,
      autoLinearized,
      autoStatsLinearInput: false,
      nativeWidth: nativeW,
      nativeHeight: nativeH,
      rawMeta: decoded.metadata || null,
      autoFrameStats: stats,
      frameStats: stats,
      statsDirty: false,
      recipe: C.defaultRecipe(),
      thumbPixels: thumb.pixels,
      thumbWidth: thumb.width,
      thumbHeight: thumb.height,
      thumbUrl: null,
      previewPixels: prev.pixels,
      previewWidth: prev.width,
      previewHeight: prev.height,
      lastUsedAt: ++runtime.lruClock,
    };
  }

  async function loadSampleNegative() {
    if (state.isBusy) return;
    S.hideNotice();
    const existingSample = state.frames.find((f) => f.isSample);
    if (existingSample) {
      selectFrame(existingSample.id);
      if (S.dom.studioShell && typeof S.dom.studioShell.scrollIntoView === "function") {
        const sr = S.dom.studioShell.getBoundingClientRect();
        if (sr.bottom > window.innerHeight || sr.top < 56) {
          const reduced = window.matchMedia && window.matchMedia("(prefers-reduced-motion: reduce)").matches;
          S.dom.studioShell.scrollIntoView({ behavior: reduced ? "auto" : "smooth", block: "nearest" });
        }
      }
      S.announce("Focused sample negative.");
      return;
    }
    S.dom.statusPill.textContent = "Loading sample negative…";
    try {
      let decoded;
      try {
        const res = await fetch(consts.SAMPLE_URL);
        if (!res.ok) throw new Error(`HTTP ${res.status}`);
        const blob = await res.blob();
        state.sampleBlob = blob;
        decoded = await C.decodeViaBrowserImage(blob);
      } catch {
        decoded = await C.decodeViaBrowserImage(consts.SAMPLE_URL);
      }

      const hasUserFrames = state.frames.some((f) => !f.isSample);
      if (!hasUserFrames) {
        clearAllFrames();
      }
      const frame = createFrameFromDecoded(decoded, {
        title: consts.SAMPLE_TITLE,
        fileName: consts.SAMPLE_FILENAME,
        file: null,
        isSample: true,
        isRaw: false,
      });
      state.frames.push(frame);
      S.recomputeRollStats();
      S.renderThumbnailForFrame(frame);
      selectFrame(frame.id);

      state.showingBefore = true;
      state.demoPendingReveal = true;
      state.demoHintVisible = false;
      S.syncControlsFromRecipe();
      S.scheduleRender();

      if (S.dom.studioShell && typeof S.dom.studioShell.scrollIntoView === "function") {
        const sr = S.dom.studioShell.getBoundingClientRect();
        if (sr.bottom > window.innerHeight || sr.top < 56) {
          const reduced = window.matchMedia && window.matchMedia("(prefers-reduced-motion: reduce)").matches;
          S.dom.studioShell.scrollIntoView({ behavior: reduced ? "auto" : "smooth", block: "nearest" });
        }
      }

      if (hasUserFrames) {
        S.announce("Sample negative added to your roll. Click Convert to Positive to see it.");
      } else {
        S.announce("Sample negative loaded. Click Convert to Positive to see it.");
      }
    } catch {
      S.showNotice(`<strong>Couldn’t load the sample negative.</strong> You can still drop in any RAW, TIFF, JPEG, PNG, or WebP file.`);
      S.dom.statusPill.textContent = S.readyStatusLabel();
    }
  }

  async function importFiles(rawFiles) {
    if (state.isBusy) return;
    const files = Array.from(rawFiles || []).filter(S.isSupportedFile);
    if (!files.length) {
      S.showNotice(
        `<strong>No film scans found.</strong> Unmask opens camera RAW (NEF, CR3, ARW, DNG and more), TIFF, JPEG, PNG, and WebP files.`,
        { allowSample: true }
      );
      return;
    }

    // Natural sort so multi-file/folder drops preserve DSC_0001..DSC_0036 order
    files.sort((a, b) => a.name.localeCompare(b.name, undefined, { numeric: true, sensitivity: "base" }));

    S.hideNotice();
    abortPendingPreviewLoad();
    S.flushPendingSliderUndo();

    if (state.frames.length === 1 && state.frames[0].isSample) {
      clearAllFrames();
    }

    const ac = new AbortController();
    state.isBusy = true;
    state.activeAbort = ac;
    S.setControlsEnabled(state.frames.length > 0);

    let firstAddedId = null;
    let importedCount = 0;
    const failedNames = [];
    let lastErrorMessage = "";

    try {
      for (let i = 0; i < files.length; i++) {
        if (ac.signal.aborted) break;
        const file = files[i];
        const isRaw = S.isRawFileName(file);
        const countStr = files.length > 1 ? `${i + 1} / ${files.length}` : "";

        if (isRaw && R && typeof R.isEngineLoaded === "function" && !R.isEngineLoaded()) {
          S.showProgress("Loading RAW support…", null, countStr);
          S.dom.statusPill.textContent = "Loading RAW support…";
        } else {
          S.showProgress(`Opening ${file.name}…`, i / files.length, countStr);
          S.dom.statusPill.textContent = `Opening ${file.name}…`;
        }

        try {
          const decoded = await S.decodeSourceFile(file, {
            halfSize: true,
            maxDim: consts.PREVIEW_MAX_DIM,
            signal: ac.signal,
            onProgress: (stage, message) => {
              if (ac.signal.aborted) return;
              if (stage === "loading-wasm") {
                S.showProgress(message || "Loading RAW engine (first time only)…", null, countStr);
              } else if (stage === "decoding") {
                S.showProgress(message || `Decoding ${file.name}…`, i / files.length, countStr);
              }
            },
          });

          if (ac.signal.aborted) break;

          const stem = file.name.replace(/\.[^.]+$/, "") || "negative";
          const frame = createFrameFromDecoded(decoded, {
            title: stem,
            fileName: file.name,
            file,
            isSample: false,
            isRaw,
          });
          decoded.pixels = null;

          state.frames.push(frame);
          importedCount += 1;

          S.recomputeRollStats();
          S.renderThumbnailForFrame(frame);

          if (firstAddedId === null) {
            firstAddedId = frame.id;
            state.activeId = frame.id;
            state.showingBefore = false;
            state.selectedIds = new Set([frame.id]);
            state.selectionAnchorId = frame.id;
            state.renderer.uploadSource(frame.previewPixels, frame.previewWidth, frame.previewHeight);
            state.uploadedFrameId = frame.id;
            S.enforcePreviewBudget(frame.id);
            S.renderFilmstrip();
            S.syncControlsFromRecipe();
            S.scheduleRender();
          } else {
            S.enforcePreviewBudget(state.activeId);
            S.renderFilmstrip();
            S.updateRollBarUI();
            S.updateExportUI();
          }

          S.showProgress(`Imported ${file.name}`, (i + 1) / files.length, countStr);
          await new Promise((r) => setTimeout(r, 0));
        } catch (err) {
          if (err && err.name === "AbortError") break;
          failedNames.push(file.name);
          if (err && err.message) lastErrorMessage = String(err.message);
        }
      }
    } finally {
      window.UnmaskRawDecoder?.releaseMemory?.();
      state.isBusy = false;
      state.activeAbort = null;
      S.hideProgress();
      S.recomputeRollStats();
      if (state.useRollAnalysis && importedCount > 0) {
        S.refreshAllThumbnails();
      }
      S.renderFilmstrip();
      S.syncControlsFromRecipe();
      S.scheduleRender();
    }

    if (failedNames.length > 0) {
      const sample = failedNames.slice(0, 3).map(S.escapeHtml).join(", ");
      const more = failedNames.length > 3 ? ` (+${failedNames.length - 3} more)` : "";
      const hasRawFailure = failedNames.some((n) => S.isRawFileName(n));
      const detail =
        failedNames.length === 1 && /compressed DNG variant/i.test(lastErrorMessage)
          ? S.escapeHtml(lastErrorMessage)
          : "Unmask opens camera RAW (NEF, CR3, ARW, DNG and more), TIFF, JPEG, PNG, and WebP.";
      S.showNotice(
        `<strong>Couldn’t open ${failedNames.length} file${failedNames.length > 1 ? "s" : ""}</strong> (${sample}${more}). ${detail}`,
        { suggestMac: hasRawFailure }
      );
    }
  }

  async function extractDroppedFiles(dataTransfer) {
    if (!dataTransfer) return [];
    const items = dataTransfer.items ? Array.from(dataTransfer.items) : [];
    const entries = items
      .map((item) => (typeof item.webkitGetAsEntry === "function" ? item.webkitGetAsEntry() : null))
      .filter(Boolean);

    if (!entries.length) {
      return Array.from(dataTransfer.files || []);
    }

    const collected = [];
    async function walkEntry(entry) {
      if (!entry) return;
      if (entry.isFile) {
        await new Promise((resolve) => {
          entry.file(
            (f) => { collected.push(f); resolve(); },
            () => resolve()
          );
        });
      } else if (entry.isDirectory) {
        const reader = entry.createReader();
        while (true) {
          const batch = await new Promise((resolve) => {
            reader.readEntries((list) => resolve(list || []), () => resolve([]));
          });
          if (!batch.length) break;
          for (let i = 0; i < batch.length; i++) {
            await walkEntry(batch[i]);
          }
        }
      }
    }

    for (let i = 0; i < entries.length; i++) {
      await walkEntry(entries[i]);
    }
    return collected;
  }

  Object.assign(S, {
    abortPendingPreviewLoad,
    ensureFramePreviewLoaded,
    selectFrame,
    handleFilmstripClick,
    navigateFrame,
    removeFramesByIds,
    clearAllFrames,
    applySharedSettings,
    copySettings,
    pasteSettings,
    syncSettings,
    rotateActiveFrame,
    flipActiveFrameHorizontal,
    loadSampleNegative,
    importFiles,
  });

  // ---------- Bootstrap & Event Wiring ----------
  const dom = S.initDom();
  const $ = S.$;
  S.initRenderer();
  S.initTheme();
  S.wireViewportInteractions();

  $("btnOpenFile").addEventListener("click", () => dom.fileInput.click());
  $("btnEmptyOpen").addEventListener("click", () => dom.fileInput.click());
  $("btnTrySample").addEventListener("click", loadSampleNegative);
  $("btnEmptySample").addEventListener("click", loadSampleNegative);
  $("btnNoticeSample").addEventListener("click", loadSampleNegative);
  $("btnDismissNotice").addEventListener("click", S.hideNotice);

  dom.btnCancelTask.addEventListener("click", () => {
    if (state.activeAbort) {
      state.activeAbort.abort();
      S.showProgress("Cancelling…", null, "");
    }
  });

  dom.fileInput.addEventListener("change", (e) => {
    const files = e.target.files ? Array.from(e.target.files) : [];
    dom.fileInput.value = "";
    if (files.length) importFiles(files);
  });

  const dropZone = document.querySelector(".studio-frame") || dom.stageCol;
  ["dragenter", "dragover"].forEach((ev) => {
    dropZone.addEventListener(ev, (e) => {
      e.preventDefault();
      e.stopPropagation();
      dom.stageCol.classList.add("drag-over");
    });
  });
  ["dragleave", "drop"].forEach((ev) => {
    dropZone.addEventListener(ev, (e) => {
      e.preventDefault();
      e.stopPropagation();
      if (ev === "drop" || !dropZone.contains(e.relatedTarget)) {
        dom.stageCol.classList.remove("drag-over");
      }
    });
  });
  dropZone.addEventListener("drop", async (e) => {
    const files = await extractDroppedFiles(e.dataTransfer);
    if (files.length) importFiles(files);
  });

  dom.btnUndo.addEventListener("click", () => S.performUndoRedo(false));
  dom.btnRedo.addEventListener("click", () => S.performUndoRedo(true));
  dom.btnFlipH.addEventListener("click", flipActiveFrameHorizontal);
  if (dom.btnRotateCCW) {
    dom.btnRotateCCW.addEventListener("click", () => rotateActiveFrame(-1));
  }
  dom.btnRotate.addEventListener("click", () => rotateActiveFrame(1));

  dom.btnResetBase.addEventListener("click", () => {
    const frame = S.getActiveFrame();
    if (!frame || state.isBusy) return;
    state.isPickingBase = false;
    state.isPickingNeutral = false;
    S.hideNotice();
    S.applyRecipeMutation(frame, (f) => {
      f.recipe.hasCustomFilmBase = false;
      S.recomputeFrameStatsForRecipe(f);
    });
  });

  if (dom.chkLinearInput) {
    dom.chkLinearInput.addEventListener("change", () => {
      const frame = S.getActiveFrame();
      if (!frame || state.isBusy || !frame.isTIFFSource || frame.autoLinearized) return;
      const nextLinear = Boolean(dom.chkLinearInput.checked);
      S.applyRecipeMutation(frame, (f) => {
        f.recipe.linearInput = nextLinear;
        S.recomputeFrameStatsForRecipe(f);
      });
      S.announce(nextLinear ? "Linear gamma 1.0 TIFF input enabled." : "Standard sRGB TIFF input enabled.");
    });
  }

  dom.btnReset.addEventListener("click", () => {
    const frame = S.getActiveFrame();
    if (!frame || state.isBusy) return;
    state.isPickingBase = false;
    state.isPickingNeutral = false;
    const defaults = C.defaultRecipe();
    S.applyRecipeMutation(frame, (f) => {
      for (const s of consts.SLIDERS) {
        f.recipe[s.key] = defaults[s.key];
      }
    });
  });

  dom.btnRollAnalysis.addEventListener("click", () => {
    if (state.frames.length < 2 || state.isBusy) return;
    state.useRollAnalysis = !state.useRollAnalysis;
    if (state.useRollAnalysis) {
      state.rollTipDismissed = true;
      S.persistRollTipDismissed();
    }
    S.recomputeRollStats();
    S.syncControlsFromRecipe();
    S.scheduleRender();
    S.refreshAllThumbnails();
  });

  if (dom.btnDismissRollTip) {
    dom.btnDismissRollTip.addEventListener("click", () => {
      state.rollTipDismissed = true;
      S.persistRollTipDismissed();
      S.updateRollBarUI();
    });
  }

  dom.btnCopySettings.addEventListener("click", copySettings);
  dom.btnPasteSettings.addEventListener("click", pasteSettings);
  dom.btnSyncRoll.addEventListener("click", syncSettings);
  dom.btnRemoveFrame.addEventListener("click", () => removeFramesByIds(Array.from(state.selectedIds)));
  dom.btnClearRoll.addEventListener("click", clearAllFrames);

  document.querySelectorAll(".mode-seg-btn").forEach((btn) => {
    btn.addEventListener("click", () => {
      const frame = S.getActiveFrame();
      if (!frame || state.isBusy) return;
      const mode = Number(btn.dataset.mode);
      if (mode === 2 && state.isPickingNeutral) {
        state.isPickingNeutral = false;
      }
      S.applyRecipeMutation(frame, (f) => { f.recipe.conversionModel = mode; });
    });
  });

  // Tone / Colour tabs inside collapsible Fine-tune drawer (roving tabindex + arrow keys)
  const tuneTabs = Array.from(document.querySelectorAll(".tune-tab"));
  const tabTone = $("tabTone");
  const tabColour = $("tabColour");
  function activateTuneTab(target, shouldFocus = false) {
    tuneTabs.forEach((t) => {
      const active = t.dataset.tab === target;
      t.classList.toggle("is-active", active);
      t.setAttribute("aria-selected", String(active));
      t.setAttribute("tabindex", active ? "0" : "-1");
      if (active && shouldFocus) t.focus();
    });
    if (tabTone) tabTone.hidden = target !== "tone";
    if (tabColour) tabColour.hidden = target !== "colour";
  }
  tuneTabs.forEach((tab, idx) => {
    tab.addEventListener("click", () => activateTuneTab(tab.dataset.tab, false));
    tab.addEventListener("keydown", (e) => {
      if (e.key === "ArrowRight" || e.key === "ArrowLeft") {
        e.preventDefault();
        const dir = e.key === "ArrowRight" ? 1 : -1;
        const nextTab = tuneTabs[(idx + dir + tuneTabs.length) % tuneTabs.length];
        activateTuneTab(nextTab.dataset.tab, true);
      } else if (e.key === "Home") {
        e.preventDefault();
        activateTuneTab(tuneTabs[0].dataset.tab, true);
      } else if (e.key === "End") {
        e.preventDefault();
        activateTuneTab(tuneTabs[tuneTabs.length - 1].dataset.tab, true);
      }
    });
  });

  // Real-time coalesced sliders + double-click to reset
  for (const s of consts.SLIDERS) {
    const input = $(s.id);
    const meta = input.previousElementSibling;

    const beginSliderSession = () => {
      const frame = S.getActiveFrame();
      if (!frame) return;
      if (!runtime.sliderUndoSession || runtime.sliderUndoSession.frameId !== frame.id) {
        S.flushPendingSliderUndo();
        runtime.sliderUndoSession = { frameId: frame.id, before: S.cloneRecipe(frame.recipe) };
      }
    };

    input.addEventListener("pointerdown", beginSliderSession);
    input.addEventListener("input", () => {
      const frame = S.getActiveFrame();
      if (!frame || state.isBusy) return;
      beginSliderSession();
      state.showingBefore = false;
      state.demoPendingReveal = false;
      state.demoHintVisible = false;
      frame.recipe[s.key] = parseFloat(input.value);
      S.syncControlsFromRecipe();
      S.scheduleRender();
      S.scheduleActiveThumbRefresh();
      clearTimeout(runtime.sliderUndoCommitTimer);
      runtime.sliderUndoCommitTimer = setTimeout(S.flushPendingSliderUndo, 450);
    });
    input.addEventListener("change", S.flushPendingSliderUndo);

    const resetSlider = () => {
      const frame = S.getActiveFrame();
      if (!frame || state.isBusy) return;
      S.applyRecipeMutation(frame, (f) => { f.recipe[s.key] = s.def; });
    };
    input.addEventListener("dblclick", resetSlider);
    if (meta) meta.addEventListener("dblclick", resetSlider);
  }

  // Export format & sliders
  document.querySelectorAll(".fmt-seg-btn").forEach((btn) => {
    btn.addEventListener("click", () => {
      if (state.isBusy) return;
      state.exportFormat = btn.dataset.fmt;
      S.updateExportUI();
      S.scheduleExportSizeSample();
    });
  });

  $("slQuality").addEventListener("input", (e) => {
    if (state.isBusy) return;
    state.exportQuality = parseInt(e.target.value, 10);
    $("slQualityVal").textContent = `${state.exportQuality}%`;
    S.updateExportUI();
    S.scheduleExportSizeSample();
  });

  $("slScale").addEventListener("input", (e) => {
    if (state.isBusy) return;
    state.exportScale = parseInt(e.target.value, 10);
    $("slScaleVal").textContent = `${state.exportScale}%`;
    S.updateExportUI();
  });

  dom.exportBtn.addEventListener("click", S.exportSingleFrame);
  dom.btnBatchFolder.addEventListener("click", () => S.exportBatch({ toFolder: true }));
  dom.btnBatchZip.addEventListener("click", () => S.exportBatch({ toFolder: false }));

  // Film Metadata & Naming persistence
  function syncMetadataInputs() {
    if (dom.metaEmbed) dom.metaEmbed.checked = state.metadata.embed !== false;
    dom.metaStock.value = state.metadata.filmStock || "";
    dom.metaIso.value = state.metadata.iso || "";
    dom.metaCamera.value = state.metadata.camera || "";
    dom.metaLens.value = state.metadata.lens || "";
    dom.metaNotes.value = state.metadata.notes || "";
    dom.metaTemplate.value = state.metadata.template || "{name}_Unmask";
    S.updateMetadataBadge();
  }

  if (dom.metaEmbed) {
    dom.metaEmbed.addEventListener("change", () => {
      state.metadata.embed = Boolean(dom.metaEmbed.checked);
      S.persistMetadata();
      S.updateMetadataBadge();
      S.updateExportUI();
    });
  }

  const metaBindings = [
    [dom.metaStock, "filmStock"],
    [dom.metaIso, "iso"],
    [dom.metaCamera, "camera"],
    [dom.metaLens, "lens"],
    [dom.metaNotes, "notes"],
    [dom.metaTemplate, "template"],
  ];
  for (const [el, key] of metaBindings) {
    if (!el) continue;
    el.addEventListener("input", () => {
      state.metadata[key] = el.value;
      S.persistMetadata();
      S.updateMetadataBadge();
      S.updateExportUI();
    });
  }

  dom.btnClearMeta.addEventListener("click", () => {
    state.metadata = {
      embed: state.metadata.embed !== false,
      filmStock: "",
      iso: "",
      camera: "",
      lens: "",
      notes: "",
      template: "{name}_Unmask",
    };
    S.persistMetadata();
    syncMetadataInputs();
    S.updateExportUI();
  });

  // Copy Gatekeeper command button
  const copyBtn = $("copyGatekeeperBtn");
  if (copyBtn) {
    let timer = null;
    copyBtn.addEventListener("click", async () => {
      const text = copyBtn.getAttribute("data-copy") || "";
      const label = copyBtn.querySelector(".copy-label");
      const markCopied = () => {
        copyBtn.setAttribute("data-copied", "true");
        if (label) label.textContent = "Copied";
        S.announce(`Copied ${text} to clipboard.`);
        clearTimeout(timer);
        timer = setTimeout(() => {
          copyBtn.removeAttribute("data-copied");
          if (label) label.textContent = "Copy";
          S.announce("");
        }, 1800);
      };
      try {
        await navigator.clipboard.writeText(text);
        markCopied();
      } catch {
        const ta = document.createElement("textarea");
        ta.value = text;
        ta.setAttribute("readonly", "");
        ta.className = "sr-only";
        document.body.appendChild(ta);
        ta.select();
        try { document.execCommand("copy"); } catch { /* no-op */ }
        document.body.removeChild(ta);
        markCopied();
      }
    });
  }

  // Keyboard shortcuts (strictly guarded against text inputs, sliders, tabs, links & summaries)
  window.addEventListener("keydown", (e) => {
    if (S.isTextInputElement(e.target)) return;
    const mod = e.metaKey || e.ctrlKey;
    const key = e.key.toLowerCase();
    const target = e.target instanceof Element ? e.target : null;
    const inFilmstrip = !!(target && dom.filmstripStrip && dom.filmstripStrip.contains(target));
    const isInteractiveControl = !!(
      target &&
      target.closest('input, textarea, select, [contenteditable="true"], [role="tab"], a, summary')
    );
    const isInteractiveOrButton = !!(
      target &&
      target.closest('input, textarea, select, [contenteditable="true"], [role="tab"], button, a, summary')
    );

    if (e.key === "\\" && S.getActiveFrame() && !mod && !e.altKey) {
      e.preventDefault();
      S.toggleBeforeAfter();
    } else if (e.key === "Escape" && state.isCropping) {
      e.preventDefault();
      S.cancelCropMode();
    } else if (e.key === "Enter" && state.isCropping && (!isInteractiveOrButton || target === dom.slStraighten)) {
      e.preventDefault();
      const frame = S.getActiveFrame();
      if (frame) S.applyCropToTargets(frame);
    } else if (key === "c" && !mod && !e.altKey && !e.shiftKey && S.getActiveFrame() && !state.isBusy && !isInteractiveControl) {
      e.preventDefault();
      if (state.isCropping) S.cancelCropMode();
      else S.enterCropMode();
    } else if (key === "h" && !mod && !e.altKey && !e.shiftKey && S.getActiveFrame() && !state.isBusy && !isInteractiveControl) {
      e.preventDefault();
      flipActiveFrameHorizontal();
    } else if (key === "z" && !mod && !e.altKey && !e.shiftKey && S.getActiveFrame() && !state.isBusy && !state.isCropping && !isInteractiveControl) {
      e.preventDefault();
      S.cycleZoom();
    } else if (e.key === "0" && !mod && !e.altKey && !e.shiftKey && S.getActiveFrame() && !state.isBusy && !state.isCropping && !isInteractiveControl) {
      if (state.zoomLevel !== 0) {
        e.preventDefault();
        S.resetZoom(true);
        S.announce("Zoom reset to Fit.");
      }
    } else if (key === "w" && !mod && !e.altKey && !e.shiftKey && S.getActiveFrame() && !state.isBusy && !isInteractiveControl) {
      const activeFrame = S.getActiveFrame();
      if (activeFrame && activeFrame.recipe.conversionModel !== 2) {
        e.preventDefault();
        S.togglePickNeutral();
      }
    } else if (key === "f" && !mod && !e.altKey && !e.shiftKey && !isInteractiveControl) {
      e.preventDefault();
      S.toggleFullscreen();
    } else if (e.key === "Escape" && state.isPickingBase) {
      state.isPickingBase = false;
      S.syncControlsFromRecipe();
    } else if (e.key === "Escape" && state.isPickingNeutral) {
      state.isPickingNeutral = false;
      S.syncControlsFromRecipe();
    } else if (e.key === "Escape" && (state.isFullscreen || S.isNativeFullscreen())) {
      e.preventDefault();
      S.exitFullscreen();
    } else if (
      (e.key === "ArrowLeft" || e.key === "ArrowRight") &&
      !mod &&
      !e.altKey &&
      !state.isBusy &&
      !state.isCropping &&
      state.frames.length >= 2 &&
      (inFilmstrip || !isInteractiveOrButton)
    ) {
      e.preventDefault();
      navigateFrame(e.key === "ArrowRight" ? 1 : -1, e.shiftKey);
    } else if (mod && !e.shiftKey && !e.altKey && e.key === "[" && S.getActiveFrame() && !state.isBusy) {
      e.preventDefault();
      rotateActiveFrame(-1);
    } else if (mod && !e.shiftKey && !e.altKey && e.key === "]" && S.getActiveFrame() && !state.isBusy) {
      e.preventDefault();
      rotateActiveFrame(1);
    } else if (mod && !e.altKey && key === "e" && S.getActiveFrame() && !state.isBusy) {
      e.preventDefault();
      if (e.shiftKey && state.frames.length >= 2) {
        S.exportBatch({ toFolder: consts.supportsDirPicker });
      } else {
        S.exportSingleFrame();
      }
    } else if (mod && key === "z" && !e.altKey && !state.isBusy) {
      e.preventDefault();
      S.performUndoRedo(e.shiftKey);
    } else if (e.ctrlKey && !e.metaKey && key === "y" && !state.isBusy) {
      e.preventDefault();
      S.performUndoRedo(true);
    } else if (mod && e.shiftKey && key === "c" && S.getActiveFrame() && !state.isBusy) {
      e.preventDefault();
      copySettings();
    } else if (mod && e.shiftKey && key === "v" && state.copiedSettings && !state.isBusy) {
      e.preventDefault();
      pasteSettings();
    } else if (mod && e.shiftKey && key === "s" && state.frames.length >= 2 && !state.isBusy) {
      e.preventDefault();
      syncSettings();
    } else if (mod && e.altKey && key === "a" && state.frames.length >= 2 && !state.isBusy) {
      e.preventDefault();
      state.selectedIds = new Set(state.frames.map((f) => f.id));
      S.renderFilmstrip();
      S.updateRollBarUI();
      S.updateExportUI();
    } else if (mod && e.key === "Backspace" && state.selectedIds.size > 0 && !state.isBusy) {
      e.preventDefault();
      removeFramesByIds(Array.from(state.selectedIds));
    }
  });

  // Quiet Service Worker registration for offline PWA support
  if (
    "serviceWorker" in navigator &&
    (window.location.protocol === "https:" ||
      window.location.hostname === "localhost" ||
      window.location.hostname === "127.0.0.1")
  ) {
    window.addEventListener("load", () => {
      navigator.serviceWorker.register("./sw.js", { updateViaCache: "none" }).then(() => {
        if (navigator.connection && navigator.connection.saveData) return;
        return navigator.serviceWorker.ready.then((reg) => {
          const scheduleIdle = typeof window.requestIdleCallback === "function"
            ? (fn) => window.requestIdleCallback(fn, { timeout: 2500 })
            : (fn) => setTimeout(fn, 1500);
          scheduleIdle(() => {
            const sw = (reg && reg.active) || navigator.serviceWorker.controller;
            if (sw) {
              try { sw.postMessage({ type: "WARM_OFFLINE" }); } catch { /* ignore */ }
            }
          });
        });
      }).catch(() => {});
    });
  }

  // Initial state
  syncMetadataInputs();
  dom.statusPill.textContent = S.readyStatusLabel();
  S.drawHistogram(null);
  S.syncControlsFromRecipe();
})();
