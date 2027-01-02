import SwiftUI
import AppKit
import ImageIO

/// Handles Finder "Open With…" / Dock drops, confirms quitting mid-export, and flushes pending recipes on quit.
final class UnmaskAppDelegate: NSObject, NSApplicationDelegate {
    func application(_ application: NSApplication, open urls: [URL]) {
        FilmRollViewModel.shared.importURLs(urls)
        NSApplication.shared.activate(ignoringOtherApps: true)
        (NSApplication.shared.windows.first(where: { $0.canBecomeMain }) ?? NSApplication.shared.windows.first)?
            .makeKeyAndOrderFront(nil)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        true
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        let vm = FilmRollViewModel.shared
        guard vm.isExporting else { return .terminateNow }
        let alert = NSAlert()
        alert.messageText = "Export in Progress"
        alert.informativeText = "Unmask is currently exporting your converted images. Quitting now will cancel the remaining files."
        alert.alertStyle = .warning
        alert.addButton(withTitle: "Keep Exporting")
        alert.addButton(withTitle: "Quit Anyway")
        if alert.runModal() == .alertSecondButtonReturn {
            vm.cancelExport()
            return .terminateNow
        }
        return .terminateCancel
    }

    func applicationWillTerminate(_ notification: Notification) {
        FilmRollViewModel.shared.flushSidecars(synchronously: true)
    }
}

@main
public struct UnmaskApp: App {
    @NSApplicationDelegateAdaptor(UnmaskAppDelegate.self) private var appDelegate
    @StateObject private var viewModel = FilmRollViewModel.shared

    public init() {
        let args = CommandLine.arguments
        let runSelf = args.contains("--self-test")
        var goldenPath: String? = nil
        if let idx = args.firstIndex(of: "--golden-test"), idx + 1 < args.count {
            goldenPath = args[idx + 1]
        }
        if runSelf || goldenPath != nil {
            if runSelf {
                Self.runSelfTest(exitOnSuccess: goldenPath == nil)
            }
            if let goldenPath {
                Self.runGoldenTest(path: goldenPath)
            }
            exit(0)
        }
        NSApplication.shared.setActivationPolicy(.regular)
        if let iconURL = Bundle.main.url(forResource: "AppIcon", withExtension: "icns"),
           let iconImage = NSImage(contentsOf: iconURL) {
            NSApplication.shared.applicationIconImage = iconImage
        }
    }

    private static func extractU16Pixels(from cgImage: CGImage) -> [UInt16]? {
        guard let cfData = cgImage.dataProvider?.data else { return nil }
        let data = cfData as Data
        let expectedBytes = cgImage.width * cgImage.height * 4 * MemoryLayout<UInt16>.size
        guard data.count >= expectedBytes else { return nil }
        return data.withUnsafeBytes { raw in
            let ptr = raw.bindMemory(to: UInt16.self)
            return Array(ptr.prefix(cgImage.width * cgImage.height * 4))
        }
    }

    private static func runSelfTest(exitOnSuccess: Bool = true) {
        let w = 64
        let h = 48
        var pixels = Array<Float>(repeating: 0.5, count: w * h * 4)
        for y in 0..<h {
            for x in 0..<w {
                let i = y * w + x
                let grad = Float(x) / Float(max(w - 1, 1))
                pixels[i * 4 + 0] = 0.50 + 0.35 * grad
                pixels[i * 4 + 1] = 0.25 + 0.25 * grad
                pixels[i * 4 + 2] = 0.12 + 0.16 * grad
                pixels[i * 4 + 3] = 1.0
            }
        }
        let stats = RollAnalyzer.analyzeFrame(width: w, height: h, pixelsSRGBA: pixels, customBase: nil)
        let testItem = FilmItem(
            sourceURL: nil,
            title: "SelfTest",
            isSyntheticSample: true,
            fileFormatBadge: "TEST",
            dimensionsDescription: "64×48",
            fullWidth: w,
            fullHeight: h,
            fullPixelsRGBA: pixels,
            analysisWidth: w,
            analysisHeight: h,
            analysisPixelsRGBA: pixels,
            frameStats: stats,
            recipe: FilmEditRecipe()
        )

        // 1. Background-thread render of a snapshot (the path the app uses for every preview)
        let snapshot = testItem.renderSnapshot()
        final class ResultBox: @unchecked Sendable { var image: NSImage? }
        let box = ResultBox()
        let done = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .userInitiated).async {
            box.image = MetalFilmProcessor.shared.renderPreviewAndHistogram(for: snapshot, activeStats: stats).image
            done.signal()
        }
        done.wait()
        guard let img = box.image, img.size.width > 0 else {
            print("SELF-TEST FAILED: Metal preview render returned nil")
            exit(1)
        }
        guard testItem.hasFullPixels, !testItem.canReleaseFullPixels else {
            print("SELF-TEST FAILED: synthetic frame must keep its preview buffer")
            exit(1)
        }

        // 2. Verify Metal GPU vs forceCPU: true fallback parity across ALL 3 conversion modes (with rotation, flip & tonal adjustments)
        var maxDiff = 0
        for mode in ConversionModel.allCases {
            var parityRecipe = FilmEditRecipe()
            parityRecipe.conversionModel = mode
            parityRecipe.exposure = 12
            parityRecipe.contrast = 18
            parityRecipe.highlights = -20
            parityRecipe.shadows = 15
            parityRecipe.temperature = 10
            parityRecipe.tint = -6
            parityRecipe.rotationQuarterTurns = 1
            parityRecipe.flipHorizontal = true
            let parityUniforms = MetalFilmProcessor.shared.buildUniforms(recipe: parityRecipe, stats: stats)
            guard let gpuImg = MetalFilmProcessor.shared.renderBufferToCGImage(inputFloats: pixels, srcWidth: w, srcHeight: h, uniforms: parityUniforms, forceCPU: false),
                  let cpuImg = MetalFilmProcessor.shared.renderBufferToCGImage(inputFloats: pixels, srcWidth: w, srcHeight: h, uniforms: parityUniforms, forceCPU: true),
                  gpuImg.width == cpuImg.width, gpuImg.height == cpuImg.height,
                  let gpuU16 = extractU16Pixels(from: gpuImg),
                  let cpuU16 = extractU16Pixels(from: cpuImg) else {
                print("SELF-TEST FAILED: GPU vs CPU fallback render failed for \(mode.displayName)")
                exit(1)
            }
            var modeMaxDiff = 0
            for i in 0..<gpuU16.count {
                let d = abs(Int(gpuU16[i]) - Int(cpuU16[i]))
                if d > modeMaxDiff { modeMaxDiff = d }
            }
            if modeMaxDiff > maxDiff { maxDiff = modeMaxDiff }
            guard modeMaxDiff <= 1 else {
                print("SELF-TEST FAILED: Metal GPU vs CPU fallback max 16-bit delta \(modeMaxDiff) > 1 for \(mode.displayName)")
                exit(1)
            }
        }

        // 3. Verify eyedropper coordinate mapping + Pick Base rejection guards
        let mapped = FilmRollViewModel.sourceCoordinates(u: 0.25, v: 0.10, recipe: {
            var r = FilmEditRecipe(); r.rotationQuarterTurns = 1; return r
        }())
        guard abs(mapped.u - 0.10) < 1e-9, abs(mapped.v - 0.75) < 1e-9 else {
            print("SELF-TEST FAILED: eyedropper coordinate mapping (rot 90)")
            exit(1)
        }
        let mappedFlipped = FilmRollViewModel.sourceCoordinates(u: 0.25, v: 0.10, recipe: {
            var r = FilmEditRecipe(); r.rotationQuarterTurns = 1; r.flipHorizontal = true; return r
        }())
        guard abs(mappedFlipped.u - 0.10) < 1e-9, abs(mappedFlipped.v - 0.25) < 1e-9 else {
            print("SELF-TEST FAILED: eyedropper coordinate mapping (rot 90 + flip)")
            exit(1)
        }
        guard FilmRollViewModel.validateFilmBaseSample(SIMD3<Float>(0.005, 0.004, 0.003)) != nil else {
            print("SELF-TEST FAILED: Pick Base must reject dead-black film holder")
            exit(1)
        }
        guard FilmRollViewModel.validateFilmBaseSample(SIMD3<Float>(0.98, 0.97, 0.96)) != nil else {
            print("SELF-TEST FAILED: Pick Base must reject pure white sprocket backlight")
            exit(1)
        }
        guard FilmRollViewModel.validateFilmBaseSample(SIMD3<Float>(0.78, 0.36, 0.11)) == nil,
              FilmRollViewModel.validateFilmBaseSample(SIMD3<Float>(0.98, 0.55, 0.20)) == nil else {
            print("SELF-TEST FAILED: Pick Base rejected a valid film rebate sample")
            exit(1)
        }

