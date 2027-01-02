import Foundation
import AppKit
import CryptoKit

public struct HistogramData: Equatable {
    public var redBins: [Float]
    public var greenBins: [Float]
    public var blueBins: [Float]
    public var lumaBins: [Float]

    public static let empty = HistogramData(
        redBins: Array(repeating: 0, count: 64),
        greenBins: Array(repeating: 0, count: 64),
        blueBins: Array(repeating: 0, count: 64),
        lumaBins: Array(repeating: 0, count: 64)
    )
}

extension FilmEditRecipe {
    /// True when two recipes match within floating-point slider tolerance (prevents phantom writes from AppKit/SwiftUI slider rounding).
    public func isEffectivelyEqual(to other: FilmEditRecipe) -> Bool {
        let baseEqual: Bool
        if hasCustomFilmBase != other.hasCustomFilmBase {
            baseEqual = false
        } else if !hasCustomFilmBase {
            baseEqual = true
        } else {
            baseEqual = abs(customFilmBaseR - other.customFilmBaseR) < 1e-5
                && abs(customFilmBaseG - other.customFilmBaseG) < 1e-5
                && abs(customFilmBaseB - other.customFilmBaseB) < 1e-5
        }
        let fittedEqual: Bool
        if hasFittedReference != other.hasFittedReference {
            fittedEqual = false
        } else if !hasFittedReference {
            fittedEqual = true
        } else {
            fittedEqual = abs(fittedExpR - other.fittedExpR) < 1e-4
                && abs(fittedExpG - other.fittedExpG) < 1e-4
                && abs(fittedExpB - other.fittedExpB) < 1e-4
                && abs(fittedLevelR - other.fittedLevelR) < 1e-5
                && abs(fittedLevelG - other.fittedLevelG) < 1e-5
                && abs(fittedLevelB - other.fittedLevelB) < 1e-5
        }
        let cropEqual: Bool
        switch (crop?.normalized(), other.crop?.normalized()) {
        case (nil, nil):
            cropEqual = true
        case let (a?, b?):
            cropEqual = abs(a.x - b.x) <= 1e-4
                && abs(a.y - b.y) <= 1e-4
                && abs(a.w - b.w) <= 1e-4
                && abs(a.h - b.h) <= 1e-4
        default:
            cropEqual = false
        }
        return isConverted == other.isConverted
            && conversionModel == other.conversionModel
            && baseEqual
            && fittedEqual
            && cropEqual
            && abs(refExponent - other.refExponent) < 1e-4
            && abs(exposure - other.exposure) < 1e-4
            && abs(contrast - other.contrast) < 1e-4
            && abs(highlights - other.highlights) < 1e-4
            && abs(shadows - other.shadows) < 1e-4
            && abs(blacks - other.blacks) < 1e-4
            && abs(sharpness - other.sharpness) < 1e-4
            && abs(temperature - other.temperature) < 1e-4
            && abs(tint - other.tint) < 1e-4
            && abs(saturation - other.saturation) < 1e-4
            && flipHorizontal == other.flipHorizontal
            && (((rotationQuarterTurns % 4) + 4) % 4) == (((other.rotationQuarterTurns % 4) + 4) % 4)
            && abs(straightenDegrees - other.straightenDegrees) < 1e-4
            && linearInput == other.linearInput
    }

    /// True when the recipe has no edits compared to a fresh default `FilmEditRecipe()`.
    public var isEffectivelyDefault: Bool {
        isEffectivelyEqual(to: FilmEditRecipe())
    }
}

/// Disk operation for persisting a frame's non-destructive recipe inside Application Support.
public enum RecipeStorageAction: Sendable {
    case write(url: URL, data: Data)
    case remove(url: URL)
}

