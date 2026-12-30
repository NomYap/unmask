/* Unmask v0.2 Web Studio Controller
   100% client-side WebGL2 + lazy-loaded RAW WASM — zero uploads.
   Integrates window.UnmaskConverter, window.UnmaskRawDecoder, and window.UnmaskEncoders. */

(function () {
  "use strict";

  const C = window.UnmaskConverter;
  const R = window.UnmaskRawDecoder || null;
  const E = window.UnmaskEncoders || null;

  const PREVIEW_MAX_DIM = 1800;
  const THUMB_MAX_DIM = 240;
  const MAX_RESIDENT_PREVIEWS = 3;
  const MAX_UNDO_HISTORY = 60;
  const META_STORAGE_KEY = "unmask.web.metadata.v1";

  const FALLBACK_RAW_EXTENSIONS = new Set([
    "nef", "nrw", "cr2", "cr3", "arw", "dng", "raf", "orf",
    "rw2", "pef", "srw", "erf", "3fr", "fff", "iiq", "mos", "rwl", "x3f",
  ]);
  const STANDARD_IMAGE_EXTENSIONS = new Set(["jpg", "jpeg", "png", "webp", "tif", "tiff"]);

  const COPYABLE_KEYS = [
    "conversionModel",
    "refExponent",
    "exposure",
    "contrast",
    "highlights",
    "shadows",
    "blacks",
    "temperature",
    "tint",
    "saturation",
    "sharpness",
    "hasCustomFilmBase",
    "customFilmBaseR",
    "customFilmBaseG",
    "customFilmBaseB",
  ];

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

  const supportsDirPicker = typeof window.showDirectoryPicker === "function";

  let nextFrameId = 1;
  let lruClock = 1;
  let renderScheduled = false;
  let reloadEpoch = 0;
  let sliderUndoSession = null;
  let sliderUndoCommitTimer = null;
  let thumbRefreshTimer = null;

  const state = {
    frames: [],
    activeId: null,
    selectedIds: new Set(),
    selectionAnchorId: null,
    useRollAnalysis: false,
    rollStats: null,
    copiedSettings: null,
    undoStack: [],
    redoStack: [],
    isPickingBase: false,
    exportFormat: "jpeg",
    exportQuality: 98,
    exportScale: 100,
    isBusy: false,
    activeAbort: null,
    uploadedFrameId: null,
    sampleBlob: null,
    metadata: loadPersistedMetadata(),
  };

  // ---------- DOM References ----------
  const $ = (id) => document.getElementById(id);
  const studioShell = $("studioShell") || document.querySelector(".studio-shell");
  const previewCanvas = $("previewCanvas");
  const histCanvas = $("histogramCanvas");
  const stageCol = $("stageCol");
  const emptyState = $("emptyState");
  const rawNotice = $("rawNotice");
  const rawNoticeText = $("rawNoticeText");
  const btnNoticeSample = $("btnNoticeSample");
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
  const metaActiveBadge = $("metaActiveBadge");
  const liveAnnounce = $("liveAnnounce");

  const btnUndo = $("btnUndo");
  const btnRedo = $("btnRedo");
  const btnBeforeAfter = $("btnBeforeAfter");
  const btnFlipH = $("btnFlipH");
  const btnRotate = $("btnRotate");
  const btnPickBase = $("btnPickBase");
  const btnReset = $("btnReset");
  const btnResetBase = $("btnResetBase");

  const rollBar = $("rollBar");
  const btnRollAnalysis = $("btnRollAnalysis");
  const rollAnalysisLabel = $("rollAnalysisLabel");
  const rollSelectionInfo = $("rollSelectionInfo");
  const btnCopySettings = $("btnCopySettings");
  const btnPasteSettings = $("btnPasteSettings");
  const btnSyncRoll = $("btnSyncRoll");
  const btnRemoveFrame = $("btnRemoveFrame");
  const btnClearRoll = $("btnClearRoll");

  const filmstripBar = $("filmstripBar");
  const filmstripStrip = $("filmstripStrip");

  const progressBanner = $("progressBanner");
  const progressLabel = $("progressLabel");
  const progressCount = $("progressCount");
  const progressFill = $("progressFill");
  const btnCancelTask = $("btnCancelTask");

  const batchExportRow = $("batchExportRow");
  const btnBatchFolder = $("btnBatchFolder");
  const btnBatchZip = $("btnBatchZip");

  const metaStock = $("metaStock");
  const metaIso = $("metaIso");
  const metaCamera = $("metaCamera");
  const metaLens = $("metaLens");
  const metaNotes = $("metaNotes");
  const metaTemplate = $("metaTemplate");
  const btnClearMeta = $("btnClearMeta");

  const renderer = new C.UnmaskRenderer(previewCanvas);
  state.renderer = renderer;
  const thumbCanvas = document.createElement("canvas");

  // ---------- Utilities ----------
  function escapeHtml(str) {
    return String(str).replace(/[&<>"']/g, (ch) => ({
      "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;",
    }[ch]));
  }

  function cloneRecipe(recipe) {
    return Object.assign({}, recipe);
  }

  function recipesEqual(a, b) {
    if (!a || !b) return false;
    const keys = Object.keys(a);
    for (let i = 0; i < keys.length; i++) {
      const k = keys[i];
      if (typeof a[k] === "number" && typeof b[k] === "number") {
        if (Math.abs(a[k] - b[k]) > 1e-5) return false;
      } else if (a[k] !== b[k]) {
        return false;
      }
    }
    return true;
  }

  function getFileExtension(name) {
    const idx = String(name || "").lastIndexOf(".");
    return idx >= 0 ? name.slice(idx + 1).toLowerCase() : "";
  }

  function isRawFileName(fileOrName) {
    if (R && typeof R.isRawFile === "function") {
      return R.isRawFile(fileOrName);
    }
    const name = typeof fileOrName === "string" ? fileOrName : (fileOrName && fileOrName.name) || "";
    return FALLBACK_RAW_EXTENSIONS.has(getFileExtension(name));
  }

  function isSupportedFile(file) {
    if (!file || !file.name) return false;
    if (file.name.startsWith(".")) return false;
    const ext = getFileExtension(file.name);
    if (STANDARD_IMAGE_EXTENSIONS.has(ext)) return true;
    if (isRawFileName(file)) return true;
    if (file.type && file.type.startsWith("image/")) return true;
    return false;
  }

  function sanitizeFilenamePart(str) {
    return String(str || "")
      .replace(/[\\/:*?"<>|]+/g, "_")
      .replace(/\s+/g, " ")
      .trim()
      .replace(/^\.+/, "");
  }

  function formatDateStamp() {
    const d = new Date();
    const y = d.getFullYear();
    const m = String(d.getMonth() + 1).padStart(2, "0");
    const day = String(d.getDate()).padStart(2, "0");
    return `${y}-${m}-${day}`;
  }

  function formatExportFilename(frame, index1Based, ext, usedNames) {
    const template = (state.metadata.template || "").trim() || "{name}_Unmask";
    const stem = sanitizeFilenamePart(frame ? frame.title : "film") || "film";
    const stock = sanitizeFilenamePart(state.metadata.filmStock || "").replace(/\s+/g, "_");
    const num = String(Math.max(1, index1Based || 1)).padStart(2, "0");
    const date = formatDateStamp();

    let base = template
      .replace(/\{name\}/gi, stem)
      .replace(/\{n\}/gi, num)
      .replace(/\{stock\}/gi, stock)
      .replace(/\{date\}/gi, date);

    base = sanitizeFilenamePart(base)
      .replace(/[_-]{2,}/g, "_")
      .replace(/^[_-]+|[_-]+$/g, "") || `${stem}_Unmask`;

    let candidate = `${base}.${ext}`;
    if (usedNames) {
      let suffix = 2;
      while (usedNames.has(candidate.toLowerCase())) {
        candidate = `${base}_${suffix}.${ext}`;
        suffix += 1;
      }
      usedNames.add(candidate.toLowerCase());
    }
    return candidate;
  }

  function loadPersistedMetadata() {
    const def = { filmStock: "", iso: "", camera: "", lens: "", notes: "", template: "{name}_Unmask" };
    try {
      const raw = localStorage.getItem(META_STORAGE_KEY);
      if (!raw) return def;
      const parsed = JSON.parse(raw);
      return Object.assign(def, parsed && typeof parsed === "object" ? parsed : {});
    } catch {
      return def;
    }
  }

  function persistMetadata() {
    try {
      localStorage.setItem(META_STORAGE_KEY, JSON.stringify(state.metadata));
    } catch {
      /* ignore storage quota/private mode errors */
    }
  }

  function buildExportMetadata(frame) {
    const rawMeta = (frame && frame.rawMeta) || {};
    const m = state.metadata;
    const camera = (m.camera || "").trim();
    const out = {
      software: "Unmask Web",
      filmStock: (m.filmStock || "").trim() || undefined,
      iso: (m.iso || "").trim() || (rawMeta.iso ? String(rawMeta.iso) : undefined),
      camera: camera || undefined,
      make: !camera && rawMeta.make ? rawMeta.make : undefined,
      model: !camera && rawMeta.model ? rawMeta.model : undefined,
      lens: (m.lens || "").trim() || rawMeta.lens || undefined,
      notes: (m.notes || "").trim() || undefined,
      dateTime: rawMeta.timestamp || undefined,
    };
    return out;
  }

  function announce(msg) {
    if (!liveAnnounce) return;
    liveAnnounce.textContent = msg;
  }

  function showNotice(html, { allowSample = false } = {}) {
    rawNoticeText.innerHTML = html;
    if (btnNoticeSample) {
      btnNoticeSample.hidden = !allowSample || state.frames.length > 0;
    }
    rawNotice.classList.add("visible");
  }

  function hideNotice() {
    rawNotice.classList.remove("visible");
  }

  function showProgress(label, fraction, countText) {
    progressBanner.hidden = false;
    progressLabel.textContent = label || "Working…";
    progressCount.textContent = countText || "";
    if (typeof fraction === "number" && Number.isFinite(fraction)) {
      progressFill.classList.remove("indeterminate");
      progressFill.style.width = `${Math.max(0, Math.min(100, Math.round(fraction * 100)))}%`;
    } else {
      progressFill.classList.add("indeterminate");
      progressFill.style.width = "";
    }
  }

  function hideProgress() {
    progressBanner.hidden = true;
    progressFill.classList.remove("indeterminate");
    progressFill.style.width = "0%";
    progressCount.textContent = "";
  }

  function getActiveFrame() {
    if (state.activeId === null) return null;
    return state.frames.find((f) => f.id === state.activeId) || null;
  }

  function getFrameById(id) {
    return state.frames.find((f) => f.id === id) || null;
  }

  function getSelectedFramesInOrder() {
    return state.frames.filter((f) => state.selectedIds.has(f.id));
  }

  function getBatchExportTargets() {
    const selected = getSelectedFramesInOrder();
    return selected.length > 1 ? selected : state.frames;
  }

  function isTextInputElement(el) {
    if (!el) return false;
    if (el.isContentEditable) return true;
    const tag = el.tagName;
    if (tag === "TEXTAREA" || tag === "SELECT") return true;
    if (tag === "INPUT") {
      const t = (el.type || "").toLowerCase();
      return t !== "range" && t !== "button" && t !== "checkbox" && t !== "radio";
    }
    return false;
  }

  // ---------- Roll Analysis & LRU Memory Budget ----------
  function recomputeRollStats() {
    if (state.frames.length >= 2 && typeof C.analyzeRoll === "function") {
      state.rollStats = C.analyzeRoll(
        state.frames.map((f) => ({ frameStats: f.frameStats, recipe: f.recipe }))
      );
    } else {
      state.rollStats = null;
      if (state.frames.length < 2) {
        state.useRollAnalysis = false;
      }
    }
  }

  function effectiveStatsFor(frame) {
    if (!frame || !frame.frameStats) return null;
    if (
      state.useRollAnalysis &&
      state.rollStats &&
      !frame.recipe.hasCustomFilmBase &&
      typeof C.applyRoll === "function"
    ) {
      return C.applyRoll(state.rollStats, frame.frameStats);
    }
    return frame.frameStats;
  }

  function enforcePreviewBudget(keepId) {
    const resident = state.frames.filter((f) => f.previewPixels !== null);
    if (resident.length <= MAX_RESIDENT_PREVIEWS) return;
    resident.sort((a, b) => a.lastUsedAt - b.lastUsedAt);
    let count = resident.length;
    for (let i = 0; i < resident.length && count > MAX_RESIDENT_PREVIEWS; i++) {
      const f = resident[i];
      if (f.id === keepId || f.id === state.activeId) continue;
      f.previewPixels = null;
      f.previewWidth = 0;
      f.previewHeight = 0;
      count -= 1;
    }
  }

  function renderThumbnailForFrame(frame) {
    if (!frame || !frame.thumbPixels || !frame.thumbWidth || !frame.thumbHeight) return;
    const stats = effectiveStatsFor(frame);
    if (!stats) return;
    const uniforms = C.buildUniforms(frame.recipe, stats);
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
    const imgEl = filmstripStrip.querySelector(`img[data-thumb-id="${frame.id}"]`);
    if (imgEl && frame.thumbUrl) {
      imgEl.src = frame.thumbUrl;
    }
  }

  function scheduleActiveThumbRefresh() {
    if (state.frames.length < 2) return;
    clearTimeout(thumbRefreshTimer);
    thumbRefreshTimer = setTimeout(() => {
      const active = getActiveFrame();
      if (active) renderThumbnailForFrame(active);
    }, 110);
  }

  function refreshAllThumbnails() {
    if (state.frames.length < 2) return;
    for (let i = 0; i < state.frames.length; i++) {
      renderThumbnailForFrame(state.frames[i]);
    }
  }

  // ---------- Undo / Redo ----------
  function flushPendingSliderUndo() {
    if (sliderUndoCommitTimer) {
      clearTimeout(sliderUndoCommitTimer);
      sliderUndoCommitTimer = null;
    }
    if (!sliderUndoSession) return;
    const { frameId, before } = sliderUndoSession;
    sliderUndoSession = null;
    const frame = getFrameById(frameId);
    if (!frame) return;
    if (!recipesEqual(before, frame.recipe)) {
      pushUndoEntry([{ id: frameId, before, after: cloneRecipe(frame.recipe) }]);
    }
  }

  function pushUndoEntry(changes) {
    if (!changes || !changes.length) return;
    state.undoStack.push({ changes });
    if (state.undoStack.length > MAX_UNDO_HISTORY) {
      state.undoStack.shift();
    }
    state.redoStack.length = 0;
    updateUndoRedoButtons();
  }

  function applyRecipeMutation(targetFrames, mutator) {
    flushPendingSliderUndo();
    const list = Array.isArray(targetFrames) ? targetFrames : [targetFrames];
    const changes = [];
    for (let i = 0; i < list.length; i++) {
      const f = list[i];
      if (!f) continue;
      const before = cloneRecipe(f.recipe);
      mutator(f);
      if (!recipesEqual(before, f.recipe)) {
        changes.push({ id: f.id, before, after: cloneRecipe(f.recipe) });
      }
    }
    if (changes.length > 0) {
      pushUndoEntry(changes);
      recomputeRollStats();
      syncControlsFromRecipe();
      scheduleRender();
      for (let i = 0; i < changes.length; i++) {
        const f = getFrameById(changes[i].id);
        if (f && state.frames.length >= 2) renderThumbnailForFrame(f);
      }
    }
  }

  function performUndoRedo(isRedo) {
    flushPendingSliderUndo();
    const srcStack = isRedo ? state.redoStack : state.undoStack;
    const dstStack = isRedo ? state.undoStack : state.redoStack;
    if (!srcStack.length) return;
    const entry = srcStack.pop();
    dstStack.push(entry);

    for (let i = 0; i < entry.changes.length; i++) {
      const ch = entry.changes[i];
      const frame = getFrameById(ch.id);
      if (!frame) continue;
      frame.recipe = cloneRecipe(isRedo ? ch.after : ch.before);
      if (state.frames.length >= 2) renderThumbnailForFrame(frame);
    }
    recomputeRollStats();
    updateUndoRedoButtons();
    syncControlsFromRecipe();
    scheduleRender();
    if (state.useRollAnalysis) refreshAllThumbnails();
  }

  function updateUndoRedoButtons() {
    btnUndo.disabled = state.undoStack.length === 0 || state.isBusy;
    btnRedo.disabled = state.redoStack.length === 0 || state.isBusy;
  }

  // ---------- Decoding Helpers (Lazy RAW WASM + Standard Formats) ----------
  async function decodeSourceFile(file, { halfSize = true, maxDim = 0, signal, onProgress } = {}) {
    const isRaw = isRawFileName(file);
    if (isRaw) {
      if (!R || typeof R.decodeRawFile !== "function") {
        throw new Error("RAW decoder unavailable in this build.");
      }
      return R.decodeRawFile(file, { halfSize, maxDim, signal, onProgress });
    }
    if (signal && signal.aborted) {
      throw new DOMException("Cancelled", "AbortError");
    }
    return C.decodeFile(file);
  }

  async function decodeFrameFullResolution(frame, signal, onProgress) {
    // Reuse resident preview buffer directly if it already holds full native dimensions
    if (
      frame.previewPixels &&
      frame.previewWidth === frame.nativeWidth &&
      frame.previewHeight === frame.nativeHeight
    ) {
      return {
        pixels: frame.previewPixels,
        width: frame.previewWidth,
        height: frame.previewHeight,
        owned: false,
      };
    }
    if (frame.isSample) {
      if (!state.sampleBlob) {
        const res = await fetch("./assets/sample-negative.jpg");
        if (!res.ok) throw new Error(`HTTP ${res.status}`);
        state.sampleBlob = await res.blob();
      }
      const decoded = await C.decodeViaBrowserImage(state.sampleBlob);
      return { pixels: decoded.pixels, width: decoded.width, height: decoded.height, owned: true };
    }
    if (!frame.file) {
      throw new Error(`Missing source file for ${frame.title}`);
    }
    const decoded = await decodeSourceFile(frame.file, {
      halfSize: false,
      maxDim: 0,
      signal,
      onProgress,
    });
    return { pixels: decoded.pixels, width: decoded.width, height: decoded.height, owned: true };
  }

  async function ensureFramePreviewLoaded(frame) {
    if (!frame) return;
    if (frame.previewPixels) {
      frame.lastUsedAt = ++lruClock;
      if (state.uploadedFrameId !== frame.id) {
        renderer.uploadSource(frame.previewPixels, frame.previewWidth, frame.previewHeight);
        state.uploadedFrameId = frame.id;
      }
      scheduleRender();
      return;
    }

    const epoch = ++reloadEpoch;
    statusPill.textContent = `Reloading ${frame.title}…`;
    try {
      let decoded;
      if (frame.isSample) {
        if (state.sampleBlob) {
          decoded = await C.decodeViaBrowserImage(state.sampleBlob);
        } else {
          decoded = await C.decodeViaBrowserImage("./assets/sample-negative.jpg");
        }
      } else {
        decoded = await decodeSourceFile(frame.file, {
          halfSize: true,
          maxDim: PREVIEW_MAX_DIM,
        });
      }
      if (epoch !== reloadEpoch || state.activeId !== frame.id) return;

      const prev = C.downsampleFloatRGBA(decoded.pixels, decoded.width, decoded.height, PREVIEW_MAX_DIM);
      frame.previewPixels = prev.pixels;
      frame.previewWidth = prev.width;
      frame.previewHeight = prev.height;
      frame.lastUsedAt = ++lruClock;
      enforcePreviewBudget(frame.id);

      renderer.uploadSource(frame.previewPixels, frame.previewWidth, frame.previewHeight);
      state.uploadedFrameId = frame.id;
      syncControlsFromRecipe();
      scheduleRender();
    } catch (err) {
      if (epoch !== reloadEpoch) return;
      showNotice(`<strong>Could not reload ${escapeHtml(frame.fileName)}:</strong> ${escapeHtml(err && err.message ? err.message : err)}`);
      statusPill.textContent = `${renderer.backend} · Error`;
    }
  }

  // ---------- UI Sync ----------
  function setControlsEnabled(enabled) {
    const dis = !enabled || state.isBusy;
    for (const btn of [btnBeforeAfter, btnFlipH, btnRotate, btnPickBase, btnReset, exportBtn]) {
      btn.disabled = dis;
    }
    for (const s of SLIDERS) $(s.id).disabled = dis;
    document.querySelectorAll(".mode-seg-btn").forEach((b) => { b.disabled = dis; });
    updateUndoRedoButtons();
  }

  function renderFilmstrip() {
    const showRoll = state.frames.length >= 2;
    const activeElBefore = document.activeElement;
    const hadFilmstripFocus = !!(activeElBefore && filmstripStrip.contains(activeElBefore));

    rollBar.hidden = !showRoll;
    filmstripBar.hidden = !showRoll;
    batchExportRow.hidden = !showRoll;

    if (!showRoll) {
      filmstripStrip.innerHTML = "";
      return;
    }

    const frag = document.createDocumentFragment();
    for (let i = 0; i < state.frames.length; i++) {
      const f = state.frames[i];
      const isActive = f.id === state.activeId;
      const isSelected = state.selectedIds.has(f.id);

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
        ph.textContent = `#${i + 1}`;
        thumbWrap.appendChild(ph);
      }

      const num = document.createElement("span");
      num.className = "film-num";
      num.textContent = `#${i + 1}`;
      thumbWrap.appendChild(num);

      const nameEl = document.createElement("span");
      nameEl.className = "film-name";
      nameEl.textContent = f.title;
      nameEl.title = f.fileName;

      card.appendChild(thumbWrap);
      card.appendChild(nameEl);
      card.addEventListener("click", (ev) => handleFilmstripClick(f.id, ev));

      const rmBtn = document.createElement("button");
      rmBtn.type = "button";
      rmBtn.className = "film-remove";
      rmBtn.title = `Remove ${f.title}`;
      rmBtn.setAttribute("aria-label", `Remove ${f.title}`);
      rmBtn.textContent = "×";
      rmBtn.addEventListener("click", (ev) => {
        ev.stopPropagation();
        removeFramesByIds([f.id]);
      });

      wrap.appendChild(card);
      wrap.appendChild(rmBtn);
      frag.appendChild(wrap);
    }

    filmstripStrip.innerHTML = "";
    filmstripStrip.appendChild(frag);

    const activeEl = filmstripStrip.querySelector(".film-card.is-active");
    if (hadFilmstripFocus && activeEl) {
      activeEl.focus({ preventScroll: true });
    }
    if (activeEl && typeof activeEl.scrollIntoView === "function") {
      const reduced = window.matchMedia && window.matchMedia("(prefers-reduced-motion: reduce)").matches;
      activeEl.scrollIntoView({ behavior: reduced ? "auto" : "smooth", block: "nearest", inline: "nearest" });
    }
  }

  function updateRollBarUI() {
    const count = state.frames.length;
    const selCount = state.selectedIds.size;
    const activeIdx = state.frames.findIndex((f) => f.id === state.activeId);

    rollBar.hidden = count < 2;
    filmstripBar.hidden = count < 2;
    batchExportRow.hidden = count < 2;

    if (count >= 2) {
      btnRollAnalysis.classList.toggle("btn-active", state.useRollAnalysis);
      btnRollAnalysis.setAttribute("aria-pressed", String(state.useRollAnalysis));
      rollAnalysisLabel.textContent = state.useRollAnalysis
        ? `Roll Balance · ${count} frames`
        : "Roll Analysis: Off";

      rollSelectionInfo.textContent = selCount > 1
        ? `${selCount} of ${count} selected`
        : `Frame ${activeIdx + 1} of ${count}`;

      btnPasteSettings.disabled = !state.copiedSettings || state.isBusy;
      btnCopySettings.disabled = !getActiveFrame() || state.isBusy;
      btnSyncRoll.disabled = !getActiveFrame() || state.isBusy;
      btnSyncRoll.textContent = selCount > 1 ? `Sync Selected (${selCount})` : "Sync Roll";
      btnRemoveFrame.disabled = selCount === 0 || state.isBusy;
      btnClearRoll.disabled = state.isBusy;
      btnRollAnalysis.disabled = state.isBusy;
    }
  }

  function syncControlsFromRecipe() {
    const frame = getActiveFrame();
    const loaded = !!frame;
    const recipe = frame ? frame.recipe : C.defaultRecipe();

    if (studioShell) {
      studioShell.classList.toggle("has-frame", state.frames.length > 0);
    }
    if (btnNoticeSample && state.frames.length > 0) {
      btnNoticeSample.hidden = true;
    }

    emptyState.classList.toggle("hidden", loaded);
    previewCanvas.classList.toggle("visible", loaded);

    let editedCount = 0;
    for (const s of SLIDERS) {
      const input = $(s.id);
      const valEl = $(`${s.id}Val`);
      const v = recipe[s.key];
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
      const isActive = Number(btn.dataset.mode) === recipe.conversionModel;
      btn.classList.toggle("active", isActive);
      btn.setAttribute("aria-pressed", String(isActive));
    });

    const isShowingNeg = loaded && !recipe.isConverted;
    btnBeforeAfter.classList.toggle("btn-active-amber", isShowingNeg);
    btnBeforeAfter.setAttribute("aria-pressed", String(isShowingNeg));
    const baSpan = btnBeforeAfter.querySelector("span");
    if (baSpan) {
      baSpan.textContent = !loaded || recipe.isConverted ? "Before / After" : "Viewing Negative";
    }

    const isFlipped = loaded && recipe.flipHorizontal;
    btnFlipH.classList.toggle("btn-active", isFlipped);
    btnFlipH.setAttribute("aria-pressed", String(isFlipped));

    const deg = (((recipe.rotationQuarterTurns % 4) + 4) % 4) * 90;
    const isRotated = loaded && deg !== 0;
    btnRotate.classList.toggle("btn-active", isRotated);
    btnRotate.setAttribute("aria-pressed", String(isRotated));
    btnRotate.title = deg ? `Rotate 90° Clockwise (${deg}°)` : "Rotate 90° Clockwise";
    btnRotate.setAttribute(
      "aria-label",
      deg ? `Rotate 90 degrees clockwise (currently ${deg} degrees)` : "Rotate 90 degrees clockwise"
    );

    const isPicking = loaded && state.isPickingBase;
    btnPickBase.classList.toggle("btn-active-amber", isPicking);
    btnPickBase.setAttribute("aria-pressed", String(isPicking));
    previewCanvas.classList.toggle("picking", isPicking);
    btnResetBase.hidden = !(loaded && recipe.hasCustomFilmBase);

    if (stateBadge) {
      if (!loaded) {
        stateBadge.hidden = true;
      } else {
        stateBadge.hidden = false;
        const isNeg = !recipe.isConverted;
        stateBadge.classList.toggle("is-negative", isNeg);
        stateBadge.textContent = isNeg ? "Original Negative" : "Unmasked · Positive";
      }
    }

    if (!loaded) {
      hudPill.classList.remove("visible", "amber");
      stageInfo.textContent = "Ready · Drop RAW (.NEF, .CR3, .ARW, .DNG), TIFF, JPEG, PNG, or a folder";
    } else {
      const idx = state.frames.findIndex((f) => f.id === frame.id);
      const countPrefix = state.frames.length >= 2 ? `[${idx + 1}/${state.frames.length}] ` : "";
      const rawTag = frame.isRaw ? "14-bit RAW · " : "";
      stageInfo.textContent = `${countPrefix}${frame.title} · ${rawTag}${frame.nativeWidth} × ${frame.nativeHeight} px · 100% Local`;

      if (state.isPickingBase) {
        hudPill.textContent = "Click film rebate or neutral tone to sample base · Esc cancels";
        hudPill.classList.add("visible", "amber");
      } else if (!recipe.isConverted) {
        hudPill.textContent = "Before — Original Negative Scan";
        hudPill.classList.add("visible");
        hudPill.classList.remove("amber");
      } else {
        hudPill.classList.remove("visible", "amber");
      }
    }

    setControlsEnabled(loaded);
    updateRollBarUI();
    updateBaseSwatch();
    updateExportUI();
    updateMetadataBadge();
  }

  function updateBaseSwatch() {
    const frame = getActiveFrame();
    const stats = effectiveStatsFor(frame);
    if (!frame || !stats) {
      baseModeLabel.textContent = "Auto Frame";
      baseChip.classList.remove("is-custom");
      baseSwatch.style.background = "#C97D42";
      return;
    }
    const r = frame.recipe.hasCustomFilmBase ? frame.recipe.customFilmBaseR : stats.baseR;
    const g = frame.recipe.hasCustomFilmBase ? frame.recipe.customFilmBaseG : stats.baseG;
    const b = frame.recipe.hasCustomFilmBase ? frame.recipe.customFilmBaseB : stats.baseB;
    const sr = Math.round(C.linToSrgb(r) * 255);
    const sg = Math.round(C.linToSrgb(g) * 255);
    const sb = Math.round(C.linToSrgb(b) * 255);
    baseSwatch.style.background = `rgb(${sr}, ${sg}, ${sb})`;
    baseChip.classList.toggle("is-custom", frame.recipe.hasCustomFilmBase);

    if (frame.recipe.hasCustomFilmBase) {
      baseModeLabel.textContent = "Custom Base";
    } else if (stats.rollBalanced) {
      baseModeLabel.textContent = "Roll Balance";
    } else if (typeof C.isNeutralSilverBW === "function" && C.isNeutralSilverBW(stats)) {
      baseModeLabel.textContent = "Silver B&W";
    } else if (stats.redUnclippedRatio < 0.95) {
      baseModeLabel.textContent = "Clipped-Red 8-bit";
    } else {
      baseModeLabel.textContent = "Auto Frame";
    }
  }

  function updateMetadataBadge() {
    const m = state.metadata;
    const hasMeta = Boolean(
      (m.filmStock && m.filmStock.trim()) ||
      (m.iso && m.iso.trim()) ||
      (m.camera && m.camera.trim()) ||
      (m.lens && m.lens.trim()) ||
      (m.notes && m.notes.trim())
    );
    if (metaActiveBadge) {
      metaActiveBadge.hidden = !hasMeta;
    }
  }

  function updateExportUI() {
    const frame = getActiveFrame();
    const ext = state.exportFormat === "png" ? "png" : (state.exportFormat === "tiff" ? "tif" : "jpg");
    qualityRow.hidden = state.exportFormat !== "jpeg";

    document.querySelectorAll(".fmt-seg-btn").forEach((b) => {
      const active = b.dataset.fmt === state.exportFormat;
      b.classList.toggle("active", active);
      b.setAttribute("aria-pressed", String(active));
    });

    if (!frame) {
      exportBtn.textContent = "Export Converted Positive";
      exportDims.textContent = "Load a negative to export locally";
      return;
    }

    const idx = state.frames.findIndex((f) => f.id === frame.id) + 1;
    const outName = formatExportFilename(frame, idx, ext);
    exportBtn.textContent = state.isBusy ? "Exporting…" : `Export ${outName}`;

    const turns = ((frame.recipe.rotationQuarterTurns % 4) + 4) % 4;
    const baseW = turns % 2 === 1 ? frame.nativeHeight : frame.nativeWidth;
    const baseH = turns % 2 === 1 ? frame.nativeWidth : frame.nativeHeight;
    const scale = state.exportScale / 100.0;
    const outW = Math.max(1, Math.round(baseW * scale));
    const outH = Math.max(1, Math.round(baseH * scale));

    let fmtText = `JPEG ${state.exportQuality}% · EXIF`;
    if (state.exportFormat === "tiff") fmtText = "48bpp 16-bit RGB TIFF · sRGB ICC";
    else if (state.exportFormat === "png") fmtText = "Lossless PNG";
    exportDims.textContent = `${outW} × ${outH} px · ${fmtText}`;

    // Update adaptive batch export controls
    const targets = getBatchExportTargets();
    const isSelSubset = state.selectedIds.size > 1 && state.selectedIds.size < state.frames.length;
    const targetNoun = isSelSubset ? `Selected (${targets.length})` : `All (${targets.length})`;

    btnBatchFolder.hidden = !supportsDirPicker;
    btnBatchFolder.disabled = state.isBusy;
    btnBatchZip.disabled = state.isBusy;
    btnBatchZip.classList.toggle("btn-zip-compact", supportsDirPicker);
    if (supportsDirPicker) {
      btnBatchFolder.textContent = `Save ${targetNoun} to Folder…`;
      btnBatchZip.textContent = ".ZIP";
      btnBatchZip.title = `Download ${targetNoun} as a single .zip archive`;
    } else {
      btnBatchZip.textContent = `Export ${targetNoun} as .ZIP`;
      btnBatchZip.title = `Download ${targetNoun} as a single .zip archive`;
    }
  }

  // ---------- Histogram & Rendering ----------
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
    const frame = getActiveFrame();
    if (!frame || !frame.previewPixels || renderScheduled) return;
    renderScheduled = true;
    requestAnimationFrame(() => {
      renderScheduled = false;
      const current = getActiveFrame();
      if (!current || !current.previewPixels) return;
      if (state.uploadedFrameId !== current.id) {
        renderer.uploadSource(current.previewPixels, current.previewWidth, current.previewHeight);
        state.uploadedFrameId = current.id;
      }
      const stats = effectiveStatsFor(current);
      const t0 = performance.now();
      renderer.render(current.recipe, stats);
      const dt = performance.now() - t0;
      const hist = renderer.computeHistogram();
      drawHistogram(hist);
      statusPill.textContent = `${renderer.backend} · ${current.nativeWidth}×${current.nativeHeight} · ${dt.toFixed(1)} ms`;
    });
  }

  // ---------- Frame Selection & Roll Actions ----------
  function selectFrame(frameId, opts = {}) {
    const frame = getFrameById(frameId);
    if (!frame) return;
    flushPendingSliderUndo();
    state.activeId = frame.id;
    if (!opts.keepSelection) {
      state.selectedIds = new Set([frame.id]);
      state.selectionAnchorId = frame.id;
    } else if (!state.selectedIds.has(frame.id)) {
      state.selectedIds.add(frame.id);
    }
    state.isPickingBase = false;
    renderFilmstrip();
    syncControlsFromRecipe();
    ensureFramePreviewLoaded(frame);
  }

  function handleFilmstripClick(frameId, ev) {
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
        renderFilmstrip();
        syncControlsFromRecipe();
        const active = getActiveFrame();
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
    if (state.frames.length < 2) return;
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
    flushPendingSliderUndo();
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

    recomputeRollStats();

    if (state.frames.length === 0) {
      state.activeId = null;
      state.selectionAnchorId = null;
      state.isPickingBase = false;
      state.undoStack.length = 0;
      state.redoStack.length = 0;
      state.renderer?.clearSource?.();
      window.UnmaskRawDecoder?.releaseMemory?.();
      drawHistogram(null);
      statusPill.textContent = `${renderer.backend} · Ready`;
      renderFilmstrip();
      syncControlsFromRecipe();
      return;
    }

    if (removeSet.has(state.activeId) || !getActiveFrame()) {
      const nextIdx = Math.min(Math.max(0, oldActiveIdx), state.frames.length - 1);
      const next = state.frames[nextIdx];
      state.activeId = next.id;
      if (state.selectedIds.size === 0) state.selectedIds.add(next.id);
      state.selectionAnchorId = next.id;
    }

    renderFilmstrip();
    if (state.useRollAnalysis) refreshAllThumbnails();
    syncControlsFromRecipe();
    ensureFramePreviewLoaded(getActiveFrame());
  }

  function clearAllFrames() {
    if (state.isBusy) return;
    if (state.frames.length > 0) {
      removeFramesByIds(state.frames.map((f) => f.id));
    } else {
      state.renderer?.clearSource?.();
      window.UnmaskRawDecoder?.releaseMemory?.();
    }
  }

  function copySettings() {
    const active = getActiveFrame();
    if (!active) return;
    const copied = {};
    for (const k of COPYABLE_KEYS) copied[k] = active.recipe[k];
    state.copiedSettings = copied;
    updateRollBarUI();
    announce(`Copied adjustments from ${active.title}.`);
    const orig = btnCopySettings.textContent;
    btnCopySettings.textContent = "Copied";
    setTimeout(() => { btnCopySettings.textContent = orig; }, 1100);
  }

  function pasteSettings() {
    if (!state.copiedSettings) return;
    const targets = getSelectedFramesInOrder();
    if (!targets.length) return;
    applyRecipeMutation(targets, (frame) => {
      for (const k of COPYABLE_KEYS) frame.recipe[k] = state.copiedSettings[k];
    });
    announce(`Pasted settings to ${targets.length} frame${targets.length > 1 ? "s" : ""}.`);
  }

  function syncSettings() {
    const active = getActiveFrame();
    if (!active || state.frames.length < 2) return;
    const targets = state.selectedIds.size > 1 ? getSelectedFramesInOrder() : state.frames;
    const src = {};
    for (const k of COPYABLE_KEYS) src[k] = active.recipe[k];
    applyRecipeMutation(targets, (frame) => {
      if (frame.id === active.id) return;
      for (const k of COPYABLE_KEYS) frame.recipe[k] = src[k];
    });
    announce(`Synced settings from ${active.title} to ${targets.length} frames.`);
    const orig = btnSyncRoll.textContent;
    btnSyncRoll.textContent = "Synced ✓";
    setTimeout(() => { updateRollBarUI(); }, 1100);
    void orig;
  }

  // ---------- Sample & Multi-File / Folder Import ----------
  function createFrameFromDecoded(decoded, { title, fileName, file, isSample, isRaw }) {
    const nativeW = decoded.nativeWidth || decoded.width;
    const nativeH = decoded.nativeHeight || decoded.height;

    const prev = C.downsampleFloatRGBA(decoded.pixels, decoded.width, decoded.height, PREVIEW_MAX_DIM);
    const thumb = C.downsampleFloatRGBA(prev.pixels, prev.width, prev.height, THUMB_MAX_DIM);
    const stats = C.analyzeFrame(prev.pixels, prev.width, prev.height);

    const frame = {
      id: nextFrameId++,
      title,
      fileName: fileName || title,
      file: file || null,
      isSample: Boolean(isSample),
      isRaw: Boolean(isRaw),
      nativeWidth: nativeW,
      nativeHeight: nativeH,
      rawMeta: decoded.metadata || null,
      frameStats: stats,
      recipe: C.defaultRecipe(),
      thumbPixels: thumb.pixels,
      thumbWidth: thumb.width,
      thumbHeight: thumb.height,
      thumbUrl: null,
      previewPixels: prev.pixels,
      previewWidth: prev.width,
      previewHeight: prev.height,
      lastUsedAt: ++lruClock,
    };

    return frame;
  }

  async function loadSampleNegative() {
    if (state.isBusy) return;
    hideNotice();
    statusPill.textContent = "Loading sample negative…";
    try {
      let decoded;
      try {
        const res = await fetch("./assets/sample-negative.jpg");
        if (!res.ok) throw new Error(`HTTP ${res.status}`);
        const blob = await res.blob();
        state.sampleBlob = blob;
        decoded = await C.decodeViaBrowserImage(blob);
      } catch {
        decoded = await C.decodeViaBrowserImage("./assets/sample-negative.jpg");
      }

      const hasUserFrames = state.frames.some((f) => !f.isSample);
      if (!hasUserFrames) {
        // Replace existing sample-only state for a clean demo
        clearAllFrames();
      }
      const frame = createFrameFromDecoded(decoded, {
        title: "DSC_0003",
        fileName: "DSC_0003.jpg",
        file: null,
        isSample: true,
        isRaw: false,
      });
      state.frames.push(frame);
      recomputeRollStats();
      renderThumbnailForFrame(frame);
      selectFrame(frame.id);
      if (hasUserFrames) {
        announce("Added sample negative to your loaded roll.");
      }
    } catch {
      showNotice(`<strong>Could not load sample negative.</strong> Drop any local RAW, TIFF, JPEG, PNG, or WebP directly onto the canvas.`);
      statusPill.textContent = `${renderer.backend} · Ready`;
    }
  }

  async function importFiles(rawFiles) {
    if (state.isBusy) return;
    const files = Array.from(rawFiles || []).filter(isSupportedFile);
    if (!files.length) {
      showNotice(
        `<strong>No supported film scans found.</strong> Drop Camera RAW (<code>.NEF</code>, <code>.CR3</code>, <code>.ARW</code>, <code>.DNG</code>…), 8/16-bit TIFF, JPEG, PNG, or WebP files.`,
        { allowSample: true }
      );
      return;
    }

    // Natural sort so multi-file/folder drops preserve DSC_0001..DSC_0036 order
    files.sort((a, b) => a.name.localeCompare(b.name, undefined, { numeric: true, sensitivity: "base" }));

    hideNotice();
    flushPendingSliderUndo();

    // If only the demo sample was loaded, replace it with the user's real scans
    if (state.frames.length === 1 && state.frames[0].isSample) {
      clearAllFrames();
    }

    const ac = new AbortController();
    state.isBusy = true;
    state.activeAbort = ac;
    setControlsEnabled(state.frames.length > 0);

    let firstAddedId = null;
    let importedCount = 0;
    const failedNames = [];

    try {
      for (let i = 0; i < files.length; i++) {
        if (ac.signal.aborted) break;
        const file = files[i];
        const isRaw = isRawFileName(file);
        const countStr = files.length > 1 ? `${i + 1} / ${files.length}` : "";

        if (isRaw && R && typeof R.isEngineLoaded === "function" && !R.isEngineLoaded()) {
          showProgress("Loading RAW engine (first time only)…", null, countStr);
          statusPill.textContent = "Loading RAW WASM…";
        } else {
          showProgress(`Decoding ${file.name}…`, i / files.length, countStr);
          statusPill.textContent = `Decoding ${file.name}…`;
        }

        try {
          const decoded = await decodeSourceFile(file, {
            halfSize: true,
            maxDim: PREVIEW_MAX_DIM,
            signal: ac.signal,
            onProgress: (stage, message) => {
              if (ac.signal.aborted) return;
              if (stage === "loading-wasm") {
                showProgress(message || "Loading RAW engine (first time only)…", null, countStr);
              } else if (stage === "decoding") {
                showProgress(message || `Decoding ${file.name}…`, i / files.length, countStr);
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
          // Drop reference to decoded raw buffer immediately
          decoded.pixels = null;

          state.frames.push(frame);
          importedCount += 1;

          recomputeRollStats();
          renderThumbnailForFrame(frame);

          if (firstAddedId === null) {
            firstAddedId = frame.id;
            state.activeId = frame.id;
            state.selectedIds = new Set([frame.id]);
            state.selectionAnchorId = frame.id;
            renderer.uploadSource(frame.previewPixels, frame.previewWidth, frame.previewHeight);
            state.uploadedFrameId = frame.id;
            enforcePreviewBudget(frame.id);
            renderFilmstrip();
            syncControlsFromRecipe();
            scheduleRender();
          } else {
            enforcePreviewBudget(state.activeId);
            renderFilmstrip();
            updateRollBarUI();
            updateExportUI();
          }

          showProgress(`Imported ${file.name}`, (i + 1) / files.length, countStr);
          // Yield to paint between frames during large rolls
          await new Promise((r) => setTimeout(r, 0));
        } catch (err) {
          if (err && err.name === "AbortError") break;
          failedNames.push(file.name);
        }
      }
    } finally {
      state.isBusy = false;
      state.activeAbort = null;
      hideProgress();
      recomputeRollStats();
      if (state.useRollAnalysis && importedCount > 0) {
        refreshAllThumbnails();
      }
      renderFilmstrip();
      syncControlsFromRecipe();
      scheduleRender();
    }

    if (failedNames.length > 0) {
      const sample = failedNames.slice(0, 3).map(escapeHtml).join(", ");
      const more = failedNames.length > 3 ? ` (+${failedNames.length - 3} more)` : "";
      showNotice(
        `<strong>Could not decode ${failedNames.length} file${failedNames.length > 1 ? "s" : ""}</strong> (${sample}${more}). Supported formats: Camera RAW (<code>.NEF</code>, <code>.CR3</code>, <code>.ARW</code>, <code>.DNG</code>…), 8/16-bit TIFF, JPEG, PNG, and WebP.`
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

  // ---------- Export (Single, Folder, Batch ZIP) ----------
  function triggerBlobDownload(blob, filename) {
    const a = document.createElement("a");
    const url = URL.createObjectURL(blob);
    a.href = url;
    a.download = filename;
    document.body.appendChild(a);
    a.click();
    a.remove();
    setTimeout(() => URL.revokeObjectURL(url), 60000);
  }

  async function renderFrameExportBlob(frame, signal, onProgress) {
    const full = await decodeFrameFullResolution(frame, signal, onProgress);
    try {
      const stats = effectiveStatsFor(frame);
      const metadata = buildExportMetadata(frame);
      if (state.exportFormat === "tiff") {
        if (!E || typeof E.encodeTIFF16 !== "function") {
          throw new Error("16-bit TIFF encoder not loaded");
        }
        const scale = Math.min(Math.max(state.exportScale / 100.0, 0.25), 1.0);
        const res16 = C.renderToRGBA16(
          full.pixels,
          full.width,
          full.height,
          frame.recipe,
          stats,
          { scale, channels: 3 }
        );
        // Release decoded float buffer before encodeTIFF16 allocates output buffers
        if (full.owned) {
          full.pixels = null;
        }
        return E.encodeTIFF16(res16.data, res16.width, res16.height, metadata);
      }
      const result = await C.exportProcessedBlob(
        full.pixels,
        full.width,
        full.height,
        frame.recipe,
        stats,
        state.exportFormat,
        state.exportQuality / 100.0,
        state.exportScale / 100.0,
        metadata
      );
      return result.blob;
    } finally {
      if (full.owned) {
        full.pixels = null;
      }
    }
  }

  async function exportSingleFrame() {
    const frame = getActiveFrame();
    if (!frame || state.isBusy) return;
    hideNotice();

    const ac = new AbortController();
    state.isBusy = true;
    state.activeAbort = ac;
    setControlsEnabled(true);
    updateExportUI();

    const ext = state.exportFormat === "png" ? "png" : (state.exportFormat === "tiff" ? "tif" : "jpg");
    const idx = state.frames.findIndex((f) => f.id === frame.id) + 1;
    const outName = formatExportFilename(frame, idx, ext);

    try {
      showProgress(`Rendering full-resolution ${outName}…`, null, "");
      const blob = await renderFrameExportBlob(frame, ac.signal, (stage, msg) => {
        showProgress(msg || `Decoding ${frame.fileName}…`, null, "");
      });
      if (!ac.signal.aborted) {
        triggerBlobDownload(blob, outName);
        announce(`Exported ${outName}.`);
      }
    } catch (err) {
      if (!err || err.name !== "AbortError") {
        showNotice(`<strong>Export error:</strong> ${escapeHtml(err && err.message ? err.message : err)}`);
      }
    } finally {
      window.UnmaskRawDecoder?.releaseMemory?.();
      state.isBusy = false;
      state.activeAbort = null;
      hideProgress();
      syncControlsFromRecipe();
    }
  }

  async function exportBatch({ toFolder }) {
    const targets = getBatchExportTargets();
    if (!targets.length || state.isBusy) return;
    hideNotice();

    let dirHandle = null;
    if (toFolder && supportsDirPicker) {
      try {
        dirHandle = await window.showDirectoryPicker({ mode: "readwrite" });
      } catch (err) {
        if (err && err.name === "AbortError") return;
        showNotice(`<strong>Folder access cancelled or unavailable.</strong> Falling back to .ZIP export is available anytime.`);
        return;
      }
    }

    const ac = new AbortController();
    state.isBusy = true;
    state.activeAbort = ac;
    setControlsEnabled(true);
    updateExportUI();

    const ext = state.exportFormat === "png" ? "png" : (state.exportFormat === "tiff" ? "tif" : "jpg");
    const usedNames = new Set();
    const zipEntries = [];
    let exported = 0;

    try {
      for (let i = 0; i < targets.length; i++) {
        if (ac.signal.aborted) break;
        const frame = targets[i];
        const rollIndex = state.frames.findIndex((f) => f.id === frame.id) + 1;
        const outName = formatExportFilename(frame, rollIndex, ext, usedNames);
        const countStr = `${i + 1} / ${targets.length}`;
        showProgress(`Exporting ${outName}…`, i / targets.length, countStr);

        const blob = await renderFrameExportBlob(frame, ac.signal, (_stage, msg) => {
          showProgress(msg || `Decoding ${frame.fileName}…`, i / targets.length, countStr);
        });
        if (ac.signal.aborted) break;

        if (dirHandle) {
          const fh = await dirHandle.getFileHandle(outName, { create: true });
          const writable = await fh.createWritable();
          await writable.write(blob);
          await writable.close();
        } else {
          if (!E || typeof E.crc32 !== "function") {
            throw new Error("ZIP encoder unavailable.");
          }
          let crc;
          {
            const buf = new Uint8Array(await blob.arrayBuffer());
            crc = E.crc32(buf);
          }
          zipEntries.push({ name: outName, blob, size: blob.size, crc });
        }

        exported += 1;
        showProgress(`Exported ${outName}`, (i + 1) / targets.length, countStr);
        await new Promise((r) => setTimeout(r, 0));
      }

      if (!ac.signal.aborted && !dirHandle && zipEntries.length > 0) {
        if (!E || typeof E.buildStoreZip !== "function") {
          throw new Error("ZIP encoder unavailable.");
        }
        showProgress("Packaging Unmask_Roll.zip…", 0.98, `${zipEntries.length} files`);
        const zipBlob = E.buildStoreZip(zipEntries);
        const stockPart = sanitizeFilenamePart(state.metadata.filmStock || "").replace(/\s+/g, "_");
        const zipName = stockPart ? `${stockPart}_Unmask.zip` : "Unmask_Roll.zip";
        triggerBlobDownload(zipBlob, zipName);
        announce(`Exported ${exported} frames in ${zipName}.`);
      } else if (!ac.signal.aborted && dirHandle && exported > 0) {
        announce(`Saved ${exported} converted frames to folder.`);
        statusPill.textContent = `Saved ${exported} frames to folder`;
      }
    } catch (err) {
      if (!err || err.name !== "AbortError") {
        showNotice(`<strong>Batch export error:</strong> ${escapeHtml(err && err.message ? err.message : err)}`);
      }
    } finally {
      zipEntries.length = 0;
      window.UnmaskRawDecoder?.releaseMemory?.();
      state.isBusy = false;
      state.activeAbort = null;
      hideProgress();
      syncControlsFromRecipe();
    }
  }

  // ---------- Event Wiring ----------
  $("btnOpenFile").addEventListener("click", () => fileInput.click());
  $("btnEmptyOpen").addEventListener("click", () => fileInput.click());
  $("btnTrySample").addEventListener("click", loadSampleNegative);
  $("btnEmptySample").addEventListener("click", loadSampleNegative);
  $("btnNoticeSample").addEventListener("click", loadSampleNegative);
  $("btnDismissNotice").addEventListener("click", hideNotice);

  btnCancelTask.addEventListener("click", () => {
    if (state.activeAbort) {
      state.activeAbort.abort();
      showProgress("Cancelling…", null, "");
    }
  });

  fileInput.addEventListener("change", (e) => {
    const files = e.target.files ? Array.from(e.target.files) : [];
    fileInput.value = "";
    if (files.length) importFiles(files);
  });

  const dropZone = document.querySelector(".studio-frame") || stageCol;
  ["dragenter", "dragover"].forEach((ev) => {
    dropZone.addEventListener(ev, (e) => {
      e.preventDefault();
      e.stopPropagation();
      stageCol.classList.add("drag-over");
    });
  });
  ["dragleave", "drop"].forEach((ev) => {
    dropZone.addEventListener(ev, (e) => {
      e.preventDefault();
      e.stopPropagation();
      if (ev === "drop" || !dropZone.contains(e.relatedTarget)) {
        stageCol.classList.remove("drag-over");
      }
    });
  });
  dropZone.addEventListener("drop", async (e) => {
    const files = await extractDroppedFiles(e.dataTransfer);
    if (files.length) importFiles(files);
  });

  btnUndo.addEventListener("click", () => performUndoRedo(false));
  btnRedo.addEventListener("click", () => performUndoRedo(true));

  function toggleBeforeAfter() {
    const frame = getActiveFrame();
    if (!frame || state.isBusy) return;
    frame.recipe.isConverted = !frame.recipe.isConverted;
    syncControlsFromRecipe();
    scheduleRender();
  }

  btnBeforeAfter.addEventListener("click", toggleBeforeAfter);

  btnFlipH.addEventListener("click", () => {
    const frame = getActiveFrame();
    if (!frame || state.isBusy) return;
    applyRecipeMutation(frame, (f) => { f.recipe.flipHorizontal = !f.recipe.flipHorizontal; });
  });

  btnRotate.addEventListener("click", () => {
    const frame = getActiveFrame();
    if (!frame || state.isBusy) return;
    applyRecipeMutation(frame, (f) => { f.recipe.rotationQuarterTurns = (f.recipe.rotationQuarterTurns + 1) % 4; });
  });

  btnPickBase.addEventListener("click", () => {
    if (!getActiveFrame() || state.isBusy) return;
    state.isPickingBase = !state.isPickingBase;
    syncControlsFromRecipe();
  });

  btnResetBase.addEventListener("click", () => {
    const frame = getActiveFrame();
    if (!frame || state.isBusy) return;
    state.isPickingBase = false;
    applyRecipeMutation(frame, (f) => { f.recipe.hasCustomFilmBase = false; });
  });

  btnReset.addEventListener("click", () => {
    const frame = getActiveFrame();
    if (!frame || state.isBusy) return;
    state.isPickingBase = false;
    const defaults = C.defaultRecipe();
    applyRecipeMutation(frame, (f) => {
      for (const s of SLIDERS) {
        f.recipe[s.key] = defaults[s.key];
      }
    });
  });

  btnRollAnalysis.addEventListener("click", () => {
    if (state.frames.length < 2 || state.isBusy) return;
    state.useRollAnalysis = !state.useRollAnalysis;
    recomputeRollStats();
    syncControlsFromRecipe();
    scheduleRender();
    refreshAllThumbnails();
  });

  btnCopySettings.addEventListener("click", copySettings);
  btnPasteSettings.addEventListener("click", pasteSettings);
  btnSyncRoll.addEventListener("click", syncSettings);
  btnRemoveFrame.addEventListener("click", () => removeFramesByIds(Array.from(state.selectedIds)));
  btnClearRoll.addEventListener("click", clearAllFrames);

  previewCanvas.addEventListener("click", (e) => {
    const frame = getActiveFrame();
    if (!frame || !frame.previewPixels || !state.isPickingBase || state.isBusy) return;
    const rect = previewCanvas.getBoundingClientRect();
    const u = (e.clientX - rect.left) / Math.max(rect.width, 1);
    const v = (e.clientY - rect.top) / Math.max(rect.height, 1);
    const src = C.sourceCoordinates(u, v, frame.recipe);
    const sampled = C.sampleFilmBase(frame.previewPixels, frame.previewWidth, frame.previewHeight, src.u, src.v);
    state.isPickingBase = false;
    applyRecipeMutation(frame, (f) => {
      f.recipe.hasCustomFilmBase = true;
      f.recipe.customFilmBaseR = sampled[0];
      f.recipe.customFilmBaseG = sampled[1];
      f.recipe.customFilmBaseB = sampled[2];
    });
  });

  document.querySelectorAll(".mode-seg-btn").forEach((btn) => {
    btn.addEventListener("click", () => {
      const frame = getActiveFrame();
      if (!frame || state.isBusy) return;
      const mode = Number(btn.dataset.mode);
      applyRecipeMutation(frame, (f) => { f.recipe.conversionModel = mode; });
    });
  });

  previewCanvas.addEventListener("webglcontextrestored", () => {
    const frame = getActiveFrame();
    if (frame && frame.previewPixels) {
      state.uploadedFrameId = null;
      scheduleRender();
    }
  });

  // Tone / Colour tabs inside the fine-tune drawer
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
  for (const s of SLIDERS) {
    const input = $(s.id);
    const meta = input.previousElementSibling;

    const beginSliderSession = () => {
      const frame = getActiveFrame();
      if (!frame) return;
      if (!sliderUndoSession || sliderUndoSession.frameId !== frame.id) {
        flushPendingSliderUndo();
        sliderUndoSession = { frameId: frame.id, before: cloneRecipe(frame.recipe) };
      }
    };

    input.addEventListener("pointerdown", beginSliderSession);
    input.addEventListener("input", () => {
      const frame = getActiveFrame();
      if (!frame || state.isBusy) return;
      beginSliderSession();
      frame.recipe[s.key] = parseFloat(input.value);
      syncControlsFromRecipe();
      scheduleRender();
      scheduleActiveThumbRefresh();
      clearTimeout(sliderUndoCommitTimer);
      sliderUndoCommitTimer = setTimeout(flushPendingSliderUndo, 450);
    });
    input.addEventListener("change", flushPendingSliderUndo);

    const resetSlider = () => {
      const frame = getActiveFrame();
      if (!frame || state.isBusy) return;
      applyRecipeMutation(frame, (f) => { f.recipe[s.key] = s.def; });
    };
    input.addEventListener("dblclick", resetSlider);
    if (meta) meta.addEventListener("dblclick", resetSlider);
  }

  // Export format & sliders
  document.querySelectorAll(".fmt-seg-btn").forEach((btn) => {
    btn.addEventListener("click", () => {
      state.exportFormat = btn.dataset.fmt;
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

  exportBtn.addEventListener("click", exportSingleFrame);
  btnBatchFolder.addEventListener("click", () => exportBatch({ toFolder: true }));
  btnBatchZip.addEventListener("click", () => exportBatch({ toFolder: false }));

  // Film Metadata & Naming persistence
  function syncMetadataInputs() {
    metaStock.value = state.metadata.filmStock || "";
    metaIso.value = state.metadata.iso || "";
    metaCamera.value = state.metadata.camera || "";
    metaLens.value = state.metadata.lens || "";
    metaNotes.value = state.metadata.notes || "";
    metaTemplate.value = state.metadata.template || "{name}_Unmask";
    updateMetadataBadge();
  }

  const metaBindings = [
    [metaStock, "filmStock"],
    [metaIso, "iso"],
    [metaCamera, "camera"],
    [metaLens, "lens"],
    [metaNotes, "notes"],
    [metaTemplate, "template"],
  ];
  for (const [el, key] of metaBindings) {
    if (!el) continue;
    el.addEventListener("input", () => {
      state.metadata[key] = el.value;
      persistMetadata();
      updateMetadataBadge();
      updateExportUI();
    });
  }

  btnClearMeta.addEventListener("click", () => {
    state.metadata = { filmStock: "", iso: "", camera: "", lens: "", notes: "", template: "{name}_Unmask" };
    persistMetadata();
    syncMetadataInputs();
    updateExportUI();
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
        announce(`Copied ${text} to clipboard.`);
        clearTimeout(timer);
        timer = setTimeout(() => {
          copyBtn.removeAttribute("data-copied");
          if (label) label.textContent = "Copy";
          announce("");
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

  // Keyboard shortcuts (strictly guarded against text input and interactive control focus)
  window.addEventListener("keydown", (e) => {
    if (isTextInputElement(e.target)) return;
    const mod = e.metaKey || e.ctrlKey;
    const key = e.key.toLowerCase();
    const target = e.target instanceof Element ? e.target : null;
    const inFilmstrip = !!(target && filmstripStrip && filmstripStrip.contains(target));
    const isInteractiveControl = !!(
      target &&
      target.closest('input, textarea, select, [contenteditable="true"], [role="tab"], button, a, summary')
    );

    if (e.key === "\\" && getActiveFrame() && !mod && !e.altKey) {
      e.preventDefault();
      toggleBeforeAfter();
    } else if (e.key === "Escape" && state.isPickingBase) {
      state.isPickingBase = false;
      syncControlsFromRecipe();
    } else if (
      (e.key === "ArrowLeft" || e.key === "ArrowRight") &&
      !mod &&
      !e.altKey &&
      state.frames.length >= 2 &&
      (inFilmstrip || !isInteractiveControl)
    ) {
      e.preventDefault();
      navigateFrame(e.key === "ArrowRight" ? 1 : -1, e.shiftKey);
    } else if (mod && key === "z" && !e.altKey) {
      e.preventDefault();
      performUndoRedo(e.shiftKey);
    } else if (e.ctrlKey && !e.metaKey && key === "y") {
      e.preventDefault();
      performUndoRedo(true);
    } else if (mod && e.shiftKey && key === "c" && getActiveFrame()) {
      e.preventDefault();
      copySettings();
    } else if (mod && e.shiftKey && key === "v" && state.copiedSettings) {
      e.preventDefault();
      pasteSettings();
    } else if (mod && e.shiftKey && key === "s" && state.frames.length >= 2) {
      e.preventDefault();
      syncSettings();
    } else if (mod && e.altKey && key === "a" && state.frames.length >= 2) {
      e.preventDefault();
      state.selectedIds = new Set(state.frames.map((f) => f.id));
      renderFilmstrip();
      updateRollBarUI();
      updateExportUI();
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
      navigator.serviceWorker.register("./sw.js", { updateViaCache: "none" }).catch(() => {});
    });
  }

  // Initial state
  syncMetadataInputs();
  statusPill.textContent = `${renderer.backend} · Ready`;
  drawHistogram(null);
  syncControlsFromRecipe();
})();