        // Verify 9x9 median patch sampling (robust against outlier) & 1-Click Neutral White Balance solver
        var patchPixels = Array<Float>(repeating: 0.4, count: 16 * 16 * 4)
        for i in 0..<(16 * 16) {
            patchPixels[i * 4 + 0] = 0.65
            patchPixels[i * 4 + 1] = 0.35
            patchPixels[i * 4 + 2] = 0.18
            patchPixels[i * 4 + 3] = 1.0
        }
        // Inject single white dust outlier at center
        patchPixels[(8 * 16 + 8) * 4 + 0] = 1.0
        patchPixels[(8 * 16 + 8) * 4 + 1] = 1.0
        patchPixels[(8 * 16 + 8) * 4 + 2] = 1.0
        guard let patchMed = RollAnalyzer.sampleSourcePatchMedian(width: 16, height: 16, pixelsSRGBA: patchPixels, normalizedU: 0.5, normalizedV: 0.5, radius: 4),
              abs(patchMed.x - RollAnalyzer.srgbToLin(0.65)) < 1e-5,
              abs(patchMed.y - RollAnalyzer.srgbToLin(0.35)) < 1e-5,
              abs(patchMed.z - RollAnalyzer.srgbToLin(0.18)) < 1e-5 else {
            print("SELF-TEST FAILED: sampleSourcePatchMedian failed outlier rejection")
            exit(1)
        }

        // Cyan-cast negative sample (bright R / dark B -> cyan positive) should neutralize cleanly
        let cyanSampleLin = SIMD3<Float>(0.42, 0.14, 0.032)
        let wbSol = MetalFilmProcessor.shared.solveNeutralWhiteBalance(
            sampleRgbLin: cyanSampleLin,
            stats: stats,
            recipe: FilmEditRecipe()
        )
        let beforeChroma = max(abs(wbSol.beforeRgb.x - wbSol.beforeRgb.y), abs(wbSol.beforeRgb.z - wbSol.beforeRgb.y))
        let afterChroma = max(abs(wbSol.afterRgb.x - wbSol.afterRgb.y), abs(wbSol.afterRgb.z - wbSol.afterRgb.y))
        guard wbSol.ok, beforeChroma > 0.05, afterChroma < 0.015 else {
            print("SELF-TEST FAILED: solveNeutralWhiteBalance failed to neutralize cyan cast (ok=\(wbSol.ok), before=\(beforeChroma), after=\(afterChroma))")
            exit(1)
        }
        let darkWB = MetalFilmProcessor.shared.solveNeutralWhiteBalance(
            sampleRgbLin: SIMD3<Float>(0.98, 0.90, 0.85),
            stats: stats,
            recipe: FilmEditRecipe()
        )
        guard !darkWB.ok, darkWB.reason == .tooDark else {
            print("SELF-TEST FAILED: solveNeutralWhiteBalance must reject too-dark output")
            exit(1)
        }
        let brightWB = MetalFilmProcessor.shared.solveNeutralWhiteBalance(
            sampleRgbLin: SIMD3<Float>(0.01, 0.004, 0.001),
            stats: stats,
            recipe: FilmEditRecipe()
        )
        guard !brightWB.ok, brightWB.reason == .tooBright else {
            print("SELF-TEST FAILED: solveNeutralWhiteBalance must reject too-bright output")
            exit(1)
        }
        var bwCheckRecipe = FilmEditRecipe()
        bwCheckRecipe.conversionModel = .blackAndWhite
        let bwWB = MetalFilmProcessor.shared.solveNeutralWhiteBalance(
            sampleRgbLin: cyanSampleLin,
            stats: stats,
            recipe: bwCheckRecipe
        )
        guard !bwWB.ok, bwWB.reason == .bwMode else {
            print("SELF-TEST FAILED: solveNeutralWhiteBalance must reject B&W mode")
            exit(1)
        }

        // 4. Verify Match Reference Positive Codable round-trip, legacy decode defaults, and buildUniforms priority
        var fittedRecipe = FilmEditRecipe()
        fittedRecipe.hasFittedReference = true
        fittedRecipe.fittedExpR = 3.12
        fittedRecipe.fittedExpG = 2.05
        fittedRecipe.fittedExpB = 1.48
        fittedRecipe.fittedLevelR = 0.041
        fittedRecipe.fittedLevelG = 0.019
        fittedRecipe.fittedLevelB = 0.022
        guard !fittedRecipe.isEffectivelyDefault,
              let encodedFitted = try? JSONEncoder().encode(fittedRecipe),
              let decodedFitted = try? JSONDecoder().decode(FilmEditRecipe.self, from: encodedFitted),
              decodedFitted.hasFittedReference,
              decodedFitted.isEffectivelyEqual(to: fittedRecipe) else {
            print("SELF-TEST FAILED: Match Reference Positive Codable round-trip failed")
            exit(1)
        }
        let legacyJSON = Data("{\"exposure\": 12.5, \"isConverted\": true}".utf8)
        guard let decodedLegacy = try? JSONDecoder().decode(FilmEditRecipe.self, from: legacyJSON),
              !decodedLegacy.hasFittedReference,
              abs(decodedLegacy.fittedExpR - 3.85) < 1e-5,
              abs(decodedLegacy.exposure - 12.5) < 1e-5 else {
            print("SELF-TEST FAILED: Legacy recipe Codable decode failed")
            exit(1)
        }
        let softModelJSON = Data("{\"conversionModel\": \"Soft Power-Law\"}".utf8)
        let legacySoftModelJSON = Data("{\"conversionModel\": \"Legacy Power-Law\"}".utf8)
        let unknownModelJSON = Data("{\"conversionModel\": \"Unknown Mode\"}".utf8)
        guard let decSoft = try? JSONDecoder().decode(FilmEditRecipe.self, from: softModelJSON),
              decSoft.conversionModel == .softPowerLaw,
              let decLegacySoft = try? JSONDecoder().decode(FilmEditRecipe.self, from: legacySoftModelJSON),
              decLegacySoft.conversionModel == .softPowerLaw,
              let decUnknown = try? JSONDecoder().decode(FilmEditRecipe.self, from: unknownModelJSON),
              decUnknown.conversionModel == .calibratedC41 else {
            print("SELF-TEST FAILED: ConversionModel Codable decode check failed")
            exit(1)
        }
        let fittedUniforms = MetalFilmProcessor.shared.buildUniforms(recipe: decodedFitted, stats: stats)
        guard fittedUniforms.fittedExps.w > 0.5,
              abs(fittedUniforms.fittedExps.x - 3.12) < 1e-4,
              abs(fittedUniforms.fittedLevels.z - 0.022) < 1e-5 else {
            print("SELF-TEST FAILED: buildUniforms did not apply recipe fitted reference")
            exit(1)
        }

        // 5. Verify tinted silver B&W mode, TIFF dimension limits, and white-border histogram exclusion
        var bwRecipe = FilmEditRecipe()
        bwRecipe.conversionModel = .blackAndWhite
        var tintedStats = stats
        tintedStats.baseR = 0.57
        tintedStats.baseG = 0.42
        tintedStats.baseB = 0.38
        let tintedUniforms = MetalFilmProcessor.shared.buildUniforms(recipe: bwRecipe, stats: tintedStats)
        guard tintedUniforms.flags.z > 0.5 else {
            print("SELF-TEST FAILED: Tinted silver B&W in B&W mode must enable equal 1.50 exponents")
            exit(1)
        }
        guard RAWDecoder.areDimensionsWithinLimits(width: 6016, height: 4016),
              !RAWDecoder.areDimensionsWithinLimits(width: 32769, height: 100),
              !RAWDecoder.areDimensionsWithinLimits(width: 12000, height: 12000) else {
            print("SELF-TEST FAILED: RAWDecoder dimension/pixel guard check failed")
            exit(1)
        }

        // White outer 17% border + mid-grey interior must NOT produce a bin-63 spike;
        // interior white highlights in the central 64% MUST still register in bin 63.
        let bwW = 160, bwH = 120
        var borderBytes = Array<UInt8>(repeating: 255, count: bwW * bwH * 4)
        for y in 20..<100 {
            for x in 27..<133 {
                let idx = (y * bwW + x) * 4
                borderBytes[idx] = 128; borderBytes[idx + 1] = 128; borderBytes[idx + 2] = 128; borderBytes[idx + 3] = 255
            }
        }
        let srgbSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let borderCG: CGImage? = borderBytes.withUnsafeMutableBytes { rawBuf in
            guard let base = rawBuf.baseAddress,
                  let ctx = CGContext(
                      data: base,
                      width: bwW,
                      height: bwH,
                      bitsPerComponent: 8,
                      bytesPerRow: bwW * 4,
                      space: srgbSpace,
                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                  ) else {
                return nil
            }
            return ctx.makeImage()
        }
        if let borderCG {
            let borderHist = MetalFilmProcessor.shared.computeHistogram(from: borderCG)
            guard borderHist.lumaBins[63] == 0 else {
                print("SELF-TEST FAILED: Histogram failed to exclude white outer film-holder border (bin63=\(borderHist.lumaBins[63]))")
                exit(1)
            }
        }
        for y in 50..<70 {
            for x in 70..<90 {
                let idx = (y * bwW + x) * 4
                borderBytes[idx] = 255; borderBytes[idx + 1] = 255; borderBytes[idx + 2] = 255; borderBytes[idx + 3] = 255
            }
        }
        let highlightCG: CGImage? = borderBytes.withUnsafeMutableBytes { rawBuf in
            guard let base = rawBuf.baseAddress,
                  let ctx = CGContext(
                      data: base,
                      width: bwW,
                      height: bwH,
                      bitsPerComponent: 8,
                      bytesPerRow: bwW * 4,
                      space: srgbSpace,
                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                  ) else {
                return nil
            }
            return ctx.makeImage()
        }
        if let highlightCG {
            let highlightHist = MetalFilmProcessor.shared.computeHistogram(from: highlightCG)
            guard highlightHist.lumaBins[63] > 0.01 else {
                print("SELF-TEST FAILED: Histogram dropped interior highlights (bin63=\(highlightHist.lumaBins[63]))")
                exit(1)
            }
        }