/// One frame of the roll.
///
/// Threading model: a `FilmItem` that is visible in the UI is only mutated on the main thread.
/// Background work (rendering, export) never touches a live item; it receives an immutable
/// copy produced by `renderSnapshot(recipe:)` on the main thread (pixel arrays are copy-on-write,
/// so snapshots are cheap).
public final class FilmItem: Identifiable, ObservableObject {
    public let id: UUID
    public let sourceURL: URL?
    public let title: String
    public let isSyntheticSample: Bool
    public let fileFormatBadge: String
    public let dimensionsDescription: String
    /// True when the source file embedded a linear (gamma ~1.0) ICC profile that macOS ColorSync already converted to sRGB.
    public let hasAutoLinearizedICC: Bool
    public let nativeWidth: Int
    public let nativeHeight: Int

    /// Full/working resolution (≤2560px) RGBA floating-point negative scan used for the preview.
    /// The app may release this buffer for frames that are not being viewed (memory budget) and
    /// re-decode it on demand; check `hasFullPixels` before rendering a preview.
    public let fullWidth: Int
    public let fullHeight: Int
    public internal(set) var fullPixelsRGBA: [Float]

    /// Downsampled linear RGBA float pixels for instant CPU roll/frame density analysis + thumbnails
    public let analysisWidth: Int
    public let analysisHeight: Int
    public let analysisPixelsRGBA: [Float]

    /// Per-frame analyzed optical density statistics
    @Published public var frameStats: ChannelDensityStats

    /// True when `frameStats` was recomputed from the 512px `analysisPixelsRGBA` while `fullPixelsRGBA` was evicted,
    /// and should be refined on full pixels upon `ensureFullPixels` reload or full-res export.
    public var statsDirty: Bool

    /// Non-destructive editing recipe
    @Published public var recipe: FilmEditRecipe

    /// Cached thumbnail for the bottom filmstrip
    @Published public var thumbnail: NSImage?

    public init(
        id: UUID = UUID(),
        sourceURL: URL?,
        title: String,
        isSyntheticSample: Bool = false,
        fileFormatBadge: String,
        dimensionsDescription: String,
        hasAutoLinearizedICC: Bool = false,
        nativeWidth: Int? = nil,
        nativeHeight: Int? = nil,
        fullWidth: Int,
        fullHeight: Int,
        fullPixelsRGBA: [Float],
        analysisWidth: Int,
        analysisHeight: Int,
        analysisPixelsRGBA: [Float],
        frameStats: ChannelDensityStats = ChannelDensityStats(),
        statsDirty: Bool = false,
        recipe: FilmEditRecipe = FilmEditRecipe()
    ) {
        self.id = id
        self.sourceURL = sourceURL
        self.title = title
        self.isSyntheticSample = isSyntheticSample
        self.fileFormatBadge = fileFormatBadge
        self.dimensionsDescription = dimensionsDescription
        self.hasAutoLinearizedICC = hasAutoLinearizedICC
        self.nativeWidth = nativeWidth ?? fullWidth
        self.nativeHeight = nativeHeight ?? fullHeight
        self.fullWidth = fullWidth
        self.fullHeight = fullHeight
        self.fullPixelsRGBA = fullPixelsRGBA
        self.analysisWidth = analysisWidth
        self.analysisHeight = analysisHeight
        self.analysisPixelsRGBA = analysisPixelsRGBA
        self.frameStats = frameStats
        self.statsDirty = statsDirty
        self.recipe = recipe
    }

    // MARK: - Snapshots & memory management

    /// True when this frame originates from a TIFF file (enables the Linear input gamma 1.0 UI).
    public var isTIFFSource: Bool {
        if let ext = sourceURL?.pathExtension.lowercased() {
            return ext == "tif" || ext == "tiff"
        }
        let badge = fileFormatBadge.uppercased()
        return badge == "TIF" || badge == "TIFF"
    }

    /// True when manual `Linear input (γ 1.0)` toggling is valid (TIFF without an auto-converted linear ICC profile).
    public var canToggleLinearInput: Bool {
        isTIFFSource && !hasAutoLinearizedICC
    }

    /// True when the working-resolution preview buffer is resident in memory.
    public var hasFullPixels: Bool {
        fullPixelsRGBA.count >= fullWidth * fullHeight * 4 && fullWidth > 0 && fullHeight > 0
    }

