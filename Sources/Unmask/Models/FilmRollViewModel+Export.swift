import Foundation
import AppKit
import ImageIO
import UniformTypeIdentifiers

extension FilmRollViewModel {
    private static let exportDateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd"
        return f
    }()

    // MARK: - Live export size estimates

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

    func invalidateSizeSamples(for ids: [UUID]) {
        let prefixes = ids.map { $0.uuidString + "|" }
        sizeSamples = sizeSamples.filter { key, _ in !prefixes.contains(where: { key.hasPrefix($0) }) }
        lastFormatSamples = lastFormatSamples.filter { key, _ in !prefixes.contains(where: { key.hasPrefix($0) }) }
    }

    func scheduleExportSizeEstimate() {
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

    // MARK: - Export paths & overwrite protection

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

    /// Single-pass, case-insensitive expansion of `{name}`, `{n}`, `{stock}`, and `{date}` tokens.
    nonisolated public static func expandFilenameTemplate(
        _ rawTemplate: String,
        title: String,
        frameNumber: Int,
        stock rawStock: String,
        dateString: String
    ) -> String {
        let trimmed = rawTemplate.trimmingCharacters(in: .whitespacesAndNewlines)
        let effective = trimmed.isEmpty ? defaultFilenameTemplate : trimmed
        let stock = rawStock.trimmingCharacters(in: .whitespacesAndNewlines)
        let stockValue = stock.isEmpty ? "Film" : stock
        let numValue = String(format: "%02d", max(1, frameNumber))

        var out = ""
        var idx = effective.startIndex
        while idx < effective.endIndex {
            if effective[idx] == "{",
               let close = effective[idx...].firstIndex(of: "}") {
                let token = effective[effective.index(after: idx)..<close].lowercased()
                switch token {
                case "name":
                    out += title
                    idx = effective.index(after: close)
                    continue
                case "n":
                    out += numValue
                    idx = effective.index(after: close)
                    continue
                case "stock":
                    out += stockValue
                    idx = effective.index(after: close)
                    continue
                case "date":
                    out += dateString
                    idx = effective.index(after: close)
                    continue
                default:
                    break
                }
            }
            out.append(effective[idx])
            idx = effective.index(after: idx)
        }
        let fallback = title.isEmpty ? "Frame_\(max(1, frameNumber))" : title
        return sanitizeFilenameComponent(out, fallback: fallback)
    }

    /// Expands the filename template for one frame (without extension).
    public func exportBaseName(for item: FilmItem) -> String {
        Self.expandFilenameTemplate(
            exportFilenameTemplate,
            title: item.title,
            frameNumber: frameNumber(of: item),
            stock: metaFilmStock,
            dateString: Self.exportDateFormatter.string(from: Date())
        )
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

    // MARK: - Single & batch export execution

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
        let rollAnalysis: RollAnalysis?
        let url: URL
        let metadata: [CFString: Any]?
    }

    private enum ExportOutcome: Sendable {
        case written(URL, UUID, Bool, SIMD3<Float>?, Bool, ChannelDensityStats?)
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
        let activeRoll: RollAnalysis? = (useRollAnalysis && rollAnalysis.frameCount >= 2) ? rollAnalysis : nil
        var prepared: [ExportJob?] = jobs.map { item, url in
            ExportJob(
                snapshot: item.exportSnapshot(),
                stats: activeStats(for: item),
                rollAnalysis: activeRoll,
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
            var anyDirtyRefined = false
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
                    case .written(let url, let itemID, let snapHasBase, let snapBase, let snapLinear, let refined):
                        written.append(url)
                        if let self, let refined,
                           let live = self.items.first(where: { $0.id == itemID }),
                           live.statsDirty,
                           live.recipe.hasCustomFilmBase == snapHasBase,
                           live.recipe.linearInput == snapLinear {
                            let baseMatches = !snapHasBase || (
                                snapBase != nil
                                    && live.recipe.customFilmBaseR == snapBase?.x
                                    && live.recipe.customFilmBaseG == snapBase?.y
                                    && live.recipe.customFilmBaseB == snapBase?.z
                            )
                            if baseMatches {
                                live.frameStats = refined
                                live.statsDirty = false
                                anyDirtyRefined = true
                            }
                        }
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
            if anyDirtyRefined {
                self.recomputeRollAnalysis(refreshUIOnChange: true)
            }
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
                        let r = job.snapshot.recipe
                        let snapBase: SIMD3<Float>? = r.hasCustomFilmBase
                            ? SIMD3<Float>(r.customFilmBaseR, r.customFilmBaseG, r.customFilmBaseB)
                            : nil
                        let refined = try MetalFilmProcessor.shared.exportProcessedImage(
                            item: job.snapshot,
                            activeStats: job.stats,
                            rollAnalysis: job.rollAnalysis,
                            destinationURL: job.url,
                            format: format,
                            jpegQuality: quality,
                            scaleFactor: scale,
                            extraProperties: job.metadata
                        )
                        return .written(job.url, job.snapshot.id, r.hasCustomFilmBase, snapBase, r.linearInput, refined)
                    } catch {
                        return .failed(job.url, error.localizedDescription)
                    }
                }
            }
        } onCancel: {
            flag.cancel()
        }
    }

    // MARK: - EXIF / IPTC / TIFF metadata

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