        // Verify EXIF metadata formatting (printable ASCII UserComment + rich UTF-8 description, Make/Model split, ISO 65535 cap & "400/27°" parse)
        let metaWithNotes = FilmRollViewModel.buildExportMetadata(
            title: "DSC_0001",
            stock: "Kodak Portra 400",
            iso: "100000",
            camera: "Nikon FM2",
            lens: "50mm f/1.4",
            notes: "Pushed +1 stop at café"
        )
        let tiff1 = metaWithNotes[kCGImagePropertyTIFFDictionary] as? [CFString: Any]
        let exif1 = metaWithNotes[kCGImagePropertyExifDictionary] as? [CFString: Any]
        guard (tiff1?[kCGImagePropertyTIFFMake] as? String) == "Nikon",
              (tiff1?[kCGImagePropertyTIFFModel] as? String) == "FM2",
              (tiff1?[kCGImagePropertyTIFFImageDescription] as? String)?.contains("café") == true,
              (exif1?[kCGImagePropertyExifISOSpeedRatings] as? [Int]) == [65535],
              (exif1?[kCGImagePropertyExifUserComment] as? String) == "Pushed +1 stop at cafe" else {
            print("SELF-TEST FAILED: exportMetadata check with notes failed")
            exit(1)
        }
        let metaFallback = FilmRollViewModel.buildExportMetadata(
            title: "DSC_0002",
            stock: "Ilford HP5",
            iso: "400/27°",
            camera: "Leica",
            lens: "",
            notes: ""
        )
        let tiff2 = metaFallback[kCGImagePropertyTIFFDictionary] as? [CFString: Any]
        let exif2 = metaFallback[kCGImagePropertyExifDictionary] as? [CFString: Any]
        guard tiff2?[kCGImagePropertyTIFFMake] == nil,
              (tiff2?[kCGImagePropertyTIFFModel] as? String) == "Leica",
              (exif2?[kCGImagePropertyExifISOSpeedRatings] as? [Int]) == [400],
              (exif2?[kCGImagePropertyExifUserComment] as? String) == "Ilford HP5 - ISO 400 - Leica" else {
            print("SELF-TEST FAILED: exportMetadata fallback check failed")
            exit(1)
        }

        // Verify flip+rotate turn math (R o F = F o R^-1) & cross-orientation crop transform
        guard FilmRollViewModel.rotatedQuarterTurns(currentTurns: 0, flipHorizontal: false, deltaClockwise: 1) == 1,
              FilmRollViewModel.rotatedQuarterTurns(currentTurns: 0, flipHorizontal: true, deltaClockwise: 1) == 3,
              FilmRollViewModel.rotatedQuarterTurns(currentTurns: 0, flipHorizontal: true, deltaClockwise: 3) == 1 else {
            print("SELF-TEST FAILED: rotatedQuarterTurns flip+rotate check failed")
            exit(1)
        }
        if let transformedCrop = CropRect(x: 0.0, y: 0.0, w: 1.0, h: 0.25).transformed(fromTurns: 0, fromFlip: false, toTurns: 1, toFlip: false) {
            guard transformedCrop.isEffectivelyEqual(to: CropRect(x: 0.75, y: 0.0, w: 0.25, h: 1.0)) else {
                print("SELF-TEST FAILED: CropRect.transformed orientation check failed")
                exit(1)
            }
        } else {
            print("SELF-TEST FAILED: CropRect.transformed returned nil")
            exit(1)
        }

        // 6. Verify CropRect Codable round-trip, geometry transforms, cropped Metal GPU vs CPU parity, and cropped export
        let sampleCrop = CropRect(x: 0.125, y: 0.25, w: 0.5, h: 0.5)
        guard CropRect(x: 0.0, y: 0.0, w: 1.0, h: 1.0).normalized() == nil,
              let clampedCrop = CropRect(x: -0.2, y: 0.98, w: 0.01, h: 0.5).normalized(),
              clampedCrop.x == 0.0, clampedCrop.w >= 0.05, clampedCrop.y <= 0.95, clampedCrop.y + clampedCrop.h <= 1.0 + 1e-9 else {
            print("SELF-TEST FAILED: CropRect.normalized() bounds check failed")
            exit(1)
        }
        var croppedRecipe = FilmEditRecipe()
        croppedRecipe.crop = sampleCrop
        croppedRecipe.exposure = 10
        guard !croppedRecipe.isEffectivelyDefault,
              let encCrop = try? JSONEncoder().encode(croppedRecipe),
              let decCrop = try? JSONDecoder().decode(FilmEditRecipe.self, from: encCrop),
              let decRect = decCrop.crop,
              decRect.isEffectivelyEqual(to: sampleCrop),
              decCrop.isEffectivelyEqual(to: croppedRecipe) else {
            print("SELF-TEST FAILED: CropRect Codable round-trip failed")
            exit(1)
        }
        var resetCropRecipe = decCrop
        resetCropRecipe.resetAdjustments()
        guard resetCropRecipe.crop?.isEffectivelyEqual(to: sampleCrop) == true,
              resetCropRecipe.exposure == 0.0 else {
            print("SELF-TEST FAILED: resetAdjustments() must preserve crop")
            exit(1)
        }
        let cropCoord = FilmRollViewModel.sourceCoordinates(u: 0.5, v: 0.5, recipe: croppedRecipe)
        guard abs(cropCoord.u - 0.375) < 1e-9, abs(cropCoord.v - 0.50) < 1e-9 else {
            print("SELF-TEST FAILED: cropped sourceCoordinates mapping failed")
            exit(1)
        }
        let cropUniforms = MetalFilmProcessor.shared.buildUniforms(recipe: croppedRecipe, stats: stats)
        guard let cropGPU = MetalFilmProcessor.shared.renderBufferToCGImage(inputFloats: pixels, srcWidth: w, srcHeight: h, uniforms: cropUniforms, forceCPU: false),
              let cropCPU = MetalFilmProcessor.shared.renderBufferToCGImage(inputFloats: pixels, srcWidth: w, srcHeight: h, uniforms: cropUniforms, forceCPU: true),
              cropGPU.width == 32, cropGPU.height == 24,
              cropCPU.width == 32, cropCPU.height == 24,
              let cropGpuU16 = extractU16Pixels(from: cropGPU),
              let cropCpuU16 = extractU16Pixels(from: cropCPU) else {
            print("SELF-TEST FAILED: cropped GPU/CPU render dimensions mismatch")
            exit(1)
        }
        var cropMaxDiff = 0
        for i in 0..<cropGpuU16.count {
            let d = abs(Int(cropGpuU16[i]) - Int(cropCpuU16[i]))
            if d > cropMaxDiff { cropMaxDiff = d }
        }
        guard cropMaxDiff <= 1 else {
            print("SELF-TEST FAILED: cropped Metal GPU vs CPU fallback max 16-bit delta \(cropMaxDiff) > 1")
            exit(1)
        }
        let uncroppedUniforms = MetalFilmProcessor.shared.buildUniforms(recipe: croppedRecipe, stats: stats, ignoreCrop: true)
        guard let uncroppedCG = MetalFilmProcessor.shared.renderBufferToCGImage(inputFloats: pixels, srcWidth: w, srcHeight: h, uniforms: uncroppedUniforms, forceCPU: false),
              uncroppedCG.width == w, uncroppedCG.height == h else {
            print("SELF-TEST FAILED: ignoreCrop preview render did not preserve full dimensions")
            exit(1)
        }
        guard FilmRollViewModel.formatFileSize(Double(6016 * 4016) * 6.0 + 4096.0, approximate: false) == "145.0 MB" else {
            print("SELF-TEST FAILED: TIFF16 file size formatting check failed")
            exit(1)
        }

