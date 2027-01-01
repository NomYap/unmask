import Foundation
import AppKit
import UniformTypeIdentifiers
import simd

extension FilmRollViewModel {
    // MARK: - Roll Analysis

    public func setRollAnalysis(_ enabled: Bool) {
        guard useRollAnalysis != enabled else { return }
        useRollAnalysis = enabled
        recomputeRollAnalysis()
        triggerPreviewRender()
        refreshAllThumbnails()
        if enabled {
            if rollAnalysis.frameCount >= 2 {
                statusBannerMessage = "Roll Analysis ON · shared colour balance across \(rollAnalysis.frameCount) frames (per-frame exposure kept)"
            } else {
                statusBannerMessage = "Roll Analysis ON · import 2+ frames to share colour balance across the roll"
            }
        } else {
            statusBannerMessage = "Roll Analysis OFF · per-frame automatic colour balance"
        }
    }

    public func toggleRollAnalysis() {
        setRollAnalysis(!useRollAnalysis)
    }

    @discardableResult
    func recomputeRollAnalysis(refreshUIOnChange: Bool = false) -> Bool {
        let updated = RollAnalyzer.analyzeRoll(items)
        let changed = updated != rollAnalysis
        rollAnalysis = updated
        if refreshUIOnChange && changed && useRollAnalysis {
            triggerPreviewRender()
            refreshAllThumbnails()
            return true
        }
        return false
    }

    // MARK: - Editing (undoable)

    /// Applies an edit to a specific frame (ignoring floating-point no-op jitter).
    /// Pass a `coalesceKey` for continuous controls (sliders) so a whole drag becomes a single undo step.
    public func updateRecipe(for itemID: UUID, coalesceKey: String? = nil, _ mutate: (inout FilmEditRecipe) -> Void) {
        guard let item = items.first(where: { $0.id == itemID }) else { return }
        var recipe = item.recipe
        mutate(&recipe)
        guard !recipe.isEffectivelyEqual(to: item.recipe) else { return }
        performEdit(on: [item], coalesceKey: coalesceKey) {
            item.recipe = recipe
        }
    }

    /// Applies an edit to the primary frame. Pass a `coalesceKey` for continuous controls (sliders)
    /// so a whole drag becomes a single undo step.
    public func updateSelectedRecipe(coalesceKey: String? = nil, _ mutate: (inout FilmEditRecipe) -> Void) {
        guard let item = selectedItem else { return }
        updateRecipe(for: item.id, coalesceKey: coalesceKey, mutate)
    }

    func performEdit(on targets: [FilmItem], coalesceKey: String? = nil, _ body: () -> Void) {
        guard !targets.isEmpty else { return }
        let beforeSnapshots = targets.map(snapshot(of:))
        registerUndo(beforeSnapshots, coalesceKey: coalesceKey)
        if holdingBeforePreview {
            holdingBeforePreview = false
        }
        body()
        let conversionModelChanged = zip(beforeSnapshots, targets).contains {
            $0.0.recipe.conversionModel != $0.1.recipe.conversionModel
        }
        afterEdit(targets, conversionModelChanged: conversionModelChanged)
    }

    private func snapshot(of item: FilmItem) -> EditSnapshot {
        EditSnapshot(id: item.id, recipe: item.recipe, stats: item.frameStats)
    }

    private func registerUndo(_ before: [EditSnapshot], coalesceKey: String?) {
        let now = Date()
        let key = coalesceKey.map { k in k + "|" + before.map(\.id.uuidString).joined(separator: ",") }
        let merges = key != nil && key == lastCoalesceKey && now.timeIntervalSince(lastEditTime) < 0.8
        if !merges {
            undoStack.append(before)
            if undoStack.count > maxUndoDepth { undoStack.removeFirst(undoStack.count - maxUndoDepth) }
        }
        lastCoalesceKey = key
        lastEditTime = now
        if !redoStack.isEmpty { redoStack.removeAll() }
    }