    /// Only frames backed by a file on disk can drop their preview buffer (it can be re-decoded).
    public var canReleaseFullPixels: Bool {
        sourceURL != nil && !isSyntheticSample
    }

    /// Frees the working-resolution buffer (≈70 MB for a 2560px frame). Thumbnails keep working
    /// because they render from the small analysis buffer.
    public func releaseFullPixels() {
        guard canReleaseFullPixels, hasFullPixels else { return }
        fullPixelsRGBA = []
    }

    /// Restores a re-decoded working buffer. Ignored if the dimensions don't match.
    @discardableResult
    public func restoreFullPixels(_ pixels: [Float], width: Int, height: Int) -> Bool {
        guard width == fullWidth, height == fullHeight, pixels.count >= width * height * 4 else { return false }
        fullPixelsRGBA = pixels
        return true
    }

    /// An independent, immutable-by-convention copy safe to hand to a background render/export.
    public func renderSnapshot(recipe overrideRecipe: FilmEditRecipe? = nil) -> FilmItem {
        FilmItem(
            id: id,
            sourceURL: sourceURL,
            title: title,
            isSyntheticSample: isSyntheticSample,
            fileFormatBadge: fileFormatBadge,
            dimensionsDescription: dimensionsDescription,
            hasAutoLinearizedICC: hasAutoLinearizedICC,
            nativeWidth: nativeWidth,
            nativeHeight: nativeHeight,
            fullWidth: fullWidth,
            fullHeight: fullHeight,
            fullPixelsRGBA: fullPixelsRGBA,
            analysisWidth: analysisWidth,
            analysisHeight: analysisHeight,
            analysisPixelsRGBA: analysisPixelsRGBA,
            frameStats: frameStats,
            statsDirty: statsDirty,
            recipe: overrideRecipe ?? recipe
        )
    }

    /// Lightweight immutable snapshot for filmstrip thumbnail rendering.
    /// Omits `fullPixelsRGBA` (~70 MB/frame) since thumbnails render strictly from `analysisPixelsRGBA`.
    public func thumbnailSnapshot(recipe overrideRecipe: FilmEditRecipe? = nil) -> FilmItem {
        FilmItem(
            id: id,
            sourceURL: sourceURL,
            title: title,
            isSyntheticSample: isSyntheticSample,
            fileFormatBadge: fileFormatBadge,
            dimensionsDescription: dimensionsDescription,
            hasAutoLinearizedICC: hasAutoLinearizedICC,
            nativeWidth: nativeWidth,
            nativeHeight: nativeHeight,
            fullWidth: fullWidth,
            fullHeight: fullHeight,
            fullPixelsRGBA: [],
            analysisWidth: analysisWidth,
            analysisHeight: analysisHeight,
            analysisPixelsRGBA: analysisPixelsRGBA,
            frameStats: frameStats,
            statsDirty: statsDirty,
            recipe: overrideRecipe ?? recipe
        )
    }

    /// Lightweight immutable snapshot for full-resolution export.
    /// File-backed frames omit `fullPixelsRGBA` / `analysisPixelsRGBA` (saving ~70 MB/frame) because
    /// `MetalFilmProcessor.exportProcessedImage` decodes directly from `sourceURL`.
    /// Always forces `isConverted = true` so negative inspection (`⌘I` / Convert Negative toggle) never leaks into exported files.
    public func exportSnapshot() -> FilmItem {
        let keepPixels = (sourceURL == nil || isSyntheticSample)
        var exportRecipe = recipe
        exportRecipe.isConverted = true
        return FilmItem(
            id: id,
            sourceURL: sourceURL,
            title: title,
            isSyntheticSample: isSyntheticSample,
            fileFormatBadge: fileFormatBadge,
            dimensionsDescription: dimensionsDescription,
            hasAutoLinearizedICC: hasAutoLinearizedICC,
            nativeWidth: nativeWidth,
            nativeHeight: nativeHeight,
            fullWidth: fullWidth,
            fullHeight: fullHeight,
            fullPixelsRGBA: keepPixels ? fullPixelsRGBA : [],
            analysisWidth: analysisWidth,
            analysisHeight: analysisHeight,
            analysisPixelsRGBA: keepPixels ? analysisPixelsRGBA : [],
            frameStats: frameStats,
            statsDirty: statsDirty,
            recipe: exportRecipe
        )
    }

