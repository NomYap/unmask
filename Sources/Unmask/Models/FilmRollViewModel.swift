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

/// Supported export formats (matching Web Studio v0.3.2).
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

/// Interactive crop aspect-ratio presets.
public enum CropAspect: String, CaseIterable, Identifiable {
    case free
    case r3_2
    case r4_5
    case r1_1
    case original

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .free: return "Free"
        case .r3_2: return "3:2"
        case .r4_5: return "4:5"
        case .r1_1: return "1:1"
        case .original: return "Original"
        }
    }
}

/// Interactive crop drag handle target (zero @State in SwiftUI views).
public enum CropDragHandle: Equatable {
    case move
    case nw, ne, sw, se
    case n, s, w, e
}

private enum PrefKey {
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

    public static let defaultStatusMessage = "Drop or Import Film Negative Scans (RAW, NEF, CR3, ARW, DNG, TIFF, JPEG)"
    public static let defaultFilenameTemplate = "{name}_Unmask"

    // MARK: Roll & selection
    @Published public var items: [FilmItem] = []
    /// Primary (displayed) frame
    @Published public var selectedItemID: UUID?
    /// All selected frames (always contains the primary frame when one exists)
    @Published public var selectedIDs: Set<UUID> = []

    // MARK: Roll Analysis (opt-in; default OFF so per-frame automatic balancing is the default)
    @Published public var useRollAnalysis: Bool = false
    @Published public private(set) var rollAnalysis: RollAnalysis = RollAnalysis()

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
    @Published public var cropAspect: CropAspect = .free
    @Published public var zoomScale: CGFloat = 1.0
    @Published public var isDropTargeted: Bool = false
    @Published public var statusBannerMessage: String = FilmRollViewModel.defaultStatusMessage
    @Published public private(set) var exportSizeRevision: Int = 0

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

    // MARK: Private state
    private var activeImportTasks: [Task<Void, Never>] = []
    private var pendingImportPaths = Set<String>()
    private var importEpoch: Int = 0
    private var exportTask: Task<Void, Never>?

    private var renderInFlight = false
    private var renderPending = false
    private var currentPreviewItemID: UUID?
    private var currentPreviewCGImage: CGImage?
    private var currentPreviewWasUncropped = false

    private struct SizeSample {
        let bytes: Double
        let prevArea: Double
        let quality: Int
    }
    private var sizeSamples: [String: SizeSample] = [:]
    private var lastFormatSamples: [String: SizeSample] = [:]
    private var sizeSampleTask: Task<Void, Never>?

    private var cropDragStartRect: CropRect?
    private var cropDragHandle: CropDragHandle?

    /// Most-recently-viewed frames whose 2560px preview buffers stay in memory (most recent last)
    private var residentOrder: [UUID] = []
    private let maxResidentFrames = 10
    private var reloadTokens: [UUID: Int] = [:]
    private var nextReloadToken: Int = 0
    private var reloadTasks: [UUID: Task<Void, Never>] = [:]
    private var failedReloadIDs = Set<UUID>()

    private var thumbnailVersions: [UUID: Int] = [:]
    private var thumbnailRefreshTask: Task<Void, Never>?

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

    /// Native 100%-scale pixel dimensions of the current draft crop for the live crop overlay pill.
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

    private func cropCacheKey(_ crop: CropRect?) -> String {
        guard let c = crop?.normalized() else { return "full" }
        return String(format: "%.3f,%.3f,%.3f,%.3f", c.x, c.y, c.w, c.h)
    }

    /// Live calibrated output dimensions + estimated file size for the Export panel.
    public func estimatedExportMetaText(for item: FilmItem) -> String {
        _ = exportSizeRevision
        let dims = outputDimensions(for: item, useDraftCrop: true)
        let est = estimateSingleFrameBytes(for: item, outWidth: dims.width, outHeight: dims.height)
        let sizeText = Self.formatFileSize(est.bytes, approximate: est.approximate)
        return sizeText.isEmpty
            ? "\(dims.width) × \(dims.height) px"
            : "\(dims.width) × \(dims.height) px · \(sizeText)"
    }