    private func afterEdit(_ targets: [FilmItem], conversionModelChanged: Bool = false) {
        for item in targets { scheduleSidecarSave(item) }
        invalidateSizeSamples(for: targets.map(\.id))
        if isPickingNeutral && selectedItem?.recipe.conversionModel == .blackAndWhite {
            isPickingNeutral = false
        }
        let refreshedAll = conversionModelChanged ? recomputeRollAnalysis(refreshUIOnChange: true) : false
        objectWillChange.send()
        if !refreshedAll {
            let primaryID = selectedItem?.id
            let others = targets.filter { $0.id != primaryID }
            if !others.isEmpty { refreshThumbnails(others) }
            if targets.contains(where: { $0.id == primaryID }) {
                triggerPreviewRender()
            }
        }
    }

    public func undo(allowTextFieldUndo: Bool = true) {
        if allowTextFieldUndo, let responder = NSApp?.keyWindow?.firstResponder, responder is NSText {
            if let textView = responder as? NSTextView,
               let manager = textView.undoManager, manager.canUndo {
                manager.undo()
            }
            // Never fall through to photo-edit undo while a text field has focus
            return
        }
        while let entry = undoStack.popLast() {
            let targets = entry.compactMap { snap in items.first(where: { $0.id == snap.id }) }
            guard !targets.isEmpty else { continue }
            redoStack.append(targets.map(snapshot(of:)))
            if isCropping {
                isCropping = false
                draftCrop = .full
                cropDragStartRect = nil
                cropDragHandle = nil
            }
            if holdingBeforePreview && targets.contains(where: { $0.id == selectedItem?.id }) {
                holdingBeforePreview = false
            }
            apply(entry)
            lastCoalesceKey = nil
            afterEdit(targets)
            let detail = targets.count > 1
                ? " (\(targets.count) frames)"
                : (targets[0].id != selectedItem?.id ? " (\(targets[0].title))" : "")
            statusBannerMessage = "Undo" + detail
            return
        }
    }

    public func redo(allowTextFieldUndo: Bool = true) {
        if allowTextFieldUndo, let responder = NSApp?.keyWindow?.firstResponder, responder is NSText {
            if let textView = responder as? NSTextView,
               let manager = textView.undoManager, manager.canRedo {
                manager.redo()
            }
            // Never fall through to photo-edit redo while a text field has focus
            return
        }
        while let entry = redoStack.popLast() {
            let targets = entry.compactMap { snap in items.first(where: { $0.id == snap.id }) }
            guard !targets.isEmpty else { continue }
            undoStack.append(targets.map(snapshot(of:)))
            if isCropping {
                isCropping = false
                draftCrop = .full
                cropDragStartRect = nil
                cropDragHandle = nil
            }
            if holdingBeforePreview && targets.contains(where: { $0.id == selectedItem?.id }) {
                holdingBeforePreview = false
            }
            apply(entry)
            lastCoalesceKey = nil
            afterEdit(targets)
            let detail = targets.count > 1
                ? " (\(targets.count) frames)"
                : (targets[0].id != selectedItem?.id ? " (\(targets[0].title))" : "")
            statusBannerMessage = "Redo" + detail
            return
        }
    }

    private func apply(_ snapshots: [EditSnapshot]) {
        for snap in snapshots {
            guard let item = items.first(where: { $0.id == snap.id }) else { continue }
            item.recipe = snap.recipe
            item.frameStats = snap.stats
        }
        recomputeRollAnalysis(refreshUIOnChange: true)
    }

    // MARK: - Flip & Rotate

    /// Computes updated `rotationQuarterTurns` when visually rotating by `+delta` quarter-turns CW.
    /// Because the display shader applies flip AFTER rotation (`F o R^t`), `R^delta o F = F o R^-delta`.
    nonisolated public static func rotatedQuarterTurns(currentTurns: Int, flipHorizontal: Bool, deltaClockwise delta: Int) -> Int {
        let normalizedCurrent = ((currentTurns % 4) + 4) % 4
        let normalizedDelta = ((delta % 4) + 4) % 4
        let turnDelta = flipHorizontal ? ((4 - normalizedDelta) % 4) : normalizedDelta
        return (normalizedCurrent + turnDelta) % 4
    }

    public func rotateSelected(clockwise: Bool) {
        let delta = clockwise ? 1 : 3
        if isCropping {
            draftCrop = draftCrop.rotated(byQuarterTurns: delta) ?? .full
        }
        updateSelectedRecipe { r in
            r.rotationQuarterTurns = Self.rotatedQuarterTurns(
                currentTurns: r.rotationQuarterTurns,
                flipHorizontal: r.flipHorizontal,
                deltaClockwise: delta
            )
            if let existing = r.crop {
                r.crop = existing.rotated(byQuarterTurns: delta)
            }
        }
    }

