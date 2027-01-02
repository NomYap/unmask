import Foundation
import AppKit
import UniformTypeIdentifiers
import simd

extension FilmRollViewModel {
    // MARK: - Import

    public func openImportPanel() {
        let panel = NSOpenPanel()
        panel.title = "Import Film Negative Scans (RAW, DNG, TIFF, PNG, JPEG, WebP, HEIC)"
        panel.prompt = "Import"
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = true
        panel.canChooseFiles = true
        panel.allowedContentTypes = [.rawImage, .tiff, .png, .jpeg, .heic, .heif, .webP, .image, .folder]

        if panel.runModal() == .OK {
            importURLs(panel.urls)
        }
    }

    /// Canonical path resolving symlinks so duplicate/symlinked scans deduplicate reliably.
    nonisolated static func canonicalPath(for url: URL) -> String {
        let resolved = (url as NSURL).filePathURL ?? url
        return resolved.resolvingSymlinksInPath().standardizedFileURL.path
    }

    /// Recursively collects supported image files, sorted in natural (Finder) order.
    nonisolated static func discoverSupportedFiles(in urls: [URL]) -> [URL] {
        var discovered: [URL] = []
        let fm = FileManager.default
        func acceptRegularFile(_ rawURL: URL) -> URL? {
            let url = (rawURL as NSURL).filePathURL ?? rawURL
            let name = url.lastPathComponent
            guard !name.hasPrefix("."),
                  RAWDecoder.supportedAllExtensions.contains(url.pathExtension.lowercased()) else {
                return nil
            }
            // Reject broken symlinks, missing files, and directories named like image files
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: url.path, isDirectory: &isDir), !isDir.boolValue else {
                return nil
            }
            return url
        }
        for rawURL in urls {
            let url = (rawURL as NSURL).filePathURL ?? rawURL
            var isDir: ObjCBool = false
            if fm.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue {
                if let enumerator = fm.enumerator(
                    at: url,
                    includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey],
                    options: [.skipsHiddenFiles, .skipsPackageDescendants]
                ) {
                    for case let fileURL as URL in enumerator {
                        if let valid = acceptRegularFile(fileURL) {
                            discovered.append(valid)
                        }
                    }
                }
            } else if let valid = acceptRegularFile(url) {
                discovered.append(valid)
            }
        }
        // De-duplicate by canonical path (handles symlinks & /var vs /private/var) and sort naturally
        var seen = Set<String>()
        discovered = discovered.filter { seen.insert(canonicalPath(for: $0)).inserted }
        discovered.sort { lhs, rhs in
            let l = lhs.deletingPathExtension().lastPathComponent
            let r = rhs.deletingPathExtension().lastPathComponent
            let c = l.localizedStandardCompare(r)
            if c != .orderedSame { return c == .orderedAscending }
            return lhs.path.localizedStandardCompare(rhs.path) == .orderedAscending
        }
        return discovered
    }

    /// Imports files/folders without blocking the UI: discovery and decoding run on background threads
    /// (bounded by `BackgroundQueues.decodeLimit`) and frames appear in the filmstrip in order as they finish.
    public func importURLs(_ urls: [URL]) {
        guard !urls.isEmpty else { return }
        if !isImporting {
            statusBannerMessage = "Scanning selection…"
        }
        let previous = activeImportTasks.last
        let task = Task { [weak self] in
            await previous?.value
            guard let self, !Task.isCancelled else { return }
            let found = await Self.runBlocking(on: BackgroundQueues.io) {
                Self.discoverSupportedFiles(in: urls)
            }
            guard !Task.isCancelled else { return }
            let existing = Set(self.items.compactMap { $0.sourceURL.map(Self.canonicalPath(for:)) })
                .union(self.pendingImportPaths)
            let files = found.filter { !existing.contains(Self.canonicalPath(for: $0)) }
            guard !files.isEmpty else {
                self.statusBannerMessage = found.isEmpty
                    ? "No supported RAW/TIFF/Image files found in selection."
                    : "Those scans are already in the roll."
                return
            }
            let filePaths = files.map(Self.canonicalPath(for:))
            self.pendingImportPaths.formUnion(filePaths)
            defer { self.pendingImportPaths.subtract(filePaths) }
            await self.runImport(files, sourceInputs: urls)
        }
        activeImportTasks.append(task)
        Task { [weak self] in
            await task.value
            self?.activeImportTasks.removeAll { $0 == task }
        }
    }

    private func runImport(_ files: [URL], sourceInputs: [URL]) async {
        let epoch = importEpoch
        guard !Task.isCancelled else { return }

        if !items.isEmpty && items.allSatisfy({ $0.isSyntheticSample }) {
            items.removeAll()
            selectedItemID = nil
            selectedIDs = []
            rollAnalysis = RollAnalysis()
            currentPreviewImage = nil
            currentPreviewItemID = nil
            currentHistogram = .empty
        }

        importActivity = BackgroundActivity(kind: .importing, title: "Importing", completed: 0, total: files.count)
        statusBannerMessage = "Decoding \(files.count) scan(s)…"

        let maxConcurrent = max(1, min(3, ProcessInfo.processInfo.activeProcessorCount / 3))
        var buffered: [Int: FilmItem?] = [:]
        var nextToEmit = 0
        var loaded = 0
        var loadedURLs: [URL] = []
        var failedNames: [String] = []
        var firstNewID: UUID?
        let selectFirst = selectedItemID == nil || items.isEmpty

        await withTaskGroup(of: (Int, FilmItem?).self) { group in
            var nextToStart = 0
            while nextToStart < min(maxConcurrent, files.count) && !Task.isCancelled && epoch == importEpoch {
                let index = nextToStart
                let url = files[index]
                group.addTask { (index, await Self.decodeForImport(url)) }
                nextToStart += 1
            }

            while let (index, decoded) = await group.next() {
                if Task.isCancelled || epoch != importEpoch {
                    group.cancelAll()
                    continue
                }

                buffered[index] = .some(decoded)

                // Emit in roll order so the filmstrip doesn't shuffle
                while let entry = buffered.removeValue(forKey: nextToEmit) {
                    if let item = entry {
                        items.append(item)
                        loaded += 1
                        if let src = item.sourceURL { loadedURLs.append(src) }
                        if residentOrder.count < maxResidentFrames { touchResident(item.id) }
                        if firstNewID == nil {
                            firstNewID = item.id
                            if selectFirst { setPrimarySelection(item, resetMultiSelection: true) }
                        }
                        enforceMemoryBudget()
                    } else {
                        failedNames.append(files[nextToEmit].lastPathComponent)
                    }
                    nextToEmit += 1
                }

                importActivity?.completed += 1
                if let activity = importActivity {
                    statusBannerMessage = "Decoding scans… \(activity.completed)/\(activity.total)"
                }

                if Task.isCancelled || epoch != importEpoch {
                    group.cancelAll()
                } else if nextToStart < files.count {
                    let i = nextToStart
                    let url = files[i]
                    group.addTask { (i, await Self.decodeForImport(url)) }
                    nextToStart += 1
                }
            }
        }

        // If the roll was cleared while this import was running, leave the cleared state untouched
        guard epoch == importEpoch else { return }

        importActivity = nil
        if !loadedURLs.isEmpty {
            recordRecents(sourceInputs: sourceInputs, loadedURLs: loadedURLs)
        }
        recomputeRollAnalysis()
        if useRollAnalysis && loaded > 0 {
            triggerPreviewRender()
            refreshAllThumbnails()
        }
        if Task.isCancelled {
            statusBannerMessage = "Import cancelled • \(loaded) of \(files.count) scan(s) imported"
        } else if loaded == 0 {
            statusBannerMessage = "Could not decode selected file(s)."
        } else if !failedNames.isEmpty {
            statusBannerMessage = "Imported \(loaded) scan(s) • could not decode: \(failedNames.prefix(3).joined(separator: ", "))\(failedNames.count > 3 ? "…" : "")"
        } else {
            statusBannerMessage = "Imported \(loaded) negative scan(s) • 1-Click Auto-Conversion applied"
        }
    }

    public func cancelImport() {
        for task in activeImportTasks { task.cancel() }
    }

    nonisolated private static func decodeForImport(_ url: URL) async -> FilmItem? {
        guard !Task.isCancelled else { return nil }
        let flag = CancellationFlag()
        return await withTaskCancellationHandler {
            await runBlocking(on: BackgroundQueues.decode) { () -> FilmItem? in
                guard !flag.isCancelled else { return nil }
                BackgroundQueues.decodeLimit.wait()
                defer { BackgroundQueues.decodeLimit.signal() }
                return autoreleasepool {
                    guard !flag.isCancelled else { return nil }
                    guard let item = RAWDecoder.loadFilmItem(from: url) else { return nil }
                    guard !flag.isCancelled else { return nil }
                    // If a saved sidecar specifies a custom film base or linear TIFF input, reflect it in frameStats right away
                    if item.recipe.hasCustomFilmBase || item.recipe.linearInput {
                        let custom: SIMD3<Float>? = item.recipe.hasCustomFilmBase
                            ? SIMD3<Float>(item.recipe.customFilmBaseR, item.recipe.customFilmBaseG, item.recipe.customFilmBaseB)
                            : nil
                        let useFull = item.hasFullPixels
                        item.frameStats = RollAnalyzer.analyzeFrame(
                            width: useFull ? item.fullWidth : item.analysisWidth,
                            height: useFull ? item.fullHeight : item.analysisHeight,
                            pixelsSRGBA: useFull ? item.fullPixelsRGBA : item.analysisPixelsRGBA,
                            customBase: custom,
                            linearInput: item.recipe.linearInput
                        )
                    }
                    guard !flag.isCancelled else { return nil }
                    // The item isn't shared with the UI yet, so it's safe to fill its thumbnail here
                    item.thumbnail = MetalFilmProcessor.shared.renderThumbnail(for: item, activeStats: item.frameStats)
                    return item
                }
            }
        } onCancel: {
            flag.cancel()
        }
    }

    public func handleDroppedProviders(_ providers: [NSItemProvider]) -> Bool {
        let fileProviders = providers.filter { $0.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) }
        guard !fileProviders.isEmpty else { return false }

        final class URLCollector: @unchecked Sendable {
            private let lock = NSLock()
            private var urls: [URL] = []
            func add(_ url: URL) { lock.lock(); urls.append(url); lock.unlock() }
            func all() -> [URL] { lock.lock(); defer { lock.unlock() }; return urls }
        }
        let collector = URLCollector()
        let group = DispatchGroup()

        for provider in fileProviders {
            group.enter()
            provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
                let rawURL: URL?
                if let data = item as? Data, let url = URL(dataRepresentation: data, relativeTo: nil) {
                    rawURL = url
                } else if let url = item as? URL {
                    rawURL = url
                } else if let str = item as? String, let url = URL(string: str) {
                    rawURL = url
                } else {
                    rawURL = nil
                }
                if let rawURL {
                    // Convert Finder file-reference URLs (file:///.file/id=...) to real path URLs
                    let pathURL = (rawURL as NSURL).filePathURL ?? rawURL
                    collector.add(pathURL)
                }
                group.leave()
            }
        }

        group.notify(queue: .main) { [weak self] in
            let urls = collector.all()
            guard !urls.isEmpty else { return }
            MainActor.assumeIsolated {
                self?.importURLs(urls)
            }
        }
        return true
    }

    // MARK: - Preview rendering (background, coalesced)

    /// Requests a preview render of the primary frame. Renders run on a background queue; while one is
    /// in flight further requests collapse into a single follow-up render of the latest state, so slider
    /// drags never build a backlog and the UI thread never blocks.
    public func triggerPreviewRender() {
        renderPending = true
        pumpRender()
    }

    private func pumpRender() {
        guard !renderInFlight, renderPending else { return }
        renderPending = false

        guard let item = selectedItem else {
            currentPreviewImage = nil
            currentPreviewCGImage = nil
            currentPreviewItemID = nil
            currentPreviewWasUncropped = false
            currentHistogram = .empty
            isPreviewLoading = false
            return
        }

        guard item.hasFullPixels else {
            if currentPreviewItemID != item.id {
                currentPreviewImage = item.thumbnail
                currentPreviewCGImage = nil
            }
            if failedReloadIDs.contains(item.id) || item.sourceURL == nil {
                isPreviewLoading = false
                if let name = item.sourceURL?.lastPathComponent {
                    statusBannerMessage = "Could not re-read \(name) · showing thumbnail preview"
                }
            } else {
                isPreviewLoading = true
                ensureFullPixels(item)
            }
            return
        }

        renderInFlight = true
        if currentPreviewItemID != item.id { isPreviewLoading = true }

        var previewRecipe = item.recipe
        let showingBefore = holdingBeforePreview
        let uncroppedForCropUI = isCropping
        if uncroppedForCropUI { previewRecipe.straightenDegrees = draftStraighten }
        if showingBefore { previewRecipe.isConverted = false }
        let previewSnap = item.renderSnapshot(recipe: previewRecipe)
        let thumbSnap: FilmItem? = (showingBefore || uncroppedForCropUI) ? nil : item.thumbnailSnapshot()
        let stats = activeStats(for: item)
        let itemID = item.id
        let thumbVersion = bumpThumbnailVersion(itemID)

        Task { [weak self] in
            let result = await Self.runBlocking(on: BackgroundQueues.preview) { () -> (NSImage?, CGImage?, HistogramData, NSImage?) in
                let rendered = MetalFilmProcessor.shared.renderPreviewAndHistogram(
                    for: previewSnap,
                    activeStats: stats,
                    ignoreCrop: uncroppedForCropUI
                )
                let thumb = thumbSnap.flatMap { MetalFilmProcessor.shared.renderThumbnail(for: $0, activeStats: stats) }
                return (rendered.image, rendered.cgImage, rendered.histogram, thumb)
            }
            guard let self else { return }
            self.renderInFlight = false
            if let live = self.items.first(where: { $0.id == itemID }) {
                if let thumb = result.3, self.thumbnailVersions[itemID] == thumbVersion {
                    live.thumbnail = thumb
                }
                if self.selectedItem?.id == itemID {
                    if let image = result.0 {
                        self.currentPreviewImage = image
                        self.currentPreviewCGImage = result.1
                        self.currentPreviewWasUncropped = uncroppedForCropUI
                        self.currentHistogram = result.2
                        self.currentPreviewItemID = itemID
                        self.scheduleExportSizeEstimate()
                    }
                    self.isPreviewLoading = false
                }
            }
            self.pumpRender()
        }
    }

    func bumpThumbnailVersion(_ id: UUID) -> Int {
        let v = (thumbnailVersions[id] ?? 0) + 1
        thumbnailVersions[id] = v
        return v
    }

    /// Re-renders filmstrip thumbnails in the background (all frames when `targets` is nil).
    /// Uses lightweight `thumbnailSnapshot()` (omitting ~70 MB `fullPixelsRGBA`) and cancels stale full-roll refreshes.
    public func refreshThumbnails(_ targets: [FilmItem]? = nil) {
        let isFullRefresh = (targets == nil)
        let jobs = (targets ?? items).map { item in
            (id: item.id, snap: item.thumbnailSnapshot(), stats: activeStats(for: item), version: bumpThumbnailVersion(item.id))
        }
        if isFullRefresh {
            thumbnailRefreshTask?.cancel()
            thumbnailRefreshTask = nil
        }
        guard !jobs.isEmpty else { return }
        let task = Task { [weak self] in
            for job in jobs {
                guard !Task.isCancelled else { return }
                let image = await Self.runBlocking(on: BackgroundQueues.thumbnail) {
                    MetalFilmProcessor.shared.renderThumbnail(for: job.snap, activeStats: job.stats)
                }
                guard let self, !Task.isCancelled else { return }
                if self.thumbnailVersions[job.id] == job.version,
                   let live = self.items.first(where: { $0.id == job.id }) {
                    live.thumbnail = image
                }
            }
        }
        if isFullRefresh {
            thumbnailRefreshTask = task
        }
    }

    public func refreshAllThumbnails() {
        refreshThumbnails(nil)
    }

    // MARK: - Neighbor prefetching & on-demand full-pixel reload

    func prefetchNeighbors(of item: FilmItem) {
        guard let index = items.firstIndex(where: { $0.id == item.id }) else { return }
        let neighborIDs: [UUID] = [1, -1].compactMap { offset in
            let i = index + offset
            return items.indices.contains(i) ? items[i].id : nil
        }
        let keepIDs = Set(neighborIDs).union([item.id])
        // Cancel stale primary AND neighbor decodes on rapid selection scrubbing
        for (id, task) in reloadTasks where !keepIDs.contains(id) {
            task.cancel()
            reloadTasks.removeValue(forKey: id)
            reloadTokens.removeValue(forKey: id)
        }

        for offset in [1, -1] {
            let i = index + offset
            guard items.indices.contains(i) else { continue }
            let neighbor = items[i]
            if !neighbor.hasFullPixels {
                touchResident(neighbor.id)
                ensureFullPixels(neighbor)
            }
        }
    }

    func ensureFullPixels(_ item: FilmItem) {
        guard !item.hasFullPixels, let url = item.sourceURL,
              reloadTokens[item.id] == nil, !failedReloadIDs.contains(item.id) else { return }
        nextReloadToken += 1
        let token = nextReloadToken
        let id = item.id
        reloadTokens[id] = token
        let w = item.fullWidth
        let h = item.fullHeight
        let flag = CancellationFlag()

        let task = Task { [weak self] in
            let pixels = await withTaskCancellationHandler {
                await Self.runBlocking(on: BackgroundQueues.decode) { () -> [Float]? in
                    guard !flag.isCancelled else { return nil }
                    BackgroundQueues.decodeLimit.wait()
                    defer { BackgroundQueues.decodeLimit.signal() }
                    return autoreleasepool {
                        guard !flag.isCancelled else { return nil }
                        let decoded = RAWDecoder.loadFilmItem(from: url)?.fullPixelsRGBA
                        return flag.isCancelled ? nil : decoded
                    }
                }
            } onCancel: {
                flag.cancel()
            }
            guard let self else { return }
            guard self.reloadTokens[id] == token else { return }
            self.reloadTokens.removeValue(forKey: id)
            self.reloadTasks.removeValue(forKey: id)
            guard !Task.isCancelled, !flag.isCancelled else { return }
            guard let live = self.items.first(where: { $0.id == id }) else { return }
            if let pixels, live.restoreFullPixels(pixels, width: w, height: h) {
                if !self.residentOrder.contains(id) { self.touchResident(id) }
                let wasDirty = live.statsDirty
                let rollRefreshed = wasDirty ? self.recomputeStats(for: live, recomputeRoll: true) : false
                if wasDirty && !rollRefreshed {
                    self.refreshThumbnails([live])
                }
                self.enforceMemoryBudget()
                if !rollRefreshed && self.selectedItem?.id == id {
                    self.triggerPreviewRender()
                }
            } else {
                self.failedReloadIDs.insert(id)
                if self.selectedItem?.id == id {
                    self.isPreviewLoading = false
                    self.statusBannerMessage = "Could not re-read \(url.lastPathComponent) · was it moved or deleted?"
                }
            }
        }
        reloadTasks[id] = task
    }
}
