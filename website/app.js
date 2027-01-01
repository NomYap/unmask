/* Unmask v0.3.5 Web Studio Controller
   100% client-side GPU + on-demand Camera RAW. Zero uploads.
   Integrates window.UnmaskConverter, window.UnmaskRawDecoder, and window.UnmaskEncoders. */

(function () {
  "use strict";

  const C = window.UnmaskConverter;
  const R = window.UnmaskRawDecoder || null;
  const E = window.UnmaskEncoders || null;

  const SAMPLE_URL = "./assets/sample-barbican.jpg?v=0.3.5";
  const SAMPLE_TITLE = "Barbican_Conservatory";
  const SAMPLE_FILENAME = "Barbican_Conservatory.jpg";
  const PREVIEW_MAX_DIM = 1800;
  const THUMB_MAX_DIM = 240;
  const MAX_RESIDENT_PREVIEWS = 3;
  const MAX_UNDO_HISTORY = 60;
  const META_STORAGE_KEY = "unmask.web.metadata.v1";
  const THEME_STORAGE_KEY = "unmask.web.theme.v1";
  const ROLL_TIP_STORAGE_KEY = "unmask.web.rolltip.v1";

  const FALLBACK_RAW_EXTENSIONS = new Set([
    "nef", "nrw", "cr2", "cr3", "arw", "dng", "raf", "orf",
    "rw2", "pef", "srw", "erf", "3fr", "fff", "iiq", "mos", "rwl", "x3f",
  ]);
  const STANDARD_IMAGE_EXTENSIONS = new Set(["jpg", "jpeg", "png", "webp", "tif", "tiff"]);

  const COPYABLE_ADJUSTMENT_KEYS = [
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
  ];

  const COPYABLE_KEYS = [
    ...COPYABLE_ADJUSTMENT_KEYS,
    "hasCustomFilmBase",
    "customFilmBaseR",
    "customFilmBaseG",
    "customFilmBaseB",
  ];

  const ZIP_MEMORY_WARN_BYTES = 1.5 * 1024 * 1024 * 1024;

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
  let previewLoadController = null;
  let sliderUndoSession = null;
  let sliderUndoCommitTimer = null;
  let thumbRefreshTimer = null;
  let demoHintTimer = null;
  let hudFeedbackTimer = null;
  let sizeEstimateTimer = null;
  let sizeEstimateEpoch = 0;

  function loadRollTipDismissed() {
    try {
      return localStorage.getItem(ROLL_TIP_STORAGE_KEY) === "1";
    } catch {
      return false;
    }
  }

  function persistRollTipDismissed() {
    try {
      localStorage.setItem(ROLL_TIP_STORAGE_KEY, "1");
    } catch {
      /* ignore storage errors */
    }
  }

  const state = {
    frames: [],
    activeId: null,
    selectedIds: new Set(),
    selectionAnchorId: null,
    useRollAnalysis: false,
    rollTipDismissed: loadRollTipDismissed(),
    rollStats: null,
    copiedSettings: null,
    undoStack: [],
    redoStack: [],
    showingBefore: false,
    demoPendingReveal: false,
    demoHintVisible: false,
    isPickingBase: false,
    isPickingNeutral: false,
    isCropping: false,
    isFullscreen: false,
    zoomLevel: 0,
    panX: 0,
    panY: 0,
    panDrag: null,
    hudFeedback: "",
    cropDraft: null,
    cropAspect: "free",
    cropDrag: null,
    exportFormat: "jpeg",
    exportQuality: 98,
    exportScale: 100,
    sizeSamples: new Map(),
    lastFormatSample: new Map(),
    isBusy: false,
    activeAbort: null,
    uploadedFrameId: null,
    sampleBlob: null,
    metadata: loadPersistedMetadata(),
  };

  // ---------- DOM References ----------
  const $ = (id) => document.getElementById(id);
  const studioShell = $("studioShell") || document.querySelector(".studio-shell");
  const stageSurface = $("stageSurface") || document.querySelector(".stage-surface");
  const previewCanvas = $("previewCanvas");
  const histCanvas = $("histogramCanvas");
  const stageCol = $("stageCol");
  const emptyState = $("emptyState");
  const rawNotice = $("rawNotice");
  const rawNoticeText = $("rawNoticeText");
  const btnNoticeSample = $("btnNoticeSample");
  const btnNoticeMac = $("btnNoticeMac");
  const isMacOS = /Mac/i.test((navigator && (navigator.platform || navigator.userAgent)) || "");
  const hudPill = $("hudPill");
  const demoRevealPill = $("demoRevealPill");
  const btnDemoReveal = $("btnDemoReveal");
  const demoHintPill = $("demoHintPill");
  const btnDismissDemoHint = $("btnDismissDemoHint");
  const stateBadge = $("stateBadge");
  const statusPill = $("statusPill");
  const stageInfo = $("stageInfo");
  const fileInput = $("fileInput");
  const baseChip = $("baseChip");
  const baseSwatch = $("baseSwatch");
  const baseModeLabel = $("baseModeLabel");
  const exportBtn = $("exportBtn");
  const exportFilename = $("exportFilename");
  const exportMeta = $("exportMeta") || $("exportDims");
  const btnThemeToggle = $("btnThemeToggle");
  const btnFullscreen = $("btnFullscreen");
  const themeColorMetas = Array.from(document.querySelectorAll('meta[name="theme-color"]'));
  const darkMediaQuery = window.matchMedia ? window.matchMedia("(prefers-color-scheme: dark)") : null;
  const qualityRow = $("qualityRow");
  const editCountBadge = $("editCountBadge");
  const metaActiveBadge = $("metaActiveBadge");
  const liveAnnounce = $("liveAnnounce");

  const btnUndo = $("btnUndo");
  const btnRedo = $("btnRedo");
  const btnTrySample = $("btnTrySample");
  const btnBeforeAfter = $("btnBeforeAfter");
  const btnFlipH = $("btnFlipH");
  const btnRotateCCW = $("btnRotateCCW");
  const btnRotate = $("btnRotate");
  const btnCrop = $("btnCrop");
  const btnPickBase = $("btnPickBase");
  const btnPickNeutral = $("btnPickNeutral");
  const btnZoom = $("btnZoom");
  const zoomLabel = $("zoomLabel");
  const btnReset = $("btnReset");
  const btnResetBase = $("btnResetBase");
  const rollTip = $("rollTip");
  const btnDismissRollTip = $("btnDismissRollTip");

  const cropBar = $("cropBar");
  const btnCropApply = $("btnCropApply");
  const btnCropApplyRoll = $("btnCropApplyRoll");
  const btnCropReset = $("btnCropReset");
  const btnCropCancel = $("btnCropCancel");
  const cropOverlay = $("cropOverlay");
  const cropBox = $("cropBox");
  const cropMaskTop = $("cropMaskTop");
  const cropMaskBottom = $("cropMaskBottom");
  const cropMaskLeft = $("cropMaskLeft");
  const cropMaskRight = $("cropMaskRight");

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

  const metaEmbed = $("metaEmbed");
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

  function isCpuFallbackBackend() {
    return !renderer || !String(renderer.backend || "").includes("WebGL2");
  }

  function readyStatusLabel() {
    return isCpuFallbackBackend() ? "Local · CPU mode" : "Local · Ready";
  }

  function statusPrefix() {
    return isCpuFallbackBackend() ? "Local · CPU mode" : "Local";
  }

  // ---------- Utilities ----------
  function escapeHtml(str) {
    return String(str).replace(/[&<>"']/g, (ch) => ({
      "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;",
    }[ch]));
  }

  function normalizeCropRect(crop) {
    if (C && typeof C.normalizeCrop === "function") {
      return C.normalizeCrop(crop);
    }
    if (!crop || typeof crop !== "object") return null;
    let x = Number(crop.x), y = Number(crop.y), w = Number(crop.w), h = Number(crop.h);
    if (!Number.isFinite(x) || !Number.isFinite(y) || !Number.isFinite(w) || !Number.isFinite(h)) return null;
    x = Math.min(Math.max(x, 0), 0.95);
    y = Math.min(Math.max(y, 0), 0.95);
    w = Math.min(Math.max(w, 0.05), 1 - x);
    h = Math.min(Math.max(h, 0.05), 1 - y);
    if (x <= 0.001 && y <= 0.001 && w >= 0.999 && h >= 0.999) return null;
    return { x, y, w, h };
  }

  function cloneCrop(crop) {
    return crop && typeof crop === "object"
      ? { x: crop.x, y: crop.y, w: crop.w, h: crop.h }
      : null;
  }

  function cropsEqual(a, b) {
    const ca = normalizeCropRect(a);
    const cb = normalizeCropRect(b);
    if (!ca && !cb) return true;
    if (!ca || !cb) return false;
    return (
      Math.abs(ca.x - cb.x) <= 1e-4 &&
      Math.abs(ca.y - cb.y) <= 1e-4 &&
      Math.abs(ca.w - cb.w) <= 1e-4 &&
      Math.abs(ca.h - cb.h) <= 1e-4
    );
  }

  function cropKeyFor(crop) {
    const c = normalizeCropRect(crop);
    if (!c) return "full";
    return `${c.x.toFixed(4)},${c.y.toFixed(4)},${c.w.toFixed(4)},${c.h.toFixed(4)}`;
  }

  function cloneRecipe(recipe) {
    const copy = Object.assign({}, recipe);
    copy.crop = cloneCrop(recipe ? recipe.crop : null);
    return copy;
  }

  function recipesEqual(a, b) {
    if (!a || !b) return false;
    const keys = new Set([...Object.keys(a), ...Object.keys(b)]);
    for (const k of keys) {
      if (k === "crop") {
        if (!cropsEqual(a.crop, b.crop)) return false;
      } else if (typeof a[k] === "number" && typeof b[k] === "number") {
        if (Math.abs(a[k] - b[k]) > 1e-5) return false;
      } else if (a[k] !== b[k]) {
        return false;
      }
    }
    return true;
  }

  function getOutputDimsForFrame(frame, recipeOverride) {
    const recipe = recipeOverride || frame.recipe;
    const scale = state.exportScale / 100.0;
    if (C && typeof C.getCroppedDimensions === "function") {
      return C.getCroppedDimensions(frame.nativeWidth, frame.nativeHeight, recipe, scale);
    }
    const turns = (((recipe.rotationQuarterTurns || 0) % 4) + 4) % 4;
    const fullW = turns % 2 === 1 ? frame.nativeHeight : frame.nativeWidth;
    const fullH = turns % 2 === 1 ? frame.nativeWidth : frame.nativeHeight;
    const crop = normalizeCropRect(recipe.crop);
    const cropW = crop ? Math.max(1, Math.round(fullW * crop.w)) : fullW;
    const cropH = crop ? Math.max(1, Math.round(fullH * crop.h)) : fullH;
    return {
      width: Math.max(1, Math.round(cropW * scale)),
      height: Math.max(1, Math.round(cropH * scale)),
      fullWidth: fullW,
      fullHeight: fullH,
    };
  }

  function formatFileSize(bytes, approximate = true) {
    if (!Number.isFinite(bytes) || bytes <= 0) return "";
    const prefix = approximate ? "~" : "";
    if (bytes >= 1e6) {
      return `${prefix}${(bytes / 1e6).toFixed(1)} MB`;
    }
    return `${prefix}${Math.max(1, Math.round(bytes / 1e3))} KB`;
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
    const stock = state.metadata.embed === false
      ? ""
      : sanitizeFilenamePart(state.metadata.filmStock || "").replace(/\s+/g, "_");
    const num = String(Math.max(1, index1Based || 1)).padStart(2, "0");
    const date = formatDateStamp();

    let base = template
      .replace(/\{name\}/gi, () => stem)
      .replace(/\{n\}/gi, () => num)
      .replace(/\{stock\}/gi, () => stock)
      .replace(/\{date\}/gi, () => date);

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
    const def = { embed: true, filmStock: "", iso: "", camera: "", lens: "", notes: "", template: "{name}_Unmask" };
    try {
      const raw = localStorage.getItem(META_STORAGE_KEY);
      if (!raw) return def;
      const parsed = JSON.parse(raw);
      const merged = Object.assign(def, parsed && typeof parsed === "object" ? parsed : {});
      merged.embed = merged.embed !== false;
      return merged;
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
    if (m.embed === false) {
      return {
        software: "Unmask Web",
        make: rawMeta.make || undefined,
        model: rawMeta.model || undefined,
        lens: rawMeta.lens || undefined,
        iso: rawMeta.iso ? String(rawMeta.iso) : undefined,
        dateTime: rawMeta.timestamp || undefined,
      };
    }
    const camera = (m.camera || "").trim();
    return {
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
  }

  function announce(msg) {
    if (!liveAnnounce) return;
    liveAnnounce.textContent = msg;
  }

  function showNotice(html, { allowSample = false, suggestMac = false } = {}) {
    rawNoticeText.innerHTML = html;
    if (btnNoticeSample) {
      btnNoticeSample.hidden = !allowSample || state.frames.length > 0;
    }
    if (btnNoticeMac) {
      btnNoticeMac.hidden = !(suggestMac && isMacOS);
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
  function recomputeFrameStatsForRecipe(frame) {
    if (!frame) return;
    if (!frame.recipe.hasCustomFilmBase) {
      frame.statsDirty = false;
      if (frame.autoFrameStats) {
        frame.frameStats = frame.autoFrameStats;
      } else if (frame.previewPixels && frame.previewWidth > 0 && frame.previewHeight > 0) {
        frame.frameStats = C.analyzeFrame(frame.previewPixels, frame.previewWidth, frame.previewHeight);
        frame.autoFrameStats = frame.frameStats;
      }
      return;
    }
    if (frame.previewPixels && frame.previewWidth > 0 && frame.previewHeight > 0) {
      const customBase = [
        frame.recipe.customFilmBaseR,
        frame.recipe.customFilmBaseG,
        frame.recipe.customFilmBaseB,
      ];
      frame.frameStats = C.analyzeFrame(frame.previewPixels, frame.previewWidth, frame.previewHeight, { customBase });
      frame.statsDirty = false;
    } else {
      frame.statsDirty = true;
    }
  }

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
      state.showingBefore = false;
      state.demoPendingReveal = false;
      state.demoHintVisible = false;
      pushUndoEntry(changes);
      recomputeRollStats();
      syncControlsFromRecipe();
      scheduleRender();
      if (state.useRollAnalysis) {
        refreshAllThumbnails();
      } else {
        for (let i = 0; i < changes.length; i++) {
          const f = getFrameById(changes[i].id);
          if (f && state.frames.length >= 2) renderThumbnailForFrame(f);
        }
      }
    }
  }

  function performUndoRedo(isRedo) {
    if (state.isBusy) return;
    flushPendingSliderUndo();
    const srcStack = isRedo ? state.redoStack : state.undoStack;
    const dstStack = isRedo ? state.undoStack : state.redoStack;
    if (!srcStack.length) return;
    const entry = srcStack.pop();
    dstStack.push(entry);
    state.showingBefore = false;
    state.demoPendingReveal = false;
    state.demoHintVisible = false;
    if (state.isCropping) {
      state.isCropping = false;
      state.cropDraft = null;
      state.cropDrag = null;
    }

    for (let i = 0; i < entry.changes.length; i++) {
      const ch = entry.changes[i];
      const frame = getFrameById(ch.id);
      if (!frame) continue;
      const prevBase = frame.recipe.hasCustomFilmBase;
      const prevR = frame.recipe.customFilmBaseR;
      const prevG = frame.recipe.customFilmBaseG;
      const prevB = frame.recipe.customFilmBaseB;
      frame.recipe = cloneRecipe(isRedo ? ch.after : ch.before);
      const baseChanged =
        frame.recipe.hasCustomFilmBase !== prevBase ||
        Math.abs(frame.recipe.customFilmBaseR - prevR) > 1e-5 ||
        Math.abs(frame.recipe.customFilmBaseG - prevG) > 1e-5 ||
        Math.abs(frame.recipe.customFilmBaseB - prevB) > 1e-5;
      if (baseChanged) {
        recomputeFrameStatsForRecipe(frame);
      }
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
        throw new Error("RAW support isn’t available in this build.");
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
        const res = await fetch(SAMPLE_URL);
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

  function abortPendingPreviewLoad() {
    if (previewLoadController) {
      try { previewLoadController.abort(); } catch { /* ignore */ }
      previewLoadController = null;
    }
  }

  async function ensureFramePreviewLoaded(frame) {
    if (!frame) return;
    abortPendingPreviewLoad();
    if (frame.previewPixels) {
      frame.lastUsedAt = ++lruClock;
      if (frame.recipe.hasCustomFilmBase && frame.statsDirty) {
        recomputeFrameStatsForRecipe(frame);
        recomputeRollStats();
      }
      if (state.uploadedFrameId !== frame.id) {
        renderer.uploadSource(frame.previewPixels, frame.previewWidth, frame.previewHeight);
        state.uploadedFrameId = frame.id;
      }
      scheduleRender();
      return;
    }

    const epoch = ++reloadEpoch;
    const ac = new AbortController();
    previewLoadController = ac;
    statusPill.textContent = `Reloading ${frame.title}…`;
    try {
      let decoded;
      if (frame.isSample) {
        if (state.sampleBlob) {
          decoded = await C.decodeViaBrowserImage(state.sampleBlob);
        } else {
          decoded = await C.decodeViaBrowserImage(SAMPLE_URL);
        }
      } else {
        decoded = await decodeSourceFile(frame.file, {
          halfSize: true,
          maxDim: PREVIEW_MAX_DIM,
          signal: ac.signal,
        });
      }
      if (ac.signal.aborted || epoch !== reloadEpoch || state.activeId !== frame.id) return;

      const prev = C.downsampleFloatRGBA(decoded.pixels, decoded.width, decoded.height, PREVIEW_MAX_DIM);
      frame.previewPixels = prev.pixels;
      frame.previewWidth = prev.width;
      frame.previewHeight = prev.height;
      frame.lastUsedAt = ++lruClock;
      enforcePreviewBudget(frame.id);

      if (frame.recipe.hasCustomFilmBase) {
        recomputeFrameStatsForRecipe(frame);
        recomputeRollStats();
      }

      renderer.uploadSource(frame.previewPixels, frame.previewWidth, frame.previewHeight);
      state.uploadedFrameId = frame.id;
      syncControlsFromRecipe();
      scheduleRender();
    } catch (err) {
      if ((err && err.name === "AbortError") || ac.signal.aborted || epoch !== reloadEpoch) return;
      showNotice(
        `<strong>Couldn’t reload ${escapeHtml(frame.fileName)}.</strong> ${escapeHtml(err && err.message ? err.message : err)}`,
        { suggestMac: frame.isRaw }
      );
      statusPill.textContent = `${statusPrefix()} · Error`;
    } finally {
      if (previewLoadController === ac) {
        previewLoadController = null;
      }
      if (frame.isRaw) {
        window.UnmaskRawDecoder?.releaseMemory?.();
      }
    }
  }

  // ---------- UI Sync ----------
  function setControlsEnabled(enabled) {
    const dis = !enabled || state.isBusy;
    for (const btn of [btnBeforeAfter, btnFlipH, btnRotateCCW, btnRotate, btnCrop, btnPickBase, btnZoom, btnReset, exportBtn]) {
      if (btn) btn.disabled = dis;
    }
    const frame = getActiveFrame();
    if (btnPickNeutral) {
      btnPickNeutral.disabled = dis || !frame || frame.recipe.conversionModel === 2;
    }
    for (const s of SLIDERS) $(s.id).disabled = dis;
    document.querySelectorAll(".mode-seg-btn").forEach((b) => { b.disabled = dis; });
    document.querySelectorAll(".fmt-seg-btn").forEach((b) => { b.disabled = state.isBusy; });
    const slQualityEl = $("slQuality");
    const slScaleEl = $("slScale");
    if (slQualityEl) slQualityEl.disabled = state.isBusy;
    if (slScaleEl) slScaleEl.disabled = state.isBusy;
    updateUndoRedoButtons();
  }

  function syncDemoPills() {
    const loaded = !!getActiveFrame();
    if (demoRevealPill) {
      demoRevealPill.hidden = !(loaded && state.demoPendingReveal && state.showingBefore && !state.isCropping);
    }
    if (demoHintPill) {
      demoHintPill.hidden = !(loaded && state.demoHintVisible && !state.showingBefore && !state.isCropping && !state.isPickingBase);
    }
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
        ? "Roll Analysis: On"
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
    if (rollTip) {
      rollTip.hidden = !(count >= 2 && !state.useRollAnalysis && !state.rollTipDismissed);
    }
  }

  function showHudFeedback(msg, durationMs = 2200) {
    state.hudFeedback = msg || "";
    clearTimeout(hudFeedbackTimer);
    if (state.hudFeedback) {
      hudFeedbackTimer = setTimeout(() => {
        state.hudFeedback = "";
        syncControlsFromRecipe();
      }, durationMs);
    }
    syncControlsFromRecipe();
  }

  function clearHudFeedback() {
    if (state.hudFeedback) {
      state.hudFeedback = "";
      clearTimeout(hudFeedbackTimer);
    }
  }

  function getZoomScaleForLevel(level) {
    if (level <= 0) return 1;
    const frame = getActiveFrame();
    const baseW = previewCanvas ? previewCanvas.offsetWidth : 0;
    const baseH = previewCanvas ? previewCanvas.offsetHeight : 0;
    let scale100 = 2.0;
    if (frame && baseW > 2 && baseH > 2) {
      const pw = frame.previewWidth || previewCanvas.width || baseW;
      const ph = frame.previewHeight || previewCanvas.height || baseH;
      const nativeRatio = Math.max(pw / baseW, ph / baseH);
      scale100 = Math.min(3.0, Math.max(2.0, nativeRatio));
    }
    return level === 1 ? scale100 : scale100 * 2.0;
  }

  function clampPan(px, py, scale) {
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
    const loaded = !!getActiveFrame();
    const level = loaded && !state.isCropping ? state.zoomLevel : 0;
    const isPickingAny = loaded && (state.isPickingBase || state.isPickingNeutral);
    if (level <= 0) {
      state.panX = 0;
      state.panY = 0;
      state.panDrag = null;
      previewCanvas.style.transform = "";
      previewCanvas.classList.remove("is-zoomed", "is-panning");
    } else {
      const scale = getZoomScaleForLevel(level);
      const clamped = clampPan(state.panX, state.panY, scale);
      state.panX = clamped.x;
      state.panY = clamped.y;
      previewCanvas.style.transform = `translate(${state.panX.toFixed(1)}px, ${state.panY.toFixed(1)}px) scale(${scale.toFixed(4)})`;
      previewCanvas.classList.toggle("is-zoomed", !isPickingAny);
      if (isPickingAny) previewCanvas.classList.remove("is-panning");
    }
    if (btnZoom) {
      const label = level === 1 ? "100%" : (level === 2 ? "200%" : "Fit");
      if (zoomLabel) zoomLabel.textContent = label;
      btnZoom.classList.toggle("btn-active", level > 0);
      btnZoom.setAttribute("aria-pressed", String(level > 0));
      btnZoom.setAttribute("aria-label", `Zoom preview (currently ${label})`);
    }
  }

  function resetZoom(shouldSync = true) {
    state.zoomLevel = 0;
    state.panX = 0;
    state.panY = 0;
    state.panDrag = null;
    if (shouldSync) {
      applyZoomTransform();
    } else {
      previewCanvas.style.transform = "";
      previewCanvas.classList.remove("is-zoomed", "is-panning");
    }
  }

  function setZoomLevel(nextLevel, focusClientPt) {
    const frame = getActiveFrame();
    if (!frame || state.isBusy || state.isCropping) return;
    const target = ((nextLevel % 3) + 3) % 3;
    if (target === 0) {
      resetZoom(true);
      announce("Zoom reset to Fit.");
      return;
    }
    const prevScale = getZoomScaleForLevel(state.zoomLevel);
    const nextScale = getZoomScaleForLevel(target);
    if (focusClientPt && previewCanvas) {
      const rect = previewCanvas.getBoundingClientRect();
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
    announce(target === 1 ? "Zoomed to 100%." : "Zoomed to 200%.");
  }

  function cycleZoom() {
    setZoomLevel((state.zoomLevel + 1) % 3);
  }

  function syncControlsFromRecipe() {
    const frame = getActiveFrame();
    const loaded = !!frame;
    const recipe = frame ? frame.recipe : C.defaultRecipe();

    if (studioShell) {
      studioShell.classList.toggle("has-frame", state.frames.length > 0);
    }
    if (btnTrySample) {
      btnTrySample.hidden = state.frames.length === 0;
    }
    if (btnNoticeSample && state.frames.length > 0) {
      btnNoticeSample.hidden = true;
    }
    if (loaded && recipe.conversionModel === 2 && state.isPickingNeutral) {
      state.isPickingNeutral = false;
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

    const isShowingNeg = loaded && state.showingBefore;
    btnBeforeAfter.classList.toggle("btn-active-amber", isShowingNeg);
    btnBeforeAfter.setAttribute("aria-pressed", String(isShowingNeg));
    const baSpan = btnBeforeAfter.querySelector("span");
    if (baSpan) {
      baSpan.textContent = isShowingNeg ? "Viewing Negative" : "Before / After";
    }

    const isFlipped = loaded && recipe.flipHorizontal;
    btnFlipH.classList.toggle("btn-active", isFlipped);
    btnFlipH.setAttribute("aria-pressed", String(isFlipped));

    const deg = (((recipe.rotationQuarterTurns % 4) + 4) % 4) * 90;
    const isRotated = loaded && deg !== 0;
    if (btnRotateCCW) {
      btnRotateCCW.classList.toggle("btn-active", isRotated);
      btnRotateCCW.setAttribute("aria-pressed", String(isRotated));
      btnRotateCCW.title = deg
        ? `Rotate left 90° · now ${deg}° (⌘[ / Ctrl+[)`
        : "Rotate left 90° (⌘[ / Ctrl+[)";
      btnRotateCCW.setAttribute(
        "aria-label",
        deg ? `Rotate 90 degrees counter-clockwise (currently ${deg} degrees)` : "Rotate 90 degrees counter-clockwise"
      );
    }
    btnRotate.classList.toggle("btn-active", isRotated);
    btnRotate.setAttribute("aria-pressed", String(isRotated));
    btnRotate.title = deg
      ? `Rotate right 90° · now ${deg}° (⌘] / Ctrl+])`
      : "Rotate right 90° (⌘] / Ctrl+])";
    btnRotate.setAttribute(
      "aria-label",
      deg ? `Rotate 90 degrees clockwise (currently ${deg} degrees)` : "Rotate 90 degrees clockwise"
    );

    const hasCrop = loaded && !!normalizeCropRect(recipe.crop);
    if (btnCrop) {
      btnCrop.classList.toggle("btn-active-amber", loaded && state.isCropping);
      btnCrop.classList.toggle("btn-active", hasCrop && !state.isCropping);
      btnCrop.setAttribute("aria-pressed", String(loaded && state.isCropping));
    }
    if (cropBar) {
      cropBar.hidden = !(loaded && state.isCropping);
    }
    if (btnCropApplyRoll) {
      btnCropApplyRoll.hidden = state.frames.length < 2;
      btnCropApplyRoll.disabled = state.isBusy;
    }
    if (cropOverlay) {
      cropOverlay.hidden = !(loaded && state.isCropping);
    }

    const isPickingBase = loaded && state.isPickingBase;
    const isPickingNeutral = loaded && state.isPickingNeutral && recipe.conversionModel !== 2;
    const isPickingAny = isPickingBase || isPickingNeutral;
    btnPickBase.classList.toggle("btn-active-amber", isPickingBase);
    btnPickBase.setAttribute("aria-pressed", String(isPickingBase));
    if (btnPickNeutral) {
      btnPickNeutral.classList.toggle("btn-active-amber", isPickingNeutral);
      btnPickNeutral.setAttribute("aria-pressed", String(isPickingNeutral));
    }
    previewCanvas.classList.toggle("picking", isPickingAny);
    btnResetBase.hidden = !(loaded && recipe.hasCustomFilmBase);

    if (stateBadge) {
      if (!loaded) {
        stateBadge.hidden = true;
      } else {
        stateBadge.hidden = false;
        const isNeg = state.showingBefore;
        stateBadge.classList.toggle("is-negative", isNeg);
        stateBadge.textContent = isNeg ? "Original Negative" : "Positive";
      }
    }

    if (!loaded) {
      hudPill.classList.remove("visible", "amber");
      stageInfo.textContent = "Ready · Drop RAW, TIFF, JPEG, PNG, or a whole folder";
    } else {
      const idx = state.frames.findIndex((f) => f.id === frame.id);
      const countPrefix = state.frames.length >= 2 ? `[${idx + 1}/${state.frames.length}] ` : "";
      const rawTag = frame.isRaw ? "14-bit RAW · " : "";
      stageInfo.textContent = `${countPrefix}${frame.title} · ${rawTag}${frame.nativeWidth} × ${frame.nativeHeight} px · Local`;

      if (state.isCropping && state.cropDraft) {
        const draftDims = getOutputDimsForFrame(frame, Object.assign({}, recipe, { crop: state.cropDraft }));
        hudPill.textContent = `Crop · ${draftDims.width} × ${draftDims.height} px · Enter to apply · Esc to cancel`;
        hudPill.classList.add("visible", "amber");
      } else if (isPickingBase) {
        hudPill.textContent = "Click the blank film border (the unexposed edge) · Esc to cancel";
        hudPill.classList.add("visible", "amber");
      } else if (isPickingNeutral) {
        hudPill.textContent = "Click a white or grey surface to balance colour (Esc to cancel)";
        hudPill.classList.add("visible", "amber");
      } else if (state.hudFeedback) {
        hudPill.textContent = state.hudFeedback;
        hudPill.classList.add("visible");
        hudPill.classList.remove("amber");
      } else {
        hudPill.classList.remove("visible", "amber");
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

  function updateBaseSwatch() {
    const frame = getActiveFrame();
    const stats = effectiveStatsFor(frame);
    if (!frame || !stats) {
      baseModeLabel.textContent = "Auto Frame";
      baseChip.classList.remove("is-custom");
      baseSwatch.style.background = "";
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
    if (!metaActiveBadge) return;
    const m = state.metadata;
    const stock = (m.filmStock || "").trim();
    const iso = (m.iso || "").trim();
    const camera = (m.camera || "").trim();
    const lens = (m.lens || "").trim();
    const notes = (m.notes || "").trim();
    const hasMeta = Boolean(stock || iso || camera || lens || notes);

    if (m.embed === false) {
      metaActiveBadge.hidden = false;
      metaActiveBadge.textContent = "Off";
      metaActiveBadge.title = "Film details won’t be embedded";
      metaActiveBadge.classList.remove("edit-badge-teal");
      metaActiveBadge.classList.add("edit-badge-muted");
      return;
    }

    metaActiveBadge.classList.remove("edit-badge-muted");
    metaActiveBadge.classList.add("edit-badge-teal");

    if (!hasMeta) {
      metaActiveBadge.hidden = true;
      metaActiveBadge.textContent = "";
      metaActiveBadge.title = "";
      return;
    }

    const parts = [];
    if (stock) parts.push(stock);
    if (iso) parts.push(`ISO ${iso}`);
    if (!parts.length && camera) parts.push(camera);
    if (!parts.length && lens) parts.push(lens);
    if (!parts.length && notes) parts.push("Notes");
    const summary = parts.join(" · ");
    metaActiveBadge.hidden = false;
    metaActiveBadge.textContent = summary;
    metaActiveBadge.title = summary;
  }

  function estimateSingleFrameBytes(frame, outW, outH) {
    const outArea = Math.max(1, outW * outH);
    const fmt = state.exportFormat;
    if (fmt === "tiff") {
      return { bytes: outArea * 6 + 4096, approximate: false };
    }
    const q = state.exportQuality;
    const cropKey = cropKeyFor(state.isCropping && state.cropDraft ? state.cropDraft : frame.recipe.crop);
    const exactKey = `${frame.id}|${fmt}|${fmt === "jpeg" ? q : 0}|${cropKey}`;
    const exp = fmt === "jpeg" ? 0.92 : 0.95;

    const exact = state.sizeSamples.get(exactKey);
    if (exact && exact.prevArea > 0) {
      return {
        bytes: exact.bytes * Math.pow(outArea / exact.prevArea, exp),
        approximate: true,
      };
    }

    // Immediate smooth estimate while debounced toBlob sample is pending
    const fallbackKey = `${frame.id}|${fmt}`;
    const prevSample = state.lastFormatSample.get(fallbackKey);
    if (prevSample && prevSample.prevArea > 0) {
      let scaled = prevSample.bytes * Math.pow(outArea / prevSample.prevArea, exp);
      if (fmt === "jpeg" && prevSample.quality !== q) {
        const qCurve = (val) => Math.exp((val - 80) * 0.048);
        scaled *= qCurve(q) / qCurve(prevSample.quality);
      }
      return { bytes: Math.max(4096, scaled), approximate: true };
    }

    // First-paint heuristic before first positive preview renders
    if (fmt === "png") {
      return { bytes: outArea * 1.9, approximate: true };
    }
    const jpegBpp = 0.14 * Math.exp((q - 75) * 0.048);
    return { bytes: Math.max(4096, outArea * jpegBpp), approximate: true };
  }

  function scheduleExportSizeSample() {
    clearTimeout(sizeEstimateTimer);
    const frame = getActiveFrame();
    if (!frame || state.exportFormat === "tiff" || state.showingBefore || state.isCropping) return;
    if (!previewCanvas.width || !previewCanvas.height) return;

    const epoch = ++sizeEstimateEpoch;
    const fmt = state.exportFormat;
    const q = state.exportQuality;
    const cropKey = cropKeyFor(frame.recipe.crop);
    const exactKey = `${frame.id}|${fmt}|${fmt === "jpeg" ? q : 0}|${cropKey}`;
    const fallbackKey = `${frame.id}|${fmt}`;

    sizeEstimateTimer = setTimeout(() => {
      const current = getActiveFrame();
      if (
        epoch !== sizeEstimateEpoch ||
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
          if (!blob || epoch !== sizeEstimateEpoch) return;
          const entry = { bytes: blob.size, prevArea, quality: q };
          state.sizeSamples.set(exactKey, entry);
          state.lastFormatSample.set(fallbackKey, entry);
          if (state.sizeSamples.size > 48) {
            const firstKey = state.sizeSamples.keys().next().value;
            state.sizeSamples.delete(firstKey);
          }
          if (getActiveFrame()?.id === frame.id && state.exportFormat === fmt) {
            updateExportUI();
          }
        }, mime, qualityArg);
      } catch {
        /* ignore canvas taint/toBlob issues */
      }
    }, 120);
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
      exportBtn.textContent = "Export Photo";
      if (exportFilename) {
        exportFilename.hidden = true;
        exportFilename.textContent = "";
        exportFilename.title = "";
      }
      if (exportMeta) exportMeta.textContent = "Open a negative to export it";
      return;
    }

    const idx = state.frames.findIndex((f) => f.id === frame.id) + 1;
    const outName = formatExportFilename(frame, idx, ext);
    if (exportFilename) {
      exportFilename.hidden = false;
      exportFilename.textContent = outName;
      exportFilename.title = outName;
    }
    const fmtLabel =
      state.exportFormat === "tiff"
        ? "16-bit TIFF"
        : state.exportFormat === "png"
          ? "PNG"
          : "JPEG";
    exportBtn.textContent = state.isBusy ? "Exporting…" : `Export ${fmtLabel}`;

    const activeRecipe = state.isCropping && state.cropDraft
      ? Object.assign({}, frame.recipe, { crop: state.cropDraft })
      : frame.recipe;
    const dims = getOutputDimsForFrame(frame, activeRecipe);
    const est = estimateSingleFrameBytes(frame, dims.width, dims.height);
    const sizeText = formatFileSize(est.bytes, est.approximate);

    if (exportMeta) {
      exportMeta.textContent = sizeText
        ? `${dims.width} × ${dims.height} px · ${sizeText}`
        : `${dims.width} × ${dims.height} px`;
    }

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
      btnBatchZip.title = `Download ${targetNoun} as one .zip file`;
    } else {
      btnBatchZip.textContent = `Export ${targetNoun} as .ZIP`;
      btnBatchZip.title = `Download ${targetNoun} as one .zip file`;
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
      const viewportRecipe = state.showingBefore
        ? Object.assign({}, current.recipe, { isConverted: false })
        : current.recipe;
      renderer.render(viewportRecipe, stats, state.isCropping ? { ignoreCrop: true } : undefined);
      const hist = renderer.computeHistogram();
      drawHistogram(hist);
      statusPill.textContent = `${statusPrefix()} · ${current.nativeWidth}×${current.nativeHeight}`;
      if (state.isCropping) {
        syncCropOverlayGeometry();
      } else if (!state.showingBefore) {
        scheduleExportSizeSample();
      }
    });
  }

  // ---------- Interactive Non-Destructive Crop Helpers ----------
  function getCropAspectTargetRatio(frame, aspectKey) {
    if (aspectKey === "3:2") return 3 / 2;
    if (aspectKey === "4:5") return 4 / 5;
    if (aspectKey === "1:1") return 1;
    if (aspectKey === "original" && frame) {
      const dims = getOutputDimsForFrame(frame, Object.assign({}, frame.recipe, { crop: null }));
      return dims.fullWidth / Math.max(dims.fullHeight, 1);
    }
    return null;
  }

  function getPostRotationAspect(frame) {
    if (!frame) return 1.5;
    const dims = getOutputDimsForFrame(frame, Object.assign({}, frame.recipe, { crop: null }));
    return dims.fullWidth / Math.max(dims.fullHeight, 1);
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
    let x = Math.max(0, Math.min(1 - w, cx - w * 0.5));
    let y = Math.max(0, Math.min(1 - h, cy - h * 0.5));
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
    if (!state.isCropping || !state.cropDraft || !cropOverlay || !stageSurface) return;
    const sRect = stageSurface.getBoundingClientRect();
    const cRect = previewCanvas.getBoundingClientRect();
    if (cRect.width < 2 || cRect.height < 2) return;

    cropOverlay.style.left = `${cRect.left - sRect.left}px`;
    cropOverlay.style.top = `${cRect.top - sRect.top}px`;
    cropOverlay.style.width = `${cRect.width}px`;
    cropOverlay.style.height = `${cRect.height}px`;

    const { x, y, w, h } = state.cropDraft;
    const xPct = `${(x * 100).toFixed(3)}%`;
    const yPct = `${(y * 100).toFixed(3)}%`;
    const wPct = `${(w * 100).toFixed(3)}%`;
    const hPct = `${(h * 100).toFixed(3)}%`;
    const rPct = `${((1 - x - w) * 100).toFixed(3)}%`;
    const bPct = `${((1 - y - h) * 100).toFixed(3)}%`;
    const bTop = `${((y + h) * 100).toFixed(3)}%`;
    const rLeft = `${((x + w) * 100).toFixed(3)}%`;

    cropBox.style.left = xPct;
    cropBox.style.top = yPct;
    cropBox.style.width = wPct;
    cropBox.style.height = hPct;

    cropMaskTop.style.left = "0%";
    cropMaskTop.style.top = "0%";
    cropMaskTop.style.width = "100%";
    cropMaskTop.style.height = yPct;

    cropMaskBottom.style.left = "0%";
    cropMaskBottom.style.top = bTop;
    cropMaskBottom.style.width = "100%";
    cropMaskBottom.style.height = bPct;

    cropMaskLeft.style.left = "0%";
    cropMaskLeft.style.top = yPct;
    cropMaskLeft.style.width = xPct;
    cropMaskLeft.style.height = hPct;

    cropMaskRight.style.left = rLeft;
    cropMaskRight.style.top = yPct;
    cropMaskRight.style.width = rPct;
    cropMaskRight.style.height = hPct;
  }

  function enterCropMode() {
    const frame = getActiveFrame();
    if (!frame || state.isBusy) return;
    flushPendingSliderUndo();
    clearHudFeedback();
    resetZoom(false);
    state.isPickingBase = false;
    state.isPickingNeutral = false;
    state.showingBefore = false;
    state.demoPendingReveal = false;
    state.demoHintVisible = false;
    state.isCropping = true;
    state.cropAspect = "free";
    state.cropDraft = cloneCrop(frame.recipe.crop) || { x: 0.035, y: 0.035, w: 0.93, h: 0.93 };
    updateCropAspectButtons();
    syncControlsFromRecipe();
    scheduleRender();
  }

  function cancelCropMode() {
    if (!state.isCropping) return;
    state.isCropping = false;
    state.cropDraft = null;
    state.cropDrag = null;
    syncControlsFromRecipe();
    scheduleRender();
  }

  function applyCropToTargets(targets, sourceFrame) {
    if (!state.isCropping || !state.cropDraft) return;
    const normalized = normalizeCropRect(state.cropDraft);
    const src = sourceFrame || getActiveFrame();
    const srcRecipe = src ? cloneRecipe(src.recipe) : null;
    state.isCropping = false;
    state.cropDraft = null;
    state.cropDrag = null;
    applyRecipeMutation(targets, (f) => {
      f.recipe.crop = srcRecipe && normalized
        ? transformCropBetweenOrientations(normalized, srcRecipe, f.recipe)
        : cloneCrop(normalized);
    });
    // Ensure fresh render & export size sample even if crop matched prior value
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

    // Corner handles: anchor opposite corner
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

    // Edge handles with locked aspect ratio
    if (action === "w" || action === "e") {
      const anchorX = action === "w" ? start.x + start.w : start.x;
      const signX = action === "w" ? -1 : 1;
      const cy = start.y + start.h * 0.5;
      const maxW = signX < 0 ? anchorX : (1 - anchorX);
      const maxH = 1.0;
      const capW = Math.min(maxW, maxH * normRatio);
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
    const maxW = 1.0;
    const capH = Math.min(maxH, maxW / normRatio);
    const h = Math.max(minH, Math.min(capH, start.h + signY * dy));
    const w = h * normRatio;
    const y = signY < 0 ? anchorY - h : anchorY;
    const x = Math.max(0, Math.min(1 - w, cx - w * 0.5));
    return { x, y: Math.max(0, Math.min(1 - h, y)), w, h };
  }

  function transformCropForFlipH(crop) {
    const c = normalizeCropRect(crop);
    if (!c) return null;
    return normalizeCropRect({ x: 1 - c.x - c.w, y: c.y, w: c.w, h: c.h });
  }

  function transformCropForRotate(crop, deltaTurns) {
    const c = normalizeCropRect(crop);
    if (!c) return null;
    const d = ((deltaTurns % 4) + 4) % 4;
    if (d === 1) return normalizeCropRect({ x: 1 - c.y - c.h, y: c.x, w: c.h, h: c.w });
    if (d === 3) return normalizeCropRect({ x: c.y, y: 1 - c.x - c.w, w: c.h, h: c.w });
    if (d === 2) return normalizeCropRect({ x: 1 - c.x - c.w, y: 1 - c.y - c.h, w: c.w, h: c.h });
    return c;
  }

  function transformCropBetweenOrientations(crop, srcRecipe, dstRecipe) {
    let c = normalizeCropRect(crop);
    if (!c) return null;
    const srcFlip = Boolean(srcRecipe && srcRecipe.flipHorizontal);
    const dstFlip = Boolean(dstRecipe && dstRecipe.flipHorizontal);
    const srcTurns = srcRecipe ? (((srcRecipe.rotationQuarterTurns || 0) % 4) + 4) % 4 : 0;
    const dstTurns = dstRecipe ? (((dstRecipe.rotationQuarterTurns || 0) % 4) + 4) % 4 : 0;
    if (srcFlip === dstFlip && srcTurns === dstTurns) return cloneCrop(c);
    // Map source display crop -> sensor space -> target display space
    if (srcFlip) c = transformCropForFlipH(c);
    if (srcTurns) c = transformCropForRotate(c, -srcTurns);
    if (dstTurns) c = transformCropForRotate(c, dstTurns);
    if (dstFlip) c = transformCropForFlipH(c);
    return c;
  }

  // ---------- Frame Selection & Roll Actions ----------
  function selectFrame(frameId, opts = {}) {
    if (state.isBusy) return;
    const frame = getFrameById(frameId);
    if (!frame) return;
    flushPendingSliderUndo();
    clearHudFeedback();
    resetZoom(false);
    state.activeId = frame.id;
    state.showingBefore = false;
    state.demoPendingReveal = false;
    state.demoHintVisible = false;
    state.isCropping = false;
    state.cropDraft = null;
    state.cropDrag = null;
    if (!opts.keepSelection) {
      state.selectedIds = new Set([frame.id]);
      state.selectionAnchorId = frame.id;
    } else if (!state.selectedIds.has(frame.id)) {
      state.selectedIds.add(frame.id);
    }
    state.isPickingBase = false;
    state.isPickingNeutral = false;
    renderFilmstrip();
    syncControlsFromRecipe();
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
      state.showingBefore = false;
      state.demoPendingReveal = false;
      state.demoHintVisible = false;
      state.isPickingBase = false;
      state.isPickingNeutral = false;
      state.isCropping = false;
      clearHudFeedback();
      resetZoom(false);
      state.cropDraft = null;
      state.cropDrag = null;
      state.sizeSamples.clear();
      state.lastFormatSample.clear();
      state.undoStack.length = 0;
      state.redoStack.length = 0;
      state.renderer?.clearSource?.();
      window.UnmaskRawDecoder?.releaseMemory?.();
      drawHistogram(null);
      statusPill.textContent = readyStatusLabel();
      renderFilmstrip();
      syncControlsFromRecipe();
      return;
    }

    if (removeSet.has(state.activeId) || !getActiveFrame()) {
      const nextIdx = Math.min(Math.max(0, oldActiveIdx), state.frames.length - 1);
      const next = state.frames[nextIdx];
      state.activeId = next.id;
      state.showingBefore = false;
      state.demoPendingReveal = false;
      state.demoHintVisible = false;
      state.isCropping = false;
      state.cropDraft = null;
      state.cropDrag = null;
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
    state.showingBefore = false;
    state.demoPendingReveal = false;
    state.demoHintVisible = false;
    state.isPickingBase = false;
    state.isPickingNeutral = false;
    state.isCropping = false;
    state.cropDraft = null;
    state.cropDrag = null;
    clearHudFeedback();
    resetZoom(false);
    if (state.frames.length > 0) {
      removeFramesByIds(state.frames.map((f) => f.id));
    } else {
      state.renderer?.clearSource?.();
      window.UnmaskRawDecoder?.releaseMemory?.();
    }
  }

  function applySharedSettings(src, frame) {
    for (const k of COPYABLE_ADJUSTMENT_KEYS) {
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
        recomputeFrameStatsForRecipe(frame);
      }
    }
  }

  function copySettings() {
    if (state.isBusy) return;
    const active = getActiveFrame();
    if (!active) return;
    const copied = {};
    for (const k of COPYABLE_KEYS) {
      copied[k] = active.recipe[k];
    }
    state.copiedSettings = copied;
    updateRollBarUI();
    announce(`Copied settings from ${active.title}.`);
    const orig = btnCopySettings.textContent;
    btnCopySettings.textContent = "Copied";
    setTimeout(() => { btnCopySettings.textContent = orig; }, 1100);
  }

  function pasteSettings() {
    if (state.isBusy || !state.copiedSettings) return;
    const targets = getSelectedFramesInOrder();
    if (!targets.length) return;
    applyRecipeMutation(targets, (frame) => {
      applySharedSettings(state.copiedSettings, frame);
    });
    announce(`Pasted settings to ${targets.length} frame${targets.length > 1 ? "s" : ""}.`);
  }

  function syncSettings() {
    if (state.isBusy) return;
    const active = getActiveFrame();
    if (!active || state.frames.length < 2) return;
    const targets = state.selectedIds.size > 1 ? getSelectedFramesInOrder() : state.frames;
    const src = {};
    for (const k of COPYABLE_KEYS) {
      src[k] = active.recipe[k];
    }
    applyRecipeMutation(targets, (frame) => {
      if (frame.id === active.id) return;
      applySharedSettings(src, frame);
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
        const res = await fetch(SAMPLE_URL);
        if (!res.ok) throw new Error(`HTTP ${res.status}`);
        const blob = await res.blob();
        state.sampleBlob = blob;
        decoded = await C.decodeViaBrowserImage(blob);
      } catch {
        decoded = await C.decodeViaBrowserImage(SAMPLE_URL);
      }

      const hasUserFrames = state.frames.some((f) => !f.isSample);
      if (!hasUserFrames) {
        // Replace existing sample-only state for a clean demo
        clearAllFrames();
      }
      const frame = createFrameFromDecoded(decoded, {
        title: SAMPLE_TITLE,
        fileName: SAMPLE_FILENAME,
        file: null,
        isSample: true,
        isRaw: false,
      });
      state.frames.push(frame);
      recomputeRollStats();
      renderThumbnailForFrame(frame);
      selectFrame(frame.id);

      // Open interactive sample demo on original orange negative with Convert to Positive reveal
      state.showingBefore = true;
      state.demoPendingReveal = true;
      state.demoHintVisible = false;
      syncControlsFromRecipe();
      scheduleRender();

      if (studioShell && typeof studioShell.scrollIntoView === "function") {
        const sr = studioShell.getBoundingClientRect();
        if (sr.bottom > window.innerHeight || sr.top < 56) {
          const reduced = window.matchMedia && window.matchMedia("(prefers-reduced-motion: reduce)").matches;
          studioShell.scrollIntoView({ behavior: reduced ? "auto" : "smooth", block: "nearest" });
        }
      }

      if (hasUserFrames) {
        announce("Sample negative added to your roll. Click Convert to Positive to see it.");
      } else {
        announce("Sample negative loaded. Click Convert to Positive to see it.");
      }
    } catch {
      showNotice(`<strong>Couldn’t load the sample negative.</strong> You can still drop in any RAW, TIFF, JPEG, PNG, or WebP file.`);
      statusPill.textContent = readyStatusLabel();
    }
  }

  async function importFiles(rawFiles) {
    if (state.isBusy) return;
    const files = Array.from(rawFiles || []).filter(isSupportedFile);
    if (!files.length) {
      showNotice(
        `<strong>No film scans found.</strong> Unmask opens camera RAW (NEF, CR3, ARW, DNG and more), TIFF, JPEG, PNG, and WebP files.`,
        { allowSample: true }
      );
      return;
    }

    // Natural sort so multi-file/folder drops preserve DSC_0001..DSC_0036 order
    files.sort((a, b) => a.name.localeCompare(b.name, undefined, { numeric: true, sensitivity: "base" }));

    hideNotice();
    abortPendingPreviewLoad();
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
          showProgress("Loading RAW support…", null, countStr);
          statusPill.textContent = "Loading RAW support…";
        } else {
          showProgress(`Opening ${file.name}…`, i / files.length, countStr);
          statusPill.textContent = `Opening ${file.name}…`;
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
            state.showingBefore = false;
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
      window.UnmaskRawDecoder?.releaseMemory?.();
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
      const hasRawFailure = failedNames.some((n) => isRawFileName(n));
      showNotice(
        `<strong>Couldn’t open ${failedNames.length} file${failedNames.length > 1 ? "s" : ""}</strong> (${sample}${more}). Unmask opens camera RAW (NEF, CR3, ARW, DNG and more), TIFF, JPEG, PNG, and WebP.`,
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

  function estimateBatchExportBytes(targets) {
    let total = 0;
    for (let i = 0; i < targets.length; i++) {
      const f = targets[i];
      const dims = getOutputDimsForFrame(f);
      total += estimateSingleFrameBytes(f, dims.width, dims.height).bytes;
    }
    return total;
  }

  async function computeBlobCrc32(blob) {
    if (
      E &&
      typeof E.crc32Update === "function" &&
      typeof E.crc32Finish === "function" &&
      typeof blob.stream === "function"
    ) {
      const reader = blob.stream().getReader();
      let crc = 0xffffffff;
      try {
        while (true) {
          const { done, value } = await reader.read();
          if (done) break;
          if (value && value.byteLength > 0) {
            crc = E.crc32Update(crc, value);
          }
        }
      } finally {
        reader.releaseLock();
      }
      return E.crc32Finish(crc);
    }
    if (!E || typeof E.crc32 !== "function") {
      throw new Error("ZIP export isn’t available.");
    }
    const buf = new Uint8Array(await blob.arrayBuffer());
    return E.crc32(buf);
  }

  async function resolveUniqueFolderFilename(dirHandle, desiredName, usedNames) {
    const dotIdx = desiredName.lastIndexOf(".");
    const base = dotIdx > 0 ? desiredName.slice(0, dotIdx) : desiredName;
    const ext = dotIdx > 0 ? desiredName.slice(dotIdx) : "";
    let candidate = desiredName;
    let suffix = 2;
    while (true) {
      let exists = false;
      try {
        await dirHandle.getFileHandle(candidate, { create: false });
        exists = true;
      } catch {
        exists = false;
      }
      if (!exists) {
        if (usedNames) usedNames.add(candidate.toLowerCase());
        return candidate;
      }
      do {
        candidate = `${base}_${suffix}${ext}`;
        suffix += 1;
      } while (usedNames && usedNames.has(candidate.toLowerCase()));
    }
  }

  async function renderFrameExportBlob(frame, signal, onProgress, exportOpts, recipeSnapshot) {
    const opts = exportOpts || {
      format: state.exportFormat,
      quality: state.exportQuality,
      scale: state.exportScale,
    };
    const recipeSrc = recipeSnapshot || frame.recipe;
    const full = await decodeFrameFullResolution(frame, signal, onProgress);
    try {
      // Viewport Before/After preview must never leak into exported files
      const exportRecipe = recipeSrc.isConverted
        ? recipeSrc
        : Object.assign({}, recipeSrc, { isConverted: true });
      if (exportRecipe.hasCustomFilmBase && frame.statsDirty) {
        const customBase = [
          exportRecipe.customFilmBaseR,
          exportRecipe.customFilmBaseG,
          exportRecipe.customFilmBaseB,
        ];
        const sample = C.downsampleFloatRGBA(full.pixels, full.width, full.height, PREVIEW_MAX_DIM);
        frame.frameStats = C.analyzeFrame(sample.pixels, sample.width, sample.height, { customBase });
        frame.statsDirty = false;
      }
      const stats = effectiveStatsFor(frame);
      const metadata = buildExportMetadata(frame);
      if (opts.format === "tiff") {
        if (!E || typeof E.encodeTIFF16 !== "function") {
          throw new Error("16-bit TIFF export isn’t loaded.");
        }
        const scale = Math.min(Math.max(opts.scale / 100.0, 0.25), 1.0);
        const res16 = C.renderToRGBA16(
          full.pixels,
          full.width,
          full.height,
          exportRecipe,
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
        exportRecipe,
        stats,
        opts.format,
        opts.quality / 100.0,
        opts.scale / 100.0,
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
    abortPendingPreviewLoad();

    const exportOpts = {
      format: state.exportFormat,
      quality: state.exportQuality,
      scale: state.exportScale,
    };
    const recipeSnapshot = cloneRecipe(frame.recipe);

    const ac = new AbortController();
    state.isBusy = true;
    state.activeAbort = ac;
    setControlsEnabled(true);
    updateExportUI();

    const ext = exportOpts.format === "png" ? "png" : (exportOpts.format === "tiff" ? "tif" : "jpg");
    const idx = state.frames.findIndex((f) => f.id === frame.id) + 1;
    const outName = formatExportFilename(frame, idx, ext);

    try {
      showProgress(`Rendering full-resolution ${outName}…`, null, "");
      const blob = await renderFrameExportBlob(frame, ac.signal, (stage, msg) => {
        showProgress(msg || `Decoding ${frame.fileName}…`, null, "");
      }, exportOpts, recipeSnapshot);
      if (!ac.signal.aborted) {
        triggerBlobDownload(blob, outName);
        announce(`Exported ${outName}.`);
      }
    } catch (err) {
      if (!err || err.name !== "AbortError") {
        showNotice(
          `<strong>Export failed.</strong> ${escapeHtml(err && err.message ? err.message : err)}`,
          { suggestMac: frame.isRaw }
        );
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
    abortPendingPreviewLoad();

    const exportOpts = {
      format: state.exportFormat,
      quality: state.exportQuality,
      scale: state.exportScale,
    };
    const targetSnapshots = targets.map((f) => ({
      frame: f,
      recipe: cloneRecipe(f.recipe),
    }));

    let dirHandle = null;
    if (toFolder && supportsDirPicker) {
      try {
        dirHandle = await window.showDirectoryPicker({ mode: "readwrite" });
      } catch (err) {
        if (err && err.name === "AbortError") return;
        showNotice(`<strong>Couldn’t open that folder.</strong> You can export the roll as a .zip instead.`);
        return;
      }
    }

    if (!dirHandle) {
      const estBytes = estimateBatchExportBytes(targets);
      if (estBytes > ZIP_MEMORY_WARN_BYTES) {
        const estGB = (estBytes / (1024 * 1024 * 1024)).toFixed(1);
        const tip = supportsDirPicker
          ? "For big 16-bit TIFF rolls, <strong>Save All to Folder…</strong> avoids the browser’s memory limits."
          : "For big 16-bit TIFF rolls, try smaller batches, switch to JPEG, or use the Mac app.";
        showNotice(
          `<strong>This .zip will be large (about ${estGB} GB).</strong> ${tip}`,
          { suggestMac: true }
        );
      }
    }

    const ac = new AbortController();
    state.isBusy = true;
    state.activeAbort = ac;
    setControlsEnabled(true);
    updateExportUI();

    const ext = exportOpts.format === "png" ? "png" : (exportOpts.format === "tiff" ? "tif" : "jpg");
    const usedNames = new Set();
    const zipEntries = [];
    let exported = 0;

    try {
      for (let i = 0; i < targetSnapshots.length; i++) {
        if (ac.signal.aborted) break;
        const { frame, recipe } = targetSnapshots[i];
        const rollIndex = state.frames.findIndex((f) => f.id === frame.id) + 1;
        let outName = formatExportFilename(frame, rollIndex, ext, usedNames);
        if (dirHandle) {
          outName = await resolveUniqueFolderFilename(dirHandle, outName, usedNames);
        }
        const countStr = `${i + 1} / ${targetSnapshots.length}`;
        showProgress(`Exporting ${outName}…`, i / targetSnapshots.length, countStr);

        let blob;
        try {
          blob = await renderFrameExportBlob(frame, ac.signal, (_stage, msg) => {
            showProgress(msg || `Decoding ${frame.fileName}…`, i / targetSnapshots.length, countStr);
          }, exportOpts, recipe);
        } finally {
          if (frame.isRaw) {
            window.UnmaskRawDecoder?.releaseMemory?.();
          }
        }
        if (ac.signal.aborted) break;

        if (dirHandle) {
          const fh = await dirHandle.getFileHandle(outName, { create: true });
          const writable = await fh.createWritable();
          await writable.write(blob);
          await writable.close();
        } else {
          const crc = await computeBlobCrc32(blob);
          zipEntries.push({ name: outName, blob, size: blob.size, crc });
        }

        exported += 1;
        showProgress(`Exported ${outName}`, (i + 1) / targetSnapshots.length, countStr);
        await new Promise((r) => setTimeout(r, 0));
      }

      if (!ac.signal.aborted && !dirHandle && zipEntries.length > 0) {
        if (!E || typeof E.buildStoreZip !== "function") {
          throw new Error("ZIP export isn’t available.");
        }
        showProgress("Packaging Unmask_Roll.zip…", 0.98, `${zipEntries.length} files`);
        const zipBlob = E.buildStoreZip(zipEntries);
        const stockPart = state.metadata.embed === false
          ? ""
          : sanitizeFilenamePart(state.metadata.filmStock || "").replace(/\s+/g, "_");
        const zipName = stockPart ? `${stockPart}_Unmask.zip` : "Unmask_Roll.zip";
        triggerBlobDownload(zipBlob, zipName);
        announce(`Exported ${exported} frames to ${zipName}.`);
      } else if (!ac.signal.aborted && dirHandle && exported > 0) {
        announce(`Saved ${exported} frames to your folder.`);
        statusPill.textContent = `Saved ${exported} frames to folder`;
      }
    } catch (err) {
      if (!err || err.name !== "AbortError") {
        showNotice(
          `<strong>Batch export failed.</strong> ${escapeHtml(err && err.message ? err.message : err)}`,
          { suggestMac: targets.some((f) => f.isRaw) }
        );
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

  function revealDemoPositive(showHint = true) {
    if (!getActiveFrame() || state.isBusy) return;
    const wasDemo = state.demoPendingReveal;
    state.showingBefore = false;
    state.demoPendingReveal = false;
    if (wasDemo && showHint) {
      state.demoHintVisible = true;
      clearTimeout(demoHintTimer);
      demoHintTimer = setTimeout(() => {
        state.demoHintVisible = false;
        syncDemoPills();
      }, 7500);
    }
    syncControlsFromRecipe();
    scheduleRender();
    if (wasDemo) announce("Sample converted to a positive.");
  }

  function toggleBeforeAfter() {
    const frame = getActiveFrame();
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

  function rotateActiveFrame(deltaTurns) {
    const frame = getActiveFrame();
    if (!frame || state.isBusy) return;
    if (state.isCropping) cancelCropMode();
    applyRecipeMutation(frame, (f) => {
      // Pipeline applies rotation then display-horizontal flip (R*F = F*R^-1)
      const effectiveDelta = f.recipe.flipHorizontal ? -deltaTurns : deltaTurns;
      f.recipe.rotationQuarterTurns = (((f.recipe.rotationQuarterTurns + effectiveDelta) % 4) + 4) % 4;
      if (f.recipe.crop) {
        f.recipe.crop = transformCropForRotate(f.recipe.crop, deltaTurns);
      }
    });
  }

  if (btnDemoReveal) {
    btnDemoReveal.addEventListener("click", () => revealDemoPositive(true));
  }
  if (btnDismissDemoHint) {
    btnDismissDemoHint.addEventListener("click", () => {
      state.demoHintVisible = false;
      clearTimeout(demoHintTimer);
      syncDemoPills();
    });
  }

  btnBeforeAfter.addEventListener("click", toggleBeforeAfter);

  function flipActiveFrameHorizontal() {
    const frame = getActiveFrame();
    if (!frame || state.isBusy) return;
    if (state.isCropping) cancelCropMode();
    applyRecipeMutation(frame, (f) => {
      f.recipe.flipHorizontal = !f.recipe.flipHorizontal;
      if (f.recipe.crop) {
        f.recipe.crop = transformCropForFlipH(f.recipe.crop);
      }
    });
  }

  btnFlipH.addEventListener("click", flipActiveFrameHorizontal);

  // ---------- Light / Dark Theme Toggle ----------
  function getEffectiveTheme() {
    const explicit = document.documentElement.getAttribute("data-theme");
    if (explicit === "dark" || explicit === "light") return explicit;
    return darkMediaQuery && darkMediaQuery.matches ? "dark" : "light";
  }

  function syncThemeUI() {
    const effective = getEffectiveTheme();
    const isDark = effective === "dark";
    const explicit = document.documentElement.getAttribute("data-theme");
    themeColorMetas.forEach((meta) => {
      if (explicit === "dark" || explicit === "light") {
        meta.setAttribute("content", isDark ? "#111113" : "#FAF8F4");
      } else {
        const media = meta.getAttribute("media") || "";
        if (media.includes("dark")) meta.setAttribute("content", "#111113");
        else if (media.includes("light")) meta.setAttribute("content", "#FAF8F4");
        else meta.setAttribute("content", isDark ? "#111113" : "#FAF8F4");
      }
    });
    if (btnThemeToggle) {
      const label = isDark ? "Switch to light mode" : "Switch to dark mode";
      btnThemeToggle.setAttribute("aria-label", label);
      btnThemeToggle.setAttribute("aria-pressed", String(isDark));
      btnThemeToggle.title = label;
    }
  }

  function setThemePreference(theme) {
    if (theme === "dark" || theme === "light") {
      document.documentElement.setAttribute("data-theme", theme);
      try {
        localStorage.setItem(THEME_STORAGE_KEY, theme);
      } catch {
        /* ignore storage errors */
      }
    } else {
      document.documentElement.removeAttribute("data-theme");
      try {
        localStorage.removeItem(THEME_STORAGE_KEY);
      } catch {
        /* ignore storage errors */
      }
    }
    syncThemeUI();
  }

  (function initTheme() {
    try {
      const saved = localStorage.getItem(THEME_STORAGE_KEY);
      if (saved === "dark" || saved === "light") {
        document.documentElement.setAttribute("data-theme", saved);
      }
    } catch {
      /* ignore */
    }
    syncThemeUI();
  })();

  if (btnThemeToggle) {
    btnThemeToggle.addEventListener("click", () => {
      const next = getEffectiveTheme() === "dark" ? "light" : "dark";
      setThemePreference(next);
      announce(next === "dark" ? "Dark mode on" : "Light mode on");
    });
  }

  if (darkMediaQuery && typeof darkMediaQuery.addEventListener === "function") {
    darkMediaQuery.addEventListener("change", () => {
      if (!document.documentElement.getAttribute("data-theme")) {
        syncThemeUI();
      }
    });
  }

  // ---------- Fullscreen Darkroom Mode (Native + CSS Fallback) ----------
  function isNativeFullscreen() {
    return Boolean(
      studioShell &&
      (document.fullscreenElement === studioShell || document.webkitFullscreenElement === studioShell)
    );
  }

  function syncFullscreenUI() {
    const active = state.isFullscreen || isNativeFullscreen();
    state.isFullscreen = active;
    if (studioShell) {
      studioShell.classList.toggle("is-fullscreen", active);
    }
    document.body.classList.toggle("studio-fullscreen-lock", active);
    if (btnFullscreen) {
      btnFullscreen.classList.toggle("btn-active", active);
      btnFullscreen.setAttribute("aria-pressed", String(active));
      const label = active ? "Exit fullscreen" : "Enter fullscreen";
      btnFullscreen.setAttribute("aria-label", label);
      btnFullscreen.title = active ? "Exit fullscreen darkroom (F or Esc)" : "Toggle fullscreen darkroom (F)";
    }
    if (state.isCropping) {
      requestAnimationFrame(() => syncCropOverlayGeometry());
    } else if (state.zoomLevel > 0) {
      requestAnimationFrame(() => applyZoomTransform());
    }
  }

  function enterFullscreen() {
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

  if (btnFullscreen) {
    btnFullscreen.addEventListener("click", toggleFullscreen);
  }

  function handleNativeFullscreenChange() {
    if (isNativeFullscreen()) {
      state.isFullscreen = true;
    } else if (state.isFullscreen && !document.fullscreenElement && !document.webkitFullscreenElement) {
      state.isFullscreen = false;
    }
    syncFullscreenUI();
  }
  document.addEventListener("fullscreenchange", handleNativeFullscreenChange);
  document.addEventListener("webkitfullscreenchange", handleNativeFullscreenChange);

  if (btnRotateCCW) {
    btnRotateCCW.addEventListener("click", () => rotateActiveFrame(-1));
  }

  btnRotate.addEventListener("click", () => rotateActiveFrame(1));

  if (btnCrop) {
    btnCrop.addEventListener("click", () => {
      if (!getActiveFrame() || state.isBusy) return;
      if (state.isCropping) {
        cancelCropMode();
      } else {
        enterCropMode();
      }
    });
  }

  document.querySelectorAll(".crop-aspect-btn").forEach((btn) => {
    btn.addEventListener("click", () => {
      const frame = getActiveFrame();
      if (!frame || !state.isCropping || !state.cropDraft) return;
      state.cropAspect = btn.dataset.aspect || "free";
      updateCropAspectButtons();
      const targetRatio = getCropAspectTargetRatio(frame, state.cropAspect);
      if (targetRatio) {
        state.cropDraft = fitAspectCrop(state.cropDraft, targetRatio, getPostRotationAspect(frame));
      }
      syncControlsFromRecipe();
      syncCropOverlayGeometry();
    });
  });

  if (btnCropApply) {
    btnCropApply.addEventListener("click", () => {
      const frame = getActiveFrame();
      if (frame) applyCropToTargets(frame);
    });
  }

  if (btnCropApplyRoll) {
    btnCropApplyRoll.addEventListener("click", () => {
      if (state.frames.length >= 2) {
        applyCropToTargets(state.frames, getActiveFrame());
        announce(`Cropped all ${state.frames.length} frames.`);
      }
    });
  }

  if (btnCropReset) {
    btnCropReset.addEventListener("click", () => {
      if (!state.isCropping) return;
      state.cropAspect = "free";
      state.cropDraft = { x: 0, y: 0, w: 1, h: 1 };
      updateCropAspectButtons();
      syncControlsFromRecipe();
      syncCropOverlayGeometry();
    });
  }

  if (btnCropCancel) {
    btnCropCancel.addEventListener("click", cancelCropMode);
  }

  if (cropOverlay) {
    cropOverlay.addEventListener("pointerdown", (e) => {
      const frame = getActiveFrame();
      if (!frame || !state.isCropping || !state.cropDraft) return;
      const handleEl = e.target instanceof Element ? e.target.closest("[data-crop-action]") : null;
      if (!handleEl) return;
      const action = handleEl.dataset.cropAction;
      const rect = cropOverlay.getBoundingClientRect();
      if (rect.width < 2 || rect.height < 2) return;
      e.preventDefault();
      state.cropDrag = {
        action,
        pointerId: e.pointerId,
        startX: e.clientX,
        startY: e.clientY,
        rectW: rect.width,
        rectH: rect.height,
        startCrop: cloneCrop(state.cropDraft),
      };
      try { cropOverlay.setPointerCapture(e.pointerId); } catch { /* ignore */ }
    });

    cropOverlay.addEventListener("pointermove", (e) => {
      if (!state.cropDrag || e.pointerId !== state.cropDrag.pointerId) return;
      const frame = getActiveFrame();
      if (!frame || !state.isCropping) return;
      const d = state.cropDrag;
      const dx = (e.clientX - d.startX) / d.rectW;
      const dy = (e.clientY - d.startY) / d.rectH;
      state.cropDraft = applyCropDrag(d.action, d.startCrop, dx, dy, frame);
      syncCropOverlayGeometry();
      const draftDims = getOutputDimsForFrame(frame, Object.assign({}, frame.recipe, { crop: state.cropDraft }));
      hudPill.textContent = `Crop · ${draftDims.width} × ${draftDims.height} px · Enter to apply · Esc to cancel`;
      updateExportUI();
    });

    const endCropDrag = (e) => {
      if (!state.cropDrag || e.pointerId !== state.cropDrag.pointerId) return;
      try { cropOverlay.releasePointerCapture(e.pointerId); } catch { /* ignore */ }
      state.cropDrag = null;
    };
    cropOverlay.addEventListener("pointerup", endCropDrag);
    cropOverlay.addEventListener("pointercancel", endCropDrag);
  }

  if (typeof ResizeObserver === "function" && stageSurface) {
    const ro = new ResizeObserver(() => {
      if (state.isCropping) syncCropOverlayGeometry();
      else if (state.zoomLevel > 0) applyZoomTransform();
    });
    ro.observe(stageSurface);
    ro.observe(previewCanvas);
  }
  window.addEventListener("resize", () => {
    if (state.isCropping) syncCropOverlayGeometry();
    else if (state.zoomLevel > 0) applyZoomTransform();
  });

  if (btnZoom) {
    btnZoom.addEventListener("click", cycleZoom);
  }

  function togglePickNeutral() {
    const frame = getActiveFrame();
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

  if (btnPickNeutral) {
    btnPickNeutral.addEventListener("click", togglePickNeutral);
  }

  btnPickBase.addEventListener("click", () => {
    if (!getActiveFrame() || state.isBusy) return;
    if (state.isCropping) cancelCropMode();
    clearHudFeedback();
    state.showingBefore = false;
    state.demoPendingReveal = false;
    state.demoHintVisible = false;
    state.isPickingNeutral = false;
    state.isPickingBase = !state.isPickingBase;
    syncControlsFromRecipe();
    scheduleRender();
  });

  btnResetBase.addEventListener("click", () => {
    const frame = getActiveFrame();
    if (!frame || state.isBusy) return;
    state.isPickingBase = false;
    state.isPickingNeutral = false;
    hideNotice();
    applyRecipeMutation(frame, (f) => {
      f.recipe.hasCustomFilmBase = false;
      recomputeFrameStatsForRecipe(f);
    });
  });

  btnReset.addEventListener("click", () => {
    const frame = getActiveFrame();
    if (!frame || state.isBusy) return;
    state.isPickingBase = false;
    state.isPickingNeutral = false;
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
    if (state.useRollAnalysis) {
      state.rollTipDismissed = true;
      persistRollTipDismissed();
    }
    recomputeRollStats();
    syncControlsFromRecipe();
    scheduleRender();
    refreshAllThumbnails();
  });

  if (btnDismissRollTip) {
    btnDismissRollTip.addEventListener("click", () => {
      state.rollTipDismissed = true;
      persistRollTipDismissed();
      updateRollBarUI();
    });
  }

  btnCopySettings.addEventListener("click", copySettings);
  btnPasteSettings.addEventListener("click", pasteSettings);
  btnSyncRoll.addEventListener("click", syncSettings);
  btnRemoveFrame.addEventListener("click", () => removeFramesByIds(Array.from(state.selectedIds)));
  btnClearRoll.addEventListener("click", clearAllFrames);

  // Click-drag panning & double-click loupe on previewCanvas
  previewCanvas.addEventListener("pointerdown", (e) => {
    if (e.button !== 0) return;
    if (state.zoomLevel <= 0 || state.isCropping || state.isPickingBase || state.isPickingNeutral) return;
    if (!getActiveFrame() || state.isBusy) return;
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

  previewCanvas.addEventListener("dblclick", (e) => {
    if (!getActiveFrame() || state.isBusy || state.isCropping || state.isPickingBase || state.isPickingNeutral) return;
    e.preventDefault();
    if (state.zoomLevel > 0) {
      resetZoom(true);
      announce("Zoom reset to Fit.");
    } else {
      setZoomLevel(1, { x: e.clientX, y: e.clientY });
    }
  });

  previewCanvas.addEventListener("click", (e) => {
    const frame = getActiveFrame();
    if (!frame || !frame.previewPixels || state.isBusy) return;
    if (!state.isPickingBase && !state.isPickingNeutral) return;
    const rect = previewCanvas.getBoundingClientRect();
    const u = (e.clientX - rect.left) / Math.max(rect.width, 1);
    const v = (e.clientY - rect.top) / Math.max(rect.height, 1);
    const src = C.sourceCoordinates(u, v, frame.recipe);

    if (state.isPickingNeutral) {
      state.isPickingNeutral = false;
      const sample = typeof C.sampleSourcePatchMedian === "function"
        ? C.sampleSourcePatchMedian(frame.previewPixels, frame.previewWidth, frame.previewHeight, src.u, src.v, 4)
        : C.sampleFilmBase(frame.previewPixels, frame.previewWidth, frame.previewHeight, src.u, src.v);
      const activeStats = effectiveStatsFor(frame);
      const res = typeof C.solveNeutralWhiteBalance === "function"
        ? C.solveNeutralWhiteBalance(sample, activeStats, frame.recipe)
        : { ok: false, reason: "unavailable" };

      if (!res || !res.ok) {
        syncControlsFromRecipe();
        if (res && res.reason === "too-dark") {
          showNotice("<strong>That spot is too dark to balance.</strong> Click a grey or white surface.");
          announce("That spot is too dark to balance. Click a grey or white surface.");
        } else if (res && res.reason === "too-bright") {
          showNotice("<strong>That spot is too bright to balance.</strong> Click a mid-grey or shaded white surface.");
          announce("That spot is too bright to balance. Click a mid-grey or shaded white surface.");
        } else if (res && res.reason === "bw-mode") {
          showNotice("<strong>Neutral white balance isn’t used in B&amp;W mode.</strong> Switch to Colour or Soft first.");
          announce("Neutral white balance isn't used in black and white mode.");
        } else {
          showNotice("<strong>Couldn’t balance from that spot.</strong> Click a neutral white or grey surface.");
          announce("Couldn't balance from that spot. Click a neutral white or grey surface.");
        }
        return;
      }

      hideNotice();
      applyRecipeMutation(frame, (f) => {
        f.recipe.temperature = res.temperature;
        f.recipe.tint = res.tint;
      });
      showHudFeedback("White balance matched");
      announce("White balance matched.");
      return;
    }

    const sampled = C.sampleFilmBase(frame.previewPixels, frame.previewWidth, frame.previewHeight, src.u, src.v);
    const [linR, linG, linB] = sampled;
    const isDeadHolder = Math.max(linR, linG, linB) < 0.02;
    const isWhiteBacklight =
      (linR > 0.95 && linG > 0.95 && linB > 0.95) ||
      (Math.min(linR, linG, linB) > 0.85 && Math.max(linR, linG, linB) > 0.95);
    state.isPickingBase = false;

    if (isDeadHolder || isWhiteBacklight) {
      syncControlsFromRecipe();
      showNotice(
        "<strong>That spot doesn’t look like film base.</strong> It looks like the film holder or backlight. Click the blank strip of film just outside the picture, or click <strong>Auto Base</strong>."
      );
      announce("That spot isn’t film base. Click the blank film border, or choose Auto Base.");
      return;
    }

    hideNotice();
    applyRecipeMutation(frame, (f) => {
      f.recipe.hasCustomFilmBase = true;
      f.recipe.customFilmBaseR = linR;
      f.recipe.customFilmBaseG = linG;
      f.recipe.customFilmBaseB = linB;
      recomputeFrameStatsForRecipe(f);
    });
  });

  document.querySelectorAll(".mode-seg-btn").forEach((btn) => {
    btn.addEventListener("click", () => {
      const frame = getActiveFrame();
      if (!frame || state.isBusy) return;
      const mode = Number(btn.dataset.mode);
      if (mode === 2 && state.isPickingNeutral) {
        state.isPickingNeutral = false;
      }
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
      state.showingBefore = false;
      state.demoPendingReveal = false;
      state.demoHintVisible = false;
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
      if (state.isBusy) return;
      state.exportFormat = btn.dataset.fmt;
      updateExportUI();
      scheduleExportSizeSample();
    });
  });

  $("slQuality").addEventListener("input", (e) => {
    if (state.isBusy) return;
    state.exportQuality = parseInt(e.target.value, 10);
    $("slQualityVal").textContent = `${state.exportQuality}%`;
    updateExportUI();
    scheduleExportSizeSample();
  });

  $("slScale").addEventListener("input", (e) => {
    if (state.isBusy) return;
    state.exportScale = parseInt(e.target.value, 10);
    $("slScaleVal").textContent = `${state.exportScale}%`;
    updateExportUI();
  });

  exportBtn.addEventListener("click", exportSingleFrame);
  btnBatchFolder.addEventListener("click", () => exportBatch({ toFolder: true }));
  btnBatchZip.addEventListener("click", () => exportBatch({ toFolder: false }));

  // Film Metadata & Naming persistence
  function syncMetadataInputs() {
    if (metaEmbed) metaEmbed.checked = state.metadata.embed !== false;
    metaStock.value = state.metadata.filmStock || "";
    metaIso.value = state.metadata.iso || "";
    metaCamera.value = state.metadata.camera || "";
    metaLens.value = state.metadata.lens || "";
    metaNotes.value = state.metadata.notes || "";
    metaTemplate.value = state.metadata.template || "{name}_Unmask";
    updateMetadataBadge();
  }

  if (metaEmbed) {
    metaEmbed.addEventListener("change", () => {
      state.metadata.embed = Boolean(metaEmbed.checked);
      persistMetadata();
      updateMetadataBadge();
      updateExportUI();
    });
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
    state.metadata = {
      embed: state.metadata.embed !== false,
      filmStock: "",
      iso: "",
      camera: "",
      lens: "",
      notes: "",
      template: "{name}_Unmask",
    };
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

  // Keyboard shortcuts (strictly guarded against text inputs, sliders, tabs, links & summaries)
  window.addEventListener("keydown", (e) => {
    if (isTextInputElement(e.target)) return;
    const mod = e.metaKey || e.ctrlKey;
    const key = e.key.toLowerCase();
    const target = e.target instanceof Element ? e.target : null;
    const inFilmstrip = !!(target && filmstripStrip && filmstripStrip.contains(target));
    const isInteractiveControl = !!(
      target &&
      target.closest('input, textarea, select, [contenteditable="true"], [role="tab"], a, summary')
    );
    const isInteractiveOrButton = !!(
      target &&
      target.closest('input, textarea, select, [contenteditable="true"], [role="tab"], button, a, summary')
    );

    if (e.key === "\\" && getActiveFrame() && !mod && !e.altKey) {
      e.preventDefault();
      toggleBeforeAfter();
    } else if (e.key === "Escape" && state.isCropping) {
      e.preventDefault();
      cancelCropMode();
    } else if (e.key === "Enter" && state.isCropping && !isInteractiveOrButton) {
      e.preventDefault();
      const frame = getActiveFrame();
      if (frame) applyCropToTargets(frame);
    } else if (key === "c" && !mod && !e.altKey && !e.shiftKey && getActiveFrame() && !state.isBusy && !isInteractiveControl) {
      e.preventDefault();
      if (state.isCropping) cancelCropMode();
      else enterCropMode();
    } else if (key === "h" && !mod && !e.altKey && !e.shiftKey && getActiveFrame() && !state.isBusy && !isInteractiveControl) {
      e.preventDefault();
      flipActiveFrameHorizontal();
    } else if (key === "z" && !mod && !e.altKey && !e.shiftKey && getActiveFrame() && !state.isBusy && !state.isCropping && !isInteractiveControl) {
      e.preventDefault();
      cycleZoom();
    } else if (e.key === "0" && !mod && !e.altKey && !e.shiftKey && getActiveFrame() && !state.isBusy && !state.isCropping && !isInteractiveControl) {
      if (state.zoomLevel !== 0) {
        e.preventDefault();
        resetZoom(true);
        announce("Zoom reset to Fit.");
      }
    } else if (key === "w" && !mod && !e.altKey && !e.shiftKey && getActiveFrame() && !state.isBusy && !isInteractiveControl) {
      const activeFrame = getActiveFrame();
      if (activeFrame && activeFrame.recipe.conversionModel !== 2) {
        e.preventDefault();
        togglePickNeutral();
      }
    } else if (key === "f" && !mod && !e.altKey && !e.shiftKey && !isInteractiveControl) {
      e.preventDefault();
      toggleFullscreen();
    } else if (e.key === "Escape" && state.isPickingBase) {
      state.isPickingBase = false;
      syncControlsFromRecipe();
    } else if (e.key === "Escape" && state.isPickingNeutral) {
      state.isPickingNeutral = false;
      syncControlsFromRecipe();
    } else if (e.key === "Escape" && (state.isFullscreen || isNativeFullscreen())) {
      e.preventDefault();
      exitFullscreen();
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
    } else if (mod && !e.shiftKey && !e.altKey && e.key === "[" && getActiveFrame() && !state.isBusy) {
      e.preventDefault();
      rotateActiveFrame(-1);
    } else if (mod && !e.shiftKey && !e.altKey && e.key === "]" && getActiveFrame() && !state.isBusy) {
      e.preventDefault();
      rotateActiveFrame(1);
    } else if (mod && !e.altKey && key === "e" && getActiveFrame() && !state.isBusy) {
      e.preventDefault();
      if (e.shiftKey && state.frames.length >= 2) {
        exportBatch({ toFolder: supportsDirPicker });
      } else {
        exportSingleFrame();
      }
    } else if (mod && key === "z" && !e.altKey && !state.isBusy) {
      e.preventDefault();
      performUndoRedo(e.shiftKey);
    } else if (e.ctrlKey && !e.metaKey && key === "y" && !state.isBusy) {
      e.preventDefault();
      performUndoRedo(true);
    } else if (mod && e.shiftKey && key === "c" && getActiveFrame() && !state.isBusy) {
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
  statusPill.textContent = readyStatusLabel();
  drawHistogram(null);
  syncControlsFromRecipe();
})();