    public func flipSelectedHorizontal() {
        if isCropping {
            draftCrop = draftCrop.flippedHorizontally() ?? .full
        }
        updateSelectedRecipe { r in
            r.flipHorizontal.toggle()
            if let existing = r.crop {
                r.crop = existing.flippedHorizontally()
            }
        }
    }

    // MARK: - Interactive Non-Destructive Crop

    public func toggleCropMode() {
        if isCropping {
            cancelCrop()
        } else {
            enterCropMode()
        }
    }

    public func enterCropMode() {
        guard let item = selectedItem else { return }
        isPickingFilmBase = false
        isPickingNeutral = false
        holdingBeforePreview = false
        zoomScale = 1.0
        isCropping = true
        cropAspect = .free
        // Smart 3.5% default inset on uncropped frames so users can immediately trim film borders or press Enter
        draftCrop = item.recipe.crop?.normalized() ?? CropRect(x: 0.035, y: 0.035, w: 0.93, h: 0.93)
        cropDragStartRect = nil
        cropDragHandle = nil
        triggerPreviewRender()
        statusBannerMessage = "Drag handles to crop · Enter to apply · Esc to cancel"
    }

    public func cancelCrop() {
        guard isCropping else { return }
        isCropping = false
        cropDragStartRect = nil
        cropDragHandle = nil
        triggerPreviewRender()
        statusBannerMessage = "Crop cancelled"
    }

    public func resetDraftCrop() {
        guard isCropping else { return }
        cropAspect = .free
        draftCrop = .full
        scheduleExportSizeEstimate()
    }

    public func setCropAspect(_ aspect: CropAspect) {
        cropAspect = aspect
        guard isCropping,
              let item = selectedItem,
              let targetRatio = targetAspectRatio(for: item, aspect: aspect) else {
            return
        }
        let imgAspect = postRotationAspect(for: item)
        draftCrop = Self.fitAspectCrop(base: draftCrop, targetRatio: targetRatio, imageAspect: imgAspect)
        scheduleExportSizeEstimate()
    }

    public func applyCrop() {
        guard isCropping, let item = selectedItem else { return }
        let normalized = draftCrop.normalized()
        isCropping = false
        cropDragStartRect = nil
        cropDragHandle = nil
        let alreadyEqual = (item.recipe.crop?.isEffectivelyEqual(to: normalized)) ?? (normalized == nil)
        if !alreadyEqual {
            performEdit(on: [item]) {
                item.recipe.crop = normalized
            }
        } else {
            triggerPreviewRender()
        }
        statusBannerMessage = normalized == nil ? "Crop reset to full frame" : "Applied crop to \(item.title)"
    }

    public func applyCropToRoll() {
        guard isCropping, let source = selectedItem, !items.isEmpty else { return }
        let normalized = draftCrop.normalized()
        let srcTurns = source.recipe.rotationQuarterTurns
        let srcFlip = source.recipe.flipHorizontal
        isCropping = false
        cropDragStartRect = nil
        cropDragHandle = nil

        let targets = batchTargets
        var changedPairs: [(FilmItem, CropRect?)] = []
        for frame in targets {
            let mappedCrop: CropRect?
            if let norm = normalized {
                mappedCrop = norm.transformed(
                    fromTurns: srcTurns,
                    fromFlip: srcFlip,
                    toTurns: frame.recipe.rotationQuarterTurns,
                    toFlip: frame.recipe.flipHorizontal
                )
            } else {
                mappedCrop = nil
            }
            let alreadyEqual = (frame.recipe.crop?.isEffectivelyEqual(to: mappedCrop)) ?? (mappedCrop == nil)
            if !alreadyEqual {
                changedPairs.append((frame, mappedCrop))
            }
        }

        if !changedPairs.isEmpty {
            performEdit(on: changedPairs.map(\.0)) {
                for (frame, crop) in changedPairs {
                    frame.recipe.crop = crop
                }
            }
        } else {
            triggerPreviewRender()
        }

        let scope = selectionTargets.count > 1 ? "\(targets.count) selected frames" : "all \(targets.count) frames"
        statusBannerMessage = normalized == nil
            ? "Reset crop on \(scope)"
            : "Applied crop to \(scope)"
    }