    public func estimateSingleFrameBytes(for item: FilmItem, outWidth: Int, outHeight: Int) -> (bytes: Double, approximate: Bool) {
        let outArea = Double(max(1, outWidth * outHeight))
        if exportFormat == .tiff16 {
            return (outArea * 6.0 + 4096.0, false)
        }
        let q = Int(round(exportQualityPercent))
        let activeCrop: CropRect? = (isCropping && selectedItem?.id == item.id)
            ? draftCrop.normalized()
            : item.recipe.crop?.normalized()
        let exactKey = "\(item.id.uuidString)|\(exportFormat.rawValue)|\(exportFormat == .jpeg ? q : 0)|\(cropCacheKey(activeCrop))"
        let exp = (exportFormat == .jpeg) ? 0.92 : 0.95

        if let sample = sizeSamples[exactKey], sample.prevArea > 0 {
            return (max(4096.0, sample.bytes * pow(outArea / sample.prevArea, exp)), true)
        }

        let fallbackKey = "\(item.id.uuidString)|\(exportFormat.rawValue)"
        if let prev = lastFormatSamples[fallbackKey], prev.prevArea > 0 {
            var scaled = prev.bytes * pow(outArea / prev.prevArea, exp)
            if exportFormat == .jpeg && prev.quality != q {
                let qNow = Foundation.exp(Double(q - 80) * 0.048)
                let qOld = Foundation.exp(Double(prev.quality - 80) * 0.048)
                scaled *= qNow / max(qOld, 1e-6)
            }
            return (max(4096.0, scaled), true)
        }

        if exportFormat == .png {
            return (max(4096.0, outArea * 1.9), true)
        }
        let jpegBpp = 0.14 * Foundation.exp(Double(q - 75) * 0.048)
        return (max(4096.0, outArea * jpegBpp), true)
    }

    private func invalidateSizeSamples(for ids: [UUID]) {
        let prefixes = ids.map { $0.uuidString + "|" }
        sizeSamples = sizeSamples.filter { key, _ in !prefixes.contains(where: { key.hasPrefix($0) }) }
        lastFormatSamples = lastFormatSamples.filter { key, _ in !prefixes.contains(where: { key.hasPrefix($0) }) }
    }