        // Verify orientation-aware crop aspect ratios (landscape vs portrait, including 120 4:3 and 6:7)
        guard FilmRollViewModel.resolvedAspectRatio(.free, displayWidth: 6000, displayHeight: 4000) == nil,
              abs((FilmRollViewModel.resolvedAspectRatio(.threeTwo, displayWidth: 6000, displayHeight: 4000) ?? 0) - 1.5) < 1e-9,
              abs((FilmRollViewModel.resolvedAspectRatio(.threeTwo, displayWidth: 4000, displayHeight: 6000) ?? 0) - (2.0 / 3.0)) < 1e-9,
              abs((FilmRollViewModel.resolvedAspectRatio(.fourThree, displayWidth: 6000, displayHeight: 4000) ?? 0) - (4.0 / 3.0)) < 1e-9,
              abs((FilmRollViewModel.resolvedAspectRatio(.fourThree, displayWidth: 4000, displayHeight: 6000) ?? 0) - 0.75) < 1e-9,
              abs((FilmRollViewModel.resolvedAspectRatio(.sixSeven, displayWidth: 6000, displayHeight: 4000) ?? 0) - (7.0 / 6.0)) < 1e-9,
              abs((FilmRollViewModel.resolvedAspectRatio(.sixSeven, displayWidth: 4000, displayHeight: 6000) ?? 0) - (6.0 / 7.0)) < 1e-9,
              abs((FilmRollViewModel.resolvedAspectRatio(.oneOne, displayWidth: 4000, displayHeight: 6000) ?? 0) - 1.0) < 1e-9,
              abs((FilmRollViewModel.resolvedAspectRatio(.fourFive, displayWidth: 6000, displayHeight: 4000) ?? 0) - 1.25) < 1e-9,
              abs((FilmRollViewModel.resolvedAspectRatio(.fourFive, displayWidth: 4000, displayHeight: 6000) ?? 0) - 0.8) < 1e-9 else {
            print("SELF-TEST FAILED: orientation-aware CropAspect ratio check failed")
            exit(1)
        }

        // Verify exportSnapshot and exportProcessedImage always force isConverted = true (never silently export orange negative)
        var negRecipe = croppedRecipe
        negRecipe.isConverted = false
        let negItem = testItem.renderSnapshot(recipe: negRecipe)
        guard negItem.exportSnapshot().recipe.isConverted == true else {
            print("SELF-TEST FAILED: exportSnapshot() did not force isConverted = true")
            exit(1)
        }

        // Verify Fine Tilt Straightening (+3.7 and -7.2 deg) GPU vs CPU parity (<= 1/65535), zero black corners, and 0 deg identity
        let scalePos = MetalFilmProcessor.computeStraightenInscribeScale(dispW: w, dispH: h, straightenDegrees: 3.7)
        let scaleNeg = MetalFilmProcessor.computeStraightenInscribeScale(dispW: w, dispH: h, straightenDegrees: -3.7)
        guard abs(scalePos - scaleNeg) < 1e-12,
              scalePos > 1.05,
              MetalFilmProcessor.computeStraightenInscribeScale(dispW: w, dispH: h, straightenDegrees: 0.0) == 1.0 else {
            print("SELF-TEST FAILED: computeStraightenInscribeScale symmetry/identity check failed")
            exit(1)
        }
        var straightenZeroRecipe = FilmEditRecipe()
        straightenZeroRecipe.straightenDegrees = 0.0
        let uZero = MetalFilmProcessor.shared.buildUniforms(recipe: straightenZeroRecipe, stats: stats)
        let uBase = MetalFilmProcessor.shared.buildUniforms(recipe: FilmEditRecipe(), stats: stats)
        guard let cgZero = MetalFilmProcessor.shared.renderBufferToCGImage(inputFloats: pixels, srcWidth: w, srcHeight: h, uniforms: uZero, forceCPU: false),
              let cgBase = MetalFilmProcessor.shared.renderBufferToCGImage(inputFloats: pixels, srcWidth: w, srcHeight: h, uniforms: uBase, forceCPU: false),
              let pxZero = extractU16Pixels(from: cgZero),
              let pxBase = extractU16Pixels(from: cgBase),
              pxZero == pxBase else {
            print("SELF-TEST FAILED: straightenDegrees=0.0 is not bit-identical to default")
            exit(1)
        }
        var maxStraightenDiff = 0
        for deg in [3.7, -7.2] {
            var sRecipe = FilmEditRecipe()
            sRecipe.straightenDegrees = deg
            sRecipe.rotationQuarterTurns = 1
            sRecipe.flipHorizontal = true
            let sUniforms = MetalFilmProcessor.shared.buildUniforms(recipe: sRecipe, stats: stats)
            guard let sGPU = MetalFilmProcessor.shared.renderBufferToCGImage(inputFloats: pixels, srcWidth: w, srcHeight: h, uniforms: sUniforms, forceCPU: false),
                  let sCPU = MetalFilmProcessor.shared.renderBufferToCGImage(inputFloats: pixels, srcWidth: w, srcHeight: h, uniforms: sUniforms, forceCPU: true),
                  sGPU.width == h, sGPU.height == w,
                  let gU16 = extractU16Pixels(from: sGPU),
                  let cU16 = extractU16Pixels(from: sCPU) else {
                print("SELF-TEST FAILED: straighten \(deg) render failed")
                exit(1)
            }
            for i in 0..<gU16.count {
                let d = abs(Int(gU16[i]) - Int(cU16[i]))
                if d > maxStraightenDiff { maxStraightenDiff = d }
            }
            // Verify all 4 corners remain non-black (auto-inscribed scale prevents black corner triangles)
            let cornerCoords = [(0, 0), (sGPU.width - 1, 0), (0, sGPU.height - 1), (sGPU.width - 1, sGPU.height - 1)]
            for (cx, cy) in cornerCoords {
                let idx = (cy * sGPU.width + cx) * 4
                let luma = Int(gU16[idx]) + Int(gU16[idx + 1]) + Int(gU16[idx + 2])
                guard luma > 1000 else {
                    print("SELF-TEST FAILED: straighten \(deg) produced black corner at (\(cx),\(cy))")
                    exit(1)
                }
            }
            // Verify displayUVToSourceUV stays bounded and center maps cleanly to center
            let centerMapped = FilmRollViewModel.displayUVToSourceUV(u: 0.5, v: 0.5, srcWidth: w, srcHeight: h, recipe: sRecipe)
            guard abs(centerMapped.u - 0.5) < 1e-9, abs(centerMapped.v - 0.5) < 1e-9 else {
                print("SELF-TEST FAILED: displayUVToSourceUV center check failed for straighten \(deg)")
                exit(1)
            }
        }
        guard maxStraightenDiff <= 1 else {
            print("SELF-TEST FAILED: straighten GPU vs CPU max delta \(maxStraightenDiff) > 1")
            exit(1)
        }

        // Verify flipHorizontal + straighten mirror parity: Flip(Straighten(+5.0)) == Straighten(-5.0)(Flip)
        var sPos = FilmEditRecipe()
        sPos.straightenDegrees = 5.0
        var sFlipNeg = FilmEditRecipe()
        sFlipNeg.flipHorizontal = true
        sFlipNeg.straightenDegrees = -5.0
        let uPos = MetalFilmProcessor.shared.buildUniforms(recipe: sPos, stats: stats)
        let uFlipNeg = MetalFilmProcessor.shared.buildUniforms(recipe: sFlipNeg, stats: stats)
        guard let cgPos = MetalFilmProcessor.shared.renderBufferToCGImage(inputFloats: pixels, srcWidth: w, srcHeight: h, uniforms: uPos, forceCPU: false),
              let cgFlipNeg = MetalFilmProcessor.shared.renderBufferToCGImage(inputFloats: pixels, srcWidth: w, srcHeight: h, uniforms: uFlipNeg, forceCPU: false),
              let pxPos = extractU16Pixels(from: cgPos),
              let pxFlipNeg = extractU16Pixels(from: cgFlipNeg) else {
            print("SELF-TEST FAILED: flip+straighten mirror parity render failed")
            exit(1)
        }
        var maxMirrorDiff = 0
        for y in 0..<h {
            for x in 0..<w {
                let a = (y * w + x) * 4
                let b = (y * w + (w - 1 - x)) * 4
                for c in 0..<3 {
                    let d = abs(Int(pxPos[a + c]) - Int(pxFlipNeg[b + c]))
                    if d > maxMirrorDiff { maxMirrorDiff = d }
                }
            }
        }
        guard maxMirrorDiff <= 1 else {
            print("SELF-TEST FAILED: flip+straighten mirror delta \(maxMirrorDiff) > 1")
            exit(1)
        }