    public func updateCropDrag(handle: CropDragHandle, translation: CGSize, imageSize: CGSize) {
        guard isCropping,
              let item = selectedItem,
              imageSize.width > 1,
              imageSize.height > 1 else {
            return
        }
        if cropDragStartRect == nil || cropDragHandle != handle {
            cropDragStartRect = draftCrop
            cropDragHandle = handle
        }
        let start = cropDragStartRect ?? draftCrop
        let dx = Double(translation.width / imageSize.width)
        let dy = Double(translation.height / imageSize.height)
        let targetRatio = targetAspectRatio(for: item, aspect: cropAspect)
        let imgAspect = postRotationAspect(for: item)
        draftCrop = Self.computeCropDrag(
            handle: handle,
            start: start,
            dx: dx,
            dy: dy,
            targetRatio: targetRatio,
            imageAspect: imgAspect
        )
    }

    public func endCropDrag() {
        cropDragStartRect = nil
        cropDragHandle = nil
        scheduleExportSizeEstimate()
    }

    private func postRotationAspect(for item: FilmItem) -> Double {
        let dims = outputDimensions(for: item, scale: 1.0, ignoreCrop: true)
        return Double(dims.width) / Double(max(dims.height, 1))
    }

    private func targetAspectRatio(for item: FilmItem, aspect: CropAspect) -> Double? {
        switch aspect {
        case .free: return nil
        case .r3_2: return 3.0 / 2.0
        case .r4_5: return 4.0 / 5.0
        case .r1_1: return 1.0
        case .original: return postRotationAspect(for: item)
        }
    }

    nonisolated static func fitAspectCrop(base: CropRect, targetRatio: Double, imageAspect: Double) -> CropRect {
        let cx = base.x + base.w * 0.5
        let cy = base.y + base.h * 0.5
        let normRatio = targetRatio / max(imageAspect, 1e-4)
        var w = base.w
        var h = w / normRatio
        if h > base.h {
            h = base.h
            w = h * normRatio
        }
        if w > 1.0 { w = 1.0; h = w / normRatio }
        if h > 1.0 { h = 1.0; w = h * normRatio }
        w = min(max(w, 0.05), 1.0)
        h = min(max(h, 0.05), 1.0)
        let x = min(max(cx - w * 0.5, 0.0), 1.0 - w)
        let y = min(max(cy - h * 0.5, 0.0), 1.0 - h)
        return CropRect(x: x, y: y, w: w, h: h)
    }

