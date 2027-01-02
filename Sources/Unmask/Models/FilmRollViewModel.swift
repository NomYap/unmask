import Foundation
import SwiftUI
import AppKit
import UniformTypeIdentifiers

/// Background queues for blocking work (RAW decode, Metal render, export, disk I/O).
/// Kept outside the @MainActor view model so nonisolated helpers can use them.
enum BackgroundQueues {
    /// RAW/TIFF/JPEG decoding (import + on-demand re-decode of evicted preview buffers)
    static let decode = DispatchQueue(label: "org.unmaskfilm.decode", qos: .userInitiated, attributes: .concurrent)
    /// Caps concurrent heavy CIRAWFilter/image decodes so rapid arrow scrubbing never spikes RAM
    static let decodeLimit = DispatchSemaphore(value: 2)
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
    let statsDirty: Bool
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

/// Supported export formats (matching Browser Studio).
public enum ExportFormat: String, CaseIterable, Codable, Identifiable {
    case jpeg
    case tiff16
    case png

    public var id: String { rawValue }

    public var pickerLabel: String {
        switch self {
        case .jpeg: return "JPEG"
        case .tiff16: return "16-bit TIFF"
        case .png: return "PNG"
        }
    }

    public var exportButtonTitle: String {
        switch self {
        case .jpeg: return "Export JPEG"
        case .tiff16: return "Export 16-bit TIFF"
        case .png: return "Export PNG"
        }
    }

    public var fileExtension: String {
        switch self {
        case .jpeg: return "jpg"
        case .tiff16: return "tif"
        case .png: return "png"
        }
    }

    public var utType: UTType {
        switch self {
        case .jpeg: return .jpeg
        case .tiff16: return .tiff
        case .png: return .png
        }
    }
}

/// Interactive crop aspect-ratio presets (orientation-aware for 3:2, 4:3, 6:7, and 4:5).
public enum CropAspect: String, CaseIterable, Identifiable {
    case free
    case threeTwo
    case fourThree
    case sixSeven
    case oneOne
    case fourFive

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .free: return "Free"
        case .threeTwo: return "3:2"
        case .fourThree: return "4:3"
        case .sixSeven: return "6:7"
        case .oneOne: return "1:1"
        case .fourFive: return "4:5"
        }
    }
}

/// Interactive crop drag handle target (zero @State in SwiftUI views).
public enum CropDragHandle: Equatable {
    case move
    case nw, ne, sw, se
    case n, s, w, e
}

enum PrefKey {
    static let migratedFromPositiv = "unmask.migration.fromPositivV1"
    static let exportFormat = "unmask.export.format"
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

    public static let defaultStatusMessage = "Drop or Add Film Negative Scans (RAW, NEF, CR3, ARW, DNG, TIFF, JPEG, WebP)"
    nonisolated public static let defaultFilenameTemplate = "{name}_Unmask"

    struct SizeSample {
        let bytes: Double
        let prevArea: Double
        let quality: Int
    }