    private func scheduleExportSizeEstimate() {
        sizeSampleTask?.cancel()
        guard exportFormat != .tiff16,
              !holdingBeforePreview,
              let item = selectedItem,
              let cgImage = currentPreviewCGImage,
              currentPreviewItemID == item.id else {
            return
        }
        let itemID = item.id
        let fmt = exportFormat
        let q = Int(round(exportQualityPercent))
        let activeCrop: CropRect? = isCropping ? draftCrop.normalized() : item.recipe.crop?.normalized()
        let shouldSubCrop = currentPreviewWasUncropped && activeCrop != nil
        let exactKey = "\(itemID.uuidString)|\(fmt.rawValue)|\(fmt == .jpeg ? q : 0)|\(cropCacheKey(activeCrop))"
        if sizeSamples[exactKey] != nil { return }
        let fallbackKey = "\(itemID.uuidString)|\(fmt.rawValue)"

        sizeSampleTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 120_000_000)
            guard !Task.isCancelled else { return }
            let measured = await Self.runBlocking(on: BackgroundQueues.thumbnail) { () -> SizeSample? in
                autoreleasepool {
                    var targetCG = cgImage
                    if shouldSubCrop, let crop = activeCrop {
                        let w = Double(cgImage.width)
                        let h = Double(cgImage.height)
                        let rect = CGRect(
                            x: floor(crop.x * w),
                            y: floor(crop.y * h),
                            width: max(1.0, round(crop.w * w)),
                            height: max(1.0, round(crop.h * h))
                        ).intersection(CGRect(x: 0, y: 0, width: w, height: h))
                        if !rect.isEmpty, let cropped = cgImage.cropping(to: rect) {
                            targetCG = cropped
                        }
                    }
                    guard let rgb8 = MetalFilmProcessor.shared.make8BitRGBImage(from: targetCG) else {
                        return nil
                    }
                    let rep = NSBitmapImageRep(cgImage: rgb8)
                    let data: Data?
                    if fmt == .jpeg {
                        data = rep.representation(
                            using: .jpeg,
                            properties: [.compressionFactor: NSNumber(value: Double(q) / 100.0)]
                        )
                    } else {
                        data = rep.representation(using: .png, properties: [:])
                    }
                    guard let data else { return nil }
                    let area = Double(max(1, rgb8.width * rgb8.height))
                    return SizeSample(bytes: Double(data.count), prevArea: area, quality: q)
                }
            }
            guard let self, !Task.isCancelled, let measured else { return }
            self.sizeSamples[exactKey] = measured
            self.lastFormatSamples[fallbackKey] = measured
            self.exportSizeRevision &+= 1
        }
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
    private func recomputeRollAnalysis(refreshUIOnChange: Bool = false) -> Bool {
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
                guard !flag.isCancelled else { return nil }
                BackgroundQueues.decodeLimit.wait()
                defer { BackgroundQueues.decodeLimit.signal() }
                return autoreleasepool {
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
            statusBannerMessage = "\"\(entry.displayName)\" could not be found · removed from Recents"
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
        cropAspect = .free
        cropDragStartRect = nil
        cropDragHandle = nil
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
        isPickingNeutral = false
        holdingBeforePreview = false
        if changed && isCropping {
            isCropping = false
            cropDragStartRect = nil
            cropDragHandle = nil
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
        case 36, 76: // Return / Enter applies crop while cropping
            guard isCropping, !sliderFocused, flags.isEmpty else { return false }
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

    private func bumpThumbnailVersion(_ id: UUID) -> Int {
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

    private func ensureFullPixels(_ item: FilmItem) {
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
                self.enforceMemoryBudget()
                if self.selectedItem?.id == id { self.triggerPreviewRender() }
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

    public var exportFileExtension: String { exportFormat.fileExtension }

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

    /// Protects original loaded scan paths against accidental overwrite.
    private var protectedSourcePathsLowercased: Set<String> {
        Set(items.compactMap { $0.sourceURL.map { Self.canonicalPath(for: $0).lowercased() } })
    }

    /// Ensures a single-frame export never silently clobbers an original negative scan on disk.
    nonisolated public static func safeSingleExportURL(
        requested: URL,
        protectedSourcePathsLowercased: Set<String>
    ) -> (url: URL, avoidedOverwrite: Bool) {
        let canonical = canonicalPath(for: requested).lowercased()
        guard protectedSourcePathsLowercased.contains(canonical) else {
            return (requested, false)
        }
        let fm = FileManager.default
        let dir = requested.deletingLastPathComponent()
        let stem = requested.deletingPathExtension().lastPathComponent
        let ext = requested.pathExtension
        var candidate = dir.appendingPathComponent(ext.isEmpty ? "\(stem)_Unmask" : "\(stem)_Unmask.\(ext)")
        var counter = 2
        while fm.fileExists(atPath: candidate.path)
                || protectedSourcePathsLowercased.contains(canonicalPath(for: candidate).lowercased()) {
            let suffix = "\(stem)_Unmask_\(counter)"
            candidate = dir.appendingPathComponent(ext.isEmpty ? suffix : "\(suffix).\(ext)")
            counter += 1
        }
        return (candidate, true)
    }

    /// Builds unique, collision-free destination URLs for a batch export (never overwriting existing files or original scans).
    func resolveBatchURLs(for targets: [FilmItem], in folderURL: URL) -> [(FilmItem, URL)] {
        let fm = FileManager.default
        let protected = protectedSourcePathsLowercased
        var usedNames = Set<String>()
        return targets.map { item in
            let base = exportBaseName(for: item)
            var name = "\(base).\(exportFileExtension)"
            var candidate = folderURL.appendingPathComponent(name)
            var counter = 2
            while usedNames.contains(name.lowercased())
                    || fm.fileExists(atPath: candidate.path)
                    || protected.contains(Self.canonicalPath(for: candidate).lowercased()) {
                name = "\(base)_\(counter).\(exportFileExtension)"
                candidate = folderURL.appendingPathComponent(name)
                counter += 1
            }
            usedNames.insert(name.lowercased())
            return (item, candidate)
        }
    }

    public func exportSelectedFrame() {
        guard let item = selectedItem else { return }
        guard !isExporting else {
            statusBannerMessage = "An export is already running"
            return
        }
        if isCropping {
            applyCrop()
        }
        let savePanel = NSSavePanel()
        savePanel.title = "Export Converted Positive Image"
        savePanel.nameFieldStringValue = "\(exportBaseName(for: item)).\(exportFileExtension)"
        savePanel.allowedContentTypes = [exportFormat.utType]
        savePanel.canCreateDirectories = true
        if let folder = lastExportFolderURL { savePanel.directoryURL = folder }

        guard savePanel.runModal() == .OK, let requestedURL = savePanel.url else { return }
        let safe = Self.safeSingleExportURL(
            requested: requestedURL,
            protectedSourcePathsLowercased: protectedSourcePathsLowercased
        )
        lastExportFolderPath = safe.url.deletingLastPathComponent().path
        if safe.avoidedOverwrite {
            statusBannerMessage = "Preserved original scan · exporting as \(safe.url.lastPathComponent)"
        }
        startExport([(item, safe.url)])
    }

    public func batchExportRoll() {
        let targets = batchTargets
        guard !targets.isEmpty else { return }
        guard !isExporting else {
            statusBannerMessage = "An export is already running"
            return
        }
        if isCropping {
            applyCrop()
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

    /// Exports off the main thread (2 frames at a time, or 1 for >30MP) with progress + cancel. Settings are captured up front,
    /// so editing while an export runs doesn't affect it.
    func startExport(_ jobs: [(FilmItem, URL)]) {
        guard !jobs.isEmpty, exportTask == nil else { return }
        flushSidecars()
        let format = exportFormat
        let quality = exportQualityPercent / 100.0
        let scale = exportScalePercent / 100.0
        let firstDims = outputDimensions(for: jobs[0].0, scale: scale, ignoreCrop: false, useDraftCrop: false)
        var prepared: [ExportJob?] = jobs.map { item, url in
            ExportJob(
                snapshot: item.exportSnapshot(),
                stats: activeStats(for: item),
                url: url,
                metadata: embedFilmMetadata ? exportMetadata(for: item) : nil
            )
        }
        let formatLabel: String
        switch format {
        case .jpeg: formatLabel = "JPEG \(Int(exportQualityPercent))%"
        case .tiff16: formatLabel = "16-bit TIFF"
        case .png: formatLabel = "PNG"
        }
        let total = prepared.count
        let hasHighMPFrame = jobs.contains { Int64($0.0.nativeWidth) * Int64($0.0.nativeHeight) > 30_000_000 }
        exportActivity = BackgroundActivity(kind: .exporting, title: "Exporting", completed: 0, total: total)
        statusBannerMessage = "Exporting \(total) frame(s) as \(formatLabel)…"

        exportTask = Task { [weak self] in
            var written: [URL] = []
            var failures: [String] = []
            let maxConcurrent = hasHighMPFrame ? 1 : min(2, total)

            await withTaskGroup(of: ExportOutcome.self) { group in
                var next = 0
                while next < maxConcurrent && !Task.isCancelled {
                    if let job = prepared[next] {
                        prepared[next] = nil
                        group.addTask { await Self.runExportJob(job, format: format, quality: quality, scale: scale) }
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
                        group.addTask { await Self.runExportJob(job, format: format, quality: quality, scale: scale) }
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
                self.statusBannerMessage = "Export cancelled · \(written.count)/\(total) frame(s) written\(dest)"
            } else if !failures.isEmpty {
                self.statusBannerMessage = "Exported \(written.count)/\(total) · failed: \(failures.first ?? "")"
            } else if total == 1, let url = written.first {
                self.statusBannerMessage = "Exported \(url.lastPathComponent) (\(firstDims.width)×\(firstDims.height) px · \(formatLabel))"
            } else {
                self.statusBannerMessage = "Exported \(written.count) frame(s) to \(folder) (\(formatLabel))"
            }
        }
    }

    nonisolated private static func runExportJob(_ job: ExportJob, format: ExportFormat, quality: Double, scale: Double) async -> ExportOutcome {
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
                            format: format,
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

    /// Folds a string to clean printable ASCII (0x20...0x7E) for EXIF UserComment,
    /// since Apple ImageIO encodes kCGImagePropertyExifUserComment as ASCII and replaces non-ASCII chars with "?".
    nonisolated public static func foldToPrintableASCII(_ input: String) -> String {
        let replaced = input
            .replacingOccurrences(of: " · ", with: " - ")
            .replacingOccurrences(of: "·", with: "-")
            .replacingOccurrences(of: "\u{2014}", with: "-")
            .replacingOccurrences(of: "\u{2013}", with: "-")
            .replacingOccurrences(of: "\u{2018}", with: "'")
            .replacingOccurrences(of: "\u{2019}", with: "'")
            .replacingOccurrences(of: "\u{201C}", with: "\"")
            .replacingOccurrences(of: "\u{201D}", with: "\"")
            .replacingOccurrences(of: "\u{2026}", with: "...")
        let folded = replaced.folding(options: .diacriticInsensitive, locale: Locale(identifier: "en_US_POSIX"))
        let ascii = String(folded.unicodeScalars.filter { $0.value >= 0x20 && $0.value <= 0x7E })
        return ascii.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Pure helper building ImageIO TIFF/EXIF/IPTC dictionaries from roll metadata fields.
    nonisolated public static func buildExportMetadata(
        title: String,
        stock rawStock: String,
        iso rawISO: String,
        camera rawCamera: String,
        lens rawLens: String,
        notes rawNotes: String
    ) -> [CFString: Any] {
        func clean(_ s: String) -> String { s.trimmingCharacters(in: .whitespacesAndNewlines) }
        let stock = clean(rawStock)
        let iso = clean(rawISO)
        let camera = clean(rawCamera)
        let lens = clean(rawLens)
        let notes = clean(rawNotes)

        var tiff: [CFString: Any] = [kCGImagePropertyTIFFSoftware: "Unmask for macOS"]
        var exif: [CFString: Any] = [:]
        var iptc: [CFString: Any] = [kCGImagePropertyIPTCObjectName: title]

        // Extract first contiguous digit run so "400/27°" or "400 pushed 1600" parses cleanly as 400
        let isoDigits = iso.split(whereSeparator: { !$0.isNumber }).first.map(String.init) ?? ""
        let summary = [
            stock,
            isoDigits.isEmpty ? "" : "ISO \(isoDigits)",
            camera,
            lens
        ].filter { !$0.isEmpty }.joined(separator: " · ")
        let description = [summary, notes].filter { !$0.isEmpty }.joined(separator: " · ")

        if !description.isEmpty {
            tiff[kCGImagePropertyTIFFImageDescription] = description
            iptc[kCGImagePropertyIPTCCaptionAbstract] = description
        }
        if !camera.isEmpty {
            if let spaceIdx = camera.firstIndex(of: " ") {
                let make = String(camera[..<spaceIdx]).trimmingCharacters(in: .whitespaces)
                let model = String(camera[camera.index(after: spaceIdx)...]).trimmingCharacters(in: .whitespaces)
                if !make.isEmpty { tiff[kCGImagePropertyTIFFMake] = make }
                tiff[kCGImagePropertyTIFFModel] = model.isEmpty ? camera : model
            } else {
                tiff[kCGImagePropertyTIFFModel] = camera
            }
        }
        if !lens.isEmpty { exif[kCGImagePropertyExifLensModel] = lens }
        if !isoDigits.isEmpty {
            let parsedISO = Int(isoDigits) ?? (isoDigits.contains(where: { $0 != "0" }) ? 65535 : 0)
            if parsedISO > 0 {
                exif[kCGImagePropertyExifISOSpeedRatings] = [min(parsedISO, 65535)]
            }
        }
        let rawUserComment = !notes.isEmpty ? notes : (!summary.isEmpty ? summary : "")
        let asciiComment = Self.foldToPrintableASCII(rawUserComment)
        if !asciiComment.isEmpty {
            exif[kCGImagePropertyExifUserComment] = asciiComment
        }
        if !stock.isEmpty {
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

    /// Film metadata (stock, ISO, camera, lens, notes) as ImageIO property dictionaries.
    public func exportMetadata(for item: FilmItem) -> [CFString: Any]? {
        Self.buildExportMetadata(
            title: item.title,
            stock: metaFilmStock,
            iso: metaISO,
            camera: metaCamera,
            lens: metaLens,
            notes: metaNotes
        )
    }
}