    nonisolated static func computeCropDrag(
        handle: CropDragHandle,
        start: CropRect,
        dx: Double,
        dy: Double,
        targetRatio: Double?,
        imageAspect: Double
    ) -> CropRect {
        let minEdge = 0.05
        if handle == .move {
            return CropRect(
                x: min(max(start.x + dx, 0.0), 1.0 - start.w),
                y: min(max(start.y + dy, 0.0), 1.0 - start.h),
                w: start.w,
                h: start.h
            )
        }

        let hasW = (handle == .w || handle == .nw || handle == .sw)
        let hasE = (handle == .e || handle == .ne || handle == .se)
        let hasN = (handle == .n || handle == .nw || handle == .ne)
        let hasS = (handle == .s || handle == .sw || handle == .se)

        guard let targetRatio else {
            var left = start.x
            var top = start.y
            var right = start.x + start.w
            var bottom = start.y + start.h
            if hasW { left = max(0.0, min(right - minEdge, start.x + dx)) }
            if hasE { right = min(1.0, max(left + minEdge, start.x + start.w + dx)) }
            if hasN { top = max(0.0, min(bottom - minEdge, start.y + dy)) }
            if hasS { bottom = min(1.0, max(top + minEdge, start.y + start.h + dy)) }
            return CropRect(x: left, y: top, w: right - left, h: bottom - top)
        }

        let normRatio = targetRatio / max(imageAspect, 1e-4)
        let minW = max(minEdge, minEdge * normRatio)
        let minH = minW / normRatio

        // Corner handles: anchor opposite corner
        if (hasW || hasE) && (hasN || hasS) {
            let anchorX = hasW ? (start.x + start.w) : start.x
            let anchorY = hasN ? (start.y + start.h) : start.y
            let signX = hasW ? -1.0 : 1.0
            let signY = hasN ? -1.0 : 1.0
            let maxW = signX < 0 ? anchorX : (1.0 - anchorX)
            let maxH = signY < 0 ? anchorY : (1.0 - anchorY)
            let propW = start.w + signX * dx
            let propH = start.h + signY * dy
            var w = abs(dx) >= abs(dy) ? propW : (propH * normRatio)
            let capW = min(maxW, maxH * normRatio)
            w = max(minW, min(capW, w))
            var h = w / normRatio
            if h < minH {
                h = minH
                w = h * normRatio
            }
            let x = signX < 0 ? (anchorX - w) : anchorX
            let y = signY < 0 ? (anchorY - h) : anchorY
            return CropRect(
                x: min(max(x, 0.0), 1.0 - w),
                y: min(max(y, 0.0), 1.0 - h),
                w: w,
                h: h
            )
        }

        // Left / right edge handles with locked aspect ratio
        if hasW || hasE {
            let anchorX = hasW ? (start.x + start.w) : start.x
            let signX = hasW ? -1.0 : 1.0
            let cy = start.y + start.h * 0.5
            let maxW = signX < 0 ? anchorX : (1.0 - anchorX)
            let capW = min(maxW, normRatio)
            let w = max(minW, min(capW, start.w + signX * dx))
            let h = w / normRatio
            let x = signX < 0 ? (anchorX - w) : anchorX
            let y = min(max(cy - h * 0.5, 0.0), 1.0 - h)
            return CropRect(x: min(max(x, 0.0), 1.0 - w), y: y, w: w, h: h)
        }

        // Top / bottom edge handles with locked aspect ratio
        let anchorY = hasN ? (start.y + start.h) : start.y
        let signY = hasN ? -1.0 : 1.0
        let cx = start.x + start.w * 0.5
        let maxH = signY < 0 ? anchorY : (1.0 - anchorY)
        let capH = min(maxH, 1.0 / normRatio)
        let h = max(minH, min(capH, start.h + signY * dy))
        let w = h * normRatio
        let y = signY < 0 ? (anchorY - h) : anchorY
        let x = min(max(cx - w * 0.5, 0.0), 1.0 - w)
        return CropRect(x: x, y: min(max(y, 0.0), 1.0 - h), w: w, h: h)
    }

    // MARK: - Eyedroppers (Pick Base & Pick Neutral) + Before/After

    public func togglePickFilmBase() {
        if !isPickingFilmBase {
            if isCropping { cancelCrop() }
            isPickingNeutral = false
        }
        isPickingFilmBase.toggle()
    }

    public func togglePickNeutral() {
        guard let item = selectedItem else { return }
        if item.recipe.conversionModel == .blackAndWhite {
            isPickingNeutral = false
            statusBannerMessage = "Neutral white balance is only available in Colour or Soft mode"
            return
        }
        if !isPickingNeutral {
            if isCropping { cancelCrop() }
            isPickingFilmBase = false
            holdingBeforePreview = false
        }
        isPickingNeutral.toggle()
    }

    /// Samples a 9x9 median linear patch at normalized display coords `(u, v)` and solves `(temperature, tint)` for neutral WB.
    public func sampleNeutralWhiteBalanceAtNormalizedPoint(u: Double, v: Double) {
        guard let item = selectedItem else { return }
        isPickingNeutral = false
        let src = Self.sourceCoordinates(u: u, v: v, recipe: item.recipe, ignoreCrop: isCropping)
        let useFull = item.hasFullPixels
        guard let sampled = RollAnalyzer.sampleSourcePatchMedian(
            width: useFull ? item.fullWidth : item.analysisWidth,
            height: useFull ? item.fullHeight : item.analysisHeight,
            pixelsSRGBA: useFull ? item.fullPixelsRGBA : item.analysisPixelsRGBA,
            normalizedU: src.u,
            normalizedV: src.v,
            radius: 4
        ) else {
            statusBannerMessage = "Could not sample that spot. Click a neutral grey or white surface."
            return
        }
        let active = activeStats(for: item)
        let sol = MetalFilmProcessor.shared.solveNeutralWhiteBalance(
            sampleRgbLin: sampled,
            stats: item.frameStats,
            recipe: item.recipe,
            rollAdjustedStats: active
        )
        guard sol.ok else {
            switch sol.reason {
            case .tooDark:
                statusBannerMessage = "That spot is too dark to balance. Click a grey or white surface."
            case .tooBright:
                statusBannerMessage = "That spot is too bright to balance. Click a mid-grey or shaded white surface."
            case .bwMode:
                statusBannerMessage = "Neutral white balance is only available in Colour or Soft mode."
            default:
                statusBannerMessage = "Could not sample that spot. Click a neutral grey or white surface."
            }
            return
        }
        updateRecipe(for: item.id) { r in
            r.temperature = sol.temperature
            r.tint = sol.tint
        }
        statusBannerMessage = sol.clamped
            ? "White balance matched (reached slider limit)"
            : "White balance matched"
    }