        // Verify RAWDecoder.isLinearICCProfile against Apple linearSRGB, sRGB, LittleCMS 2-entry [0, 65535] curv, and garbage bytes
        if let linSpace = CGColorSpace(name: CGColorSpace.linearSRGB),
           let linICC = linSpace.copyICCData() as Data? {
            guard RAWDecoder.isLinearICCProfile(linICC) else {
                print("SELF-TEST FAILED: isLinearICCProfile did not detect Apple linearSRGB ICC")
                exit(1)
            }
        }
        if let srgbSpace = CGColorSpace(name: CGColorSpace.sRGB),
           let srgbICC = srgbSpace.copyICCData() as Data? {
            guard !RAWDecoder.isLinearICCProfile(srgbICC) else {
                print("SELF-TEST FAILED: isLinearICCProfile falsely flagged standard sRGB ICC as linear")
                exit(1)
            }
        }
        // Synthesize minimal ICC with 2-entry identity kTRC curv [0, 65535]
        var twoEntryICC = Data(repeating: 0, count: 160)
        twoEntryICC[131] = 1 // tagCount = 1
        twoEntryICC.replaceSubrange(132..<136, with: Data("kTRC".utf8))
        twoEntryICC[139] = 144 // offset = 144
        twoEntryICC[143] = 16  // size = 16
        twoEntryICC.replaceSubrange(144..<148, with: Data("curv".utf8))
        twoEntryICC[155] = 2   // count = 2
        twoEntryICC[156] = 0; twoEntryICC[157] = 0
        twoEntryICC[158] = 0xFF; twoEntryICC[159] = 0xFF
        guard RAWDecoder.isLinearICCProfile(twoEntryICC),
              !RAWDecoder.isLinearICCProfile(Data([1, 2, 3, 4])) else {
            print("SELF-TEST FAILED: isLinearICCProfile 2-entry curv / garbage check failed")
            exit(1)
        }

        // Verify Linear (gamma 1.0) scanner TIFF input: distinct stats, Codable round-trip, and GPU vs CPU parity (<= 1/65535)
        let statsLinear = RollAnalyzer.analyzeFrame(width: w, height: h, pixelsSRGBA: pixels, customBase: nil, linearInput: true)
        guard abs(statsLinear.medianG - stats.medianG) > 0.05 else {
            print("SELF-TEST FAILED: linearInput=true analyzeFrame stats did not differ from sRGB stats")
            exit(1)
        }
        var linRecipe = FilmEditRecipe()
        linRecipe.linearInput = true
        linRecipe.straightenDegrees = -4.2
        guard let encLin = try? JSONEncoder().encode(linRecipe),
              let decLin = try? JSONDecoder().decode(FilmEditRecipe.self, from: encLin),
              decLin.linearInput == true,
              abs(decLin.straightenDegrees - (-4.2)) < 1e-9 else {
            print("SELF-TEST FAILED: linearInput/straightenDegrees Codable round-trip failed")
            exit(1)
        }
        let uLin = MetalFilmProcessor.shared.buildUniforms(recipe: linRecipe, stats: statsLinear)
        guard let linGPU = MetalFilmProcessor.shared.renderBufferToCGImage(inputFloats: pixels, srcWidth: w, srcHeight: h, uniforms: uLin, forceCPU: false),
              let linCPU = MetalFilmProcessor.shared.renderBufferToCGImage(inputFloats: pixels, srcWidth: w, srcHeight: h, uniforms: uLin, forceCPU: true),
              let linGU16 = extractU16Pixels(from: linGPU),
              let linCU16 = extractU16Pixels(from: linCPU) else {
            print("SELF-TEST FAILED: linearInput GPU/CPU render failed")
            exit(1)
        }
        var maxLinearDiff = 0
        for i in 0..<linGU16.count {
            let d = abs(Int(linGU16[i]) - Int(linCU16[i]))
            if d > maxLinearDiff { maxLinearDiff = d }
        }
        guard maxLinearDiff <= 1 else {
            print("SELF-TEST FAILED: linearInput GPU vs CPU max delta \(maxLinearDiff) > 1")
            exit(1)
        }

        // Verify .webp and .heif native extension support, case-insensitive template tokens, and linearInput reference fit
        guard RAWDecoder.supportedAllExtensions.contains("webp"),
              RAWDecoder.supportedAllExtensions.contains("heif"),
              !RAWDecoder.supportedRAWExtensions.contains("webp"),
              !RAWDecoder.supportedRAWExtensions.contains("heif") else {
            print("SELF-TEST FAILED: .webp / .heif missing from supportedAllExtensions")
            exit(1)
        }
        let expandedName = FilmRollViewModel.expandFilenameTemplate(
            "{N}_{NAME}_{Stock}_{DATE}",
            title: "Scan_{date}",
            frameNumber: 7,
            stock: "Portra 400",
            dateString: "2027-01-02"
        )
        guard expandedName == "07_Scan_{date}_Portra 400_2027-01-02" else {
            print("SELF-TEST FAILED: case-insensitive filename template expansion mismatch: \(expandedName)")
            exit(1)
        }
        let linPixels: [Float] = pixels.enumerated().map { idx, v in
            (idx % 4 == 3) ? 1.0 : RollAnalyzer.srgbToLin(v)
        }
        let fitBase = SIMD3<Float>(stats.baseR, stats.baseG, stats.baseB)
        let fitSrgb = RollAnalyzer.fitExponentsFromReference(
            negWidth: w, negHeight: h, negPixelsSRGBA: pixels,
            refWidth: w, refHeight: h, refPixelsSRGBA: pixels,
            base: fitBase, linearInput: false
        )
        let fitLin = RollAnalyzer.fitExponentsFromReference(
            negWidth: w, negHeight: h, negPixelsSRGBA: linPixels,
            refWidth: w, refHeight: h, refPixelsSRGBA: pixels,
            base: fitBase, linearInput: true
        )
        let dExp = fitSrgb.exponents - fitLin.exponents
        let dLvl = fitSrgb.levels - fitLin.levels
        guard max(abs(dExp.x), max(abs(dExp.y), abs(dExp.z))) < 1e-4,
              max(abs(dLvl.x), max(abs(dLvl.y), abs(dLvl.z))) < 1e-5 else {
            print("SELF-TEST FAILED: fitExponentsFromReference linearInput parity mismatch")
            exit(1)
        }

        // Verify About panel attributed credits contain all 4 clickable URLs
        let credits = Self.buildAboutCredits()
        var foundLinks = Set<String>()
        credits.enumerateAttribute(.link, in: NSRange(location: 0, length: credits.length)) { val, _, _ in
            if let url = val as? URL { foundLinks.insert(url.absoluteString) }
        }
        let expectedLinks: Set<String> = [
            "https://unmaskfilm.com",
            "https://paymon.co.uk",
            "https://github.com/NomYap/unmask",
            "https://buymeacoffee.com/paymon"
        ]
        guard foundLinks == expectedLinks else {
            print("SELF-TEST FAILED: About panel credits links mismatch: \(foundLinks)")
            exit(1)
        }

        // 7. Verify Roll Analysis + cropped JPEG, 8-bit PNG, and 16-bit TIFF export (with guaranteed /tmp cleanup)
        let roll = RollAnalyzer.analyzeRoll(stats: [stats, stats])
        let applied = RollAnalyzer.applyRoll(roll, to: stats)
        guard roll.frameCount == 2, applied.rollBalanced else {
            print("SELF-TEST FAILED: RollAnalyzer roll analysis check failed")
            exit(1)
        }

