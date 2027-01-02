import Foundation
import Metal
import AppKit
import ImageIO
import UniformTypeIdentifiers
import simd

public struct NeutralWBSolution: Equatable {
    public enum FailureReason: String, Equatable {
        case invalidSample = "invalid-sample"
        case bwMode = "bw-mode"
        case tooDark = "too-dark"
        case tooBright = "too-bright"
    }

    public let ok: Bool
    public let reason: FailureReason?
    public let temperature: Double
    public let tint: Double
    public let beforeRgb: SIMD3<Double>
    public let afterRgb: SIMD3<Double>
    public let clamped: Bool
}

public struct ShaderUniforms {
    /// x: baseR, y: baseG, z: baseB, w: pad
    public var baseRGB: SIMD4<Float> = .zero
    /// x: medianR, y: medianG, z: medianB (Rec.2020 linear transmittance median), w: hasCustomBase
    public var medianRGB: SIMD4<Float> = .zero
    /// x: spanR, y: spanG, z: spanB, w: redUnclippedRatio
    public var spanRGB: SIMD4<Float> = .zero
    /// x: expR, y: expG, z: expB, w: refExponent
    public var expsRGB: SIMD4<Float> = .zero
    /// x: fittedExpR, y: fittedExpG, z: fittedExpB, w: hasFittedReference (1 or 0)
    public var fittedExps: SIMD4<Float> = .zero
    /// x: fittedLevelR, y: fittedLevelG, z: fittedLevelB, w: sharpness (-1..+1)
    public var fittedLevels: SIMD4<Float> = .zero
    /// x: exposure, y: contrast, z: highlights, w: shadows
    public var tonal: SIMD4<Float> = .zero
    /// x: blacks, y: temperature, z: tint, w: saturation
    public var color: SIMD4<Float> = .zero
    /// x: inputIsLinear (1 or 0), y: autoPreviewSharp (0..0.15), z: isNeutralSilverBW (1 or 0), w: linearInput (1 or 0)
    public var flags: SIMD4<Float> = .zero
    /// x: conversionModel (0=Colour, 1=Soft, 2=B&W), y: isConverted, z: flipHorizontal, w: rotationQuarterTurns
    public var modes: SIMD4<Int32> = .zero
    /// x: cropX, y: cropY, z: cropW, w: cropH (post-rotation, post-flip normalized [0..1])
    public var cropRect: SIMD4<Float> = SIMD4<Float>(0, 0, 1, 1)
    /// x: cos(theta), y: sin(theta), z: inscribeScale, w: active (1 or 0)
    public var straighten: SIMD4<Float> = SIMD4<Float>(1, 0, 1, 0)
}

public final class MetalFilmProcessor {
    public static let shared = MetalFilmProcessor()

    private static let maxMetalTextureDim = 16384

    private let device: MTLDevice?
    private let commandQueue: MTLCommandQueue?
    private let computePipeline: MTLComputePipelineState?
    private let displayColorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()

    private init() {
        let mtlDevice = MTLCreateSystemDefaultDevice()
        self.device = mtlDevice
        self.commandQueue = mtlDevice?.makeCommandQueue()

        if let mtlDevice = mtlDevice {
            do {
                let library = try mtlDevice.makeLibrary(source: Self.metalShaderSource, options: nil)
                if let function = library.makeFunction(name: "processFilmNegative") {
                    self.computePipeline = try mtlDevice.makeComputePipelineState(function: function)
                } else {
                    self.computePipeline = nil
                }
            } catch {
                print("Metal shader compilation error: \(error)")
                self.computePipeline = nil
            }
        } else {
            self.computePipeline = nil
        }
    }

    /// Computes the exact auto-inscribed uniform scale factor so rotating a `(dispW x dispH)` frame
    /// by `straightenDegrees` never reveals black corner triangles. Returns `1.0` at `0°`.
    public static func computeStraightenInscribeScale(dispW: Int, dispH: Int, straightenDegrees: Double) -> Double {
        let deg = straightenDegrees.isFinite ? min(max(straightenDegrees, -10.0), 10.0) : 0.0
        guard abs(deg) > 1e-4, dispW > 0, dispH > 0 else { return 1.0 }
        let theta = deg * .pi / 180.0
        let cosAbs = abs(cos(theta))
        let sinAbs = abs(sin(theta))
        let aspect = Double(dispW) / Double(dispH)
        return max(cosAbs + aspect * sinAbs, cosAbs + (1.0 / aspect) * sinAbs)
    }

    @inline(__always)
    private static func finite(_ v: Float, fallback: Float, min lo: Float, max hi: Float) -> Float {
        guard v.isFinite else { return fallback }
        return Swift.min(Swift.max(v, lo), hi)
    }

    public func buildUniforms(
        recipe: FilmEditRecipe,
        stats: ChannelDensityStats,
        inputIsLinear: Bool = false,
        autoPreviewSharp: Float = 0.0,
        ignoreCrop: Bool = false
    ) -> ShaderUniforms {
        var u = ShaderUniforms()

        let rawBR = recipe.hasCustomFilmBase ? recipe.customFilmBaseR : stats.baseR
        let rawBG = recipe.hasCustomFilmBase ? recipe.customFilmBaseG : stats.baseG
        let rawBB = recipe.hasCustomFilmBase ? recipe.customFilmBaseB : stats.baseB
        let bR = Self.finite(rawBR, fallback: 1.0, min: 1e-4, max: 1e3)
        let bG = Self.finite(rawBG, fallback: 0.913, min: 1e-4, max: 1e3)
        let bB = Self.finite(rawBB, fallback: 0.503, min: 1e-4, max: 1e3)

        u.baseRGB = SIMD4<Float>(
            max(bR, 0.01),
            max(bG, 0.01),
            max(bB, 0.01),
            0.0
        )

        // Rec.2020 linear reference input (maps to 1/24 in the power-law inversion).
        // True silver B&W negatives (no C-41 orange mask) use equal (1.50, 1.50, 1.50) exponents to avoid split-toning.
        // In explicit B&W mode, also catch purple/blue-base silver B&W stocks (e.g. T-Max/Fomapan) where baseR/baseB < 1.65.
        let neutralBW = RollAnalyzer.isNeutralSilverBW(stats)
            || (recipe.conversionModel == .blackAndWhite && (bR / max(bB, 1e-4) < 1.65))
        let effExpR = neutralBW ? RollAnalyzer.defaultExpG : RollAnalyzer.defaultExpR
        let effExpG = RollAnalyzer.defaultExpG
        let effExpB = neutralBW ? RollAnalyzer.defaultExpG : RollAnalyzer.defaultExpB

        // When the user explicitly picked a custom film base / neutral spot with the Eyedropper,
        // derive the reference medians that render that exact spot neutral while keeping frame exposure anchored by medianG.
        let medG = Self.finite(stats.medianG, fallback: 0.13, min: 1e-5, max: 1e3)
        var medR = Self.finite(stats.medianR, fallback: 0.30, min: 1e-5, max: 1e3)
        var medB = Self.finite(stats.medianB, fallback: 0.045, min: 1e-5, max: 1e3)
        if recipe.hasCustomFilmBase {
            let base2020 = simd_max(
                RollAnalyzer.srgbLinToRec2020(SIMD3<Float>(bR, bG, bB)),
                SIMD3<Float>(repeating: 1e-5)
            )
            let ratioG = medG / base2020.y
            let eyeR = base2020.x * powf(ratioG, effExpG / effExpR)
            let eyeB = base2020.z * powf(ratioG, effExpG / effExpB)
            medR = Self.finite(eyeR, fallback: medR, min: 1e-5, max: 1e3)
            medB = Self.finite(eyeB, fallback: medB, min: 1e-5, max: 1e3)
        }
        u.medianRGB = SIMD4<Float>(medR, medG, medB, recipe.hasCustomFilmBase ? 1.0 : 0.0)

        u.spanRGB = SIMD4<Float>(
            Self.finite(stats.spanR, fallback: 0.2, min: 1e-3, max: 50.0),
            Self.finite(stats.spanG, fallback: 1.35, min: 1e-3, max: 50.0),
            Self.finite(stats.spanB, fallback: 1.80, min: 1e-3, max: 50.0),
            Self.finite(stats.redUnclippedRatio, fallback: 1.0, min: 0.0, max: 1.0)
        )
        u.expsRGB = SIMD4<Float>(
            Self.finite(stats.expR, fallback: 6.75, min: 0.1, max: 25.0),
            Self.finite(stats.expG, fallback: 1.0, min: 0.1, max: 25.0),
            Self.finite(stats.expB, fallback: 0.75, min: 0.1, max: 25.0),
            Self.finite(Float(recipe.refExponent), fallback: 1.0, min: 0.2, max: 3.0)
        )

        let useFitted = recipe.hasFittedReference || stats.hasFittedReference
        let fExpR = recipe.hasFittedReference ? recipe.fittedExpR : stats.fittedExpR
        let fExpG = recipe.hasFittedReference ? recipe.fittedExpG : stats.fittedExpG
        let fExpB = recipe.hasFittedReference ? recipe.fittedExpB : stats.fittedExpB
        let fLvlR = recipe.hasFittedReference ? recipe.fittedLevelR : stats.fittedLevelR
        let fLvlG = recipe.hasFittedReference ? recipe.fittedLevelG : stats.fittedLevelG
        let fLvlB = recipe.hasFittedReference ? recipe.fittedLevelB : stats.fittedLevelB

        u.fittedExps = SIMD4<Float>(
            Self.finite(fExpR, fallback: 3.85, min: 0.1, max: 25.0),
            Self.finite(fExpG, fallback: 2.41, min: 0.1, max: 25.0),
            Self.finite(fExpB, fallback: 1.65, min: 0.1, max: 25.0),
            useFitted ? 1.0 : 0.0
        )
        u.fittedLevels = SIMD4<Float>(
            Self.finite(fLvlR, fallback: 0.037, min: 1e-5, max: 10.0),
            Self.finite(fLvlG, fallback: 0.012, min: 1e-5, max: 10.0),
            Self.finite(fLvlB, fallback: 0.016, min: 1e-5, max: 10.0),
            Self.finite(Float(recipe.sharpness / 100.0), fallback: 0.0, min: -2.0, max: 2.0)
        )

        u.tonal = SIMD4<Float>(
            Self.finite(Float(recipe.exposure / 100.0), fallback: 0.0, min: -2.0, max: 2.0),
            Self.finite(Float(recipe.contrast / 100.0), fallback: 0.0, min: -2.0, max: 2.0),
            Self.finite(Float(recipe.highlights / 100.0), fallback: 0.0, min: -2.0, max: 2.0),
            Self.finite(Float(recipe.shadows / 100.0), fallback: 0.0, min: -2.0, max: 2.0)
        )

        u.color = SIMD4<Float>(
            Self.finite(Float(recipe.blacks / 100.0), fallback: 0.0, min: -2.0, max: 2.0),
            Self.finite(Float(recipe.temperature / 100.0), fallback: 0.0, min: -2.0, max: 2.0),
            Self.finite(Float(recipe.tint / 100.0), fallback: 0.0, min: -2.0, max: 2.0),
            Self.finite(Float(recipe.saturation / 100.0), fallback: 0.0, min: -2.0, max: 2.0)
        )

        u.flags = SIMD4<Float>(
            inputIsLinear ? 1.0 : 0.0,
            Self.finite(autoPreviewSharp, fallback: 0.0, min: 0.0, max: 0.5),
            neutralBW ? 1.0 : 0.0,
            recipe.linearInput ? 1.0 : 0.0
        )

        let modelIdx: Int32
        switch recipe.conversionModel {
        case .calibratedC41: modelIdx = 0
        case .softPowerLaw: modelIdx = 1
        case .blackAndWhite: modelIdx = 2
        }

        let turns = Int32(((recipe.rotationQuarterTurns % 4) + 4) % 4)
        u.modes = SIMD4<Int32>(
            modelIdx,
            recipe.isConverted ? 1 : 0,
            recipe.flipHorizontal ? 1 : 0,
            turns
        )

        if !ignoreCrop, let normCrop = recipe.crop?.normalized() {
            u.cropRect = SIMD4<Float>(
                Float(normCrop.x),
                Float(normCrop.y),
                Float(normCrop.w),
                Float(normCrop.h)
            )
        } else {
            u.cropRect = SIMD4<Float>(0.0, 0.0, 1.0, 1.0)
        }

        let clampedDeg = recipe.straightenDegrees.isFinite ? min(max(recipe.straightenDegrees, -10.0), 10.0) : 0.0
        if abs(clampedDeg) > 1e-4 {
            let theta = clampedDeg * .pi / 180.0
            u.straighten = SIMD4<Float>(Float(cos(theta)), Float(sin(theta)), 1.0, 1.0)
        } else {
            u.straighten = SIMD4<Float>(1.0, 0.0, 1.0, 0.0)
        }
        return u
    }

