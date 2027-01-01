/* Unmask v0.3.7 Web Studio · State, Constants, Recipe/Crop Math, Undo/Redo & Theme
   100% client-side local darkroom. Zero uploads, zero bundler. */

(function () {
  "use strict";

  const S = (window.UnmaskStudio = window.UnmaskStudio || {});

  const C = window.UnmaskConverter;
  const R = window.UnmaskRawDecoder || null;
  const E = window.UnmaskEncoders || null;

  S.C = C;
  S.R = R;
  S.E = E;

  const APP_VERSION = "0.3.7";
  const SAMPLE_URL = "./assets/sample-barbican.jpg?v=0.3.7";
  const SAMPLE_TITLE = "Barbican_Conservatory";
  const SAMPLE_FILENAME = "Barbican_Conservatory.jpg";
  const PREVIEW_MAX_DIM = 1800;
  const THUMB_MAX_DIM = 240;
  const MAX_RESIDENT_PREVIEWS = 3;
  const MAX_UNDO_HISTORY = 60;
  const META_STORAGE_KEY = "unmask.web.metadata.v1";
  const THEME_STORAGE_KEY = "unmask.web.theme.v1";
  const ROLL_TIP_STORAGE_KEY = "unmask.web.rolltip.v1";
  const THEME_COLOR_LIGHT = "#F3F3F5";
  const THEME_COLOR_DARK = "#0A0A0C";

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
  const isMacOS = /Mac/i.test((navigator && (navigator.platform || navigator.userAgent)) || "");

  S.consts = {
    APP_VERSION,
    SAMPLE_URL,
    SAMPLE_TITLE,
    SAMPLE_FILENAME,
    PREVIEW_MAX_DIM,
    THUMB_MAX_DIM,
    MAX_RESIDENT_PREVIEWS,
    MAX_UNDO_HISTORY,
    META_STORAGE_KEY,
    THEME_STORAGE_KEY,
    ROLL_TIP_STORAGE_KEY,
    THEME_COLOR_LIGHT,
    THEME_COLOR_DARK,
    FALLBACK_RAW_EXTENSIONS,
    STANDARD_IMAGE_EXTENSIONS,
    COPYABLE_ADJUSTMENT_KEYS,
    COPYABLE_KEYS,
    ZIP_MEMORY_WARN_BYTES,
    SLIDERS,
    supportsDirPicker,
    isMacOS,
  };

  S.runtime = {
    nextFrameId: 1,
    lruClock: 1,
    renderScheduled: false,
    reloadEpoch: 0,
    previewLoadController: null,
    sliderUndoSession: null,
    sliderUndoCommitTimer: null,
    thumbRefreshTimer: null,
    demoHintTimer: null,
    hudFeedbackTimer: null,
    sizeEstimateTimer: null,
    sizeEstimateEpoch: 0,
  };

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
      localStorage.setItem(META_STORAGE_KEY, JSON.stringify(S.state.metadata));
    } catch {
      /* ignore storage quota/private mode errors */
    }
  }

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
    straightenDraft: 0,
    isAdjustingStraighten: false,
    exportFormat: "jpeg",
    exportQuality: 98,
    exportScale: 100,
    sizeSamples: new Map(),
    lastFormatSample: new Map(),
    isBusy: false,
    activeAbort: null,
    uploadedFrameId: null,
    sampleBlob: null,
    renderer: null,
    metadata: loadPersistedMetadata(),
  };
  S.state = state;
  S.dom = {};

  function initDom() {
    const $ = (id) => document.getElementById(id);
    S.$ = $;
    Object.assign(S.dom, {
      studioShell: $("studioShell") || document.querySelector(".studio-shell"),
      stageSurface: $("stageSurface") || document.querySelector(".stage-surface"),
      previewCanvas: $("previewCanvas"),
      histCanvas: $("histogramCanvas"),
      stageCol: $("stageCol"),
      emptyState: $("emptyState"),
      rawNotice: $("rawNotice"),
      rawNoticeText: $("rawNoticeText"),
      btnNoticeSample: $("btnNoticeSample"),
      btnNoticeMac: $("btnNoticeMac"),
      hudPill: $("hudPill"),
      demoRevealPill: $("demoRevealPill"),
      btnDemoReveal: $("btnDemoReveal"),
      demoHintPill: $("demoHintPill"),
      btnDismissDemoHint: $("btnDismissDemoHint"),
      stateBadge: $("stateBadge"),
      statusPill: $("statusPill"),
      stageInfo: $("stageInfo"),
      fileInput: $("fileInput"),
      baseChip: $("baseChip"),
      baseSwatch: $("baseSwatch"),
      baseModeLabel: $("baseModeLabel"),
      exportBtn: $("exportBtn"),
      exportFilename: $("exportFilename"),
      exportMeta: $("exportMeta") || $("exportDims"),
      btnThemeToggle: $("btnThemeToggle"),
      btnFullscreen: $("btnFullscreen"),
      themeColorMetas: Array.from(document.querySelectorAll('meta[name="theme-color"]')),
      darkMediaQuery: window.matchMedia ? window.matchMedia("(prefers-color-scheme: dark)") : null,
      qualityRow: $("qualityRow"),
      editCountBadge: $("editCountBadge"),
      metaActiveBadge: $("metaActiveBadge"),
      liveAnnounce: $("liveAnnounce"),

      btnUndo: $("btnUndo"),
      btnRedo: $("btnRedo"),
      btnTrySample: $("btnTrySample"),
      btnBeforeAfter: $("btnBeforeAfter"),
      btnFlipH: $("btnFlipH"),
      btnRotateCCW: $("btnRotateCCW"),
      btnRotate: $("btnRotate"),
      btnCrop: $("btnCrop"),
      cropAngleBadge: $("cropAngleBadge"),
      btnPickBase: $("btnPickBase"),
      btnPickNeutral: $("btnPickNeutral"),
      btnZoom: $("btnZoom"),
      zoomLabel: $("zoomLabel"),
      btnReset: $("btnReset"),
      btnResetBase: $("btnResetBase"),
      rollTip: $("rollTip"),
      btnDismissRollTip: $("btnDismissRollTip"),

      cropBar: $("cropBar"),
      slStraighten: $("slStraighten"),
      btnStraightenVal: $("btnStraightenVal"),
      btnCropApply: $("btnCropApply"),
      btnCropApplyRoll: $("btnCropApplyRoll"),
      btnCropReset: $("btnCropReset"),
      btnCropCancel: $("btnCropCancel"),
      cropOverlay: $("cropOverlay"),
      cropBox: $("cropBox"),
      cropLevelGrid: $("cropLevelGrid"),
      cropMaskTop: $("cropMaskTop"),
      cropMaskBottom: $("cropMaskBottom"),
      cropMaskLeft: $("cropMaskLeft"),
      cropMaskRight: $("cropMaskRight"),

      linearInputRow: $("linearInputRow"),
      chkLinearInput: $("chkLinearInput"),
      linearAutoBadge: $("linearAutoBadge"),

      rollBar: $("rollBar"),
      btnRollAnalysis: $("btnRollAnalysis"),
      rollAnalysisLabel: $("rollAnalysisLabel"),
      rollSelectionInfo: $("rollSelectionInfo"),
      btnCopySettings: $("btnCopySettings"),
      btnPasteSettings: $("btnPasteSettings"),
      btnSyncRoll: $("btnSyncRoll"),
      btnRemoveFrame: $("btnRemoveFrame"),
      btnClearRoll: $("btnClearRoll"),

      filmstripBar: $("filmstripBar"),
      filmstripStrip: $("filmstripStrip"),

      progressBanner: $("progressBanner"),
      progressLabel: $("progressLabel"),
      progressCount: $("progressCount"),
      progressFill: $("progressFill"),
      btnCancelTask: $("btnCancelTask"),

      batchExportRow: $("batchExportRow"),
      btnBatchFolder: $("btnBatchFolder"),
      btnBatchZip: $("btnBatchZip"),

      metaEmbed: $("metaEmbed"),
      metaStock: $("metaStock"),
      metaIso: $("metaIso"),
      metaCamera: $("metaCamera"),
      metaLens: $("metaLens"),
      metaNotes: $("metaNotes"),
      metaTemplate: $("metaTemplate"),
      btnClearMeta: $("btnClearMeta"),
    });
    return S.dom;
  }

  // ---------- Status Formatting ----------
  function isCpuFallbackBackend() {
    const r = state.renderer;
    return !r || !String(r.backend || "").includes("WebGL2");
  }

  function readyStatusLabel() {
    return isCpuFallbackBackend() ? "Local · CPU mode" : "Local · Ready";
  }

  function statusPrefix() {
    return isCpuFallbackBackend() ? "Local · CPU mode" : "Local";
  }

  // ---------- Pure Utilities, Recipe & Crop Math ----------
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
    const deg = Number(copy.straightenDegrees);
    copy.straightenDegrees = Number.isFinite(deg) ? Math.min(Math.max(deg, -10), 10) : 0;
    copy.linearInput = Boolean(copy.linearInput);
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

  function isTiffFileName(fileOrName) {
    const name = typeof fileOrName === "string" ? fileOrName : (fileOrName && fileOrName.name) || "";
    const ext = getFileExtension(name);
    return ext === "tif" || ext === "tiff";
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

  function getFrameFormatTag(frame) {
    if (!frame) return "";
    if (frame.isRaw) return "RAW";
    const ext = getFileExtension(frame.fileName || frame.title);
    if (ext === "tif" || ext === "tiff") return "TIFF";
    if (ext === "png") return "PNG";
    if (ext === "webp") return "WEBP";
    return "JPG";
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

  // ---------- Announcements, Notices & Progress ----------
  function announce(msg) {
    if (!S.dom.liveAnnounce) return;
    S.dom.liveAnnounce.textContent = msg;
  }

  function showNotice(html, { allowSample = false, suggestMac = false } = {}) {
    S.dom.rawNoticeText.innerHTML = html;
    if (S.dom.btnNoticeSample) {
      S.dom.btnNoticeSample.hidden = !allowSample || state.frames.length > 0;
    }
    if (S.dom.btnNoticeMac) {
      S.dom.btnNoticeMac.hidden = !(suggestMac && isMacOS);
    }
    S.dom.rawNotice.classList.add("visible");
  }

  function hideNotice() {
    S.dom.rawNotice.classList.remove("visible");
  }

  function showProgress(label, fraction, countText) {
    S.dom.progressBanner.hidden = false;
    S.dom.progressLabel.textContent = label || "Working…";
    S.dom.progressCount.textContent = countText || "";
    if (typeof fraction === "number" && Number.isFinite(fraction)) {
      S.dom.progressFill.classList.remove("indeterminate");
      S.dom.progressFill.style.width = `${Math.max(0, Math.min(100, Math.round(fraction * 100)))}%`;
    } else {
      S.dom.progressFill.classList.add("indeterminate");
      S.dom.progressFill.style.width = "";
    }
  }

  function hideProgress() {
    S.dom.progressBanner.hidden = true;
    S.dom.progressFill.classList.remove("indeterminate");
    S.dom.progressFill.style.width = "0%";
    S.dom.progressCount.textContent = "";
  }

  // ---------- Frame Accessors & Guard Helpers ----------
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

  // ---------- Roll Analysis, Memory Budget & Live Export Estimates ----------
  function recomputeFrameStatsForRecipe(frame) {
    if (!frame) return;
    const linearInput = Boolean(frame.recipe.linearInput);
    const opts = { linearInput };
    if (!frame.recipe.hasCustomFilmBase) {
      if (frame.autoFrameStats && frame.autoStatsLinearInput === linearInput) {
        frame.frameStats = frame.autoFrameStats;
        frame.statsDirty = false;
        return;
      }
      if (frame.previewPixels && frame.previewWidth > 0 && frame.previewHeight > 0) {
        frame.frameStats = C.analyzeFrame(frame.previewPixels, frame.previewWidth, frame.previewHeight, opts);
        frame.autoFrameStats = frame.frameStats;
        frame.autoStatsLinearInput = linearInput;
        frame.statsDirty = false;
      } else {
        if (frame.thumbPixels && frame.thumbWidth > 0 && frame.thumbHeight > 0) {
          frame.frameStats = C.analyzeFrame(frame.thumbPixels, frame.thumbWidth, frame.thumbHeight, opts);
        }
        frame.statsDirty = true;
      }
      return;
    }
    opts.customBase = [
      frame.recipe.customFilmBaseR,
      frame.recipe.customFilmBaseG,
      frame.recipe.customFilmBaseB,
    ];
    if (frame.previewPixels && frame.previewWidth > 0 && frame.previewHeight > 0) {
      frame.frameStats = C.analyzeFrame(frame.previewPixels, frame.previewWidth, frame.previewHeight, opts);
      frame.statsDirty = false;
    } else {
      if (frame.thumbPixels && frame.thumbWidth > 0 && frame.thumbHeight > 0) {
        frame.frameStats = C.analyzeFrame(frame.thumbPixels, frame.thumbWidth, frame.thumbHeight, opts);
      }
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

  function computeLiveExportEstimate(frame) {
    if (!frame) return null;
    const activeRecipe = state.isCropping && state.cropDraft
      ? Object.assign({}, frame.recipe, { crop: state.cropDraft })
      : frame.recipe;
    const dims = getOutputDimsForFrame(frame, activeRecipe);
    const est = estimateSingleFrameBytes(frame, dims.width, dims.height);
    const sizeText = formatFileSize(est.bytes, est.approximate);
    return {
      width: dims.width,
      height: dims.height,
      bytes: est.bytes,
      approximate: est.approximate,
      sizeText,
      label: sizeText ? `${dims.width} × ${dims.height} px · ${sizeText}` : `${dims.width} × ${dims.height} px`,
    };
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

  // ---------- Undo / Redo Stack ----------
  function updateUndoRedoButtons() {
    if (S.dom.btnUndo) S.dom.btnUndo.disabled = state.undoStack.length === 0 || state.isBusy;
    if (S.dom.btnRedo) S.dom.btnRedo.disabled = state.redoStack.length === 0 || state.isBusy;
  }

  function flushPendingSliderUndo() {
    if (S.runtime.sliderUndoCommitTimer) {
      clearTimeout(S.runtime.sliderUndoCommitTimer);
      S.runtime.sliderUndoCommitTimer = null;
    }
    if (!S.runtime.sliderUndoSession) return;
    const { frameId, before } = S.runtime.sliderUndoSession;
    S.runtime.sliderUndoSession = null;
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
      S.syncControlsFromRecipe();
      S.scheduleRender();
      if (state.useRollAnalysis) {
        S.refreshAllThumbnails();
      } else {
        for (let i = 0; i < changes.length; i++) {
          const f = getFrameById(changes[i].id);
          if (f && state.frames.length >= 2) S.renderThumbnailForFrame(f);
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
      state.straightenDraft = 0;
      state.isAdjustingStraighten = false;
    }

    for (let i = 0; i < entry.changes.length; i++) {
      const ch = entry.changes[i];
      const frame = getFrameById(ch.id);
      if (!frame) continue;
      const prevBase = frame.recipe.hasCustomFilmBase;
      const prevR = frame.recipe.customFilmBaseR;
      const prevG = frame.recipe.customFilmBaseG;
      const prevB = frame.recipe.customFilmBaseB;
      const prevLinear = Boolean(frame.recipe.linearInput);
      frame.recipe = cloneRecipe(isRedo ? ch.after : ch.before);
      const baseChanged =
        frame.recipe.hasCustomFilmBase !== prevBase ||
        Math.abs(frame.recipe.customFilmBaseR - prevR) > 1e-5 ||
        Math.abs(frame.recipe.customFilmBaseG - prevG) > 1e-5 ||
        Math.abs(frame.recipe.customFilmBaseB - prevB) > 1e-5;
      const linearChanged = Boolean(frame.recipe.linearInput) !== prevLinear;
      if (baseChanged || linearChanged) {
        recomputeFrameStatsForRecipe(frame);
      }
      if (state.frames.length >= 2) S.renderThumbnailForFrame(frame);
    }
    recomputeRollStats();
    updateUndoRedoButtons();
    S.syncControlsFromRecipe();
    S.scheduleRender();
    if (state.useRollAnalysis) S.refreshAllThumbnails();
  }

  // ---------- Light / Dark Theme ----------
  function getEffectiveTheme() {
    const explicit = document.documentElement.getAttribute("data-theme");
    if (explicit === "dark" || explicit === "light") return explicit;
    return S.dom.darkMediaQuery && S.dom.darkMediaQuery.matches ? "dark" : "light";
  }

  function syncThemeUI() {
    const effective = getEffectiveTheme();
    const isDark = effective === "dark";
    const explicit = document.documentElement.getAttribute("data-theme");
    (S.dom.themeColorMetas || []).forEach((meta) => {
      if (explicit === "dark" || explicit === "light") {
        meta.setAttribute("content", isDark ? THEME_COLOR_DARK : THEME_COLOR_LIGHT);
      } else {
        const media = meta.getAttribute("media") || "";
        if (media.includes("dark")) meta.setAttribute("content", THEME_COLOR_DARK);
        else if (media.includes("light")) meta.setAttribute("content", THEME_COLOR_LIGHT);
        else meta.setAttribute("content", isDark ? THEME_COLOR_DARK : THEME_COLOR_LIGHT);
      }
    });
    if (S.dom.btnThemeToggle) {
      const label = isDark ? "Switch to light mode" : "Switch to dark mode";
      S.dom.btnThemeToggle.setAttribute("aria-label", label);
      S.dom.btnThemeToggle.setAttribute("aria-pressed", String(isDark));
      S.dom.btnThemeToggle.title = label;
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

  function initTheme() {
    try {
      const saved = localStorage.getItem(THEME_STORAGE_KEY);
      if (saved === "dark" || saved === "light") {
        document.documentElement.setAttribute("data-theme", saved);
      }
    } catch {
      /* ignore */
    }
    syncThemeUI();
    if (S.dom.btnThemeToggle) {
      S.dom.btnThemeToggle.addEventListener("click", () => {
        const next = getEffectiveTheme() === "dark" ? "light" : "dark";
        setThemePreference(next);
        announce(next === "dark" ? "Dark mode on" : "Light mode on");
      });
    }
    if (S.dom.darkMediaQuery && typeof S.dom.darkMediaQuery.addEventListener === "function") {
      S.dom.darkMediaQuery.addEventListener("change", () => {
        if (!document.documentElement.getAttribute("data-theme")) {
          syncThemeUI();
        }
      });
    }
  }

  Object.assign(S, {
    initDom,
    isCpuFallbackBackend,
    readyStatusLabel,
    statusPrefix,
    escapeHtml,
    normalizeCropRect,
    cloneCrop,
    cropsEqual,
    cropKeyFor,
    cloneRecipe,
    recipesEqual,
    transformCropForFlipH,
    transformCropForRotate,
    transformCropBetweenOrientations,
    getOutputDimsForFrame,
    formatFileSize,
    getFileExtension,
    isRawFileName,
    isTiffFileName,
    isSupportedFile,
    getFrameFormatTag,
    sanitizeFilenamePart,
    formatDateStamp,
    formatExportFilename,
    loadPersistedMetadata,
    persistMetadata,
    buildExportMetadata,
    loadRollTipDismissed,
    persistRollTipDismissed,
    announce,
    showNotice,
    hideNotice,
    showProgress,
    hideProgress,
    getActiveFrame,
    getFrameById,
    getSelectedFramesInOrder,
    getBatchExportTargets,
    isTextInputElement,
    recomputeFrameStatsForRecipe,
    recomputeRollStats,
    effectiveStatsFor,
    enforcePreviewBudget,
    estimateSingleFrameBytes,
    computeLiveExportEstimate,
    estimateBatchExportBytes,
    updateUndoRedoButtons,
    flushPendingSliderUndo,
    pushUndoEntry,
    applyRecipeMutation,
    performUndoRedo,
    getEffectiveTheme,
    syncThemeUI,
    setThemePreference,
    initTheme,
  });
})();
