import Foundation
import SwiftUI
import AppKit
import ImageIO
import UniformTypeIdentifiers
import simd

/// Background queues for blocking work (RAW decode, Metal render, export, disk I/O).
/// Kept outside the @MainActor view model so nonisolated helpers can use them.
enum BackgroundQueues {
    /// RAW/TIFF/JPEG decoding (import + on-demand re-decode of evicted preview buffers)
    static let decode = DispatchQueue(label: "org.unmaskfilm.decode", qos: .userInitiated, attributes: .concurrent)
    /// Interactive preview renders (serial; the view model coalesces requests so only one is ever queued)
    static let preview = DispatchQueue(label: "org.unmaskfilm.preview", qos: .userInteractive)
    /// Filmstrip thumbnails
    static let thumbnail = DispatchQueue(label: "org.unmaskfilm.thumbnail", qos: .utility)
    /// Full-resolution exports (concurrency is limited by the caller)
    static let export = DispatchQueue(label: "org.unmaskfilm.export", qos: .userInitiated, attributes: .concurrent)
    /// Recipe writes
    static let io = DispatchQueue(label: "org.unmaskfilm.io", qos: .utility)
}

/// Progress of a long-running import or export.
public struct BackgroundActivity: Equatable {
    public enum Kind: Equatable { case importing, exporting }
    public var kind: Kind
    public var title: String
    public var completed: Int
    public var total: Int

    public var fraction: Double { total > 0 ? min(1.0, Double(completed) / Double(total)) : 0 }
}

/// Undo/redo record for one frame (recipe + analysis stats, since the eyedropper/reference fit change both).
struct EditSnapshot {
    let id: UUID
    let recipe: FilmEditRecipe
    let stats: ChannelDensityStats
}

/// One entry in File → Open Recent and the empty-state Recent Rolls list.
public struct RecentRollEntry: Identifiable, Equatable {
    public let url: URL
    public let isDirectory: Bool

    public var id: String { url.path }
    public var displayName: String { url.lastPathComponent }

    public var parentHint: String {
        let parent = url.deletingLastPathComponent().path
        let home = NSHomeDirectory()
        if parent == home { return "~" }
        if parent.hasPrefix(home + "/") {
            return "~" + String(parent.dropFirst(home.count))
        }
        return parent
    }
}

private enum PrefKey {
    static let migratedFromPositiv = "unmask.migration.fromPositivV1"
    static let exportTIFF = "unmask.export.as16BitTIFF"
    static let exportQuality = "unmask.export.qualityPercent"
    static let exportScale = "unmask.export.scalePercent"
    static let exportTemplate = "unmask.export.filenameTemplate"
    static let exportFolder = "unmask.export.lastFolder"
    static let recentPaths = "unmask.import.recentPaths"
    static let metaEmbed = "unmask.meta.embed"
    static let metaStock = "unmask.meta.filmStock"
    static let metaISO = "unmask.meta.iso"
    static let metaCamera = "unmask.meta.camera"
    static let metaLens = "unmask.meta.lens"
    static let metaNotes = "unmask.meta.notes"
    static let metaExpanded = "unmask.meta.expanded"
}

@MainActor
public final class FilmRollViewModel: ObservableObject {
    /// Single shared instance (the app has exactly one window; the AppDelegate forwards Finder "Open With" files here).
    public static let shared = FilmRollViewModel()

    public static let defaultStatusMessage = "Drop or Import Film Negative Scans (RAW, NEF, CR3, ARW, DNG, TIFF, JPEG)"
    public static let defaultFilenameTemplate = "{name}_Unmask"

    // MARK: Roll & selection
    @Published public var items: [FilmItem] = []
    /// Primary (displayed) frame
    @Published public var selectedItemID: UUID?
    /// All selected frames (always contains the primary frame when one exists)
    @Published public var selectedIDs: Set<UUID> = []

    // MARK: Roll Analysis (opt-in; default OFF so per-frame RT matching is the default)
    @Published public var useRollAnalysis: Bool = false
    @Published public private(set) var rollAnalysis: RollAnalysis = RollAnalysis()

    // MARK: Preview
    @Published public var currentPreviewImage: NSImage?
    @Published public var currentHistogram: HistogramData = .empty
    /// True while the selected frame's full preview is being (re)decoded or rendered for the first time
    @Published public var isPreviewLoading: Bool = false

    // MARK: Viewport UI state
    @Published public var isPickingFilmBase: Bool = false
    @Published public var isHoveringPreview: Bool = false
    @Published public var holdingBeforePreview: Bool = false
    @Published public var zoomScale: CGFloat = 1.0
    @Published public var isDropTargeted: Bool = false
    @Published public var statusBannerMessage: String = FilmRollViewModel.defaultStatusMessage

    // MARK: Background activity & recents
    @Published public private(set) var importActivity: BackgroundActivity?
    @Published public private(set) var exportActivity: BackgroundActivity?
    @Published public private(set) var lastExportedURLs: [URL] = []
    /// Recent imported folders/files (up to 8, persisted in UserDefaults; never auto-loaded on launch)
    @Published public private(set) var recentRolls: [RecentRollEntry] = []
    public var recentURLs: [URL] { recentRolls.map(\.url) }
    private let maxRecentRolls = 8

    // MARK: Undo / clipboard
    @Published private var undoStack: [[EditSnapshot]] = []
    @Published private var redoStack: [[EditSnapshot]] = []
    @Published public private(set) var copiedRecipe: FilmEditRecipe?

    // MARK: Export preferences (persisted; JPEG is the primary default)
    @Published public var exportAs16BitTIFF: Bool = false {
        didSet { UserDefaults.standard.set(exportAs16BitTIFF, forKey: PrefKey.exportTIFF) }
    }
    @Published public var exportQualityPercent: Double = 98.0 {
        didSet { UserDefaults.standard.set(exportQualityPercent, forKey: PrefKey.exportQuality) }
    }
    @Published public var exportScalePercent: Double = 100.0 {
        didSet { UserDefaults.standard.set(exportScalePercent, forKey: PrefKey.exportScale) }
    }
    /// Tokens: {name} source file name, {n} frame number (01, 02…), {stock} film stock, {date} yyyy-MM-dd
    @Published public var exportFilenameTemplate: String = FilmRollViewModel.defaultFilenameTemplate {
        didSet { UserDefaults.standard.set(exportFilenameTemplate, forKey: PrefKey.exportTemplate) }
    }
    @Published public var lastExportFolderPath: String? {
        didSet { UserDefaults.standard.set(lastExportFolderPath, forKey: PrefKey.exportFolder) }
    }