    public func toggleBeforeAfter() {
        holdingBeforePreview.toggle()
        triggerPreviewRender()
    }

    /// Recomputes frame stats for the current film-base choice, keeping any fitted reference.
    /// Uses fullPixelsRGBA when resident so medians match RAWDecoder.loadFilmItem exactly.
    private func recomputeStats(for item: FilmItem) {
        let r = item.recipe
        let useFull = item.hasFullPixels
        var stats = RollAnalyzer.analyzeFrame(
            width: useFull ? item.fullWidth : item.analysisWidth,
            height: useFull ? item.fullHeight : item.analysisHeight,
            pixelsSRGBA: useFull ? item.fullPixelsRGBA : item.analysisPixelsRGBA,
            customBase: r.hasCustomFilmBase ? SIMD3<Float>(r.customFilmBaseR, r.customFilmBaseG, r.customFilmBaseB) : nil
        )
        let old = item.frameStats
        stats.hasFittedReference = old.hasFittedReference
        stats.fittedExpR = old.fittedExpR
        stats.fittedExpG = old.fittedExpG
        stats.fittedExpB = old.fittedExpB
        stats.fittedLevelR = old.fittedLevelR
        stats.fittedLevelG = old.fittedLevelG
        stats.fittedLevelB = old.fittedLevelB
        item.frameStats = stats
        recomputeRollAnalysis(refreshUIOnChange: true)
    }

    /// Validates a sampled linear RGB value from `Pick Base`.
    /// Returns `nil` when valid, or an explanatory rejection message for dead-black film holders / white sprocket backlights.
    nonisolated public static func validateFilmBaseSample(_ sampled: SIMD3<Float>) -> String? {
        guard sampled.x.isFinite, sampled.y.isFinite, sampled.z.isFinite else {
            return "Could not sample film base. Click the unexposed film edge (rebate) or use Auto Base."
        }
        let maxCh = max(sampled.x, max(sampled.y, sampled.z))
        let minCh = min(sampled.x, min(sampled.y, sampled.z))
        if maxCh < 0.02 {
            return "That looks like the dark film holder rather than the unexposed film edge (rebate). Click the border strip just outside the image frame, or use Auto Base."
        }
        if minCh > 0.85 && maxCh > 0.95 {
            return "That looks like a bright sprocket backlight rather than the unexposed film edge (rebate). Click the border strip just outside the image frame, or use Auto Base."
        }
        return nil
    }

    /// (u, v) are normalized coordinates in the *displayed* (rotated/flipped/cropped) preview.
    public func sampleFilmBaseAtNormalizedPoint(u: Double, v: Double) {
        guard let item = selectedItem else { return }
        let src = Self.sourceCoordinates(u: u, v: v, recipe: item.recipe, ignoreCrop: isCropping)
        let useFull = item.hasFullPixels
        let sampled = RollAnalyzer.sampleFilmBase(
            width: useFull ? item.fullWidth : item.analysisWidth,
            height: useFull ? item.fullHeight : item.analysisHeight,
            pixelsSRGBA: useFull ? item.fullPixelsRGBA : item.analysisPixelsRGBA,
            normalizedU: src.u,
            normalizedV: src.v
        )
        if let rejection = Self.validateFilmBaseSample(sampled) {
            isPickingFilmBase = false
            statusBannerMessage = rejection
            return
        }
        performEdit(on: [item]) {
            item.recipe.hasCustomFilmBase = true
            item.recipe.customFilmBaseR = sampled.x
            item.recipe.customFilmBaseG = sampled.y
            item.recipe.customFilmBaseB = sampled.z
            recomputeStats(for: item)
        }
        isPickingFilmBase = false
        statusBannerMessage = String(format: "Sampled Film Base RGB: (%.3f, %.3f, %.3f) · Sync Roll to apply it to every frame", sampled.x, sampled.y, sampled.z)
    }