    // MARK: - Internal recipe persistence (Application Support; never writes into scan folders)

    /// `~/Library/Application Support/Unmask/Recipes/`
    public static var recipeStorageDirectory: URL? {
        guard let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
            return nil
        }
        return appSupport
            .appendingPathComponent("Unmask", isDirectory: true)
            .appendingPathComponent("Recipes", isDirectory: true)
    }

    private func recipeFilename() -> String? {
        guard let sourceURL = sourceURL, !isSyntheticSample else { return nil }
        let canonical = sourceURL.standardizedFileURL.resolvingSymlinksInPath().path
        let digest = SHA256.hash(data: Data(canonical.utf8))
        let hex = digest.prefix(16).map { String(format: "%02x", $0) }.joined()
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_"))
        let stem = String(title.unicodeScalars.map { allowed.contains($0) ? Character($0) : "_" }.prefix(40))
        return stem.isEmpty ? "\(hex).json" : "\(stem)_\(hex).json"
    }

    /// Internal JSON recipe location keyed by canonical source path SHA-256 (never inside the user's photo folder).
    public var recipeStorageURL: URL? {
        guard let dir = Self.recipeStorageDirectory, let filename = recipeFilename() else { return nil }
        return dir.appendingPathComponent(filename, isDirectory: false)
    }

    /// Alias to `recipeStorageURL` (stored in Application Support, never alongside scans).
    public var sidecarURL: URL? { recipeStorageURL }

    /// Prepares the disk action for this frame's recipe (call on the owning thread; apply on any queue).
    /// Writes only when edited; removes any existing stored recipe when reset back to default.
    public func pendingRecipeStorageAction() -> RecipeStorageAction? {
        guard let url = recipeStorageURL else { return nil }
        if recipe.isEffectivelyDefault {
            return .remove(url: url)
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(recipe) else { return nil }
        return .write(url: url, data: data)
    }

    /// Executes a `RecipeStorageAction` inside `~/Library/Application Support/Unmask/Recipes/`.
    /// Returns any write error (ignore missing-file errors on `.remove`).
    @discardableResult
    public static func applyRecipeStorageAction(_ action: RecipeStorageAction) -> Error? {
        let fm = FileManager.default
        switch action {
        case .write(let url, let data):
            do {
                let dir = url.deletingLastPathComponent()
                if !fm.fileExists(atPath: dir.path) {
                    try fm.createDirectory(at: dir, withIntermediateDirectories: true)
                }
                try data.write(to: url, options: .atomic)
                return nil
            } catch {
                return error
            }
        case .remove(let url):
            if fm.fileExists(atPath: url.path) {
                try? fm.removeItem(at: url)
            }
            return nil
        }
    }

    /// Encoded recipe payload if edited (nil when at default values).
    public func encodedSidecar() -> (url: URL, data: Data)? {
        guard case .write(let url, let data)? = pendingRecipeStorageAction() else { return nil }
        return (url, data)
    }

    public func saveSidecarIfPossible() {
        guard let action = pendingRecipeStorageAction() else { return }
        Self.applyRecipeStorageAction(action)
    }

    /// Loads saved edits from `~/Library/Application Support/Unmask/Recipes/`.
    public func loadSidecarIfAvailable() {
        guard let url = recipeStorageURL,
              let data = try? Data(contentsOf: url),
              var savedRecipe = try? JSONDecoder().decode(FilmEditRecipe.self, from: data) else {
            return
        }
        if hasAutoLinearizedICC {
            savedRecipe.linearInput = false
        }
        self.recipe = savedRecipe
    }
}