    // MARK: Film metadata (roll-level, persisted, embedded into exports)
    @Published public var embedFilmMetadata: Bool = true {
        didSet { UserDefaults.standard.set(embedFilmMetadata, forKey: PrefKey.metaEmbed) }
    }
    @Published public var metaFilmStock: String = "" {
        didSet { UserDefaults.standard.set(metaFilmStock, forKey: PrefKey.metaStock) }
    }
    @Published public var metaISO: String = "" {
        didSet { UserDefaults.standard.set(metaISO, forKey: PrefKey.metaISO) }
    }
    @Published public var metaCamera: String = "" {
        didSet { UserDefaults.standard.set(metaCamera, forKey: PrefKey.metaCamera) }
    }
    @Published public var metaLens: String = "" {
        didSet { UserDefaults.standard.set(metaLens, forKey: PrefKey.metaLens) }
    }
    @Published public var metaNotes: String = "" {
        didSet { UserDefaults.standard.set(metaNotes, forKey: PrefKey.metaNotes) }
    }
    @Published public var showMetadataSection: Bool = false {
        didSet { UserDefaults.standard.set(showMetadataSection, forKey: PrefKey.metaExpanded) }
    }

    // MARK: Private state
    private var activeImportTasks: [Task<Void, Never>] = []
    private var pendingImportPaths = Set<String>()
    private var importEpoch: Int = 0
    private var exportTask: Task<Void, Never>?

    private var renderInFlight = false
    private var renderPending = false
    private var currentPreviewItemID: UUID?

    /// Most-recently-viewed frames whose 2560px preview buffers stay in memory (most recent last)
    private var residentOrder: [UUID] = []
    private let maxResidentFrames = 10
    private var reloadingIDs = Set<UUID>()
    private var failedReloadIDs = Set<UUID>()

    private var thumbnailVersions: [UUID: Int] = [:]

    private var pendingSidecarIDs = Set<UUID>()
    private var sidecarFlushTask: Task<Void, Never>?

    private var lastCoalesceKey: String?
    private var lastEditTime = Date.distantPast
    private let maxUndoDepth = 200
    /// Stable anchor frame for Shift-click range multi-selection
    private var selectionAnchorID: UUID?

    private var keyMonitor: Any?