    /// Inverse of the shader's crop + display-horizontal-flip-then-rotate mapping.
    nonisolated static func sourceCoordinates(
        u: Double,
        v: Double,
        recipe: FilmEditRecipe,
        ignoreCrop: Bool = false
    ) -> (u: Double, v: Double) {
        let clampedU = min(max(u, 0), 1)
        let clampedV = min(max(v, 0), 1)
        let cu: Double
        let cv: Double
        if !ignoreCrop, let crop = recipe.crop?.normalized() {
            cu = crop.x + clampedU * crop.w
            cv = crop.y + clampedV * crop.h
        } else {
            cu = clampedU
            cv = clampedV
        }
        let fu = recipe.flipHorizontal ? (1.0 - cu) : cu
        let fv = cv
        let su: Double
        let sv: Double
        switch ((recipe.rotationQuarterTurns % 4) + 4) % 4 {
        case 1: su = fv; sv = 1.0 - fu
        case 2: su = 1.0 - fu; sv = 1.0 - fv
        case 3: su = 1.0 - fv; sv = fu
        default: su = fu; sv = fv
        }
        return (min(max(su, 0), 1), min(max(sv, 0), 1))
    }

    public func resetFilmBaseToAuto() {
        guard let item = selectedItem else { return }
        performEdit(on: [item]) {
            item.recipe.hasCustomFilmBase = false
            recomputeStats(for: item)
        }
        statusBannerMessage = "Reset Film Base to automatic estimate"
    }

    // MARK: - Match Reference Positive

    /// Applies fitted reference exponents & levels onto a frame's persisted recipe (undoable, synced, and saved to disk).
    public func applyReferenceFit(exponents: SIMD3<Float>, levels: SIMD3<Float>, to target: FilmItem, sourceName: String? = nil) {
        performEdit(on: [target]) {
            target.recipe.hasFittedReference = true
            target.recipe.fittedExpR = exponents.x
            target.recipe.fittedExpG = exponents.y
            target.recipe.fittedExpB = exponents.z
            target.recipe.fittedLevelR = levels.x
            target.recipe.fittedLevelG = levels.y
            target.recipe.fittedLevelB = levels.z
            target.frameStats.hasFittedReference = false
        }
        let expStr = String(format: "(%.2f, %.2f, %.2f)", exponents.x, exponents.y, exponents.z)
        if let sourceName {
            statusBannerMessage = "Fitted exponents \(expStr) from \(sourceName)"
        } else {
            statusBannerMessage = "Applied reference fit \(expStr)"
        }
    }

    /// Fits per-channel power-law exponents & base levels from a known-good positive image (`fit_exponents`)
    public func matchReferencePositive() {
        guard let item = selectedItem else { return }
        let panel = NSOpenPanel()
        panel.title = "Select a Converted Reference Positive Image to Match"
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.allowedContentTypes = [.jpeg, .png, .tiff, .image]

        guard panel.runModal() == .OK, let refURL = panel.url else { return }

        let itemID = item.id
        let negW = item.analysisWidth
        let negH = item.analysisHeight
        let negPixels = item.analysisPixelsRGBA
        let base = item.recipe.hasCustomFilmBase
            ? SIMD3<Float>(item.recipe.customFilmBaseR, item.recipe.customFilmBaseG, item.recipe.customFilmBaseB)
            : SIMD3<Float>(item.frameStats.baseR, item.frameStats.baseG, item.frameStats.baseB)
        statusBannerMessage = "Matching tones from \(refURL.lastPathComponent)…"

        Task { [weak self] in
            let fitted = await Self.runBlocking(on: BackgroundQueues.decode) { () -> (exponents: SIMD3<Float>, levels: SIMD3<Float>)? in
                autoreleasepool {
                    guard let ref = RAWDecoder.loadFilmItem(from: refURL) else { return nil }
                    let f = RollAnalyzer.fitExponentsFromReference(
                        negWidth: negW,
                        negHeight: negH,
                        negPixelsSRGBA: negPixels,
                        refWidth: ref.analysisWidth,
                        refHeight: ref.analysisHeight,
                        refPixelsSRGBA: ref.analysisPixelsRGBA,
                        base: base
                    )
                    return (f.exponents, f.levels)
                }
            }
            guard let self else { return }
            guard let target = self.items.first(where: { $0.id == itemID }) else { return }
            guard let fitted else {
                self.statusBannerMessage = "Could not read reference image \(refURL.lastPathComponent)"
                return
            }
            self.applyReferenceFit(exponents: fitted.exponents, levels: fitted.levels, to: target, sourceName: refURL.lastPathComponent)
        }
    }