        let croppedItem = testItem.renderSnapshot(recipe: croppedRecipe)
        let testExportURL = URL(fileURLWithPath: "/tmp/unmask_selftest_output.tiff")
        let testJPEGURL = URL(fileURLWithPath: "/tmp/unmask_selftest_output.jpg")
        let testPNGURL = URL(fileURLWithPath: "/tmp/unmask_selftest_output.png")
        let testNegGuardURL = URL(fileURLWithPath: "/tmp/unmask_selftest_output_negguard.png")
        let cleanupExports = {
            try? FileManager.default.removeItem(at: testExportURL)
            try? FileManager.default.removeItem(at: testJPEGURL)
            try? FileManager.default.removeItem(at: testPNGURL)
            try? FileManager.default.removeItem(at: testNegGuardURL)
        }
        defer { cleanupExports() }
        do {
            let extraProps = FilmRollViewModel.buildExportMetadata(
                title: "SelfTest",
                stock: "Ilford HP5",
                iso: "400/27°",
                camera: "Nikon FM2",
                lens: "50mm f/1.4",
                notes: "Ilford HP5 · café"
            )
            let dirtySnap = FilmItem(
                id: croppedItem.id,
                sourceURL: nil,
                title: croppedItem.title,
                isSyntheticSample: true,
                fileFormatBadge: croppedItem.fileFormatBadge,
                dimensionsDescription: croppedItem.dimensionsDescription,
                fullWidth: croppedItem.fullWidth,
                fullHeight: croppedItem.fullHeight,
                fullPixelsRGBA: croppedItem.fullPixelsRGBA,
                analysisWidth: croppedItem.analysisWidth,
                analysisHeight: croppedItem.analysisHeight,
                analysisPixelsRGBA: croppedItem.analysisPixelsRGBA,
                frameStats: ChannelDensityStats(),
                statsDirty: true,
                recipe: croppedItem.recipe
            )
            let refinedExportStats = try MetalFilmProcessor.shared.exportProcessedImage(
                item: dirtySnap,
                activeStats: ChannelDensityStats(),
                destinationURL: testExportURL,
                format: .tiff16,
                extraProperties: extraProps
            )
            guard let refinedExportStats,
                  abs(refinedExportStats.medianG - testItem.frameStats.medianG) < 1e-5 else {
                cleanupExports()
                print("SELF-TEST FAILED: statsDirty export refinement did not match full-buffer stats")
                exit(1)
            }
            try MetalFilmProcessor.shared.exportProcessedImage(
                item: croppedItem,
                activeStats: applied,
                destinationURL: testJPEGURL,
                format: .jpeg,
                jpegQuality: 0.95,
                scaleFactor: 1.0,
                extraProperties: extraProps
            )
            try MetalFilmProcessor.shared.exportProcessedImage(
                item: croppedItem,
                activeStats: applied,
                destinationURL: testPNGURL,
                format: .png,
                scaleFactor: 1.0,
                extraProperties: extraProps
            )
            for (label, url, expectedDepth) in [("TIFF16", testExportURL, 16), ("JPEG", testJPEGURL, 8), ("PNG", testPNGURL, 8)] {
                guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
                      let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
                      let pw = (props[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue,
                      let ph = (props[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue,
                      pw == 32, ph == 24 else {
                    print("SELF-TEST FAILED: Exported \(label) missing or wrong cropped dimensions")
                    cleanupExports()
                    exit(1)
                }
                if let depth = (props[kCGImagePropertyDepth] as? NSNumber)?.intValue, depth != expectedDepth {
                    print("SELF-TEST FAILED: Exported \(label) depth \(depth) != \(expectedDepth)")
                    cleanupExports()
                    exit(1)
                }
                if label == "JPEG" || label == "TIFF16" {
                    let readExif = props[kCGImagePropertyExifDictionary] as? [CFString: Any]
                    let readComment = readExif?[kCGImagePropertyExifUserComment] as? String ?? ""
                    guard readComment.contains("Ilford HP5"),
                          readComment.contains("cafe"),
                          !readComment.contains("?") else {
                        print("SELF-TEST FAILED: Exported \(label) EXIF UserComment corrupted on disk: '\(readComment)'")
                        cleanupExports()
                        exit(1)
                    }
                }
            }
            try MetalFilmProcessor.shared.exportProcessedImage(
                item: negItem,
                activeStats: applied,
                destinationURL: testNegGuardURL,
                format: .png,
                scaleFactor: 1.0,
                extraProperties: extraProps
            )
            guard let posPngData = try? Data(contentsOf: testPNGURL),
                  let guardPngData = try? Data(contentsOf: testNegGuardURL),
                  posPngData == guardPngData else {
                print("SELF-TEST FAILED: exportProcessedImage with isConverted=false did not match converted positive PNG")
                cleanupExports()
                exit(1)
            }
            print("SELF-TEST PASSED: Rendered \(Int(img.size.width))x\(Int(img.size.height)) via Metal GPU (GPU/CPU max delta \(maxDiff)/65535; cropped \(cropMaxDiff)/65535; straighten \(maxStraightenDiff)/65535; linearInput \(maxLinearDiff)/65535), verified CropRect, orientation-aware CropAspect, straighten auto-inscribe, linear TIFF input, isConverted export guard, Flip+Rotate, Pick Base guard, Match Reference Codable, EXIF ASCII UserComment on-disk readback, histogram border trim, Roll Analysis & cropped 16-bit TIFF + PNG + JPEG export.")
            if exitOnSuccess {
                cleanupExports()
                exit(0)
            }
        } catch {
            print("SELF-TEST FAILED: \(error)")
            cleanupExports()
            exit(1)
        }
    }

    // MARK: - Cross-Platform Golden Fixture Validation (--golden-test <path>)

    private struct GoldenSuite: Decodable {
        struct Tolerances: Decodable {
            let stats: Double
            let pixelU8: Int
            let pixelU16: Int
        }
        struct RecipeSpec: Decodable {
            let isConverted: Bool
            let conversionModel: Int
            let hasCustomFilmBase: Bool
            let customFilmBaseR: Float
            let customFilmBaseG: Float
            let customFilmBaseB: Float
            let refExponent: Double
            let exposure: Double
            let contrast: Double
            let highlights: Double
            let shadows: Double
            let blacks: Double
            let sharpness: Double
            let temperature: Double
            let tint: Double
            let saturation: Double
            let flipHorizontal: Bool
            let rotationQuarterTurns: Int
        }
        struct ExpectedStats: Decodable {
            let baseR: Float
            let baseG: Float
            let baseB: Float
            let medianR: Float
            let medianG: Float
            let medianB: Float
            let spanR: Float
            let spanG: Float
            let spanB: Float
            let redUnclippedRatio: Float
            let isNeutralSilverBW: Bool
        }
        struct SampleU8: Decodable {
            let x: Int
            let y: Int
            let r: Int
            let g: Int
            let b: Int
        }
        struct FrameCase: Decodable {
            let id: String
            let width: Int
            let height: Int
            let palette: [[Float]]
            let indices: [Int]
            let customBase: [Float]?
            let recipe: RecipeSpec
            let expectedStats: ExpectedStats
            let expectedUniformExps: [Float]
            let expectedOutputWidth: Int
            let expectedOutputHeight: Int
            let expectedSamplesU8: [SampleU8]
        }
        struct RollFrameStats: Decodable {
            let baseR: Float
            let baseG: Float
            let baseB: Float
            let medianR: Float
            let medianG: Float
            let medianB: Float
            let spanR: Float
            let spanG: Float
            let spanB: Float
            let redUnclippedRatio: Float
        }
        struct RollFrameSpec: Decodable {
            let id: String
            let conversionModel: Int
            let stats: RollFrameStats
        }
        struct ExpectedRoll: Decodable {
            let frameCount: Int
            let logBalanceR: Float
            let logBalanceB: Float
            let baseR: Float
            let baseG: Float
            let baseB: Float
        }
        struct ExpectedApplied: Decodable {
            let id: String
            let rollBalanced: Bool
            let baseR: Float
            let baseG: Float
            let baseB: Float
            let medianR: Float
            let medianG: Float
            let medianB: Float
        }
        struct RollCase: Decodable {
            let id: String
            let frames: [RollFrameSpec]
            let expectedRoll: ExpectedRoll
            let expectedApplied: [ExpectedApplied]
        }

        let schemaVersion: Int
        let tolerances: Tolerances
        let frameCases: [FrameCase]
        let rollCases: [RollCase]
    }

    private static func runGoldenTest(path: String) {
        let url = URL(fileURLWithPath: path)
        guard let data = try? Data(contentsOf: url),
              let suite = try? JSONDecoder().decode(GoldenSuite.self, from: data) else {
            print("GOLDEN-TEST FAILED: Could not read or decode \(path)")
            exit(1)
        }

        let statTol = Float(suite.tolerances.stats)
        let u8Tol = suite.tolerances.pixelU8
        let u16Tol = suite.tolerances.pixelU16
        var failures: [String] = []

        func checkFloat(_ label: String, _ actual: Float, _ expected: Float, tol: Float = statTol) {
            if !actual.isFinite || abs(actual - expected) > tol {
                failures.append("\(label): got \(actual), expected \(expected) (tol \(tol))")
            }
        }

        for fc in suite.frameCases {
            var pixels = Array<Float>(repeating: 1.0, count: fc.width * fc.height * 4)
            for i in 0..<(fc.width * fc.height) {
                let p = fc.palette[fc.indices[i]]
                pixels[i * 4 + 0] = p[0]
                pixels[i * 4 + 1] = p[1]
                pixels[i * 4 + 2] = p[2]
                pixels[i * 4 + 3] = 1.0
            }
            let cb: SIMD3<Float>? = fc.customBase.flatMap { $0.count >= 3 ? SIMD3<Float>($0[0], $0[1], $0[2]) : nil }
            let stats = RollAnalyzer.analyzeFrame(width: fc.width, height: fc.height, pixelsSRGBA: pixels, customBase: cb)
            checkFloat("\(fc.id).baseR", stats.baseR, fc.expectedStats.baseR)
            checkFloat("\(fc.id).baseG", stats.baseG, fc.expectedStats.baseG)
            checkFloat("\(fc.id).baseB", stats.baseB, fc.expectedStats.baseB)
            checkFloat("\(fc.id).medianR", stats.medianR, fc.expectedStats.medianR)
            checkFloat("\(fc.id).medianG", stats.medianG, fc.expectedStats.medianG)
            checkFloat("\(fc.id).medianB", stats.medianB, fc.expectedStats.medianB)
            checkFloat("\(fc.id).spanR", stats.spanR, fc.expectedStats.spanR)
            checkFloat("\(fc.id).spanG", stats.spanG, fc.expectedStats.spanG)
            checkFloat("\(fc.id).spanB", stats.spanB, fc.expectedStats.spanB)
            checkFloat("\(fc.id).redUnclippedRatio", stats.redUnclippedRatio, fc.expectedStats.redUnclippedRatio)
            let neutral = RollAnalyzer.isNeutralSilverBW(stats)
            if neutral != fc.expectedStats.isNeutralSilverBW {
                failures.append("\(fc.id).isNeutralSilverBW: got \(neutral), expected \(fc.expectedStats.isNeutralSilverBW)")
            }

            var recipe = FilmEditRecipe()
            recipe.isConverted = fc.recipe.isConverted
            switch fc.recipe.conversionModel {
            case 1: recipe.conversionModel = .softPowerLaw
            case 2: recipe.conversionModel = .blackAndWhite
            default: recipe.conversionModel = .calibratedC41
            }
            recipe.hasCustomFilmBase = fc.recipe.hasCustomFilmBase
            recipe.customFilmBaseR = fc.recipe.customFilmBaseR
            recipe.customFilmBaseG = fc.recipe.customFilmBaseG
            recipe.customFilmBaseB = fc.recipe.customFilmBaseB
            recipe.refExponent = fc.recipe.refExponent
            recipe.exposure = fc.recipe.exposure
            recipe.contrast = fc.recipe.contrast
            recipe.highlights = fc.recipe.highlights
            recipe.shadows = fc.recipe.shadows
            recipe.blacks = fc.recipe.blacks
            recipe.sharpness = fc.recipe.sharpness
            recipe.temperature = fc.recipe.temperature
            recipe.tint = fc.recipe.tint
            recipe.saturation = fc.recipe.saturation
            recipe.flipHorizontal = fc.recipe.flipHorizontal
            recipe.rotationQuarterTurns = fc.recipe.rotationQuarterTurns

            let uniforms = MetalFilmProcessor.shared.buildUniforms(recipe: recipe, stats: stats)
            let effExpR: Float = (uniforms.flags.z > 0.5) ? RollAnalyzer.defaultExpG : RollAnalyzer.defaultExpR
            let effExpG: Float = RollAnalyzer.defaultExpG
            let effExpB: Float = (uniforms.flags.z > 0.5) ? RollAnalyzer.defaultExpG : RollAnalyzer.defaultExpB
            if fc.expectedUniformExps.count == 3 {
                checkFloat("\(fc.id).expR", effExpR, fc.expectedUniformExps[0])
                checkFloat("\(fc.id).expG", effExpG, fc.expectedUniformExps[1])
                checkFloat("\(fc.id).expB", effExpB, fc.expectedUniformExps[2])
            }

            guard let gpuCG = MetalFilmProcessor.shared.renderBufferToCGImage(inputFloats: pixels, srcWidth: fc.width, srcHeight: fc.height, uniforms: uniforms, forceCPU: false),
                  let cpuCG = MetalFilmProcessor.shared.renderBufferToCGImage(inputFloats: pixels, srcWidth: fc.width, srcHeight: fc.height, uniforms: uniforms, forceCPU: true),
                  let gpuU16 = extractU16Pixels(from: gpuCG),
                  let cpuU16 = extractU16Pixels(from: cpuCG) else {
                failures.append("\(fc.id): render returned nil")
                continue
            }

            if gpuCG.width != fc.expectedOutputWidth || gpuCG.height != fc.expectedOutputHeight {
                failures.append("\(fc.id).dims: got \(gpuCG.width)x\(gpuCG.height), expected \(fc.expectedOutputWidth)x\(fc.expectedOutputHeight)")
                continue
            }

            for i in 0..<gpuU16.count {
                let d = abs(Int(gpuU16[i]) - Int(cpuU16[i]))
                if d > u16Tol {
                    failures.append("\(fc.id).gpuVsCpu[\(i)]: delta \(d) > \(u16Tol)")
                    break
                }
            }

            for s in fc.expectedSamplesU8 {
                let idx = (s.y * gpuCG.width + s.x) * 4
                let r8 = Int((Double(gpuU16[idx]) / 65535.0 * 255.0).rounded())
                let g8 = Int((Double(gpuU16[idx + 1]) / 65535.0 * 255.0).rounded())
                let b8 = Int((Double(gpuU16[idx + 2]) / 65535.0 * 255.0).rounded())
                if abs(r8 - s.r) > u8Tol || abs(g8 - s.g) > u8Tol || abs(b8 - s.b) > u8Tol {
                    failures.append("\(fc.id).sample(\(s.x),\(s.y)): got (\(r8),\(g8),\(b8)), expected (\(s.r),\(s.g),\(s.b)) (tol \(u8Tol))")
                }
            }
        }

        for rc in suite.rollCases {
            let statsList: [ChannelDensityStats] = rc.frames.map { f in
                var s = ChannelDensityStats()
                s.baseR = f.stats.baseR; s.baseG = f.stats.baseG; s.baseB = f.stats.baseB
                s.medianR = f.stats.medianR; s.medianG = f.stats.medianG; s.medianB = f.stats.medianB
                s.spanR = f.stats.spanR; s.spanG = f.stats.spanG; s.spanB = f.stats.spanB
                s.redUnclippedRatio = f.stats.redUnclippedRatio
                return s
            }
            let colorPool = zip(rc.frames, statsList).filter { $0.0.conversionModel != 2 }.map(\.1)
            let pool = colorPool.count >= 2 ? colorPool : statsList
            let roll = RollAnalyzer.analyzeRoll(stats: pool)
            if roll.frameCount != rc.expectedRoll.frameCount {
                failures.append("\(rc.id).frameCount: got \(roll.frameCount), expected \(rc.expectedRoll.frameCount)")
            }
            checkFloat("\(rc.id).logBalanceR", roll.logBalanceR, rc.expectedRoll.logBalanceR)
            checkFloat("\(rc.id).logBalanceB", roll.logBalanceB, rc.expectedRoll.logBalanceB)
            checkFloat("\(rc.id).baseR", roll.baseR, rc.expectedRoll.baseR)
            checkFloat("\(rc.id).baseG", roll.baseG, rc.expectedRoll.baseG)
            checkFloat("\(rc.id).baseB", roll.baseB, rc.expectedRoll.baseB)

            for (idx, exp) in rc.expectedApplied.enumerated() where idx < statsList.count {
                let applied = RollAnalyzer.applyRoll(roll, to: statsList[idx])
                if applied.rollBalanced != exp.rollBalanced {
                    failures.append("\(rc.id).\(exp.id).rollBalanced: got \(applied.rollBalanced), expected \(exp.rollBalanced)")
                }
                checkFloat("\(rc.id).\(exp.id).baseR", applied.baseR, exp.baseR)
                checkFloat("\(rc.id).\(exp.id).baseG", applied.baseG, exp.baseG)
                checkFloat("\(rc.id).\(exp.id).baseB", applied.baseB, exp.baseB)
                checkFloat("\(rc.id).\(exp.id).medianR", applied.medianR, exp.medianR)
                checkFloat("\(rc.id).\(exp.id).medianG", applied.medianG, exp.medianG)
                checkFloat("\(rc.id).\(exp.id).medianB", applied.medianB, exp.medianB)
            }
        }

        if !failures.isEmpty {
            print("GOLDEN-TEST FAILED (\(failures.count) issue(s)):")
            for f in failures.prefix(20) { print("  - \(f)") }
            exit(1)
        }
        print("GOLDEN-TEST PASSED: \(suite.frameCases.count) frame case(s) (Metal GPU + CPU fallback) and \(suite.rollCases.count) roll case(s) matched \(url.lastPathComponent) within tolerances.")
    }

    private static func openExternalURL(_ raw: String) {
        if let url = URL(string: raw) {
            NSWorkspace.shared.open(url)
        }
    }

    private static func buildAboutCredits() -> NSAttributedString {
        let para = NSMutableParagraphStyle()
        para.alignment = .center
        para.lineSpacing = 3
        para.paragraphSpacing = 4

        let bodyFont = NSFont.systemFont(ofSize: 11)
        let smallFont = NSFont.systemFont(ofSize: 10.5)

        let bodyAttrs: [NSAttributedString.Key: Any] = [
            .font: bodyFont,
            .foregroundColor: NSColor.labelColor,
            .paragraphStyle: para
        ]
        let sepAttrs: [NSAttributedString.Key: Any] = [
            .font: bodyFont,
            .foregroundColor: NSColor.secondaryLabelColor,
            .paragraphStyle: para
        ]
        let licenseAttrs: [NSAttributedString.Key: Any] = [
            .font: smallFont,
            .foregroundColor: NSColor.secondaryLabelColor,
            .paragraphStyle: para
        ]

        func link(_ title: String, _ urlString: String) -> NSAttributedString {
            var attrs: [NSAttributedString.Key: Any] = [
                .font: bodyFont,
                .foregroundColor: NSColor.linkColor,
                .paragraphStyle: para
            ]
            if let url = URL(string: urlString) {
                attrs[.link] = url
            }
            return NSAttributedString(string: title, attributes: attrs)
        }

        let sep = NSAttributedString(string: " · ", attributes: sepAttrs)
        let out = NSMutableAttributedString()
        out.append(NSAttributedString(string: "Free, open-source local film negative converter.\n", attributes: bodyAttrs))
        out.append(link("unmaskfilm.com", "https://unmaskfilm.com"))
        out.append(sep)
        out.append(link("Made by Paymon", "https://paymon.co.uk"))
        out.append(NSAttributedString(string: "\n", attributes: sepAttrs))
        out.append(link("GitHub", "https://github.com/NomYap/unmask"))
        out.append(sep)
        out.append(link("Buy me a coffee", "https://buymeacoffee.com/paymon"))
        out.append(NSAttributedString(string: "\nLicensed under GPLv3", attributes: licenseAttrs))
        return out
    }

    private static func showAboutPanel() {
        NSApplication.shared.orderFrontStandardAboutPanel(options: [
            .credits: buildAboutCredits()
        ])
    }

    public var body: some Scene {
        Window("Unmask · Film Negative Converter", id: "main") {
            MainWorkspaceView(viewModel: viewModel)
                .frame(minWidth: 1080, minHeight: 720)
                .onAppear {
                    viewModel.installKeyMonitorIfNeeded()
                    NSApplication.shared.activate(ignoringOtherApps: true)
                }
        }
        .windowStyle(.titleBar)
        .commands {
            CommandGroup(replacing: .appInfo) {
                Button("About Unmask") {
                    Self.showAboutPanel()
                }
            }

            CommandGroup(replacing: .newItem) {
                Button("Import Negative Scans…") {
                    viewModel.openImportPanel()
                }
                .keyboardShortcut("o", modifiers: [.command])

                Menu("Open Recent") {
                    if viewModel.recentRolls.isEmpty {
                        Text("No Recent Rolls")
                    } else {
                        ForEach(viewModel.recentRolls) { entry in
                            Button(action: { viewModel.openRecent(entry) }) {
                                Label(entry.displayName, systemImage: entry.isDirectory ? "folder" : "doc")
                            }
                        }
                        Divider()
                        Button("Clear Menu") {
                            viewModel.clearRecents()
                        }
                    }
                }

                Divider()

                Button("Export Current Frame…") {
                    viewModel.exportSelectedFrame()
                }
                .keyboardShortcut("e", modifiers: [.command])
                .disabled(viewModel.items.isEmpty || viewModel.isExporting)

                Button(viewModel.multiSelectionCount > 1
                       ? "Export \(viewModel.multiSelectionCount) Selected Frames…"
                       : "Export All Frames…") {
                    viewModel.batchExportRoll()
                }
                .keyboardShortcut("e", modifiers: [.command, .shift])
                .disabled(viewModel.items.isEmpty || viewModel.isExporting)

                if !viewModel.lastExportedURLs.isEmpty {
                    Button("Show Last Export in Finder") {
                        viewModel.revealLastExport()
                    }
                }

                Divider()

                Button("Remove Selected Frames from Roll") {
                    viewModel.removeSelectedFramesFromShortcut()
                }
                .keyboardShortcut(.delete, modifiers: [.command])
                .disabled(viewModel.items.isEmpty)

                Button("Clear Roll") {
                    viewModel.clearAllItems()
                }
                .disabled(viewModel.items.isEmpty || viewModel.isImporting)
            }

            CommandGroup(replacing: .undoRedo) {
                Button("Undo") { viewModel.undo() }
                    .keyboardShortcut("z", modifiers: [.command])
                Button("Redo") { viewModel.redo() }
                    .keyboardShortcut("z", modifiers: [.command, .shift])
            }

            CommandGroup(after: .pasteboard) {
                Divider()
                Button("Select All Frames") { viewModel.selectAll() }
                    .keyboardShortcut("a", modifiers: [.command, .option])
                    .disabled(viewModel.items.isEmpty)
                Button("Copy Settings") { viewModel.copySettings() }
                    .keyboardShortcut("c", modifiers: [.command, .shift])
                    .disabled(viewModel.selectedItem == nil)
                Button(viewModel.multiSelectionCount > 1
                       ? "Paste Settings to \(viewModel.multiSelectionCount) Frames"
                       : "Paste Settings") { viewModel.pasteSettings() }
                    .keyboardShortcut("v", modifiers: [.command, .shift])
                    .disabled(viewModel.copiedRecipe == nil || viewModel.selectedItem == nil)
            }

            CommandMenu("Film Lab") {
                Button("Toggle Negative Conversion") {
                    viewModel.updateSelectedRecipe { $0.isConverted.toggle() }
                }
                .keyboardShortcut("i", modifiers: [.command])
                .disabled(viewModel.items.isEmpty)

                Button("Toggle Roll Analysis") {
                    viewModel.toggleRollAnalysis()
                }
                .keyboardShortcut("r", modifiers: [.command, .option])
                .disabled(viewModel.items.count < 2 && !viewModel.useRollAnalysis)

                Button("Toggle Before / After Negative Preview") {
                    viewModel.toggleBeforeAfter()
                }
                .keyboardShortcut("\\", modifiers: [.command])
                .disabled(viewModel.items.isEmpty)

                Button("Reset Sliders") {
                    viewModel.updateSelectedRecipe { $0.resetAdjustments() }
                }
                .keyboardShortcut("r", modifiers: [.command, .shift])
                .disabled(viewModel.items.isEmpty)

                Divider()

                Button(viewModel.isCropping ? "Exit Crop (C)" : "Crop Frame (C)") { viewModel.toggleCropMode() }
                    .disabled(viewModel.items.isEmpty)
                Button("Flip Horizontal (H)") { viewModel.flipSelectedHorizontal() }
                    .disabled(viewModel.items.isEmpty)
                Button("Rotate Left") { viewModel.rotateSelected(clockwise: false) }
                    .keyboardShortcut("[", modifiers: [.command])
                    .disabled(viewModel.items.isEmpty)
                Button("Rotate Right") { viewModel.rotateSelected(clockwise: true) }
                    .keyboardShortcut("]", modifiers: [.command])
                    .disabled(viewModel.items.isEmpty)

                Divider()

                Button("Previous Frame") { viewModel.navigateFromMenu(offset: -1) }
                    .keyboardShortcut(.leftArrow, modifiers: [.command])
                    .disabled(viewModel.items.count < 2)
                Button("Next Frame") { viewModel.navigateFromMenu(offset: 1) }
                    .keyboardShortcut(.rightArrow, modifiers: [.command])
                    .disabled(viewModel.items.count < 2)

                Divider()

                Button("Zoom In") { viewModel.zoomIn() }
                    .keyboardShortcut("=", modifiers: [.command])
                    .disabled(viewModel.items.isEmpty)
                Button("Zoom Out") { viewModel.zoomOut() }
                    .keyboardShortcut("-", modifiers: [.command])
                    .disabled(viewModel.items.isEmpty)
                Button("Zoom to Fit") { viewModel.resetZoom() }
                    .keyboardShortcut("0", modifiers: [.command])
                    .disabled(viewModel.items.isEmpty)

                Divider()

                Button("Pick Film Base (Eyedropper)") {
                    viewModel.togglePickFilmBase()
                }
                .keyboardShortcut("b", modifiers: [.command, .shift])
                .disabled(viewModel.items.isEmpty)

                Button(viewModel.isPickingNeutral ? "Cancel Pick Neutral (W)" : "Pick Neutral White Balance… (W)") {
                    viewModel.togglePickNeutral()
                }
                .disabled(viewModel.items.isEmpty || viewModel.selectedItem?.recipe.conversionModel == .blackAndWhite)

                Button("Match Reference Positive Photo…") {
                    viewModel.matchReferencePositive()
                }
                .keyboardShortcut("m", modifiers: [.command, .option])
                .disabled(viewModel.items.isEmpty)

                Button(viewModel.multiSelectionCount > 1
                       ? "Sync Settings to \(viewModel.multiSelectionCount) Selected Frames"
                       : "Sync Settings Across All Frames") {
                    viewModel.syncCurrentSettingsToEntireRoll()
                }
                .keyboardShortcut("s", modifiers: [.command, .shift])
                .disabled(viewModel.items.count < 2)
            }

            CommandGroup(after: .help) {
                Divider()
                Button("Unmask Website (unmaskfilm.com)") {
                    Self.openExternalURL("https://unmaskfilm.com")
                }
                Button("Made by Paymon") {
                    Self.openExternalURL("https://paymon.co.uk")
                }
                Button("GitHub Repository") {
                    Self.openExternalURL("https://github.com/NomYap/unmask")
                }
                Button("Buy me a coffee") {
                    Self.openExternalURL("https://buymeacoffee.com/paymon")
                }
            }
        }
    }
}