    /// Thread-safe: renders preview image, underlying CGImage (for live export size estimation), and histogram from an immutable snapshot.
    public func renderPreviewAndHistogram(
        for item: FilmItem,
        activeStats: ChannelDensityStats,
        ignoreCrop: Bool = false
    ) -> (image: NSImage?, cgImage: CGImage?, histogram: HistogramData) {
        autoreleasepool {
            // Gentle micro-contrast compensation on downscaled preview so preview crispness matches full-res export
            let isScaledRAW = (item.nativeWidth > 0 && max(item.fullWidth, item.fullHeight) < Int(Double(max(item.nativeWidth, item.nativeHeight)) * 0.75))
            let uniforms = buildUniforms(
                recipe: item.recipe,
                stats: activeStats,
                inputIsLinear: false,
                autoPreviewSharp: isScaledRAW ? 0.08 : 0.0,
                ignoreCrop: ignoreCrop
            )
            guard let cgImage = renderBufferToCGImage(
                inputFloats: item.fullPixelsRGBA,
                srcWidth: item.fullWidth,
                srcHeight: item.fullHeight,
                uniforms: uniforms
            ) else {
                return (nil, nil, .empty)
            }

            let nsImage = NSImage(cgImage: cgImage, size: NSSize(width: cgImage.width, height: cgImage.height))
            let hist = computeHistogram(from: cgImage)
            return (nsImage, cgImage, hist)
        }
    }