    public func clearFittedReference() {
        guard let item = selectedItem else { return }
        performEdit(on: [item]) {
            item.recipe.hasFittedReference = false
            item.frameStats.hasFittedReference = false
        }
        statusBannerMessage = "Reverted to automatic conversion model"
    }

    // MARK: - Copy / paste / sync

    /// Copies conversion + adjustment settings into `target` (geometry stays per-frame).
    /// The film base is copied only when the source has a custom (eyedropper) base.
    private func applySharedSettings(from src: FilmEditRecipe, to item: FilmItem) {
        var r = item.recipe
        r.isConverted = src.isConverted
        r.conversionModel = src.conversionModel
        r.refExponent = src.refExponent
        r.exposure = src.exposure
        r.contrast = src.contrast
        r.highlights = src.highlights
        r.shadows = src.shadows
        r.blacks = src.blacks
        r.sharpness = src.sharpness
        r.temperature = src.temperature
        r.tint = src.tint
        r.saturation = src.saturation
        r.hasFittedReference = src.hasFittedReference
        if src.hasFittedReference {
            r.fittedExpR = src.fittedExpR
            r.fittedExpG = src.fittedExpG
            r.fittedExpB = src.fittedExpB
            r.fittedLevelR = src.fittedLevelR
            r.fittedLevelG = src.fittedLevelG
            r.fittedLevelB = src.fittedLevelB
        } else {
            item.frameStats.hasFittedReference = false
        }
        let baseChanged = src.hasCustomFilmBase && (
            !r.hasCustomFilmBase || r.customFilmBaseR != src.customFilmBaseR ||
            r.customFilmBaseG != src.customFilmBaseG || r.customFilmBaseB != src.customFilmBaseB
        )
        if src.hasCustomFilmBase {
            r.hasCustomFilmBase = true
            r.customFilmBaseR = src.customFilmBaseR
            r.customFilmBaseG = src.customFilmBaseG
            r.customFilmBaseB = src.customFilmBaseB
        }
        item.recipe = r
        if baseChanged { recomputeStats(for: item) }
    }

    public func copySettings() {
        guard let item = selectedItem else { return }
        copiedRecipe = item.recipe
        statusBannerMessage = "Copied settings from \(item.title) • ⇧⌘V to paste onto selected frames"
    }

    public func pasteSettings() {
        guard let src = copiedRecipe else {
            statusBannerMessage = "Nothing to paste · copy settings from a frame first (⇧⌘C)"
            return
        }
        let targets = selectionTargets
        performEdit(on: targets) {
            for item in targets { applySharedSettings(from: src, to: item) }
        }
        statusBannerMessage = "Pasted settings onto \(targets.count) frame(s)"
    }

    /// Syncs the primary frame's settings to the multi-selection (if >1 frames are selected) or the whole roll.
    public func syncCurrentSettingsToEntireRoll() {
        guard let source = selectedItem else { return }
        let src = source.recipe
        let targets = batchTargets.filter { $0.id != source.id }
        guard !targets.isEmpty else {
            statusBannerMessage = "Nothing to sync · import more frames or select several"
            return
        }
        performEdit(on: targets) {
            for item in targets { applySharedSettings(from: src, to: item) }
        }
        let scope = selectionTargets.count > 1 ? "\(targets.count) selected frame(s)" : "all \(items.count) frames"
        statusBannerMessage = "Synced \(source.title)'s settings to \(scope)"
    }
}
