/* Unmask v0.3.7 Web Studio · Decoding & Full-Resolution Export (Single, Folder, Streaming ZIP64)
   Snapshots export format/quality/scale & recipe upfront; never silently overwrites files on disk. */

(function () {
  "use strict";

  const S = window.UnmaskStudio;
  const C = S.C;
  const R = S.R;
  const E = S.E;
  const state = S.state;
  const consts = S.consts;

  async function decodeSourceFile(file, { halfSize = true, maxDim = 0, signal, onProgress } = {}) {
    const isRaw = S.isRawFileName(file);
    if (isRaw) {
      if (!R || typeof R.decodeRawFile !== "function") {
        throw new Error("RAW support isn’t available in this build.");
      }
      try {
        return await R.decodeRawFile(file, { halfSize, maxDim, signal, onProgress });
      } catch (err) {
        if (err && err.name === "AbortError") throw err;
        if (S.getFileExtension(file && file.name) === "dng" && C && typeof C.decodeTIFF === "function") {
          const ab = await file.arrayBuffer();
          if (signal && signal.aborted) {
            throw new DOMException("Cancelled", "AbortError");
          }
          const tiff = await C.decodeTIFF(ab, { allowLinearDNG: true });
          if (tiff) {
            return {
              pixels: tiff.pixels,
              width: tiff.width,
              height: tiff.height,
              nativeWidth: tiff.width,
              nativeHeight: tiff.height,
              bitDepth: tiff.bitDepth || 16,
              autoLinearized: Boolean(tiff.autoLinearized),
              isLinearDNG: Boolean(tiff.isLinearDNG),
            };
          }
        }
        throw err;
      }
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
        const res = await fetch(consts.SAMPLE_URL);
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

  async function computeBlobCrc32(blob) {
    if (
      E &&
      typeof E.crc32Update === "function" &&
      typeof E.crc32Finish === "function" &&
      typeof blob.stream === "function"
    ) {
      let crc = 0xffffffff;
      const reader = blob.stream().getReader();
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
      if (frame.statsDirty) {
        const linearInput = Boolean(exportRecipe.linearInput);
        const sample = C.downsampleFloatRGBA(full.pixels, full.width, full.height, consts.PREVIEW_MAX_DIM, { linearInput });
        const analyzeOpts = { linearInput };
        if (exportRecipe.hasCustomFilmBase) {
          analyzeOpts.customBase = [
            exportRecipe.customFilmBaseR,
            exportRecipe.customFilmBaseG,
            exportRecipe.customFilmBaseB,
          ];
        }
        frame.frameStats = C.analyzeFrame(sample.pixels, sample.width, sample.height, analyzeOpts);
        if (!exportRecipe.hasCustomFilmBase) {
          frame.autoFrameStats = frame.frameStats;
          frame.autoStatsLinearInput = linearInput;
        }
        frame.statsDirty = false;
        if (state.useRollAnalysis) {
          S.recomputeRollStats();
        }
      }
      const stats = S.effectiveStatsFor(frame);
      const metadata = S.buildExportMetadata(frame);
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

  function commitPendingCropBeforeExport() {
    if (state.isCropping && state.cropDraft) {
      const activeFrame = S.getActiveFrame();
      if (activeFrame && typeof S.applyCropToTargets === "function") {
        S.applyCropToTargets(activeFrame, activeFrame);
      }
    }
  }

  async function exportSingleFrame() {
    const frame = S.getActiveFrame();
    if (!frame || state.isBusy) return;
    commitPendingCropBeforeExport();
    S.hideNotice();
    S.abortPendingPreviewLoad();

    const exportOpts = {
      format: state.exportFormat,
      quality: state.exportQuality,
      scale: state.exportScale,
    };
    const recipeSnapshot = S.cloneRecipe(frame.recipe);

    const ac = new AbortController();
    state.isBusy = true;
    state.activeAbort = ac;
    S.setControlsEnabled(true);
    S.updateExportUI();

    const ext = exportOpts.format === "png" ? "png" : (exportOpts.format === "tiff" ? "tif" : "jpg");
    const idx = state.frames.findIndex((f) => f.id === frame.id) + 1;
    const outName = S.formatExportFilename(frame, idx, ext);

    try {
      S.showProgress(`Rendering full-resolution ${outName}…`, null, "");
      const blob = await renderFrameExportBlob(frame, ac.signal, (_stage, msg) => {
        S.showProgress(msg || `Decoding ${frame.fileName}…`, null, "");
      }, exportOpts, recipeSnapshot);
      if (!ac.signal.aborted) {
        triggerBlobDownload(blob, outName);
        S.announce(`Exported ${outName}.`);
      }
    } catch (err) {
      if (!err || err.name !== "AbortError") {
        S.showNotice(
          `<strong>Export failed.</strong> ${S.escapeHtml(err && err.message ? err.message : err)}`,
          { suggestMac: frame.isRaw }
        );
      }
    } finally {
      window.UnmaskRawDecoder?.releaseMemory?.();
      state.isBusy = false;
      state.activeAbort = null;
      S.hideProgress();
      S.syncControlsFromRecipe();
    }
  }

  async function exportBatch({ toFolder }) {
    const targets = S.getBatchExportTargets();
    if (!targets.length || state.isBusy) return;
    commitPendingCropBeforeExport();
    S.hideNotice();
    S.abortPendingPreviewLoad();

    const exportOpts = {
      format: state.exportFormat,
      quality: state.exportQuality,
      scale: state.exportScale,
    };
    const targetSnapshots = targets.map((f) => ({
      frame: f,
      recipe: S.cloneRecipe(f.recipe),
    }));

    let dirHandle = null;
    if (toFolder && consts.supportsDirPicker) {
      try {
        dirHandle = await window.showDirectoryPicker({ mode: "readwrite" });
      } catch (err) {
        if (err && err.name === "AbortError") return;
        S.showNotice(`<strong>Couldn’t open that folder.</strong> You can export the roll as a .zip instead.`);
        return;
      }
    }

    if (!dirHandle) {
      const estBytes = S.estimateBatchExportBytes(targets);
      if (estBytes > consts.ZIP_MEMORY_WARN_BYTES) {
        const estGB = (estBytes / (1024 * 1024 * 1024)).toFixed(1);
        const tip = consts.supportsDirPicker
          ? "For big 16-bit TIFF rolls, <strong>Save All to Folder…</strong> avoids the browser’s memory limits."
          : "For big 16-bit TIFF rolls, try smaller batches, switch to JPEG, or use the Mac app.";
        S.showNotice(
          `<strong>This .zip will be large (about ${estGB} GB).</strong> ${tip}`,
          { suggestMac: true }
        );
      }
    }

    const ac = new AbortController();
    state.isBusy = true;
    state.activeAbort = ac;
    S.setControlsEnabled(true);
    S.updateExportUI();

    const ext = exportOpts.format === "png" ? "png" : (exportOpts.format === "tiff" ? "tif" : "jpg");
    const usedNames = new Set();
    const zipEntries = [];
    let exported = 0;

    try {
      for (let i = 0; i < targetSnapshots.length; i++) {
        if (ac.signal.aborted) break;
        const { frame, recipe } = targetSnapshots[i];
        const rollIndex = state.frames.findIndex((f) => f.id === frame.id) + 1;
        let outName = S.formatExportFilename(frame, rollIndex, ext, usedNames);
        if (dirHandle) {
          outName = await resolveUniqueFolderFilename(dirHandle, outName, usedNames);
        }
        const countStr = `${i + 1} / ${targetSnapshots.length}`;
        S.showProgress(`Exporting ${outName}…`, i / targetSnapshots.length, countStr);

        let blob;
        try {
          blob = await renderFrameExportBlob(frame, ac.signal, (_stage, msg) => {
            S.showProgress(msg || `Decoding ${frame.fileName}…`, i / targetSnapshots.length, countStr);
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
        S.showProgress(`Exported ${outName}`, (i + 1) / targetSnapshots.length, countStr);
        await new Promise((r) => setTimeout(r, 0));
      }

      if (!ac.signal.aborted && !dirHandle && zipEntries.length > 0) {
        if (!E || typeof E.buildStoreZip !== "function") {
          throw new Error("ZIP export isn’t available.");
        }
        S.showProgress("Packaging Unmask_Roll.zip…", 0.98, `${zipEntries.length} files`);
        const zipBlob = E.buildStoreZip(zipEntries);
        const stockPart = state.metadata.embed === false
          ? ""
          : S.sanitizeFilenamePart(state.metadata.filmStock || "").replace(/\s+/g, "_");
        const zipName = stockPart ? `${stockPart}_Unmask.zip` : "Unmask_Roll.zip";
        triggerBlobDownload(zipBlob, zipName);
        S.announce(`Exported ${exported} frames to ${zipName}.`);
      } else if (!ac.signal.aborted && dirHandle && exported > 0) {
        S.announce(`Saved ${exported} frames to your folder.`);
        S.dom.statusPill.textContent = `Saved ${exported} frames to folder`;
      }
    } catch (err) {
      if (!err || err.name !== "AbortError") {
        S.showNotice(
          `<strong>Batch export failed.</strong> ${S.escapeHtml(err && err.message ? err.message : err)}`,
          { suggestMac: targets.some((f) => f.isRaw) }
        );
      }
    } finally {
      zipEntries.length = 0;
      window.UnmaskRawDecoder?.releaseMemory?.();
      state.isBusy = false;
      state.activeAbort = null;
      S.hideProgress();
      S.syncControlsFromRecipe();
    }
  }

  Object.assign(S, {
    decodeSourceFile,
    decodeFrameFullResolution,
    triggerBlobDownload,
    computeBlobCrc32,
    resolveUniqueFolderFilename,
    renderFrameExportBlob,
    commitPendingCropBeforeExport,
    exportSingleFrame,
    exportBatch,
  });
})();