    /// Thread-safe: converts a 16-bit sRGB CGImage into an 8-bit 3-channel RGB sRGB CGImage (for lossless 8-bit PNG export and size calibration).
    public func make8BitRGBImage(from cgImage: CGImage) -> CGImage? {
        let w = cgImage.width
        let h = cgImage.height
        guard w > 0, h > 0 else { return nil }
        guard let ctx = CGContext(
            data: nil,
            width: w,
            height: h,
            bitsPerComponent: 8,
            bytesPerRow: w * 4,
            space: displayColorSpace,
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ) else {
            return nil
        }
        ctx.interpolationQuality = .none
        ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: w, height: h))
        return ctx.makeImage()
    }

    /// Thread-safe: renders filmstrip thumbnail from the analysis buffer.
    public func renderThumbnail(for item: FilmItem, activeStats: ChannelDensityStats) -> NSImage? {
        autoreleasepool {
            let uniforms = buildUniforms(recipe: item.recipe, stats: activeStats, inputIsLinear: false, autoPreviewSharp: 0.0)
            guard let cgImage = renderBufferToCGImage(
                inputFloats: item.analysisPixelsRGBA,
                srcWidth: item.analysisWidth,
                srcHeight: item.analysisHeight,
                uniforms: uniforms
            ) else {
                return nil
            }
            return NSImage(cgImage: cgImage, size: NSSize(width: cgImage.width, height: cgImage.height))
        }
    }

    /// Thread-safe: re-decodes file-backed items at target export resolution (with EXIF orientation; direct linear floats for RAW)
    /// and writes JPEG, lossless 8-bit sRGB PNG, or clean 3-channel 16-bit RGB TIFF with embedded sRGB ICC profile.
    /// Writes atomically via a temporary sibling file so failed or interrupted exports never leave partial files on disk.
    /// When `item.statsDirty` is true, refines `ChannelDensityStats` on the freshly decoded full-res pixels and returns them.
    /// Safe to pass snapshots with empty `fullPixelsRGBA` when `item.sourceURL != nil` (never touches `fullPixelsRGBA` for file-backed items).
    /// `extraProperties` (optional) is deep-merged into TIFF/EXIF/IPTC property dictionaries before writing.
    @discardableResult
    public func exportProcessedImage(
        item: FilmItem,
        activeStats: ChannelDensityStats,
        rollAnalysis: RollAnalysis? = nil,
        destinationURL: URL,
        format: ExportFormat,
        jpegQuality: Double = 0.98,
        scaleFactor: Double = 1.0,
        extraProperties: [CFString: Any]? = nil
    ) throws -> ChannelDensityStats? {
        try autoreleasepool {
            var exportWidth = 0
            var exportHeight = 0
            var exportPixels: [Float] = []
            var inputIsLinear = false
            let clampedScale = min(max(scaleFactor, 0.25), 1.0)
            let targetMaxDim: Double? = (clampedScale >= 0.995)
                ? nil
                : Double(max(item.nativeWidth, item.nativeHeight)) * clampedScale

            if let url = item.sourceURL {
                let ext = url.pathExtension.lowercased()
                if RAWDecoder.supportedRAWExtensions.contains(ext),
                   let rawDecoded = RAWDecoder.decodeLinearRAWFloats(from: url, maxDimension: targetMaxDim) {
                    exportWidth = rawDecoded.width
                    exportHeight = rawDecoded.height
                    exportPixels = rawDecoded.linearRGBA
                    inputIsLinear = true
                } else if let stdDecoded = RAWDecoder.decodeStandardImageFloats(from: url, scaleFactor: clampedScale) {
                    exportWidth = stdDecoded.width
                    exportHeight = stdDecoded.height
                    exportPixels = stdDecoded.pixelsSRGBA
                    inputIsLinear = false
                } else {
                    throw NSError(
                        domain: "UnmaskExport",
                        code: -4,
                        userInfo: [NSLocalizedDescriptionKey: "Could not decode source image \(url.lastPathComponent)"]
                    )
                }
            } else {
                exportWidth = item.fullWidth
                exportHeight = item.fullHeight
                exportPixels = item.fullPixelsRGBA
                inputIsLinear = false
            }

            // Export always writes a converted positive so negative preview state never leaks to disk
            var exportRecipe = item.recipe
            exportRecipe.isConverted = true

            var effectiveStats = activeStats
            var refinedFrameStats: ChannelDensityStats? = nil
            if item.statsDirty {
                let customBase: SIMD3<Float>? = exportRecipe.hasCustomFilmBase
                    ? SIMD3<Float>(exportRecipe.customFilmBaseR, exportRecipe.customFilmBaseG, exportRecipe.customFilmBaseB)
                    : nil
                var refined = RollAnalyzer.analyzeFrame(
                    width: exportWidth,
                    height: exportHeight,
                    pixelsSRGBA: exportPixels,
                    customBase: customBase,
                    linearInput: inputIsLinear || exportRecipe.linearInput
                )
                let baseStats = item.frameStats
                refined.hasFittedReference = baseStats.hasFittedReference
                refined.fittedExpR = baseStats.fittedExpR
                refined.fittedExpG = baseStats.fittedExpG
                refined.fittedExpB = baseStats.fittedExpB
                refined.fittedLevelR = baseStats.fittedLevelR
                refined.fittedLevelG = baseStats.fittedLevelG
                refined.fittedLevelB = baseStats.fittedLevelB
                refinedFrameStats = refined
                if let roll = rollAnalysis, roll.frameCount >= 2, !exportRecipe.hasCustomFilmBase {
                    effectiveStats = RollAnalyzer.applyRoll(roll, to: refined)
                } else {
                    effectiveStats = refined
                }
            }

            let uniforms = buildUniforms(
                recipe: exportRecipe,
                stats: effectiveStats,
                inputIsLinear: inputIsLinear,
                autoPreviewSharp: 0.0
            )

            let renderedCG = renderBufferToCGImage(
                inputFloats: exportPixels,
                srcWidth: exportWidth,
                srcHeight: exportHeight,
                uniforms: uniforms
            )
            // Release source float buffer (up to 384 MB at 6000x4000) immediately before ImageIO encoder allocates
            exportPixels = []

            guard let renderedCG else {
                throw NSError(domain: "UnmaskExport", code: -1, userInfo: [NSLocalizedDescriptionKey: "Failed to render positive image"])
            }

            let cgImageToWrite: CGImage
            if format == .png {
                guard let rgb8 = make8BitRGBImage(from: renderedCG) else {
                    throw NSError(domain: "UnmaskExport", code: -5, userInfo: [NSLocalizedDescriptionKey: "Failed to prepare 8-bit sRGB PNG buffer"])
                }
                cgImageToWrite = rgb8
            } else {
                cgImageToWrite = renderedCG
            }

            var tiffDict: [CFString: Any] = [
                kCGImagePropertyTIFFSoftware: "Unmask for macOS"
            ]
            var exifDict: [CFString: Any] = [:]
            var iptcDict: [CFString: Any] = [:]
            var properties: [CFString: Any] = [:]
            if format == .jpeg {
                properties[kCGImageDestinationLossyCompressionQuality] = min(max(jpegQuality, 0.50), 1.0)
            }

            if let extra = extraProperties {
                for (key, value) in extra {
                    if key == kCGImagePropertyTIFFDictionary, let d = Self.asCFDict(value) {
                        for (k, v) in d { tiffDict[k] = v }
                    } else if key == kCGImagePropertyExifDictionary, let d = Self.asCFDict(value) {
                        for (k, v) in d { exifDict[k] = v }
                    } else if key == kCGImagePropertyIPTCDictionary, let d = Self.asCFDict(value) {
                        for (k, v) in d { iptcDict[k] = v }
                    } else {
                        properties[key] = value
                    }
                }
            }

            properties[kCGImagePropertyTIFFDictionary] = tiffDict
            if !exifDict.isEmpty { properties[kCGImagePropertyExifDictionary] = exifDict }
            if !iptcDict.isEmpty { properties[kCGImagePropertyIPTCDictionary] = iptcDict }
            if format == .tiff16 {
                properties[kCGImagePropertyDepth] = 16
            } else if format == .png {
                properties[kCGImagePropertyDepth] = 8
            }

            // Write to a hidden sibling temporary file first, then atomically rename into place
            let fm = FileManager.default
            let parentDir = destinationURL.deletingLastPathComponent()
            let stem = destinationURL.deletingPathExtension().lastPathComponent
            let ext = destinationURL.pathExtension
            let tempName = ".\(stem.isEmpty ? "export" : stem).unmask-tmp-\(UUID().uuidString)"
                + (ext.isEmpty ? "" : ".\(ext)")
            let tempURL = parentDir.appendingPathComponent(tempName, isDirectory: false)
            defer {
                try? fm.removeItem(at: tempURL)
            }

            let utType: CFString = format.utType.identifier as CFString
            try autoreleasepool {
                guard let dest = CGImageDestinationCreateWithURL(tempURL as CFURL, utType, 1, nil) else {
                    throw NSError(domain: "UnmaskExport", code: -2, userInfo: [NSLocalizedDescriptionKey: "Could not create image destination at \(destinationURL.path)"])
                }
                CGImageDestinationAddImage(dest, cgImageToWrite, properties as CFDictionary)
                if !CGImageDestinationFinalize(dest) {
                    throw NSError(domain: "UnmaskExport", code: -3, userInfo: [NSLocalizedDescriptionKey: "Failed to finalize image file export"])
                }
            }

            let renamed: Bool = tempURL.withUnsafeFileSystemRepresentation { srcPtr in
                destinationURL.withUnsafeFileSystemRepresentation { dstPtr in
                    guard let s = srcPtr, let d = dstPtr else { return false }
                    return Darwin.rename(s, d) == 0
                }
            }
            if !renamed {
                _ = try fm.replaceItemAt(destinationURL, withItemAt: tempURL)
            }
            return refinedFrameStats
        }
    }

    /// Backwards-compatible overload for `as16BitTIFF: Bool`.
    public func exportProcessedImage(
        item: FilmItem,
        activeStats: ChannelDensityStats,
        destinationURL: URL,
        as16BitTIFF: Bool,
        jpegQuality: Double = 0.98,
        scaleFactor: Double = 1.0,
        extraProperties: [CFString: Any]? = nil
    ) throws {
        _ = try exportProcessedImage(
            item: item,
            activeStats: activeStats,
            destinationURL: destinationURL,
            format: as16BitTIFF ? .tiff16 : .jpeg,
            jpegQuality: jpegQuality,
            scaleFactor: scaleFactor,
            extraProperties: extraProperties
        )
    }

    private static func asCFDict(_ value: Any) -> [CFString: Any]? {
        if let d = value as? [CFString: Any] { return d }
        if let d = value as? [String: Any] {
            var out: [CFString: Any] = [:]
            for (k, v) in d { out[k as CFString] = v }
            return out
        }
        return nil
    }

    /// Renders `inputFloats` into a 16-bit sRGB `CGImage` (3-channel RGB layout via `.noneSkipLast`, zero extra CFData copy).
    /// Internal visibility allows unit tests to exercise the CPU fallback parity path directly.
    internal func renderBufferToCGImage(
        inputFloats: [Float],
        srcWidth: Int,
        srcHeight: Int,
        uniforms: ShaderUniforms,
        forceCPU: Bool = false
    ) -> CGImage? {
        guard srcWidth > 0, srcHeight > 0, inputFloats.count >= srcWidth * srcHeight * 4 else {
            return nil
        }

        let turns = Int(uniforms.modes.w)
        let rotWidth = (turns % 2 == 1) ? srcHeight : srcWidth
        let rotHeight = (turns % 2 == 1) ? srcWidth : srcHeight

        var resolvedUniforms = uniforms
        if resolvedUniforms.straighten.w > 0.5 {
            let cosAbs = abs(Double(resolvedUniforms.straighten.x))
            let sinAbs = abs(Double(resolvedUniforms.straighten.y))
            let aspect = Double(rotWidth) / Double(max(rotHeight, 1))
            let inscribeScale = max(cosAbs + aspect * sinAbs, cosAbs + (1.0 / aspect) * sinAbs)
            resolvedUniforms.straighten.z = Float(inscribeScale)
        } else {
            resolvedUniforms.straighten = SIMD4<Float>(1.0, 0.0, 1.0, 0.0)
        }
        let cropW = min(max(Double(uniforms.cropRect.z), 0.05), 1.0)
        let cropH = min(max(Double(uniforms.cropRect.w), 0.05), 1.0)
        let isFullCrop = uniforms.cropRect.x <= 0.001 && uniforms.cropRect.y <= 0.001
            && uniforms.cropRect.z >= 0.999 && uniforms.cropRect.w >= 0.999
        let outWidth = isFullCrop ? rotWidth : max(1, Int(round(Double(rotWidth) * cropW)))
        let outHeight = isFullCrop ? rotHeight : max(1, Int(round(Double(rotHeight) * cropH)))

        let floatRowBytes = srcWidth * 4 * MemoryLayout<Float>.size
        let outRowBytes = outWidth * 4 * MemoryLayout<UInt16>.size
        let byteLength = outHeight * outRowBytes

        var outData: NSMutableData? = nil
        var renderedOnGPU = false

        let fitsMetalLimits = srcWidth <= Self.maxMetalTextureDim
            && srcHeight <= Self.maxMetalTextureDim
            && outWidth <= Self.maxMetalTextureDim
            && outHeight <= Self.maxMetalTextureDim

        if !forceCPU,
           fitsMetalLimits,
           let device = device,
           let commandQueue = commandQueue,
           let pipeline = computePipeline {
            autoreleasepool {
                let inDesc = MTLTextureDescriptor.texture2DDescriptor(
                    pixelFormat: .rgba32Float,
                    width: srcWidth,
                    height: srcHeight,
                    mipmapped: false
                )
                inDesc.storageMode = .shared
                inDesc.usage = [.shaderRead]

                let outDesc = MTLTextureDescriptor.texture2DDescriptor(
                    pixelFormat: .rgba16Unorm,
                    width: outWidth,
                    height: outHeight,
                    mipmapped: false
                )
                outDesc.storageMode = .shared
                outDesc.usage = [.shaderWrite]

                var inTex: MTLTexture? = device.makeTexture(descriptor: inDesc)
                var outTex: MTLTexture? = device.makeTexture(descriptor: outDesc)
                if let inTexture = inTex,
                   let outTexture = outTex,
                   let cmdBuf = commandQueue.makeCommandBuffer(),
                   let encoder = cmdBuf.makeComputeCommandEncoder() {

                    let inRegion = MTLRegionMake2D(0, 0, srcWidth, srcHeight)
                    inputFloats.withUnsafeBytes { rawBuf in
                        if let base = rawBuf.baseAddress {
                            inTexture.replace(region: inRegion, mipmapLevel: 0, withBytes: base, bytesPerRow: floatRowBytes)
                        }
                    }

                    encoder.setComputePipelineState(pipeline)
                    encoder.setTexture(inTexture, index: 0)
                    encoder.setTexture(outTexture, index: 1)
                    var mutableUniforms = resolvedUniforms
                    encoder.setBytes(&mutableUniforms, length: MemoryLayout<ShaderUniforms>.stride, index: 0)

                    let w = pipeline.threadExecutionWidth
                    let h = max(1, pipeline.maxTotalThreadsPerThreadgroup / w)
                    let threadsPerThreadgroup = MTLSize(width: w, height: h, depth: 1)
                    let threadsPerGrid = MTLSize(width: outWidth, height: outHeight, depth: 1)
                    encoder.dispatchThreads(threadsPerGrid, threadsPerThreadgroup: threadsPerThreadgroup)
                    encoder.endEncoding()

                    cmdBuf.commit()
                    cmdBuf.waitUntilCompleted()

                    // Drop input GPU texture (up to 384 MB) BEFORE allocating output backing buffer
                    inTex = nil

                    if cmdBuf.status == .completed, let buf = NSMutableData(length: byteLength) {
                        let outRegion = MTLRegionMake2D(0, 0, outWidth, outHeight)
                        outTexture.getBytes(buf.mutableBytes, bytesPerRow: outRowBytes, from: outRegion, mipmapLevel: 0)
                        outTex = nil
                        outData = buf
                        renderedOnGPU = true
                    }
                }
                inTex = nil
                outTex = nil
            }
        }

        if !renderedOnGPU {
            guard let buf = NSMutableData(length: byteLength) else { return nil }
            let countU16 = outWidth * outHeight * 4
            let ptr = buf.mutableBytes.bindMemory(to: UInt16.self, capacity: countU16)
            Self.renderCPUFallback(
                inputFloats: inputFloats,
                srcWidth: srcWidth,
                srcHeight: srcHeight,
                outWidth: outWidth,
                outHeight: outHeight,
                uniforms: resolvedUniforms,
                outputPtr: UnsafeMutableBufferPointer(start: ptr, count: countU16)
            )
            outData = buf
        }

        guard let finalData = outData,
              let provider = CGDataProvider(data: finalData as CFData) else {
            return nil
        }

        // `.noneSkipLast` keeps the exact 4xUInt16 layout while telling ImageIO there is no alpha channel
        // (produces clean 48bpp 3-channel 16-bit RGB TIFFs with embedded sRGB ICC profile, 25% smaller than RGBA).
        let bitmapInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue | CGBitmapInfo.byteOrder16Little.rawValue)
        return CGImage(
            width: outWidth,
            height: outHeight,
            bitsPerComponent: 16,
            bitsPerPixel: 64,
            bytesPerRow: outRowBytes,
            space: displayColorSpace,
            bitmapInfo: bitmapInfo,
            provider: provider,
            decode: nil,
            shouldInterpolate: true,
            intent: .defaultIntent
        )
    }

    // MARK: - CPU Fallback (mirrors the Metal shader exactly when Metal is unavailable or >16384px)

    private static func printToneSplineCPU(_ t: Float) -> Float {
        let x = min(max(t, 0.0), 1.0)
        let x0: Float, x1: Float, y0: Float, y1: Float, m0: Float, m1: Float
        if x <= 0.0397505754 {
            x0 = 0.0;           x1 = 0.0397505754
            y0 = 0.0;           y1 = 0.0201717714
            m0 = 0.0;           m1 = 6.2215828455
        } else if x <= 0.5466974543 {
            x0 = 0.0397505754;  x1 = 0.5466974543
            y0 = 0.0201717714;  y1 = 0.6941997473
            m0 = 6.2215828455;  m1 = -3.6885610019
        } else {
            x0 = 0.5466974543;  x1 = 1.0
            y0 = 0.6941997473;  y1 = 1.0
            m0 = -3.6885610019; m1 = 0.0
        }
        let h = x1 - x0
        let a = (x1 - x) / h
        let b = (x - x0) / h
        let val = a * y0 + b * y1 + ((a * a * a - a) * m0 + (b * b * b - b) * m1) * (h * h / 6.0)
        return min(max(val, 0.0), 1.0)
    }

    private static func applyScurveCPU(_ v: Float, strength: Float, inflection: Float) -> Float {
        if v > inflection {
            let d = min(max((1.0 - v) / max(1.0 - inflection, 0.001), 0.0), 1.0)
            return 1.0 - (1.0 - inflection) * powf(d, 1.0 + strength)
        } else {
            let d = min(max(v / max(inflection, 0.001), 0.0), 1.0)
            return inflection * powf(d, 1.0 + strength)
        }
    }

    private static func smoothstepCPU(_ e0: Float, _ e1: Float, _ x: Float) -> Float {
        let t = min(max((x - e0) / (e1 - e0), 0.0), 1.0)
        return t * t * (3.0 - 2.0 * t)
    }

    @inline(__always)
    private static func linToSrgbOpenCPU(_ x: Float) -> Float {
        guard x.isFinite else { return 0.0 }
        let c = max(x, 0.0)
        return c <= 0.0031308 ? (12.92 * c) : (1.055 * powf(max(c, 1e-7), 1.0 / 2.4) - 0.055)
    }

    @inline(__always)
    private static func softSubtractScalarCPU(_ x: Float, _ d: Float, _ e: Float) -> Float {
        if d <= 1e-6 { return max(x, 0.0) }
        let u = x - d
        return 0.5 * (u + sqrtf(u * u + e * e))
    }

    @inline(__always)
    private static func softShoulderScalarCPU(_ v: Float, _ knee: Float, _ ceiling: Float) -> Float {
        if v <= knee { return v }
        let over = v - knee
        let head = ceiling - knee
        return knee + head * (over / (over + head))
    }

    @inline(__always)
    private static func softSrgbHighlightRollCPU(_ c: SIMD3<Float>, knee: Float) -> SIMD3<Float> {
        var p = simd_max(SIMD3<Float>(c.x.isFinite ? c.x : 0.0, c.y.isFinite ? c.y : 0.0, c.z.isFinite ? c.z : 0.0), .zero)
        let maxC = max(p.x, max(p.y, p.z))
        if maxC <= knee { return p }
        let Y = p.x * 0.2126 + p.y * 0.7152 + p.z * 0.0722
        let desat = smoothstepCPU(0.90, 1.75, maxC) * 0.35
        p = simd_mix(p, SIMD3<Float>(repeating: Y), SIMD3<Float>(repeating: desat))
        return SIMD3<Float>(
            softShoulderScalarCPU(p.x, knee, 0.996),
            softShoulderScalarCPU(p.y, knee, 0.996),
            softShoulderScalarCPU(p.z, knee, 0.996)
        )
    }

    private static func renderCPUFallback(
        inputFloats: [Float],
        srcWidth: Int,
        srcHeight: Int,
        outWidth: Int,
        outHeight: Int,
        uniforms u: ShaderUniforms,
        outputPtr: UnsafeMutableBufferPointer<UInt16>
    ) {
        let turns = Int(u.modes.w)
        let flip = (u.modes.z == 1)
        let isConverted = (u.modes.y != 0)
        let model = Int(u.modes.x)
        let inputIsLin = (u.flags.x > 0.5)
        let recipeLinInput = (u.flags.w > 0.5)
        let straightenActive = (u.straighten.w > 0.5)
        let cosT = u.straighten.x
        let sinT = u.straighten.y
        let inscribeScale = max(u.straighten.z, 1.0)
        let userSharp = u.fittedLevels.w
        let sharpGain = userSharp >= 0
            ? (u.flags.y + userSharp * 0.55)
            : max(u.flags.y + userSharp * 0.55, -0.55)
        let doSharp = abs(sharpGain) > 1e-4

        let refExp = max(u.expsRGB.w, 0.2)
        let baseExps = (u.flags.z > 0.5) ? SIMD3<Float>(1.50, 1.50, 1.50) : SIMD3<Float>(2.04, 1.50, 1.29)
        let powerExps = baseExps * refExp
        let refMed = simd_max(SIMD3<Float>(u.medianRGB.x, u.medianRGB.y, u.medianRGB.z), SIMD3<Float>(repeating: 1e-5))
        let baseVec = simd_max(SIMD3<Float>(u.baseRGB.x, u.baseRGB.y, u.baseRGB.z), SIMD3<Float>(repeating: 0.01))
        let unclippedW = min(max(u.spanRGB.w, 0.0), 1.0)

        let temp = u.color.y * 0.35
        let tint = u.color.z * 0.30
        let doWB = abs(temp) > 1e-5 || abs(tint) > 1e-5
        var wbNorm = SIMD3<Float>(1, 1, 1)
        if doWB {
            let wb = SIMD3<Float>(expf(temp + tint * 0.30), expf(-tint * 0.65), expf(-temp + tint * 0.30))
            let wbL = wb.x * 0.2627 + wb.y * 0.6780 + wb.z * 0.0593
            wbNorm = wb / max(wbL, 1e-4)
        }
        let expGain = abs(u.tonal.x) > 1e-5 ? exp2f(u.tonal.x * 2.0) : 1.0
        let hAdj = u.tonal.z
        let sAdj = u.tonal.w
        let bAdj = u.color.x
        let contrast = u.tonal.y
        let satAdj = u.color.w

        @inline(__always)
        func safeFinite(_ v: SIMD3<Float>) -> SIMD3<Float> {
            SIMD3<Float>(v.x.isFinite ? v.x : 0.0, v.y.isFinite ? v.y : 0.0, v.z.isFinite ? v.z : 0.0)
        }

        @inline(__always)
        func decodeNegCPU(_ raw: SIMD3<Float>) -> SIMD3<Float> {
            if inputIsLin { return safeFinite(raw) }
            if recipeLinInput { return simd_max(safeFinite(raw), .zero) }
            return SIMD3<Float>(RollAnalyzer.srgbToLin(raw.x), RollAnalyzer.srgbToLin(raw.y), RollAnalyzer.srgbToLin(raw.z))
        }

        @inline(__always)
        func readRaw(_ x: Int, _ y: Int) -> SIMD3<Float> {
            let idx = (y * srcWidth + x) * 4
            return SIMD3<Float>(inputFloats[idx], inputFloats[idx + 1], inputFloats[idx + 2])
        }

        @inline(__always)
        func readNeg(_ x: Int, _ y: Int) -> SIMD3<Float> {
            decodeNegCPU(readRaw(x, y))
        }

        @inline(__always)
        func sampleBilinearRaw(_ px: Float, _ py: Float) -> SIMD3<Float> {
            let x0 = min(max(Int(floorf(px)), 0), srcWidth - 1)
            let y0 = min(max(Int(floorf(py)), 0), srcHeight - 1)
            let x1 = min(x0 + 1, srcWidth - 1)
            let y1 = min(y0 + 1, srcHeight - 1)
            let fx = min(max(px - Float(x0), 0.0), 1.0)
            let fy = min(max(py - Float(y0), 0.0), 1.0)
            let c00 = readRaw(x0, y0)
            let c10 = readRaw(x1, y0)
            let c01 = readRaw(x0, y1)
            let c11 = readRaw(x1, y1)
            let top = c00 + (c10 - c00) * fx
            let bot = c01 + (c11 - c01) * fx
            return top + (bot - top) * fy
        }

        @inline(__always)
        func applyHighlightsShadowsCPU(_ cIn: SIMD3<Float>, lumaW: SIMD3<Float>) -> SIMD3<Float> {
            var c = simd_min(simd_max(safeFinite(cIn), .zero), SIMD3<Float>(repeating: 1e4))
            if abs(hAdj) > 1e-5 {
                if hAdj < 0 {
                    let ex = simd_max(c - SIMD3<Float>(repeating: 0.06), .zero)
                    c = simd_min(c, SIMD3<Float>(repeating: 0.06)) + ex / (SIMD3<Float>(repeating: 1.0) + ex * (-hAdj * 4.5))
                } else {
                    let Y = max(simd_dot(c, lumaW), 1e-6)
                    let hw = smoothstepCPU(0.06, 0.35, Y)
                    c *= exp2f(hAdj * 1.15 * hw)
                }
            }
            if abs(sAdj) > 1e-5 {
                let Y = max(simd_dot(c, lumaW), 1e-6)
                let sw = powf(1.0 - min(max(Y / (Y + 0.07), 0.0), 1.0), 1.7)
                c *= exp2f(sAdj * 1.6 * sw)
            }
            return simd_min(safeFinite(c), SIMD3<Float>(repeating: 1e4))
        }

        let lw = SIMD3<Float>(0.35, 0.55, 0.10)
        let r2020Luma = SIMD3<Float>(0.2627, 0.6780, 0.0593)
        let srgbLuma = SIMD3<Float>(0.2126, 0.7152, 0.0722)
        let panchroLuma = SIMD3<Float>(0.30, 0.60, 0.10)
        let isNeutralBW = (u.flags.z > 0.5)

        // Precompute shared Dmin-aware soft-toe shadow floor subtraction constants (frame-uniform)
        let base2020 = simd_max(RollAnalyzer.srgbLinToRec2020(baseVec), SIMD3<Float>(repeating: 1e-5))
        let baseFloor = simd_min(
            SIMD3<Float>(
                powf(base2020.x / refMed.x, -powerExps.x),
                powf(base2020.y / refMed.y, -powerExps.y),
                powf(base2020.z / refMed.z, -powerExps.z)
            ) * (1.0 / 24.0),
            SIMD3<Float>(repeating: 1e4)
        )
        let targetFloor: Float = (model == 2) ? 0.0032 : 0.0042
        let drWeight = smoothstepCPU(0.50, 1.15, u.spanRGB.y)
        let floorSub = simd_clamp(
            simd_max(baseFloor - SIMD3<Float>(repeating: targetFloor), .zero) * (0.92 * drWeight),
            .zero,
            SIMD3<Float>(repeating: 0.032)
        )
        let toeE = simd_min(floorSub * 0.45, SIMD3<Float>(repeating: 0.0045))
        let avgSub = simd_dot(floorSub, r2020Luma)
        let compGain: Float = 1.0 / max(1.0 - avgSub * 1.1, 0.92)

        let rotWidth = (turns % 2 == 1) ? srcHeight : srcWidth
        let rotHeight = (turns % 2 == 1) ? srcWidth : srcHeight
        let outWf = Float(outWidth)
        let outHf = Float(outHeight)
        let rotWf = Float(rotWidth)
        let rotHf = Float(rotHeight)
        let srcWf = Float(srcWidth)
        let srcHf = Float(srcHeight)

        for gidY in 0..<outHeight {
            let outV = (Float(gidY) + 0.5) / outHf
            let fullV = u.cropRect.y + outV * u.cropRect.w
            let fullY = min(max(Int(floorf(fullV * rotHf)), 0), rotHeight - 1)
            for gidX in 0..<outWidth {
                let outU = (Float(gidX) + 0.5) / outWf
                let fullU = u.cropRect.x + outU * u.cropRect.z

                let rawPixel: SIMD3<Float>
                let sx: Int
                let sy: Int
                if straightenActive {
                    let dx = (fullU - 0.5) * rotWf / inscribeScale
                    let dy = (fullV - 0.5) * rotHf / inscribeScale
                    let sxDisp =  dx * cosT + dy * sinT
                    let syDisp = -dx * sinT + dy * cosT
                    let uDisp = min(max(0.5 + sxDisp / rotWf, 0.0), 1.0)
                    let vDisp = min(max(0.5 + syDisp / rotHf, 0.0), 1.0)
                    let fu = flip ? (1.0 - uDisp) : uDisp
                    let fv = vDisp
                    let texU: Float
                    let texV: Float
                    if turns == 1 {
                        texU = fv; texV = 1.0 - fu
                    } else if turns == 2 {
                        texU = 1.0 - fu; texV = 1.0 - fv
                    } else if turns == 3 {
                        texU = 1.0 - fv; texV = fu
                    } else {
                        texU = fu; texV = fv
                    }
                    let px = texU * srcWf - 0.5
                    let py = texV * srcHf - 0.5
                    rawPixel = sampleBilinearRaw(px, py)
                    sx = min(max(Int(floorf(px + 0.5)), 0), srcWidth - 1)
                    sy = min(max(Int(floorf(py + 0.5)), 0), srcHeight - 1)
                } else {
                    let fullX = min(max(Int(floorf(fullU * rotWf)), 0), rotWidth - 1)
                    // Flip display-horizontally FIRST so "Flip Horizontal" always mirrors left<->right regardless of rotation
                    let gx = flip ? ((rotWidth - 1) - fullX) : fullX
                    let gy = fullY
                    var ix = gx
                    var iy = gy
                    if turns == 1 {
                        ix = gy; iy = (srcHeight - 1) - gx
                    } else if turns == 2 {
                        ix = (srcWidth - 1) - gx; iy = (srcHeight - 1) - gy
                    } else if turns == 3 {
                        ix = (srcWidth - 1) - gy; iy = gx
                    }
                    sx = min(max(ix, 0), srcWidth - 1)
                    sy = min(max(iy, 0), srcHeight - 1)
                    rawPixel = readRaw(sx, sy)
                }

                let oIdx = (gidY * outWidth + gidX) * 4
                if !isConverted {
                    var r = rawPixel.x.isFinite ? rawPixel.x : 0.0
                    var g = rawPixel.y.isFinite ? rawPixel.y : 0.0
                    var b = rawPixel.z.isFinite ? rawPixel.z : 0.0
                    if inputIsLin || recipeLinInput {
                        r = RollAnalyzer.linToSrgb(r); g = RollAnalyzer.linToSrgb(g); b = RollAnalyzer.linToSrgb(b)
                    } else {
                        r = min(max(r, 0), 1); g = min(max(g, 0), 1); b = min(max(b, 0), 1)
                    }
                    outputPtr[oIdx]     = UInt16(r * 65535.0 + 0.5)
                    outputPtr[oIdx + 1] = UInt16(g * 65535.0 + 0.5)
                    outputPtr[oIdx + 2] = UInt16(b * 65535.0 + 0.5)
                    outputPtr[oIdx + 3] = 65535
                    continue
                }

                let negLin = decodeNegCPU(rawPixel)
                var sharpenFactor: Float = 1.0
                if doSharp {
                    let cL = max(simd_dot(simd_max(negLin, .zero), lw), 1e-4)
                    let nL = readNeg(max(sx - 1, 0), sy)
                    let nR = readNeg(min(sx + 1, srcWidth - 1), sy)
                    let nU = readNeg(sx, max(sy - 1, 0))
                    let nD = readNeg(sx, min(sy + 1, srcHeight - 1))
                    let bL = max(0.25 * simd_dot(simd_max(nL + nR + nU + nD, .zero), lw), 1e-4)
                    let logD = logf(bL / cL)
                    sharpenFactor = expf(0.22 * tanhf(logD / 0.22) * sharpGain)
                }

                var outLin: SIMD3<Float>
                if u.fittedExps.w > 0.5 {
                    let t = simd_clamp(negLin / baseVec, SIMD3<Float>(repeating: 1e-4), SIMD3<Float>(repeating: 1.0))
                    let d = SIMD3<Float>(-logf(t.x), -logf(t.y), -logf(t.z))
                    outLin = SIMD3<Float>(
                        u.fittedLevels.x * expf(min(d.x * u.fittedExps.x * refExp, 12.0)),
                        u.fittedLevels.y * expf(min(d.y * u.fittedExps.y * refExp, 12.0)),
                        u.fittedLevels.z * expf(min(d.z * u.fittedExps.z * refExp, 12.0))
                    ) * sharpenFactor
                    if doWB { outLin *= wbNorm }
                    outLin *= expGain
                    outLin = applyHighlightsShadowsCPU(outLin, lumaW: srgbLuma)
                    outLin = simd_clamp(outLin, .zero, SIMD3<Float>(repeating: 1.0))
                } else {
                    let neg2020 = simd_max(RollAnalyzer.srgbLinToRec2020(negLin), SIMD3<Float>(repeating: 1e-6))
                    var inv2020 = SIMD3<Float>(
                        powf(neg2020.x / refMed.x, -powerExps.x),
                        powf(neg2020.y / refMed.y, -powerExps.y),
                        powf(neg2020.z / refMed.z, -powerExps.z)
                    ) * ((1.0 / 24.0) * sharpenFactor)
                    inv2020 = simd_min(safeFinite(inv2020), SIMD3<Float>(repeating: 1e4))

                    // Shared Dmin-aware soft-toe shadow floor subtraction
                    inv2020 = simd_min(
                        SIMD3<Float>(
                            softSubtractScalarCPU(inv2020.x, floorSub.x, toeE.x),
                            softSubtractScalarCPU(inv2020.y, floorSub.y, toeE.y),
                            softSubtractScalarCPU(inv2020.z, floorSub.z, toeE.z)
                        ) * compGain,
                        SIMD3<Float>(repeating: 1e4)
                    )

                    if doWB { inv2020 *= wbNorm }
                    inv2020 *= expGain
                    inv2020 = applyHighlightsShadowsCPU(inv2020, lumaW: r2020Luma)

                    let outPrimary: SIMD3<Float>
                    if model == 1 {
                        func applySoftCurve(_ c: Float) -> Float {
                            let g = softShoulderScalarCPU(linToSrgbOpenCPU(c) / 0.8854460194, 0.58, 1.0)
                            let lifted: Float = g <= 0.0 ? 0.0 : powf(max(g, 1e-7), 0.88)
                            let blended = min(max(0.55 * lifted + 0.45 * printToneSplineCPU(g), 0.0), 1.0)
                            return RollAnalyzer.srgbToLin(blended)
                        }
                        let wC = SIMD3<Float>(applySoftCurve(inv2020.x), applySoftCurve(inv2020.y), applySoftCurve(inv2020.z))
                        outPrimary = softSrgbHighlightRollCPU(RollAnalyzer.rec2020ToSrgbLin(wC), knee: 0.85)
                    } else {
                        func applyPrintCurve(_ c: Float) -> Float {
                            let g = softShoulderScalarCPU(linToSrgbOpenCPU(c) / 0.8854460194, 0.90, 1.0)
                            return RollAnalyzer.srgbToLin(printToneSplineCPU(g))
                        }
                        let wC = SIMD3<Float>(applyPrintCurve(inv2020.x), applyPrintCurve(inv2020.y), applyPrintCurve(inv2020.z))
                        outPrimary = softSrgbHighlightRollCPU(RollAnalyzer.rec2020ToSrgbLin(wC), knee: 0.85)
                    }

                    if unclippedW < 0.999 {
                        let t = simd_clamp(negLin / baseVec, SIMD3<Float>(repeating: 1e-4), SIMD3<Float>(repeating: 1.0))
                        let d = SIMD3<Float>(-logf(t.x), -logf(t.y), -logf(t.z))
                        let nr = min(d.x / max(u.spanRGB.x, 1e-3), 2.5)
                        let ng = min(d.y / max(u.spanRGB.y, 1e-3), 2.5)
                        let nb = min(d.z / max(u.spanRGB.z, 1e-3), 2.5)
                        var outClipped = SIMD3<Float>(
                            expf(min((-4.22 + 1.28 * ng + 1.92 * nb + 0.25 * nr) * refExp, 12.0)),
                            expf(min((-3.58 + 1.32 * ng + 0.98 * nb) * refExp, 12.0)),
                            expf(min((-3.72 - 0.25 * ng + 2.52 * nb) * refExp, 12.0))
                        ) * sharpenFactor
                        if doWB { outClipped *= wbNorm }
                        outClipped *= expGain
                        outClipped = applyHighlightsShadowsCPU(outClipped, lumaW: srgbLuma)
                        outClipped = simd_clamp(outClipped, .zero, SIMD3<Float>(repeating: 1.0))
                        outLin = simd_mix(outClipped, outPrimary, SIMD3<Float>(repeating: unclippedW))
                    } else {
                        outLin = outPrimary
                    }
                }

                if bAdj < -1e-5 {
                    let bp = -bAdj * 0.035
                    outLin = simd_max(outLin - SIMD3<Float>(repeating: bp), .zero) / max(1.0 - bp, 0.5)
                } else if bAdj > 1e-5 {
                    let w = SIMD3<Float>(repeating: 1.0) - simd_clamp(outLin * 4.0, .zero, SIMD3<Float>(repeating: 1.0))
                    outLin = outLin + w * (bAdj * 0.025)
                }

                if model == 2 {
                    let bwWeights = isNeutralBW ? srgbLuma : panchroLuma
                    let luma = simd_dot(simd_clamp(outLin, .zero, SIMD3<Float>(repeating: 1.0)), bwWeights)
                    outLin = SIMD3<Float>(repeating: luma)
                } else if abs(satAdj) > 1e-5 {
                    let luma = simd_dot(simd_clamp(outLin, .zero, SIMD3<Float>(repeating: 1.0)), srgbLuma)
                    outLin = simd_max(simd_mix(SIMD3<Float>(repeating: luma), outLin, SIMD3<Float>(repeating: max(0.0, 1.0 + satAdj))), .zero)
                }

                var rgb = SIMD3<Float>(
                    RollAnalyzer.linToSrgb(outLin.x),
                    RollAnalyzer.linToSrgb(outLin.y),
                    RollAnalyzer.linToSrgb(outLin.z)
                )

                if model == 2 {
                    let l0 = applyScurveCPU(rgb.x, strength: 0.12, inflection: 0.38)
                    let l1 = softShoulderScalarCPU(l0, 0.92, 0.996)
                    rgb = SIMD3<Float>(repeating: l1)
                }

                if abs(contrast) > 1e-5 {
                    if contrast > 0 {
                        let s = contrast * 0.65
                        let rgbS = SIMD3<Float>(
                            applyScurveCPU(rgb.x, strength: s, inflection: 0.48),
                            applyScurveCPU(rgb.y, strength: s, inflection: 0.48),
                            applyScurveCPU(rgb.z, strength: s, inflection: 0.48)
                        )
                        let l0 = max(simd_dot(rgb, srgbLuma), 1e-4)
                        let l1 = applyScurveCPU(l0, strength: s, inflection: 0.48)
                        let rgbL = simd_clamp(rgb * (l1 / l0), .zero, SIMD3<Float>(repeating: 1.0))
                        rgb = simd_mix(rgbL, rgbS, SIMD3<Float>(repeating: 0.30))
                    } else {
                        rgb = simd_mix(rgb, SIMD3<Float>(repeating: 0.48), SIMD3<Float>(repeating: -contrast * 0.45))
                    }
                }

                if model == 2 {
                    let l = simd_dot(rgb, srgbLuma)
                    rgb = SIMD3<Float>(repeating: l)
                }

                rgb = simd_clamp(safeFinite(rgb), .zero, SIMD3<Float>(repeating: 1.0))
                outputPtr[oIdx]     = UInt16(rgb.x * 65535.0 + 0.5)
                outputPtr[oIdx + 1] = UInt16(rgb.y * 65535.0 + 0.5)
                outputPtr[oIdx + 2] = UInt16(rgb.z * 65535.0 + 0.5)
                outputPtr[oIdx + 3] = 65535
            }
        }
    }

    /// 1-Click Neutral White Balance solver: finds integer `(temperature, tint)` in `[-100, 100]^2`
    /// that renders the sampled negative patch neutral through the exact 1x1 Swift CPU pipeline
    /// (bit-exact parity with Web Studio `UnmaskConverter.solveNeutralWhiteBalance`).
    public func solveNeutralWhiteBalance(
        sampleRgbLin: SIMD3<Float>,
        stats: ChannelDensityStats,
        recipe: FilmEditRecipe,
        rollAdjustedStats: ChannelDensityStats? = nil
    ) -> NeutralWBSolution {
        guard sampleRgbLin.x.isFinite, sampleRgbLin.y.isFinite, sampleRgbLin.z.isFinite else {
            return NeutralWBSolution(
                ok: false, reason: .invalidSample,
                temperature: recipe.temperature, tint: recipe.tint,
                beforeRgb: .zero, afterRgb: .zero, clamped: false
            )
        }
        guard recipe.conversionModel != .blackAndWhite else {
            return NeutralWBSolution(
                ok: false, reason: .bwMode,
                temperature: recipe.temperature, tint: recipe.tint,
                beforeRgb: .zero, afterRgb: .zero, clamped: false
            )
        }

        let activeStats = rollAdjustedStats ?? stats
        let px1: [Float] = [
            RollAnalyzer.linToExtendedSrgb(sampleRgbLin.x),
            RollAnalyzer.linToExtendedSrgb(sampleRgbLin.y),
            RollAnalyzer.linToExtendedSrgb(sampleRgbLin.z),
            1.0
        ]
        var evalRec = recipe
        evalRec.isConverted = true
        evalRec.sharpness = 0.0
        evalRec.flipHorizontal = false
        evalRec.rotationQuarterTurns = 0
        evalRec.crop = nil
        evalRec.straightenDegrees = 0.0
        evalRec.linearInput = false

        var u = buildUniforms(
            recipe: evalRec,
            stats: activeStats,
            inputIsLinear: false,
            autoPreviewSharp: 0.0,
            ignoreCrop: true
        )

        var outBuf = Array<UInt16>(repeating: 0, count: 4)
        func evalOne(_ tempVal: Double, _ tintVal: Double) -> SIMD3<Double> {
            u.color.y = Self.finite(Float(tempVal / 100.0), fallback: 0.0, min: -2.0, max: 2.0)
            u.color.z = Self.finite(Float(tintVal / 100.0), fallback: 0.0, min: -2.0, max: 2.0)
            outBuf.withUnsafeMutableBufferPointer { ptr in
                Self.renderCPUFallback(
                    inputFloats: px1,
                    srcWidth: 1,
                    srcHeight: 1,
                    outWidth: 1,
                    outHeight: 1,
                    uniforms: u,
                    outputPtr: ptr
                )
            }
            return SIMD3<Double>(
                Double(outBuf[0]) / 65535.0,
                Double(outBuf[1]) / 65535.0,
                Double(outBuf[2]) / 65535.0
            )
        }

        let startTemp = min(max(recipe.temperature.isFinite ? recipe.temperature : 0.0, -100.0), 100.0).rounded()
        let startTint = min(max(recipe.tint.isFinite ? recipe.tint : 0.0, -100.0), 100.0).rounded()
        let beforeRgb = evalOne(startTemp, startTint)

        if max(beforeRgb.x, max(beforeRgb.y, beforeRgb.z)) < 0.04 {
            return NeutralWBSolution(
                ok: false, reason: .tooDark,
                temperature: startTemp, tint: startTint,
                beforeRgb: beforeRgb, afterRgb: beforeRgb, clamped: false
            )
        }
        if min(beforeRgb.x, min(beforeRgb.y, beforeRgb.z)) > 0.96 {
            return NeutralWBSolution(
                ok: false, reason: .tooBright,
                temperature: startTemp, tint: startTint,
                beforeRgb: beforeRgb, afterRgb: beforeRgb, clamped: false
            )
        }

        func evalLoss(_ tempVal: Double, _ tintVal: Double) -> (err: Double, rgb: SIMD3<Double>) {
            let rgb = evalOne(tempVal, tintVal)
            let dr = rgb.x - rgb.y
            let db = rgb.z - rgb.y
            let tN = tempVal / 100.0
            let nN = tintVal / 100.0
            return (dr * dr + db * db + 1e-6 * (tN * tN + nN * nN), rgb)
        }

        let steps: [Double] = [32.0, 16.0, 8.0, 4.0, 2.0, 1.0]
        let dirs: [(Double, Double)] = [
            (-1, -1), (0, -1), (1, -1),
            (-1,  0),          (1,  0),
            (-1,  1), (0,  1), (1,  1)
        ]

        func descend(from seedTemp: Double, _ seedTint: Double) -> (temp: Double, tint: Double, err: Double) {
            var curT = seedTemp
            var curN = seedTint
            var cur = evalLoss(curT, curN)
            for step in steps {
                for _ in 0..<6 {
                    var bestT = curT
                    var bestN = curN
                    var best = cur
                    for (dx, dy) in dirs {
                        let nt = min(max(curT + dx * step, -100.0), 100.0)
                        let nn = min(max(curN + dy * step, -100.0), 100.0)
                        if nt == curT && nn == curN { continue }
                        let cand = evalLoss(nt, nn)
                        if cand.err < best.err {
                            bestT = nt
                            bestN = nn
                            best = cand
                        }
                    }
                    if bestT == curT && bestN == curN { break }
                    curT = bestT
                    curN = bestN
                    cur = best
                }
            }
            return (curT, curN, cur.err)
        }

        var bestSol = descend(from: startTemp, startTint)
        if startTemp != 0.0 || startTint != 0.0 {
            let zeroSol = descend(from: 0.0, 0.0)
            if zeroSol.err < bestSol.err {
                bestSol = zeroSol
            }
        }

        let finalTemp = bestSol.temp.rounded()
        let finalTint = bestSol.tint.rounded()
        let afterRgb = evalOne(finalTemp, finalTint)
        return NeutralWBSolution(
            ok: true,
            reason: nil,
            temperature: finalTemp,
            tint: finalTint,
            beforeRgb: beforeRgb,
            afterRgb: afterRgb,
            clamped: abs(finalTemp) >= 100.0 || abs(finalTint) >= 100.0
        )
    }

    internal func computeHistogram(from cgImage: CGImage) -> HistogramData {
        let histW = 160
        let histH = 120
        var rawBytes = Array<UInt8>(repeating: 0, count: histW * histH * 4)

        let drew = rawBytes.withUnsafeMutableBytes { rawBuf -> Bool in
            guard let base = rawBuf.baseAddress,
                  let context = CGContext(
                      data: base,
                      width: histW,
                      height: histH,
                      bitsPerComponent: 8,
                      bytesPerRow: histW * 4,
                      space: displayColorSpace,
                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                  ) else {
                return false
            }
            context.draw(cgImage, in: CGRect(x: 0, y: 0, width: histW, height: histH))
            return true
        }
        guard drew else { return .empty }

        var rBins = Array<Float>(repeating: 0, count: 64)
        var gBins = Array<Float>(repeating: 0, count: 64)
        var bBins = Array<Float>(repeating: 0, count: 64)
        var lBins = Array<Float>(repeating: 0, count: 64)

        let x0 = Int(Double(histW) * 0.06)
        let x1 = Int(Double(histW) * 0.94)
        let y0 = Int(Double(histH) * 0.06)
        let y1 = Int(Double(histH) * 0.94)

        // Exclude near-white inverted film-holder surround in the outer 18% perimeter band while preserving
        // true interior highlights inside the central 64%.
        let innerX0 = Int(Double(histW) * 0.18)
        let innerX1 = Int(Double(histW) * 0.82)
        let innerY0 = Int(Double(histH) * 0.18)
        let innerY1 = Int(Double(histH) * 0.82)

        for y in y0..<y1 {
            for x in x0..<x1 {
                let idx = (y * histW + x) * 4
                let r8 = rawBytes[idx]
                let g8 = rawBytes[idx + 1]
                let b8 = rawBytes[idx + 2]
                let inPerimeter = (x < innerX0 || x >= innerX1 || y < innerY0 || y >= innerY1)
                if inPerimeter && r8 >= 250 && g8 >= 250 && b8 >= 250 {
                    continue
                }
                let r = Int(r8) >> 2
                let g = Int(g8) >> 2
                let b = Int(b8) >> 2
                let l = min(63, max(0, (r * 30 + g * 59 + b * 11) / 100))

                rBins[r] += 1
                gBins[g] += 1
                bBins[b] += 1
                lBins[l] += 1
            }
        }

        let maxVal = max(
            rBins.max() ?? 1,
            max(gBins.max() ?? 1, max(bBins.max() ?? 1, lBins.max() ?? 1))
        )
        let norm = max(maxVal, 1.0)

        for i in 0..<64 {
            rBins[i] /= norm
            gBins[i] /= norm
            bBins[i] /= norm
            lBins[i] /= norm
        }

        return HistogramData(redBins: rBins, greenBins: gBins, blueBins: bBins, lumaBins: lBins)
    }

    // MARK: - Metal Compute Shader (Camera-Agnostic Rec.2020 Power-Law Film Inversion Engine)
    private static let metalShaderSource = """
    #include <metal_stdlib>
    using namespace metal;

    struct ShaderUniforms {
        float4 baseRGB;      // baseR, baseG, baseB, pad
        float4 medianRGB;    // medianR, medianG, medianB (linear Rec.2020 transmittance median), hasCustomBase
        float4 spanRGB;      // spanR, spanG, spanB, redUnclippedRatio
        float4 expsRGB;      // expR, expG, expB, refExponent
        float4 fittedExps;   // fittedExpR, fittedExpG, fittedExpB, hasFittedReference
        float4 fittedLevels; // fittedLevelR, fittedLevelG, fittedLevelB, sharpness
        float4 tonal;        // exposure, contrast, highlights, shadows
        float4 color;        // blacks, temperature, tint, saturation
        float4 flags;        // inputIsLinear, autoPreviewSharp, isNeutralSilverBW, linearInput
        int4 modes;          // conversionModel, isConverted, flipHorizontal, rotationQuarterTurns
        float4 cropRect;     // cropX, cropY, cropW, cropH
        float4 straighten;   // cosT, sinT, inscribeScale, active
    };

    inline float3 safeFinite(float3 x) {
        return select(float3(0.0f), x, isfinite(x));
    }

    inline float3 srgbToLin(float3 x) {
        float3 c = clamp(safeFinite(x), 0.0f, 1.0f);
        float3 lo = c / 12.92f;
        float3 hi = pow((c + 0.055f) / 1.055f, float3(2.4f));
        return select(hi, lo, c <= 0.04045f);
    }

    // Signed extended IEC 61966-2-1 inverse sRGB: preserves >1.0 headroom & <0.0 wide-gamut values
    inline float3 srgbToLinExtended(float3 x) {
        float3 fx = safeFinite(x);
        float3 a = abs(fx);
        float3 lo = a / 12.92f;
        float3 hi = pow((a + 0.055f) / 1.055f, float3(2.4f));
        float3 mag = select(hi, lo, a <= 0.04045f);
        return copysign(mag, fx);
    }

    inline float3 linToSrgb(float3 x) {
        float3 c = clamp(safeFinite(x), 0.0f, 1.0f);
        float3 lo = 12.92f * c;
        float3 hi = 1.055f * pow(max(c, float3(1e-7f)), float3(1.0f / 2.4f)) - 0.055f;
        return select(hi, lo, c <= 0.0031308f);
    }

    inline float3 linToSrgbOpen(float3 x) {
        float3 c = max(safeFinite(x), float3(0.0f));
        float3 lo = 12.92f * c;
        float3 hi = 1.055f * pow(max(c, float3(1e-7f)), float3(1.0f / 2.4f)) - 0.055f;
        return select(hi, lo, c <= 0.0031308f);
    }

    inline float3 softSubtract(float3 x, float3 d, float3 e) {
        float3 u = x - d;
        float3 ss = 0.5f * (u + sqrt(u * u + e * e));
        return select(ss, max(x, float3(0.0f)), d <= 1e-6f);
    }

    inline float3 softShoulder(float3 v, float knee, float ceiling) {
        float3 over = max(v - float3(knee), float3(0.0f));
        float head = ceiling - knee;
        return min(v, float3(knee)) + head * (over / (over + float3(head)));
    }

    inline float softShoulderScalar(float v, float knee, float ceiling) {
        if (v <= knee) return v;
        float over = v - knee;
        float head = ceiling - knee;
        return knee + head * (over / (over + head));
    }

    inline float3 softSrgbHighlightRoll(float3 c, float knee) {
        float3 p = max(safeFinite(c), float3(0.0f));
        float maxC = max(p.r, max(p.g, p.b));
        if (maxC <= knee) return p;
        float Y = dot(p, float3(0.2126f, 0.7152f, 0.0722f));
        float desat = smoothstep(0.90f, 1.75f, maxC) * 0.35f;
        p = mix(p, float3(Y), desat);
        return softShoulder(p, knee, 0.996f);
    }

    inline float3 decodeNeg(float3 raw, float inputIsLinear, float linearInput) {
        if (inputIsLinear > 0.5f) return safeFinite(raw);
        if (linearInput > 0.5f) return max(safeFinite(raw), float3(0.0f));
        return srgbToLinExtended(raw);
    }

    inline float3 sampleBilinearTex(texture2d<float, access::read> inTex, float px, float py, uint inW, uint inH) {
        int maxX = int(inW) - 1;
        int maxY = int(inH) - 1;
        int x0 = clamp(int(floor(px)), 0, maxX);
        int y0 = clamp(int(floor(py)), 0, maxY);
        int x1 = min(x0 + 1, maxX);
        int y1 = min(y0 + 1, maxY);
        float fx = clamp(px - float(x0), 0.0f, 1.0f);
        float fy = clamp(py - float(y0), 0.0f, 1.0f);
        float3 c00 = inTex.read(uint2(x0, y0)).rgb;
        float3 c10 = inTex.read(uint2(x1, y0)).rgb;
        float3 c01 = inTex.read(uint2(x0, y1)).rgb;
        float3 c11 = inTex.read(uint2(x1, y1)).rgb;
        float3 top = mix(c00, c10, fx);
        float3 bot = mix(c01, c11, fx);
        return mix(top, bot, fy);
    }

    inline float3 srgbLinToRec2020(float3 s) {
        return float3(
            dot(s, float3(0.6274040f, 0.3292820f, 0.0433136f)),
            dot(s, float3(0.0690970f, 0.9195400f, 0.0113612f)),
            dot(s, float3(0.0163916f, 0.0880132f, 0.8955950f))
        );
    }

    inline float3 rec2020ToSrgbLin(float3 w) {
        return float3(
            dot(w, float3( 1.6604910f, -0.5876411f, -0.0728499f)),
            dot(w, float3(-0.1245505f,  1.1328999f, -0.0083494f)),
            dot(w, float3(-0.0181508f, -0.1005789f,  1.1187297f))
        );
    }

    inline float3 applyScurve(float3 x, float strength, float inflection) {
        float3 low = inflection * pow(clamp(x / max(inflection, 0.001f), 0.0f, 1.0f), float3(1.0f + strength));
        float3 high = 1.0f - (1.0f - inflection) * pow(clamp((1.0f - x) / max(1.0f - inflection, 0.001f), 0.0f, 1.0f), float3(1.0f + strength));
        return select(low, high, x > inflection);
    }

    // Calibrated natural cubic print-tone spline in sRGB-gamma working space
    // Control points: (0, 0), (0.0397505754, 0.0201717714), (0.5466974543, 0.6941997473), (1, 1)
    inline float printToneSpline(float t) {
        float x = clamp(t, 0.0f, 1.0f);
        float x0, x1, y0, y1, m0, m1;
        if (x <= 0.0397505754f) {
            x0 = 0.0f;           x1 = 0.0397505754f;
            y0 = 0.0f;           y1 = 0.0201717714f;
            m0 = 0.0f;           m1 = 6.2215828455f;
        } else if (x <= 0.5466974543f) {
            x0 = 0.0397505754f;  x1 = 0.5466974543f;
            y0 = 0.0201717714f;  y1 = 0.6941997473f;
            m0 = 6.2215828455f;  m1 = -3.6885610019f;
        } else {
            x0 = 0.5466974543f;  x1 = 1.0f;
            y0 = 0.6941997473f;  y1 = 1.0f;
            m0 = -3.6885610019f; m1 = 0.0f;
        }
        float h = x1 - x0;
        float a = (x1 - x) / h;
        float b = (x - x0) / h;
        float val = a * y0 + b * y1 + ((a * a * a - a) * m0 + (b * b * b - b) * m1) * (h * h / 6.0f);
        return clamp(val, 0.0f, 1.0f);
    }

    inline float3 printToneCurve(float3 g) {
        return float3(printToneSpline(g.x), printToneSpline(g.y), printToneSpline(g.z));
    }

    // Pre-clip monotonic Highlights recovery / boost + hue-preserving Shadows lift / deepen in linear light
    // Calibrated for the 1/24 (~0.042) linear midtone anchor -> 0.76 highlight clip working scale
    inline float3 applyHighlightsShadows(float3 lin, float hAdj, float sAdj, float3 lumaW) {
        float3 c = min(max(safeFinite(lin), float3(0.0f)), float3(1e4f));
        if (abs(hAdj) > 1e-5f) {
            if (hAdj < 0.0f) {
                float3 excess = max(c - float3(0.06f), float3(0.0f));
                c = min(c, float3(0.06f)) + excess / (float3(1.0f) + (-hAdj * 4.5f) * excess);
            } else {
                float Y = max(dot(c, lumaW), 1e-6f);
                float hw = smoothstep(0.06f, 0.35f, Y);
                c *= exp2(hAdj * 1.15f * hw);
            }
        }
        if (abs(sAdj) > 1e-5f) {
            float Y = max(dot(c, lumaW), 1e-6f);
            float sw = pow(1.0f - clamp(Y / (Y + 0.07f), 0.0f, 1.0f), 1.7f);
            c *= exp2(sAdj * 1.6f * sw);
        }
        return min(safeFinite(c), float3(1e4f));
    }

    kernel void processFilmNegative(
        texture2d<float, access::read> inTex [[texture(0)]],
        texture2d<float, access::write> outTex [[texture(1)]],
        constant ShaderUniforms &u [[buffer(0)]],
        uint2 gid [[thread_position_in_grid]]
    ) {
        uint outW = outTex.get_width();
        uint outH = outTex.get_height();
        if (gid.x >= outW || gid.y >= outH) {
            return;
        }

        uint inW = inTex.get_width();
        uint inH = inTex.get_height();
        int turns = u.modes.w;
        uint rotW = (turns == 1 || turns == 3) ? inH : inW;
        uint rotH = (turns == 1 || turns == 3) ? inW : inH;

        // Map cropped output pixel center into full post-rotation/flip pixel grid
        float outU = (float(gid.x) + 0.5f) / float(outW);
        float outV = (float(gid.y) + 0.5f) / float(outH);
        float fullU = u.cropRect.x + outU * u.cropRect.z;
        float fullV = u.cropRect.y + outV * u.cropRect.w;

        float3 rawRGB;
        uint sx;
        uint sy;
        if (u.straighten.w > 0.5f) {
            float dispW = float(rotW);
            float dispH = float(rotH);
            float inscribeScale = max(u.straighten.z, 1.0f);
            float dx = (fullU - 0.5f) * dispW / inscribeScale;
            float dy = (fullV - 0.5f) * dispH / inscribeScale;
            float sxDisp =  dx * u.straighten.x + dy * u.straighten.y;
            float syDisp = -dx * u.straighten.y + dy * u.straighten.x;
            float uDisp = clamp(0.5f + sxDisp / dispW, 0.0f, 1.0f);
            float vDisp = clamp(0.5f + syDisp / dispH, 0.0f, 1.0f);
            float fu = (u.modes.z == 1) ? (1.0f - uDisp) : uDisp;
            float fv = vDisp;
            float texU = fu;
            float texV = fv;
            if (turns == 1) {
                texU = fv;
                texV = 1.0f - fu;
            } else if (turns == 2) {
                texU = 1.0f - fu;
                texV = 1.0f - fv;
            } else if (turns == 3) {
                texU = 1.0f - fv;
                texV = fu;
            }
            float px = texU * float(inW) - 0.5f;
            float py = texV * float(inH) - 0.5f;
            rawRGB = sampleBilinearTex(inTex, px, py, inW, inH);
            sx = uint(clamp(int(floor(px + 0.5f)), 0, int(inW) - 1));
            sy = uint(clamp(int(floor(py + 0.5f)), 0, int(inH) - 1));
        } else {
            int fullX = clamp(int(floor(fullU * float(rotW))), 0, int(rotW) - 1);
            int fullY = clamp(int(floor(fullV * float(rotH))), 0, int(rotH) - 1);

            // Flip display-horizontally FIRST so "Flip Horizontal" always mirrors left<->right regardless of rotation
            uint gx = (u.modes.z == 1) ? ((rotW - 1u) - uint(fullX)) : uint(fullX);
            uint gy = uint(fullY);

            sx = gx;
            sy = gy;
            if (turns == 1) {
                sx = gy;
                sy = (inH - 1u) - gx;
            } else if (turns == 2) {
                sx = (inW - 1u) - gx;
                sy = (inH - 1u) - gy;
            } else if (turns == 3) {
                sx = (inW - 1u) - gy;
                sy = gx;
            }

            sx = min(sx, inW - 1u);
            sy = min(sy, inH - 1u);
            rawRGB = inTex.read(uint2(sx, sy)).rgb;
        }

        // Unconverted negative ("Before" view)
        if (u.modes.y == 0) {
            float3 safeRaw = safeFinite(rawRGB);
            float3 disp = (u.flags.x > 0.5f || u.flags.w > 0.5f)
                ? linToSrgb(clamp(safeRaw, 0.0f, 1.0f))
                : clamp(safeRaw, 0.0f, 1.0f);
            outTex.write(float4(disp, 1.0f), gid);
            return;
        }

        // 1. Decode to extended linear sRGB (preserves >1.0 headroom & <0.0 wide-gamut colors)
        float3 negLin = decodeNeg(rawRGB, u.flags.x, u.flags.w);

        // 2. Halo-controlled, luminance-weighted capture sharpening (skipped completely when sharpGain == 0)
        float userSharp = u.fittedLevels.w;
        float sharpGain = (userSharp >= 0.0f)
            ? (u.flags.y + userSharp * 0.55f)
            : max(u.flags.y + userSharp * 0.55f, -0.55f);
        float sharpenFactor = 1.0f;
        if (abs(sharpGain) > 1e-4f) {
            const float3 lw = float3(0.35f, 0.55f, 0.10f);
            float cL = max(dot(max(negLin, float3(0.0f)), lw), 1e-4f);
            float3 nL = decodeNeg(inTex.read(uint2(max(sx, 1u) - 1u, sy)).rgb, u.flags.x, u.flags.w);
            float3 nR = decodeNeg(inTex.read(uint2(min(sx + 1u, inW - 1u), sy)).rgb, u.flags.x, u.flags.w);
            float3 nU = decodeNeg(inTex.read(uint2(sx, max(sy, 1u) - 1u)).rgb, u.flags.x, u.flags.w);
            float3 nD = decodeNeg(inTex.read(uint2(sx, min(sy + 1u, inH - 1u))).rgb, u.flags.x, u.flags.w);
            float bL = max(0.25f * dot(max(nL + nR + nU + nD, float3(0.0f)), lw), 1e-4f);
            float logDetail = log(bL / cL);
            sharpenFactor = exp(0.22f * tanh(logDetail / 0.22f) * sharpGain);
        }

        // Precompute luminance-preserving White Balance gains (in Rec.2020) and Exposure
        const float3 r2020Luma   = float3(0.2627f, 0.6780f, 0.0593f);
        const float3 srgbLuma    = float3(0.2126f, 0.7152f, 0.0722f);
        const float3 panchroLuma = float3(0.30f, 0.60f, 0.10f);
        bool isNeutralBW = (u.flags.z > 0.5f);
        float temp = u.color.y * 0.35f;
        float tint = u.color.z * 0.30f;
        bool doWB = (abs(temp) > 1e-5f || abs(tint) > 1e-5f);
        float3 wbNorm = float3(1.0f);
        if (doWB) {
            float3 wb = float3(exp(temp + tint * 0.30f), exp(-tint * 0.65f), exp(-temp + tint * 0.30f));
            wbNorm = wb / max(dot(wb, r2020Luma), 1e-4f);
        }
        float expGain = (abs(u.tonal.x) > 1e-5f) ? exp2(u.tonal.x * 2.0f) : 1.0f;

        float refExp = max(u.expsRGB.w, 0.2f);
        float hAdj = u.tonal.z;
        float sAdj = u.tonal.w;
        float3 outLin;

        if (u.fittedExps.w > 0.5f) {
            // Direct fitted exponents from a user-supplied reference positive
            float3 t = clamp(negLin / max(u.baseRGB.xyz, float3(0.01f)), 1e-4f, 1.0f);
            float3 d = -log(t);
            outLin = u.fittedLevels.xyz * exp(min(d * u.fittedExps.xyz * refExp, float3(12.0f))) * sharpenFactor;
            if (doWB) { outLin *= wbNorm; }
            outLin *= expGain;
            outLin = applyHighlightsShadows(outLin, hAdj, sAdj, srgbLuma);
            outLin = clamp(outLin, 0.0f, 1.0f);
        } else {
            // Camera-agnostic Rec.2020 Working-Space Film Negative Inversion:
            //   1. Linear sRGB -> Linear Rec.2020
            //   2. Per-channel power law normalised to frame (or roll) Rec.2020 transmittance median -> 1/24 midtone anchor
            //   3. Shared Dmin-aware soft-toe shadow floor subtraction (spanG-gated for flat pastel crops)
            //   4. Linear-light WB, Exposure, Highlights (pre-clip recovery), Shadows (hue-preserving)
            //   5. Mode 0/2: Extended sRGB + 0.90 highlight shoulder + natural cubic print-tone spline
            //      Mode 1:   Exposure-matched Soft curve (0.58 shoulder + 0.55*pow(g,0.88) + 0.45*spline)
            //   6. Linear Rec.2020 -> Linear sRGB + gamut-safe highlight rolloff above 0.85
            float3 neg2020 = max(srgbLinToRec2020(negLin), float3(1e-6f));
            float3 refMed  = max(u.medianRGB.xyz, float3(1e-5f));
            float3 baseExps = isNeutralBW ? float3(1.50f, 1.50f, 1.50f) : float3(2.04f, 1.50f, 1.29f);
            float3 powerExps = baseExps * refExp;
            float3 inv2020 = ((1.0f / 24.0f) * sharpenFactor) * pow(neg2020 / refMed, -powerExps);
            inv2020 = min(safeFinite(inv2020), float3(1e4f));

            // Shared Dmin-aware soft-toe shadow floor subtraction
            float3 base2020 = max(srgbLinToRec2020(max(u.baseRGB.xyz, float3(0.01f))), float3(1e-5f));
            float3 baseFloor = min((1.0f / 24.0f) * pow(base2020 / refMed, -powerExps), float3(1e4f));
            float targetFloor = (u.modes.x == 2) ? 0.0032f : 0.0042f;
            float drWeight = smoothstep(0.50f, 1.15f, u.spanRGB.y);
            float3 floorSub = clamp(max(baseFloor - float3(targetFloor), float3(0.0f)) * (0.92f * drWeight), float3(0.0f), float3(0.032f));
            float3 toeE = min(floorSub * 0.45f, float3(0.0045f));
            float avgSub = dot(floorSub, r2020Luma);
            float compGain = 1.0f / max(1.0f - avgSub * 1.1f, 0.92f);
            inv2020 = min(softSubtract(inv2020, floorSub, toeE) * compGain, float3(1e4f));

            if (doWB) { inv2020 *= wbNorm; }
            inv2020 *= expGain;
            inv2020 = applyHighlightsShadows(inv2020, hAdj, sAdj, r2020Luma);

            float3 outPrimary;
            if (u.modes.x == 1) {
                // Mode 1: Exposure-matched Soft editorial matte print curve
                float3 gSoft = softShoulder(linToSrgbOpen(inv2020) / 0.8854460194f, 0.58f, 1.0f);
                float3 lifted = select(pow(max(gSoft, float3(1e-7f)), float3(0.88f)), float3(0.0f), gSoft <= 0.0f);
                gSoft = clamp(0.55f * lifted + 0.45f * printToneCurve(gSoft), 0.0f, 1.0f);
                outPrimary = softSrgbHighlightRoll(rec2020ToSrgbLin(srgbToLin(gSoft)), 0.85f);
            } else {
                // Mode 0 (Colour) & Mode 2 (B&W): Highlight headroom scale + 0.90 shoulder + natural cubic print-tone spline
                float3 g2020 = softShoulder(linToSrgbOpen(inv2020) / 0.8854460194f, 0.90f, 1.0f);
                g2020 = printToneCurve(g2020);
                outPrimary = softSrgbHighlightRoll(rec2020ToSrgbLin(srgbToLin(g2020)), 0.85f);
            }

            // Fallback ONLY for heavily clipped Red 8-bit JPEG scans (unclippedWeight == 1.0 for all RAW/16-bit scans)
            float unclippedWeight = clamp(u.spanRGB.w, 0.0f, 1.0f);
            if (unclippedWeight < 0.999f) {
                float3 t = clamp(negLin / max(u.baseRGB.xyz, float3(0.01f)), 1e-4f, 1.0f);
                float3 d = -log(t);
                float nr = min(d.r / max(u.spanRGB.x, 1e-3f), 2.5f);
                float ng = min(d.g / max(u.spanRGB.y, 1e-3f), 2.5f);
                float nb = min(d.b / max(u.spanRGB.z, 1e-3f), 2.5f);
                float logR_c = -4.22f + 1.28f * ng + 1.92f * nb + 0.25f * nr;
                float logG_c = -3.58f + 1.32f * ng + 0.98f * nb;
                float logB_c = -3.72f - 0.25f * ng + 2.52f * nb;
                float3 outClipped = exp(min(float3(logR_c, logG_c, logB_c) * refExp, float3(12.0f))) * sharpenFactor;
                if (doWB) { outClipped *= wbNorm; }
                outClipped *= expGain;
                outClipped = applyHighlightsShadows(outClipped, hAdj, sAdj, srgbLuma);
                outClipped = clamp(outClipped, 0.0f, 1.0f);
                outLin = mix(outClipped, outPrimary, unclippedWeight);
            } else {
                outLin = outPrimary;
            }
        }

        // 3. Linear-light Black Point
        float bAdj = u.color.x;
        if (bAdj < -1e-5f) {
            float bp = -bAdj * 0.035f;
            outLin = max(outLin - float3(bp), float3(0.0f)) / max(1.0f - bp, 0.5f);
        } else if (bAdj > 1e-5f) {
            outLin = outLin + bAdj * 0.025f * (float3(1.0f) - clamp(outLin * 4.0f, 0.0f, 1.0f));
        }

        // 4. B&W Panchromatic/Neutral Luminance or Linear-Light Saturation
        if (u.modes.x == 2) {
            float3 bwWeights = isNeutralBW ? srgbLuma : panchroLuma;
            float lumaLin = dot(clamp(outLin, 0.0f, 1.0f), bwWeights);
            outLin = float3(lumaLin);
        } else if (abs(u.color.w) > 1e-5f) {
            float lumaLin = dot(clamp(outLin, 0.0f, 1.0f), srgbLuma);
            float satFactor = max(0.0f, 1.0f + u.color.w);
            outLin = max(mix(float3(lumaLin), outLin, satFactor), float3(0.0f));
        }

        // 5. Display sRGB encoding + Silver-Gelatin Grade 2.5 print curve (B&W) + user Contrast S-curve
        float3 rgb = linToSrgb(clamp(outLin, 0.0f, 1.0f));

        if (u.modes.x == 2) {
            float l = applyScurve(float3(rgb.x), 0.12f, 0.38f).x;
            l = softShoulderScalar(l, 0.92f, 0.996f);
            rgb = float3(l);
        }

        float contrast = u.tonal.y;
        if (abs(contrast) > 1e-5f) {
            if (contrast > 0.0f) {
                float3 rgbS = applyScurve(rgb, contrast * 0.65f, 0.48f);
                float l0 = max(dot(rgb, srgbLuma), 1e-4f);
                float l1 = applyScurve(float3(l0), contrast * 0.65f, 0.48f).x;
                float3 rgbL = clamp(rgb * (l1 / l0), 0.0f, 1.0f);
                rgb = mix(rgbL, rgbS, 0.30f);
            } else {
                rgb = mix(rgb, float3(0.48f), -contrast * 0.45f);
            }
        }

        if (u.modes.x == 2) {
            float finalLuma = dot(rgb, srgbLuma);
            rgb = float3(finalLuma);
        }

        outTex.write(float4(clamp(safeFinite(rgb), 0.0f, 1.0f), 1.0f), gid);
    }
    """
}