    final class CancellationFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var cancelled = false
        func cancel() { lock.lock(); cancelled = true; lock.unlock() }
        var isCancelled: Bool { lock.lock(); defer { lock.unlock() }; return cancelled }
    }

    // MARK: Roll & selection
    @Published public var items: [FilmItem] = []
    /// Primary (displayed) frame
    @Published public var selectedItemID: UUID?
    /// All selected frames (always contains the primary frame when one exists)
    @Published public var selectedIDs: Set<UUID> = []

    // MARK: Roll Analysis (opt-in; default OFF so per-frame automatic balancing is the default)
    @Published public var useRollAnalysis: Bool = false
    @Published public internal(set) var rollAnalysis: RollAnalysis = RollAnalysis()

    // MARK: Preview
    @Published public var currentPreviewImage: NSImage?
    @Published public var currentHistogram: HistogramData = .empty
    /// True while the selected frame's full preview is being (re)decoded or rendered for the first time
    @Published public var isPreviewLoading: Bool = false

    // MARK: Viewport UI state
    @Published public var isPickingFilmBase: Bool = false
    @Published public var isPickingNeutral: Bool = false
    @Published public var isHoveringPreview: Bool = false
    @Published public var holdingBeforePreview: Bool = false
    @Published public var isCropping: Bool = false
    @Published public var draftCrop: CropRect = .full
    @Published public var draftStraighten: Double = 0.0
    @Published public var isAdjustingStraighten: Bool = false
    @Published public var cropAspect: CropAspect = .free
    @Published public var zoomScale: CGFloat = 1.0
    @Published public var isDropTargeted: Bool = false
    @Published public var statusBannerMessage: String = FilmRollViewModel.defaultStatusMessage
    @Published public internal(set) var exportSizeRevision: Int = 0

    // MARK: Background activity & recents
    @Published public internal(set) var importActivity: BackgroundActivity?
    @Published public internal(set) var exportActivity: BackgroundActivity?
    @Published public internal(set) var lastExportedURLs: [URL] = []
    /// Recent imported folders/files (up to 8, persisted in UserDefaults; never auto-loaded on launch)
    @Published public internal(set) var recentRolls: [RecentRollEntry] = []
    public var recentURLs: [URL] { recentRolls.map(\.url) }
    let maxRecentRolls = 8

    // MARK: Undo / clipboard
    @Published var undoStack: [[EditSnapshot]] = []
    @Published var redoStack: [[EditSnapshot]] = []
    @Published public internal(set) var copiedRecipe: FilmEditRecipe?

    // MARK: Export preferences (persisted; JPEG is the primary default)
    @Published public var exportFormat: ExportFormat = .jpeg {
        didSet {
            UserDefaults.standard.set(exportFormat.rawValue, forKey: PrefKey.exportFormat)
            UserDefaults.standard.set(exportFormat == .tiff16, forKey: PrefKey.exportTIFF)
            scheduleExportSizeEstimate()
        }
    }
    public var exportAs16BitTIFF: Bool {
        get { exportFormat == .tiff16 }
        set { exportFormat = newValue ? .tiff16 : .jpeg }
    }
    @Published public var exportQualityPercent: Double = 98.0 {
        didSet {
            UserDefaults.standard.set(exportQualityPercent, forKey: PrefKey.exportQuality)
            scheduleExportSizeEstimate()
        }
    }
    @Published public var exportScalePercent: Double = 100.0 {
        didSet {
            UserDefaults.standard.set(exportScalePercent, forKey: PrefKey.exportScale)
            scheduleExportSizeEstimate()
        }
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

    // MARK: Internal state (shared across FilmRollViewModel+*.swift extensions)
    var activeImportTasks: [Task<Void, Never>] = []
    var pendingImportPaths = Set<String>()
    var importEpoch: Int = 0
    var exportTask: Task<Void, Never>?

    var renderInFlight = false
    var renderPending = false
    var currentPreviewItemID: UUID?
    var currentPreviewCGImage: CGImage?
    var currentPreviewWasUncropped = false

    var sizeSamples: [String: SizeSample] = [:]
    var lastFormatSamples: [String: SizeSample] = [:]
    var sizeSampleTask: Task<Void, Never>?

    var cropDragStartRect: CropRect?
    var cropDragHandle: CropDragHandle?
    var cropPresetBase: CropRect?
    var copiedRecipeFromLinearToggleableTIFF: Bool = false

    /// Most-recently-viewed frames whose 2560px preview buffers stay in memory (most recent last)
    var residentOrder: [UUID] = []
    let maxResidentFrames = 10
    var reloadTokens: [UUID: Int] = [:]
    var nextReloadToken: Int = 0
    var reloadTasks: [UUID: Task<Void, Never>] = [:]
    var failedReloadIDs = Set<UUID>()

    var thumbnailVersions: [UUID: Int] = [:]
    var thumbnailRefreshTask: Task<Void, Never>?

    var pendingSidecarIDs = Set<UUID>()
    var sidecarFlushTask: Task<Void, Never>?

    var lastCoalesceKey: String?
    var lastEditTime = Date.distantPast
    let maxUndoDepth = 200
    /// Stable anchor frame for Shift-click range multi-selection
    var selectionAnchorID: UUID?

    private var keyMonitor: Any?

    deinit {
        if let monitor = keyMonitor {
            NSEvent.removeMonitor(monitor)
        }
    }

    public init() {
        let d = UserDefaults.standard
        Self.migrateLegacyPreferencesIfNeeded(in: d)
        if let rawFmt = d.string(forKey: PrefKey.exportFormat),
           let parsedFmt = ExportFormat(rawValue: rawFmt) {
            exportFormat = parsedFmt
        } else if d.object(forKey: PrefKey.exportTIFF) != nil {
            exportFormat = d.bool(forKey: PrefKey.exportTIFF) ? .tiff16 : .jpeg
        }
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

    public func activeStats(for item: FilmItem) -> ChannelDensityStats {
        if useRollAnalysis, rollAnalysis.frameCount >= 2, !item.recipe.hasCustomFilmBase {
            return RollAnalyzer.applyRoll(rollAnalysis, to: item.frameStats)
        }
        return item.frameStats
    }

    // MARK: - UI formatting & dimensions

    /// Export pixel dimensions for `item` at the current scale, accounting for rotation and active crop.
    public func outputDimensions(
        for item: FilmItem,
        scale: Double? = nil,
        ignoreCrop: Bool = false,
        useDraftCrop: Bool = false
    ) -> (width: Int, height: Int) {
        let s = scale ?? (exportScalePercent / 100.0)
        let turns = ((item.recipe.rotationQuarterTurns % 4) + 4) % 4
        let rotW = (turns % 2 == 1) ? item.nativeHeight : item.nativeWidth
        let rotH = (turns % 2 == 1) ? item.nativeWidth : item.nativeHeight
        let scaledW = (s >= 0.995 && s <= 1.005) ? rotW : max(1, Int(round(Double(rotW) * s)))
        let scaledH = (s >= 0.995 && s <= 1.005) ? rotH : max(1, Int(round(Double(rotH) * s)))
        if ignoreCrop { return (scaledW, scaledH) }
        let activeCrop: CropRect? = (useDraftCrop && isCropping && selectedItem?.id == item.id)
            ? draftCrop.normalized()
            : item.recipe.crop?.normalized()
        guard let crop = activeCrop else { return (scaledW, scaledH) }
        return (
            max(1, Int(round(Double(scaledW) * crop.w))),
            max(1, Int(round(Double(scaledH) * crop.h)))
        )
    }

    /// Native 100%-scale pixel dimensions of the current draft crop for the live crop overlay readout.
    public func draftCropPixelDimensions(for item: FilmItem) -> (width: Int, height: Int) {
        outputDimensions(for: item, scale: 1.0, ignoreCrop: false, useDraftCrop: true)
    }

    /// Formats a byte count in decimal MB/KB matching macOS Finder and Web Studio.
    nonisolated public static func formatFileSize(_ bytes: Double, approximate: Bool) -> String {
        guard bytes.isFinite, bytes > 0 else { return "" }
        let prefix = approximate ? "~" : ""
        if bytes >= 1_000_000 {
            return String(format: "%@%.1f MB", prefix, bytes / 1_000_000.0)
        }
        return "\(prefix)\(max(1, Int(round(bytes / 1_000.0)))) KB"
    }

    func cropCacheKey(_ crop: CropRect?) -> String {
        guard let c = crop?.normalized() else { return "full" }
        return String(format: "%.3f,%.3f,%.3f,%.3f", c.x, c.y, c.w, c.h)
    }

    /// Runs blocking work on a GCD queue and resumes the caller when it's done.
    nonisolated static func runBlocking<T>(on queue: DispatchQueue, _ work: @escaping () -> T) async -> T {
        await withCheckedContinuation { (continuation: CheckedContinuation<T, Never>) in
            queue.async {
                continuation.resume(returning: work())
            }
        }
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
        currentPreviewCGImage = nil
        currentPreviewItemID = nil
        currentPreviewWasUncropped = false
        currentHistogram = .empty
        isPreviewLoading = false
        isPickingFilmBase = false
        isPickingNeutral = false
        holdingBeforePreview = false
        isCropping = false
        draftCrop = .full
        draftStraighten = 0.0
        isAdjustingStraighten = false
        cropAspect = .free
        cropDragStartRect = nil
        cropDragHandle = nil
        cropPresetBase = nil
        sizeSampleTask?.cancel()
        sizeSamples.removeAll()
        lastFormatSamples.removeAll()
        residentOrder.removeAll()
        for task in reloadTasks.values { task.cancel() }
        reloadTasks.removeAll()
        reloadTokens.removeAll()
        failedReloadIDs.removeAll()
        thumbnailRefreshTask?.cancel()
        thumbnailRefreshTask = nil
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
        invalidateSizeSamples(for: Array(ids))
        for id in ids {
            reloadTasks.removeValue(forKey: id)?.cancel()
            reloadTokens.removeValue(forKey: id)
        }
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

    /// Removes currently selected frames (always acts on frames, used by context menus/buttons).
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
            let anchorIndex: Int
            if let anchorID = selectionAnchorID,
               let idx = items.firstIndex(where: { $0.id == anchorID }) {
                anchorIndex = idx
            } else {
                selectionAnchorID = items[current].id
                anchorIndex = current
            }
            let range = items[min(anchorIndex, target)...max(anchorIndex, target)].map(\.id)
            selectedIDs = Set(range)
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

    func setPrimarySelection(_ item: FilmItem, resetMultiSelection: Bool) {
        let changed = selectedItemID != item.id
        selectedItemID = item.id
        if resetMultiSelection {
            selectedIDs = [item.id]
        } else {
            selectedIDs.insert(item.id)
        }
        guard changed || currentPreviewItemID != item.id else { return }
        isPickingFilmBase = false
        isPickingNeutral = false
        holdingBeforePreview = false
        if changed && isCropping {
            isCropping = false
            draftStraighten = 0.0
            isAdjustingStraighten = false
            cropDragStartRect = nil
            cropDragHandle = nil
            cropPresetBase = nil
        }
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
        let responder = NSApp?.keyWindow?.firstResponder
        if responder is NSText { return false }
        guard NSApp?.keyWindow?.attachedSheet == nil else { return false }
        let flags = event.modifierFlags.intersection([.command, .option, .control, .shift])
        let sliderFocused = (responder is NSSlider)
        let controlFocused = (responder is NSText || responder is NSSlider || responder is NSButton)

        // Layout-independent '\' (Before / After preview toggle; works on US, UK/ISO, and JIS keyboards)
        if flags.isEmpty, event.charactersIgnoringModifiers == "\\" {
            guard !items.isEmpty else { return false }
            toggleBeforeAfter()
            return true
        }

        // Single-key darkroom shortcuts strictly guarded against text fields & focused sliders
        if flags.isEmpty, !sliderFocused, let ch = event.charactersIgnoringModifiers?.lowercased() {
            if ch == "c" {
                guard !items.isEmpty else { return false }
                toggleCropMode()
                return true
            }
            if ch == "h" {
                guard !items.isEmpty else { return false }
                flipSelectedHorizontal()
                return true
            }
            if ch == "w" {
                guard !items.isEmpty else { return false }
                togglePickNeutral()
                return true
            }
        }

        switch event.keyCode {
        case 36, 76: // Return / Enter applies crop while cropping (including right after dragging the Straighten slider)
            guard isCropping, flags.isEmpty else { return false }
            applyCrop()
            return true
        case 123: // ←
            guard !controlFocused, !isCropping, flags.isEmpty || flags == .shift else { return false }
            selectAdjacent(offset: -1, extend: flags == .shift)
            return true
        case 124: // →
            guard !controlFocused, !isCropping, flags.isEmpty || flags == .shift else { return false }
            selectAdjacent(offset: 1, extend: flags == .shift)
            return true
        case 53: // Esc
            guard flags.isEmpty else { return false }
            if isCropping {
                cancelCrop()
                return true
            }
            if isPickingFilmBase {
                isPickingFilmBase = false
                statusBannerMessage = "Film base picking cancelled"
                return true
            }
            if isPickingNeutral {
                isPickingNeutral = false
                statusBannerMessage = "Neutral white balance picking cancelled"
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

    // MARK: - Memory budget for preview buffers

    func touchResident(_ id: UUID) {
        residentOrder.removeAll { $0 == id }
        residentOrder.append(id)
    }

    /// Keeps at most `maxResidentFrames` working-resolution buffers (~70 MB each) in memory.
    func enforceMemoryBudget() {
        let liveIDs = Set(items.map(\.id))
        residentOrder.removeAll { !liveIDs.contains($0) }
        var keep = Set(residentOrder.suffix(maxResidentFrames))
        if let id = selectedItem?.id { keep.insert(id) }
        for item in items where item.hasFullPixels && !keep.contains(item.id) && item.canReleaseFullPixels {
            item.releaseFullPixels()
        }
    }
}