    private static let exportDateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd"
        return f
    }()

    deinit {
        if let monitor = keyMonitor {
            NSEvent.removeMonitor(monitor)
        }
    }

    /// One-time migration of legacy `positiv.*` UserDefaults (from current defaults or the former `org.positiv.macos` bundle domain).
    static func migrateLegacyPreferencesIfNeeded(in defaults: UserDefaults = .standard) {
        guard !defaults.bool(forKey: PrefKey.migratedFromPositiv) else { return }
        let legacyDomain = defaults.persistentDomain(forName: "org.positiv.macos") ?? [:]
        let keyPairs: [(String, String)] = [
            ("positiv.export.as16BitTIFF", PrefKey.exportTIFF),
            ("positiv.export.qualityPercent", PrefKey.exportQuality),
            ("positiv.export.scalePercent", PrefKey.exportScale),
            ("positiv.export.filenameTemplate", PrefKey.exportTemplate),
            ("positiv.export.lastFolder", PrefKey.exportFolder),
            ("positiv.import.recentPaths", PrefKey.recentPaths),
            ("positiv.meta.embed", PrefKey.metaEmbed),
            ("positiv.meta.filmStock", PrefKey.metaStock),
            ("positiv.meta.iso", PrefKey.metaISO),
            ("positiv.meta.camera", PrefKey.metaCamera),
            ("positiv.meta.lens", PrefKey.metaLens),
            ("positiv.meta.notes", PrefKey.metaNotes),
            ("positiv.meta.expanded", PrefKey.metaExpanded)
        ]
        for (legacyKey, newKey) in keyPairs {
            guard defaults.object(forKey: newKey) == nil else { continue }
            if let value = defaults.object(forKey: legacyKey) ?? legacyDomain[legacyKey] {
                defaults.set(value, forKey: newKey)
            }
        }
        defaults.set(true, forKey: PrefKey.migratedFromPositiv)
    }

    public init() {
        let d = UserDefaults.standard
        Self.migrateLegacyPreferencesIfNeeded(in: d)
        if d.object(forKey: PrefKey.exportTIFF) != nil { exportAs16BitTIFF = d.bool(forKey: PrefKey.exportTIFF) }
        if d.object(forKey: PrefKey.exportQuality) != nil {
            exportQualityPercent = min(max(d.double(forKey: PrefKey.exportQuality), 50), 100)
        }
        if d.object(forKey: PrefKey.exportScale) != nil {
            exportScalePercent = min(max(d.double(forKey: PrefKey.exportScale), 25), 100)
        }
        if let t = d.string(forKey: PrefKey.exportTemplate), !t.trimmingCharacters(in: .whitespaces).isEmpty {
            if t == "{name}_Positive" || t == "{name}_Positiv" {
                exportFilenameTemplate = Self.defaultFilenameTemplate
                d.set(Self.defaultFilenameTemplate, forKey: PrefKey.exportTemplate)
            } else {
                exportFilenameTemplate = t
            }
        }
        lastExportFolderPath = d.string(forKey: PrefKey.exportFolder)
        if d.object(forKey: PrefKey.metaEmbed) != nil { embedFilmMetadata = d.bool(forKey: PrefKey.metaEmbed) }
        metaFilmStock = d.string(forKey: PrefKey.metaStock) ?? ""
        metaISO = d.string(forKey: PrefKey.metaISO) ?? ""
        metaCamera = d.string(forKey: PrefKey.metaCamera) ?? ""
        metaLens = d.string(forKey: PrefKey.metaLens) ?? ""
        metaNotes = d.string(forKey: PrefKey.metaNotes) ?? ""
        showMetadataSection = d.bool(forKey: PrefKey.metaExpanded)
        loadRecentsFromDefaults()
    }

    // MARK: - Derived state

    public var selectedItem: FilmItem? {
        guard let id = selectedItemID else { return items.first }
        return items.first(where: { $0.id == id }) ?? items.first
    }

    /// Selected frames in roll order (falls back to the primary frame)
    public var selectionTargets: [FilmItem] {
        let picked = items.filter { selectedIDs.contains($0.id) }
        if !picked.isEmpty { return picked }
        if let item = selectedItem { return [item] }
        return []
    }

    public var multiSelectionCount: Int { selectionTargets.count }

    /// Frames that "Export All" / "Sync" act on: the multi-selection when >1 frames are selected, else the whole roll
    public var batchTargets: [FilmItem] {
        let sel = selectionTargets
        return sel.count > 1 ? sel : items
    }

    public var canUndo: Bool { !undoStack.isEmpty }
    public var canRedo: Bool { !redoStack.isEmpty }
    public var isImporting: Bool { importActivity != nil }
    public var isExporting: Bool { exportActivity != nil }

    public func frameNumber(of item: FilmItem) -> Int {
        (items.firstIndex(where: { $0.id == item.id }) ?? 0) + 1
    }

    /// Export pixel dimensions for `item` at the current scale, accounting for 90°/270° rotation.
    public func outputDimensions(for item: FilmItem, scale: Double? = nil) -> (width: Int, height: Int) {
        let s = scale ?? (exportScalePercent / 100.0)
        let w = max(1, Int(round(Double(item.nativeWidth) * s)))
        let h = max(1, Int(round(Double(item.nativeHeight) * s)))
        let turns = ((item.recipe.rotationQuarterTurns % 4) + 4) % 4
        return turns % 2 == 1 ? (h, w) : (w, h)
    }

    public func activeStats(for item: FilmItem) -> ChannelDensityStats {
        if useRollAnalysis, rollAnalysis.frameCount >= 2, !item.recipe.hasCustomFilmBase {
            return RollAnalyzer.applyRoll(rollAnalysis, to: item.frameStats)
        }
        return item.frameStats
    }

    public func setRollAnalysis(_ enabled: Bool) {
        guard useRollAnalysis != enabled else { return }
        useRollAnalysis = enabled
        recomputeRollAnalysis()
        triggerPreviewRender()
        refreshAllThumbnails()
        if enabled {
            if rollAnalysis.frameCount >= 2 {
                statusBannerMessage = "Roll Analysis ON — shared colour balance across \(rollAnalysis.frameCount) frames (per-frame exposure kept)"
            } else {
                statusBannerMessage = "Roll Analysis ON — import 2+ frames to share colour balance across the roll"
            }
        } else {
            statusBannerMessage = "Roll Analysis OFF — per-frame automatic colour balance"
        }
    }

    public func toggleRollAnalysis() {
        setRollAnalysis(!useRollAnalysis)
    }

    private func recomputeRollAnalysis(refreshUIOnChange: Bool = false) {
        let updated = RollAnalyzer.analyzeRoll(items)
        let changed = updated != rollAnalysis
        rollAnalysis = updated
        if refreshUIOnChange && changed && useRollAnalysis {
            triggerPreviewRender()
            refreshAllThumbnails()
        }
    }

    // MARK: - Import

    public func openImportPanel() {
        let panel = NSOpenPanel()
        panel.title = "Import Film Negative Scans (RAW, DNG, TIFF, PNG, JPEG)"
        panel.prompt = "Import"
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = true
        panel.canChooseFiles = true
        panel.allowedContentTypes = [.rawImage, .tiff, .png, .jpeg, .heic, .image, .folder]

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
    /// (up to 3 at once) and frames appear in the filmstrip in order as they finish.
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

    private final class CancellationFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var cancelled = false
        func cancel() { lock.lock(); cancelled = true; lock.unlock() }
        var isCancelled: Bool { lock.lock(); defer { lock.unlock() }; return cancelled }
    }

    nonisolated private static func decodeForImport(_ url: URL) async -> FilmItem? {
        guard !Task.isCancelled else { return nil }
        let flag = CancellationFlag()
        return await withTaskCancellationHandler {
            await runBlocking(on: BackgroundQueues.decode) { () -> FilmItem? in
                autoreleasepool {
                    guard !flag.isCancelled else { return nil }
                    guard let item = RAWDecoder.loadFilmItem(from: url) else { return nil }
                    guard !flag.isCancelled else { return nil }
                    // If a saved sidecar specifies a custom film base, reflect it in frameStats right away
                    if item.recipe.hasCustomFilmBase {
                        let custom = SIMD3<Float>(item.recipe.customFilmBaseR, item.recipe.customFilmBaseG, item.recipe.customFilmBaseB)
                        let useFull = item.hasFullPixels
                        item.frameStats = RollAnalyzer.analyzeFrame(
                            width: useFull ? item.fullWidth : item.analysisWidth,
                            height: useFull ? item.fullHeight : item.analysisHeight,
                            pixelsSRGBA: useFull ? item.fullPixelsRGBA : item.analysisPixelsRGBA,
                            customBase: custom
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

    /// Runs blocking work on a GCD queue and resumes the caller when it's done.
    nonisolated static func runBlocking<T>(on queue: DispatchQueue, _ work: @escaping () -> T) async -> T {
        await withCheckedContinuation { (continuation: CheckedContinuation<T, Never>) in
            queue.async {
                continuation.resume(returning: work())
            }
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

    // MARK: - Recent rolls (persisted in UserDefaults; never auto-loaded on launch)

    private func loadRecentsFromDefaults() {
        let rawPaths = UserDefaults.standard.stringArray(forKey: PrefKey.recentPaths) ?? []
        let fm = FileManager.default
        var seen = Set<String>()
        var valid: [RecentRollEntry] = []
        for path in rawPaths {
            let canonical = Self.canonicalPath(for: URL(fileURLWithPath: path))
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: canonical, isDirectory: &isDir),
                  seen.insert(canonical).inserted else { continue }
            valid.append(RecentRollEntry(
                url: URL(fileURLWithPath: canonical, isDirectory: isDir.boolValue),
                isDirectory: isDir.boolValue
            ))
            if valid.count >= maxRecentRolls { break }
        }
        recentRolls = valid
        let persisted = valid.map(\.url.path)
        if persisted != rawPaths {
            saveRecentsToDefaults()
        }
    }

    private func saveRecentsToDefaults() {
        let paths = recentRolls.map(\.url.path)
        if paths.isEmpty {
            UserDefaults.standard.removeObject(forKey: PrefKey.recentPaths)
        } else {
            UserDefaults.standard.set(paths, forKey: PrefKey.recentPaths)
        }
    }

    /// Removes any recent entries whose folder or file no longer exists on disk.
    public func pruneMissingRecents() {
        let fm = FileManager.default
        let kept = recentRolls.filter { fm.fileExists(atPath: $0.url.path) }
        guard kept != recentRolls else { return }
        recentRolls = kept
        saveRecentsToDefaults()
    }

    /// Records the imported folder(s) or single file(s) at the top of `recentRolls` (max 8, canonical dedup).
    private func recordRecents(sourceInputs: [URL], loadedURLs: [URL]) {
        guard !loadedURLs.isEmpty else { return }
        let fm = FileManager.default
        let loadedCanonical = loadedURLs.map(Self.canonicalPath(for:))

        var candidates: [String] = []
        var coveredIndices = Set<Int>()

        // 1. Folders explicitly imported by the user
        for input in sourceInputs {
            let path = Self.canonicalPath(for: input)
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: path, isDirectory: &isDir), isDir.boolValue else { continue }
            let prefix = path.hasSuffix("/") ? path : path + "/"
            var matchedAny = false
            for (idx, filePath) in loadedCanonical.enumerated() where filePath.hasPrefix(prefix) {
                coveredIndices.insert(idx)
                matchedAny = true
            }
            if matchedAny { candidates.append(path) }
        }

        // 2. Directly selected files: collapse >=2 files from the same folder into that folder; keep single files as-is
        var filesByParent: [String: [String]] = [:]
        var parentOrder: [String] = []
        for (idx, filePath) in loadedCanonical.enumerated() where !coveredIndices.contains(idx) {
            let parent = URL(fileURLWithPath: filePath).deletingLastPathComponent().path
            if filesByParent[parent] == nil { parentOrder.append(parent) }
            filesByParent[parent, default: []].append(filePath)
        }
        for parent in parentOrder {
            let group = filesByParent[parent] ?? []
            if group.count >= 2 {
                candidates.append(parent)
            } else if let single = group.first {
                candidates.append(single)
            }
        }

        guard !candidates.isEmpty else { return }
        var updated = recentRolls
        for path in candidates.reversed() {
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: path, isDirectory: &isDir) else { continue }
            let entry = RecentRollEntry(
                url: URL(fileURLWithPath: path, isDirectory: isDir.boolValue),
                isDirectory: isDir.boolValue
            )
            updated.removeAll { $0.id == entry.id }
            updated.insert(entry, at: 0)
        }
        // Prune vanished entries and cap at 8
        updated = updated.filter { fm.fileExists(atPath: $0.url.path) }
        if updated.count > maxRecentRolls {
            updated = Array(updated.prefix(maxRecentRolls))
        }
        recentRolls = updated
        saveRecentsToDefaults()
    }

    public func openRecent(_ entry: RecentRollEntry) {
        guard FileManager.default.fileExists(atPath: entry.url.path) else {
            recentRolls.removeAll { $0.id == entry.id }
            saveRecentsToDefaults()
            statusBannerMessage = "\"\(entry.displayName)\" could not be found — removed from Recents"
            return
        }
        importURLs([entry.url])
    }

    public func clearRecents() {
        recentRolls = []
        saveRecentsToDefaults()
    }

    // MARK: - Roll management

    public func clearAllItems() {
        importEpoch += 1
        cancelImport()
        importActivity = nil
        pendingImportPaths.removeAll()
        flushSidecars()
        items.removeAll()
        selectedItemID = nil
        selectedIDs = []
        selectionAnchorID = nil
        rollAnalysis = RollAnalysis()
        currentPreviewImage = nil
        currentPreviewItemID = nil
        currentHistogram = .empty
        isPreviewLoading = false
        isPickingFilmBase = false
        residentOrder.removeAll()
        reloadingIDs.removeAll()
        failedReloadIDs.removeAll()
        thumbnailVersions.removeAll()
        undoStack.removeAll()
        redoStack.removeAll()
        pruneMissingRecents()
        statusBannerMessage = Self.defaultStatusMessage
    }

    /// Removes the given frames from the roll (files on disk are untouched).
    public func removeItems(withIDs ids: Set<UUID>) {
        guard !ids.isEmpty else { return }
        let oldIndex = items.firstIndex(where: { $0.id == selectedItemID }) ?? 0
        let removedSelected = selectedItemID.map { ids.contains($0) } ?? true
        flushSidecars()
        let count = items.filter { ids.contains($0.id) }.count
        items.removeAll { ids.contains($0.id) }
        selectedIDs.subtract(ids)
        if let anchor = selectionAnchorID, ids.contains(anchor) {
            selectionAnchorID = nil
        }
        residentOrder.removeAll { ids.contains($0) }
        reloadingIDs.subtract(ids)
        failedReloadIDs.subtract(ids)
        for id in ids { thumbnailVersions[id] = nil }
        undoStack = undoStack.compactMap { entry in
            let kept = entry.filter { !ids.contains($0.id) }
            return kept.isEmpty ? nil : kept
        }
        redoStack = redoStack.compactMap { entry in
            let kept = entry.filter { !ids.contains($0.id) }
            return kept.isEmpty ? nil : kept
        }

        if items.isEmpty {
            clearAllItems()
            statusBannerMessage = "Removed \(count) frame(s) • roll is empty"
            return
        }
        if removedSelected {
            let next = items[min(oldIndex, items.count - 1)]
            setPrimarySelection(next, resetMultiSelection: selectedIDs.isEmpty)
        }
        recomputeRollAnalysis()
        if useRollAnalysis {
            triggerPreviewRender()
            refreshAllThumbnails()
        }
        statusBannerMessage = "Removed \(count) frame(s) from the roll (files on disk untouched)"
    }

    /// Removes currently selected frames (always acts on frames — used by context menus/buttons).
    public func removeSelectedFrames() {
        removeItems(withIDs: Set(selectionTargets.map(\.id)))
    }

    /// Invoked by ⌘⌫ menu shortcut: delegates to text deletion when a text field is focused.
    public func removeSelectedFramesFromShortcut() {
        if NSApp?.keyWindow?.firstResponder is NSText {
            NSApp?.sendAction(#selector(NSResponder.deleteToBeginningOfLine(_:)), to: nil, from: nil)
            return
        }
        removeSelectedFrames()
    }

    public func revealInFinder(_ item: FilmItem) {
        guard let url = item.sourceURL else { return }
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    public func revealLastExport() {
        guard !lastExportedURLs.isEmpty else { return }
        NSWorkspace.shared.activateFileViewerSelecting(lastExportedURLs)
    }

    // MARK: - Selection & navigation

    /// Filmstrip click: plain = select, ⌘ = toggle in selection, ⇧ = range select from stable anchor.
    public func handleFilmstripClick(_ item: FilmItem) {
        let flags = NSApp?.currentEvent?.modifierFlags ?? []
        if flags.contains(.shift),
           let anchorID = selectionAnchorID ?? selectedItem?.id,
           let a = items.firstIndex(where: { $0.id == anchorID }),
           let b = items.firstIndex(where: { $0.id == item.id }) {
            let range = items[min(a, b)...max(a, b)].map(\.id)
            if flags.contains(.command) {
                selectedIDs.formUnion(range)
            } else {
                selectedIDs = Set(range)
            }
            selectionAnchorID = anchorID
            setPrimarySelection(item, resetMultiSelection: false)
        } else if flags.contains(.command) {
            if selectedIDs.contains(item.id) && selectedIDs.count > 1 {
                selectedIDs.remove(item.id)
                if selectionAnchorID == item.id {
                    selectionAnchorID = items.first(where: { selectedIDs.contains($0.id) })?.id
                }
                if selectedItemID == item.id, let other = items.first(where: { selectedIDs.contains($0.id) }) {
                    setPrimarySelection(other, resetMultiSelection: false)
                }
            } else {
                selectedIDs.insert(item.id)
                selectionAnchorID = item.id
                setPrimarySelection(item, resetMultiSelection: false)
            }
        } else {
            selectionAnchorID = item.id
            setPrimarySelection(item, resetMultiSelection: true)
        }
    }

    public func selectItem(_ item: FilmItem) {
        selectionAnchorID = item.id
        setPrimarySelection(item, resetMultiSelection: true)
    }

    public func selectAll() {
        selectedIDs = Set(items.map(\.id))
        objectWillChange.send()
    }

    public func clearMultiSelection() {
        guard let item = selectedItem else { return }
        selectedIDs = [item.id]
        selectionAnchorID = item.id
    }

    public func zoomIn() {
        zoomScale = min(4.0, (zoomScale * 1.25 * 20).rounded() / 20)
    }

    public func zoomOut() {
        let next = (zoomScale / 1.25 * 20).rounded() / 20
        zoomScale = next <= 1.05 ? 1.0 : next
    }

    public func resetZoom() {
        zoomScale = 1.0
    }

    /// Moves to the previous/next frame (←/→). With `extend`, grows the multi-selection (⇧←/⇧→).
    public func selectAdjacent(offset: Int, extend: Bool = false) {
        guard !items.isEmpty else { return }
        let current = items.firstIndex(where: { $0.id == selectedItem?.id }) ?? 0
        let target = min(max(current + offset, 0), items.count - 1)
        guard target != current || selectedItemID == nil else { return }
        let item = items[target]
        if extend {
            if selectionAnchorID == nil { selectionAnchorID = selectedItem?.id }
            selectedIDs.insert(item.id)
            setPrimarySelection(item, resetMultiSelection: false)
        } else {
            selectionAnchorID = item.id
            setPrimarySelection(item, resetMultiSelection: true)
        }
    }

    /// Invoked by ⌘← / ⌘→ menu items: preserves start/end-of-line cursor motion inside text fields.
    public func navigateFromMenu(offset: Int) {
        if NSApp?.keyWindow?.firstResponder is NSText {
            let sel = offset < 0
                ? #selector(NSResponder.moveToLeftEndOfLine(_:))
                : #selector(NSResponder.moveToRightEndOfLine(_:))
            NSApp?.sendAction(sel, to: nil, from: nil)
            return
        }
        selectAdjacent(offset: offset)
    }

    private func setPrimarySelection(_ item: FilmItem, resetMultiSelection: Bool) {
        let changed = selectedItemID != item.id
        selectedItemID = item.id
        if resetMultiSelection {
            selectedIDs = [item.id]
        } else {
            selectedIDs.insert(item.id)
        }
        guard changed || currentPreviewItemID != item.id else { return }
        isPickingFilmBase = false
        touchResident(item.id)
        if !item.hasFullPixels {
            // Show the thumbnail instantly while the full preview buffer is re-decoded
            currentPreviewImage = item.thumbnail
            currentPreviewItemID = nil
        }
        triggerPreviewRender()
        prefetchNeighbors(of: item)
        enforceMemoryBudget()
    }

    // MARK: - Keyboard

    /// Installs ←/→ frame navigation, ⇧←/⇧→ selection, Esc (cancel eyedropper / clear selection).
    public func installKeyMonitorIfNeeded() {
        guard keyMonitor == nil else { return }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            let handled = MainActor.assumeIsolated {
                self?.handleKeyDown(event) ?? false
            }
            return handled ? nil : event
        }
    }

    private func handleKeyDown(_ event: NSEvent) -> Bool {
        // Never steal keys from text fields (metadata, filename template)
        if let responder = NSApp?.keyWindow?.firstResponder, responder is NSText { return false }
        guard NSApp?.keyWindow?.attachedSheet == nil else { return false }
        let flags = event.modifierFlags.intersection([.command, .option, .control, .shift])
        switch event.keyCode {
        case 123: // ←
            guard flags.isEmpty || flags == .shift else { return false }
            selectAdjacent(offset: -1, extend: flags == .shift)
            return true
        case 124: // →
            guard flags.isEmpty || flags == .shift else { return false }
            selectAdjacent(offset: 1, extend: flags == .shift)
            return true
        case 42: // \ (Before / After preview toggle; safely ignored when a text field has focus)
            guard flags.isEmpty, !items.isEmpty else { return false }
            toggleBeforeAfter()
            return true
        case 53: // Esc
            guard flags.isEmpty else { return false }
            if isPickingFilmBase {
                isPickingFilmBase = false
                statusBannerMessage = "Film base picking cancelled"
                return true
            }
            if selectedIDs.count > 1, let item = selectedItem {
                setPrimarySelection(item, resetMultiSelection: true)
                return true
            }
            return false
        default:
            return false
        }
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

    private func performEdit(on targets: [FilmItem], coalesceKey: String? = nil, _ body: () -> Void) {
        guard !targets.isEmpty else { return }
        registerUndo(targets.map(snapshot(of:)), coalesceKey: coalesceKey)
        body()
        afterEdit(targets)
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

    private func afterEdit(_ targets: [FilmItem]) {
        for item in targets { scheduleSidecarSave(item) }
        objectWillChange.send()
        let primaryID = selectedItem?.id
        let others = targets.filter { $0.id != primaryID }
        if !others.isEmpty { refreshThumbnails(others) }
        if targets.contains(where: { $0.id == primaryID }) {
            triggerPreviewRender()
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

    public func rotateSelected(clockwise: Bool) {
        updateSelectedRecipe { r in
            r.rotationQuarterTurns = (r.rotationQuarterTurns + (clockwise ? 1 : 3)) % 4
        }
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

    /// (u, v) are normalized coordinates in the *displayed* (rotated/flipped) preview.
    public func sampleFilmBaseAtNormalizedPoint(u: Double, v: Double) {
        guard let item = selectedItem else { return }
        let src = Self.sourceCoordinates(u: u, v: v, recipe: item.recipe)
        let sampled = RollAnalyzer.sampleFilmBase(
            width: item.analysisWidth,
            height: item.analysisHeight,
            pixelsSRGBA: item.analysisPixelsRGBA,
            normalizedU: src.u,
            normalizedV: src.v
        )
        performEdit(on: [item]) {
            item.recipe.hasCustomFilmBase = true
            item.recipe.customFilmBaseR = sampled.x
            item.recipe.customFilmBaseG = sampled.y
            item.recipe.customFilmBaseB = sampled.z
            recomputeStats(for: item)
        }
        isPickingFilmBase = false
        statusBannerMessage = String(format: "Sampled Film Base RGB: (%.3f, %.3f, %.3f) • Sync Roll to apply it to every frame", sampled.x, sampled.y, sampled.z)
    }

    /// Inverse of the shader's display-horizontal-flip-then-rotate mapping.
    nonisolated static func sourceCoordinates(u: Double, v: Double, recipe: FilmEditRecipe) -> (u: Double, v: Double) {
        let fu = recipe.flipHorizontal ? (1.0 - u) : u
        let fv = v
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

    /// Fits per-channel power-law exponents & base levels from a known-good positive image (`fit_exponents`)
    public func matchReferencePositive() {
        guard let item = selectedItem else { return }
        let panel = NSOpenPanel()
        panel.title = "Select a Converted Reference Positive Image to Fit Exponents"
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.allowedContentTypes = [.jpeg, .png, .tiff, .image]

        guard panel.runModal() == .OK, let refURL = panel.url else { return }

        let itemID = item.id
        let negW = item.analysisWidth
        let negH = item.analysisHeight
        let negPixels = item.analysisPixelsRGBA
        let base = SIMD3<Float>(item.frameStats.baseR, item.frameStats.baseG, item.frameStats.baseB)
        statusBannerMessage = "Fitting exponents from \(refURL.lastPathComponent)…"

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
            self.performEdit(on: [target]) {
                target.frameStats.hasFittedReference = true
                target.frameStats.fittedExpR = fitted.exponents.x
                target.frameStats.fittedExpG = fitted.exponents.y
                target.frameStats.fittedExpB = fitted.exponents.z
                target.frameStats.fittedLevelR = fitted.levels.x
                target.frameStats.fittedLevelG = fitted.levels.y
                target.frameStats.fittedLevelB = fitted.levels.z
            }
            let expStr = String(format: "(%.2f, %.2f, %.2f)", fitted.exponents.x, fitted.exponents.y, fitted.exponents.z)
            self.statusBannerMessage = "Fitted exponents \(expStr) from \(refURL.lastPathComponent)"
        }
    }

    public func clearFittedReference() {
        guard let item = selectedItem else { return }
        performEdit(on: [item]) {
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
            statusBannerMessage = "Nothing to paste — copy settings from a frame first (⇧⌘C)"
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
            statusBannerMessage = "Nothing to sync — import more frames or select several"
            return
        }
        performEdit(on: targets) {
            for item in targets { applySharedSettings(from: src, to: item) }
        }
        let scope = selectionTargets.count > 1 ? "\(targets.count) selected frame(s)" : "all \(items.count) frames"
        statusBannerMessage = "Synced \(source.title)'s settings to \(scope)"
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
            currentPreviewItemID = nil
            currentHistogram = .empty
            isPreviewLoading = false
            return
        }

        guard item.hasFullPixels else {
            if currentPreviewItemID != item.id {
                currentPreviewImage = item.thumbnail
            }
            if failedReloadIDs.contains(item.id) || item.sourceURL == nil {
                isPreviewLoading = false
                if let name = item.sourceURL?.lastPathComponent {
                    statusBannerMessage = "Could not re-read \(name) — showing thumbnail preview"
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
        if showingBefore { previewRecipe.isConverted = false }
        let previewSnap = item.renderSnapshot(recipe: previewRecipe)
        let thumbSnap: FilmItem? = showingBefore ? nil : item.renderSnapshot()
        let stats = activeStats(for: item)
        let itemID = item.id
        let thumbVersion = bumpThumbnailVersion(itemID)

        Task { [weak self] in
            let result = await Self.runBlocking(on: BackgroundQueues.preview) { () -> (NSImage?, HistogramData, NSImage?) in
                let rendered = MetalFilmProcessor.shared.renderPreviewAndHistogram(for: previewSnap, activeStats: stats)
                let thumb = thumbSnap.flatMap { MetalFilmProcessor.shared.renderThumbnail(for: $0, activeStats: stats) }
                return (rendered.image, rendered.histogram, thumb)
            }
            guard let self else { return }
            self.renderInFlight = false
            if let live = self.items.first(where: { $0.id == itemID }) {
                if let thumb = result.2, self.thumbnailVersions[itemID] == thumbVersion {
                    live.thumbnail = thumb
                }
                if self.selectedItem?.id == itemID {
                    if let image = result.0 {
                        self.currentPreviewImage = image
                        self.currentHistogram = result.1
                        self.currentPreviewItemID = itemID
                    }
                    self.isPreviewLoading = false
                }
            }
            self.pumpRender()
        }
    }

    private func bumpThumbnailVersion(_ id: UUID) -> Int {
        let v = (thumbnailVersions[id] ?? 0) + 1
        thumbnailVersions[id] = v
        return v
    }

    /// Re-renders filmstrip thumbnails in the background (all frames when `targets` is nil).
    public func refreshThumbnails(_ targets: [FilmItem]? = nil) {
        let jobs = (targets ?? items).map { item in
            (id: item.id, snap: item.renderSnapshot(), stats: activeStats(for: item), version: bumpThumbnailVersion(item.id))
        }
        guard !jobs.isEmpty else { return }
        Task { [weak self] in
            for job in jobs {
                let image = await Self.runBlocking(on: BackgroundQueues.thumbnail) {
                    MetalFilmProcessor.shared.renderThumbnail(for: job.snap, activeStats: job.stats)
                }
                guard let self else { return }
                if self.thumbnailVersions[job.id] == job.version,
                   let live = self.items.first(where: { $0.id == job.id }) {
                    live.thumbnail = image
                }
            }
        }
    }

    public func refreshAllThumbnails() {
        refreshThumbnails(nil)
    }

    // MARK: - Memory budget for preview buffers

    private func touchResident(_ id: UUID) {
        residentOrder.removeAll { $0 == id }
        residentOrder.append(id)
    }

    /// Keeps at most `maxResidentFrames` working-resolution buffers (~70 MB each) in memory.
    private func enforceMemoryBudget() {
        let liveIDs = Set(items.map(\.id))
        residentOrder.removeAll { !liveIDs.contains($0) }
        var keep = Set(residentOrder.suffix(maxResidentFrames))
        if let id = selectedItem?.id { keep.insert(id) }
        for item in items where item.hasFullPixels && !keep.contains(item.id) && item.canReleaseFullPixels {
            item.releaseFullPixels()
        }
    }

    private func prefetchNeighbors(of item: FilmItem) {
        guard let index = items.firstIndex(where: { $0.id == item.id }) else { return }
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

    private func ensureFullPixels(_ item: FilmItem) {
        guard !item.hasFullPixels, let url = item.sourceURL,
              !reloadingIDs.contains(item.id), !failedReloadIDs.contains(item.id) else { return }
        reloadingIDs.insert(item.id)
        let id = item.id
        let w = item.fullWidth
        let h = item.fullHeight

        Task { [weak self] in
            let pixels = await Self.runBlocking(on: BackgroundQueues.decode) { () -> [Float]? in
                autoreleasepool {
                    RAWDecoder.loadFilmItem(from: url)?.fullPixelsRGBA
                }
            }
            guard let self else { return }
            self.reloadingIDs.remove(id)
            guard let live = self.items.first(where: { $0.id == id }) else { return }
            if let pixels, live.restoreFullPixels(pixels, width: w, height: h) {
                if !self.residentOrder.contains(id) { self.touchResident(id) }
                self.enforceMemoryBudget()
                if self.selectedItem?.id == id { self.triggerPreviewRender() }
            } else {
                self.failedReloadIDs.insert(id)
                if self.selectedItem?.id == id {
                    self.isPreviewLoading = false
                    self.statusBannerMessage = "Could not re-read \(url.lastPathComponent) — was it moved or deleted?"
                }
            }
        }
    }

    // MARK: - Internal recipe persistence (debounced, stored in Application Support)

    private func scheduleSidecarSave(_ item: FilmItem) {
        guard item.recipeStorageURL != nil else { return }
        pendingSidecarIDs.insert(item.id)
        sidecarFlushTask?.cancel()
        sidecarFlushTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 700_000_000)
            guard !Task.isCancelled else { return }
            self?.flushSidecars()
        }
    }

    /// Persists edited recipes to `~/Library/Application Support/Unmask/Recipes/` (and deletes any stored
    /// recipe whose frame was reset back to default). Never writes files into the user's scan folders.
    /// With `synchronously: true`, also drains any already-queued async writes before returning (used on quit).
    public func flushSidecars(synchronously: Bool = false) {
        let actions: [RecipeStorageAction]
        if pendingSidecarIDs.isEmpty {
            actions = []
        } else {
            actions = items
                .filter { pendingSidecarIDs.contains($0.id) }
                .compactMap { $0.pendingRecipeStorageAction() }
            pendingSidecarIDs.removeAll()
        }
        guard !actions.isEmpty || synchronously else { return }
        let applyActions: @Sendable () -> Void = {
            for action in actions {
                if let err = FilmItem.applyRecipeStorageAction(action) {
                    fputs("Unmask: failed to save recipe: \(err.localizedDescription)\n", stderr)
                }
            }
        }
        if synchronously {
            BackgroundQueues.io.sync(execute: applyActions)
        } else {
            BackgroundQueues.io.async(execute: applyActions)
        }
    }

    // MARK: - Export

    public var lastExportFolderURL: URL? {
        guard let path = lastExportFolderPath else { return nil }
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDir), isDir.boolValue else { return nil }
        return URL(fileURLWithPath: path, isDirectory: true)
    }

    public var exportFileExtension: String { exportAs16BitTIFF ? "tif" : "jpg" }

    /// Sanitizes an individual filename (no path separators, control chars, leading dots, or excessive length).
    nonisolated static func sanitizeFilenameComponent(_ raw: String, fallback: String) -> String {
        let illegal = CharacterSet(charactersIn: "/:\\\0").union(.controlCharacters).union(.newlines)
        var cleaned = raw
            .components(separatedBy: illegal)
            .joined(separator: "-")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        while cleaned.hasPrefix(".") {
            cleaned.removeFirst()
        }
        cleaned = cleaned.trimmingCharacters(in: .whitespacesAndNewlines)
        if cleaned.isEmpty {
            cleaned = fallback
                .components(separatedBy: illegal)
                .joined(separator: "-")
                .trimmingCharacters(in: CharacterSet(charactersIn: ".").union(.whitespacesAndNewlines))
        }
        if cleaned.isEmpty { cleaned = "Unmask_Export" }
        // Keep safely under macOS 255-byte filename limit (leaving room for "-999.tiff")
        if cleaned.utf8.count > 200 {
            var trimmed = ""
            for ch in cleaned {
                if trimmed.utf8.count + String(ch).utf8.count > 200 { break }
                trimmed.append(ch)
            }
            cleaned = trimmed.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return cleaned.isEmpty ? "Unmask_Export" : cleaned
    }

    /// Expands the filename template for one frame (without extension).
    public func exportBaseName(for item: FilmItem) -> String {
        let template = exportFilenameTemplate.trimmingCharacters(in: .whitespacesAndNewlines)
        let effective = template.isEmpty ? Self.defaultFilenameTemplate : template
        let stock = metaFilmStock.trimmingCharacters(in: .whitespacesAndNewlines)
        let expanded = effective
            .replacingOccurrences(of: "{name}", with: item.title)
            .replacingOccurrences(of: "{n}", with: String(format: "%02d", frameNumber(of: item)))
            .replacingOccurrences(of: "{stock}", with: stock.isEmpty ? "Film" : stock)
            .replacingOccurrences(of: "{date}", with: Self.exportDateFormatter.string(from: Date()))
        return Self.sanitizeFilenameComponent(expanded, fallback: item.title.isEmpty ? "Frame_\(frameNumber(of: item))" : item.title)
    }

    /// Builds unique, collision-free destination URLs for a batch export (case-insensitive for APFS/HFS+).
    func resolveBatchURLs(for targets: [FilmItem], in folderURL: URL) -> [(FilmItem, URL)] {
        var usedNames = Set<String>()
        return targets.map { item in
            let base = exportBaseName(for: item)
            var name = "\(base).\(exportFileExtension)"
            var counter = 2
            while usedNames.contains(name.lowercased()) {
                name = "\(base)-\(counter).\(exportFileExtension)"
                counter += 1
            }
            usedNames.insert(name.lowercased())
            return (item, folderURL.appendingPathComponent(name))
        }
    }

    public func exportSelectedFrame() {
        guard let item = selectedItem else { return }
        guard !isExporting else {
            statusBannerMessage = "An export is already running"
            return
        }
        let savePanel = NSSavePanel()
        savePanel.title = "Export Converted Positive Image"
        savePanel.nameFieldStringValue = "\(exportBaseName(for: item)).\(exportFileExtension)"
        savePanel.allowedContentTypes = [exportAs16BitTIFF ? .tiff : .jpeg]
        savePanel.canCreateDirectories = true
        if let folder = lastExportFolderURL { savePanel.directoryURL = folder }

        guard savePanel.runModal() == .OK, let destURL = savePanel.url else { return }
        lastExportFolderPath = destURL.deletingLastPathComponent().path
        startExport([(item, destURL)])
    }

    public func batchExportRoll() {
        let targets = batchTargets
        guard !targets.isEmpty else { return }
        guard !isExporting else {
            statusBannerMessage = "An export is already running"
            return
        }
        let openPanel = NSOpenPanel()
        openPanel.title = "Select Destination Folder for Batch Export"
        openPanel.canChooseFiles = false
        openPanel.canChooseDirectories = true
        openPanel.canCreateDirectories = true
        openPanel.prompt = "Export \(targets.count) Frame\(targets.count == 1 ? "" : "s") Here"
        if let folder = lastExportFolderURL { openPanel.directoryURL = folder }

        guard openPanel.runModal() == .OK, let folderURL = openPanel.url else { return }
        lastExportFolderPath = folderURL.path

        let jobs = resolveBatchURLs(for: targets, in: folderURL)
        startExport(jobs)
    }

    public func cancelExport() {
        exportTask?.cancel()
    }

    private struct ExportJob {
        let snapshot: FilmItem
        let stats: ChannelDensityStats
        let url: URL
        let metadata: [CFString: Any]?
    }

    private enum ExportOutcome: Sendable {
        case written(URL)
        case failed(URL, String)
        case cancelled
    }

    /// Exports off the main thread (2 frames at a time) with progress + cancel. Settings are captured up front,
    /// so editing while an export runs doesn't affect it.
    func startExport(_ jobs: [(FilmItem, URL)]) {
        guard !jobs.isEmpty, exportTask == nil else { return }
        flushSidecars()
        let as16 = exportAs16BitTIFF
        let quality = exportQualityPercent / 100.0
        let scale = exportScalePercent / 100.0
        let firstDims = outputDimensions(for: jobs[0].0, scale: scale)
        var prepared: [ExportJob?] = jobs.map { item, url in
            ExportJob(
                snapshot: item.exportSnapshot(),
                stats: activeStats(for: item),
                url: url,
                metadata: embedFilmMetadata ? exportMetadata(for: item) : nil
            )
        }
        let formatLabel = as16 ? "16-bit TIFF" : "JPEG \(Int(exportQualityPercent))%"
        let total = prepared.count
        exportActivity = BackgroundActivity(kind: .exporting, title: "Exporting", completed: 0, total: total)
        statusBannerMessage = "Exporting \(total) frame(s) as \(formatLabel)…"

        exportTask = Task { [weak self] in
            var written: [URL] = []
            var failures: [String] = []
            let maxConcurrent = min(2, total)

            await withTaskGroup(of: ExportOutcome.self) { group in
                var next = 0
                while next < maxConcurrent && !Task.isCancelled {
                    if let job = prepared[next] {
                        prepared[next] = nil
                        group.addTask { await Self.runExportJob(job, as16: as16, quality: quality, scale: scale) }
                    }
                    next += 1
                }
                while let outcome = await group.next() {
                    switch outcome {
                    case .written(let url):
                        written.append(url)
                    case .failed(let url, let error):
                        failures.append("\(url.lastPathComponent): \(error)")
                    case .cancelled:
                        break
                    }
                    if let self, !Task.isCancelled {
                        self.exportActivity?.completed = written.count + failures.count
                        self.statusBannerMessage = "Exporting… \(written.count + failures.count)/\(total)"
                    }
                    if Task.isCancelled {
                        group.cancelAll()
                    } else if next < total, let job = prepared[next] {
                        prepared[next] = nil
                        group.addTask { await Self.runExportJob(job, as16: as16, quality: quality, scale: scale) }
                        next += 1
                    }
                }
            }

            guard let self else { return }
            self.exportTask = nil
            self.exportActivity = nil
            if !written.isEmpty {
                self.lastExportedURLs = written
            }
            let folder = written.first?.deletingLastPathComponent().lastPathComponent ?? ""
            if Task.isCancelled {
                let dest = folder.isEmpty ? "" : " to \(folder)"
                self.statusBannerMessage = "Export cancelled • \(written.count)/\(total) frame(s) written\(dest)"
            } else if !failures.isEmpty {
                self.statusBannerMessage = "Exported \(written.count)/\(total) • failed: \(failures.first ?? "")"
            } else if total == 1, let url = written.first {
                self.statusBannerMessage = "Exported \(url.lastPathComponent) (\(firstDims.width)×\(firstDims.height) px • \(formatLabel))"
            } else {
                self.statusBannerMessage = "Exported \(written.count) frame(s) to \(folder) (\(formatLabel))"
            }
        }
    }

    nonisolated private static func runExportJob(_ job: ExportJob, as16: Bool, quality: Double, scale: Double) async -> ExportOutcome {
        guard !Task.isCancelled else { return .cancelled }
        let flag = CancellationFlag()
        return await withTaskCancellationHandler {
            await runBlocking(on: BackgroundQueues.export) { () -> ExportOutcome in
                autoreleasepool {
                    guard !flag.isCancelled else { return .cancelled }
                    if let src = job.snapshot.sourceURL, !FileManager.default.fileExists(atPath: src.path) {
                        return .failed(job.url, "source file is missing")
                    }
                    do {
                        try MetalFilmProcessor.shared.exportProcessedImage(
                            item: job.snapshot,
                            activeStats: job.stats,
                            destinationURL: job.url,
                            as16BitTIFF: as16,
                            jpegQuality: quality,
                            scaleFactor: scale,
                            extraProperties: job.metadata
                        )
                        return .written(job.url)
                    } catch {
                        return .failed(job.url, error.localizedDescription)
                    }
                }
            }
        } onCancel: {
            flag.cancel()
        }
    }

    /// Film metadata (stock, ISO, camera, lens, notes) as ImageIO property dictionaries.
    public func exportMetadata(for item: FilmItem) -> [CFString: Any]? {
        func clean(_ s: String) -> String { s.trimmingCharacters(in: .whitespacesAndNewlines) }
        let stock = clean(metaFilmStock)
        let iso = clean(metaISO)
        let camera = clean(metaCamera)
        let lens = clean(metaLens)
        let notes = clean(metaNotes)

        var tiff: [CFString: Any] = [kCGImagePropertyTIFFSoftware: "Unmask for macOS"]
        var exif: [CFString: Any] = [:]
        var iptc: [CFString: Any] = [kCGImagePropertyIPTCObjectName: item.title]

        let isoDigits = iso.filter(\.isNumber)
        let summary = [
            stock,
            isoDigits.isEmpty ? "" : "ISO \(isoDigits)",
            camera,
            lens
        ].filter { !$0.isEmpty }.joined(separator: " · ")
        let description = [summary, notes].filter { !$0.isEmpty }.joined(separator: " — ")

        if !description.isEmpty {
            tiff[kCGImagePropertyTIFFImageDescription] = description
            iptc[kCGImagePropertyIPTCCaptionAbstract] = description
        }
        if !camera.isEmpty { tiff[kCGImagePropertyTIFFModel] = camera }
        if !lens.isEmpty { exif[kCGImagePropertyExifLensModel] = lens }
        if let isoValue = Int(isoDigits), isoValue > 0 { exif[kCGImagePropertyExifISOSpeedRatings] = [isoValue] }
        if !stock.isEmpty {
            exif[kCGImagePropertyExifUserComment] = "Film: \(stock)"
            iptc[kCGImagePropertyIPTCKeywords] = [stock, "film", "negative"]
        }
        if !notes.isEmpty { iptc[kCGImagePropertyIPTCSpecialInstructions] = notes }

        var props: [CFString: Any] = [
            kCGImagePropertyTIFFDictionary: tiff,
            kCGImagePropertyIPTCDictionary: iptc
        ]
        if !exif.isEmpty { props[kCGImagePropertyExifDictionary] = exif }
        return props
    }
}
