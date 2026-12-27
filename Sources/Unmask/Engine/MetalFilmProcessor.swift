import Foundation
import Metal
import AppKit
import ImageIO
import UniformTypeIdentifiers
import simd

public struct ShaderUniforms {
    /// x: baseR, y: baseG, z: baseB, w: rtNorm995
    public var baseRGB: SIMD4<Float> = .zero
    /// x: medianR, y: medianG, z: medianB (Rec.2020 linear reference input), w: hasCustomBase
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
    /// x: inputIsLinear (1 or 0), y: autoPreviewSharp (0..0.15), z: isNeutralSilverBW (1 or 0), w: 0
    public var flags: SIMD4<Float> = .zero
    /// x: conversionModel (0=Colour/RT, 1=Colour Soft, 2=B&W), y: isConverted, z: flipHorizontal, w: rotationQuarterTurns
    public var modes: SIMD4<Int32> = .zero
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

    @inline(__always)
    private static func finite(_ v: Float, fallback: Float, min lo: Float, max hi: Float) -> Float {
        guard v.isFinite else { return fallback }
        return Swift.min(Swift.max(v, lo), hi)
    }

    public func buildUniforms(
        recipe: FilmEditRecipe,
        stats: ChannelDensityStats,
        inputIsLinear: Bool = false,
        autoPreviewSharp: Float = 0.0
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
            Self.finite(stats.rtNorm995, fallback: 0.015, min: 1e-5, max: 1e4)
        )

        // Rec.2020 linear reference input (maps to 1/24 in the power-law inversion).
        // True silver B&W negatives (no C-41 orange mask) use equal (1.50, 1.50, 1.50) exponents to avoid split-toning.
        let neutralBW = RollAnalyzer.isNeutralSilverBW(stats)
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

        u.fittedExps = SIMD4<Float>(
            Self.finite(stats.fittedExpR, fallback: 3.85, min: 0.1, max: 25.0),
            Self.finite(stats.fittedExpG, fallback: 2.41, min: 0.1, max: 25.0),
            Self.finite(stats.fittedExpB, fallback: 1.65, min: 0.1, max: 25.0),
            stats.hasFittedReference ? 1.0 : 0.0
        )
        u.fittedLevels = SIMD4<Float>(
            Self.finite(stats.fittedLevelR, fallback: 0.037, min: 1e-5, max: 10.0),
            Self.finite(stats.fittedLevelG, fallback: 0.012, min: 1e-5, max: 10.0),
            Self.finite(stats.fittedLevelB, fallback: 0.016, min: 1e-5, max: 10.0),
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
            0.0
        )

        let modelIdx: Int32
        switch recipe.conversionModel {
        case .calibratedC41: modelIdx = 0
        case .rawTherapeePowerLaw: modelIdx = 1
        case .blackAndWhite: modelIdx = 2
        }

        let turns = Int32(((recipe.rotationQuarterTurns % 4) + 4) % 4)
        u.modes = SIMD4<Int32>(
            modelIdx,
            recipe.isConverted ? 1 : 0,
            recipe.flipHorizontal ? 1 : 0,
            turns
        )
        return u
    }

    /// Thread-safe: renders preview image and histogram from an immutable snapshot.
    public func renderPreviewAndHistogram(
        for item: FilmItem,
        activeStats: ChannelDensityStats
    ) -> (image: NSImage?, histogram: HistogramData) {
        autoreleasepool {
            // Gentle micro-contrast compensation on downscaled preview so preview crispness matches full-res export
            let isScaledRAW = (item.nativeWidth > 0 && max(item.fullWidth, item.fullHeight) < Int(Double(max(item.nativeWidth, item.nativeHeight)) * 0.75))
            let uniforms = buildUniforms(
                recipe: item.recipe,
                stats: activeStats,
                inputIsLinear: false,
                autoPreviewSharp: isScaledRAW ? 0.08 : 0.0
            )
            guard let cgImage = renderBufferToCGImage(
                inputFloats: item.fullPixelsRGBA,
                srcWidth: item.fullWidth,
                srcHeight: item.fullHeight,
                uniforms: uniforms
            ) else {
                return (nil, .empty)
            }

            let nsImage = NSImage(cgImage: cgImage, size: NSSize(width: cgImage.width, height: cgImage.height))
            let hist = computeHistogram(from: cgImage)
            return (nsImage, hist)
        }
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
    /// and writes JPEG or clean 3-channel 16-bit RGB TIFF with embedded sRGB ICC profile.
    /// Safe to pass snapshots with empty `fullPixelsRGBA` when `item.sourceURL != nil` (never touches `fullPixelsRGBA` for file-backed items).
    /// `extraProperties` (optional) is deep-merged into TIFF/EXIF/IPTC property dictionaries before writing.
    public func exportProcessedImage(
        item: FilmItem,
        activeStats: ChannelDensityStats,
        destinationURL: URL,
        as16BitTIFF: Bool,
        jpegQuality: Double = 0.98,
        scaleFactor: Double = 1.0,
        extraProperties: [CFString: Any]? = nil
    ) throws {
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

            let uniforms = buildUniforms(
                recipe: item.recipe,
                stats: activeStats,
                inputIsLinear: inputIsLinear,
                autoPreviewSharp: 0.0
            )

            let cgImage = renderBufferToCGImage(
                inputFloats: exportPixels,
                srcWidth: exportWidth,
                srcHeight: exportHeight,
                uniforms: uniforms
            )
            // Release source float buffer (up to 384 MB at 6000x4000) immediately before ImageIO encoder allocates
            exportPixels = []

            guard let cgImage = cgImage else {
                throw NSError(domain: "UnmaskExport", code: -1, userInfo: [NSLocalizedDescriptionKey: "Failed to render positive image"])
            }

            let utType: CFString = as16BitTIFF ? (UTType.tiff.identifier as CFString) : (UTType.jpeg.identifier as CFString)
            guard let dest = CGImageDestinationCreateWithURL(destinationURL as CFURL, utType, 1, nil) else {
                throw NSError(domain: "UnmaskExport", code: -2, userInfo: [NSLocalizedDescriptionKey: "Could not create image destination at \(destinationURL.path)"])
            }

            var tiffDict: [CFString: Any] = [
                kCGImagePropertyTIFFSoftware: "Unmask for macOS"
            ]
            var exifDict: [CFString: Any] = [:]
            var iptcDict: [CFString: Any] = [:]
            var properties: [CFString: Any] = [
                kCGImageDestinationLossyCompressionQuality: min(max(jpegQuality, 0.50), 1.0)
            ]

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
            if as16BitTIFF {
                properties[kCGImagePropertyDepth] = 16
            }

            CGImageDestinationAddImage(dest, cgImage, properties as CFDictionary)
            if !CGImageDestinationFinalize(dest) {
                throw NSError(domain: "UnmaskExport", code: -3, userInfo: [NSLocalizedDescriptionKey: "Failed to finalize image file export"])
            }
        }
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
        let outWidth = (turns % 2 == 1) ? srcHeight : srcWidth
        let outHeight = (turns % 2 == 1) ? srcWidth : srcHeight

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
                    var mutableUniforms = uniforms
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
                uniforms: uniforms,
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

    private static func rtToneCurve2SplineCPU(_ t: Float) -> Float {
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
        let userSharp = u.fittedLevels.w
        let sharpGain = userSharp >= 0
            ? (u.flags.y + userSharp * 0.55)
            : max(u.flags.y + userSharp * 0.55, -0.55)
        let doSharp = abs(sharpGain) > 1e-4

        let refExp = max(u.expsRGB.w, 0.2)
        let baseExps = (u.flags.z > 0.5) ? SIMD3<Float>(1.50, 1.50, 1.50) : SIMD3<Float>(2.04, 1.50, 1.29)
        let rtExps = baseExps * refExp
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
        func readNeg(_ x: Int, _ y: Int) -> SIMD3<Float> {
            let idx = (y * srcWidth + x) * 4
            let r = inputFloats[idx], g = inputFloats[idx + 1], b = inputFloats[idx + 2]
            if inputIsLin { return safeFinite(SIMD3<Float>(r, g, b)) }
            return SIMD3<Float>(RollAnalyzer.srgbToLin(r), RollAnalyzer.srgbToLin(g), RollAnalyzer.srgbToLin(b))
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

        for gy in 0..<outHeight {
            for gidX in 0..<outWidth {
                // Flip display-horizontally FIRST so "Flip Horizontal" always mirrors left<->right regardless of rotation
                let gx = flip ? ((outWidth - 1) - gidX) : gidX
                var sx = gx
                var sy = gy
                if turns == 1 {
                    sx = gy; sy = (srcHeight - 1) - gx
                } else if turns == 2 {
                    sx = (srcWidth - 1) - gx; sy = (srcHeight - 1) - gy
                } else if turns == 3 {
                    sx = (srcWidth - 1) - gy; sy = gx
                }
                sx = min(max(sx, 0), srcWidth - 1)
                sy = min(max(sy, 0), srcHeight - 1)

                let oIdx = (gy * outWidth + gidX) * 4
                if !isConverted {
                    let sIdx = (sy * srcWidth + sx) * 4
                    var r = inputFloats[sIdx].isFinite ? inputFloats[sIdx] : 0.0
                    var g = inputFloats[sIdx + 1].isFinite ? inputFloats[sIdx + 1] : 0.0
                    var b = inputFloats[sIdx + 2].isFinite ? inputFloats[sIdx + 2] : 0.0
                    if inputIsLin {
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

                let negLin = readNeg(sx, sy)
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
                        powf(neg2020.x / refMed.x, -rtExps.x),
                        powf(neg2020.y / refMed.y, -rtExps.y),
                        powf(neg2020.z / refMed.z, -rtExps.z)
                    ) * ((1.0 / 24.0) * sharpenFactor)
                    inv2020 = simd_min(safeFinite(inv2020), SIMD3<Float>(repeating: 1e4))

                    if doWB { inv2020 *= wbNorm }
                    inv2020 *= expGain
                    inv2020 = applyHighlightsShadowsCPU(inv2020, lumaW: r2020Luma)

                    let outPrimary: SIMD3<Float>
                    if model == 1 {
                        let over = simd_max(inv2020 - SIMD3<Float>(repeating: 0.55), .zero)
                        let soft2020 = simd_min(inv2020, SIMD3<Float>(repeating: 0.55)) + over / (SIMD3<Float>(repeating: 1.0) + over / 0.45)
                        func softToe(_ c: Float) -> Float {
                            let g = RollAnalyzer.linToSrgb(c)
                            return RollAnalyzer.srgbToLin(min(max((g * g / (g + 0.025)) * 1.025, 0.0), 1.0))
                        }
                        let wC = SIMD3<Float>(softToe(soft2020.x), softToe(soft2020.y), softToe(soft2020.z))
                        outPrimary = simd_clamp(RollAnalyzer.rec2020ToSrgbLin(wC), .zero, SIMD3<Float>(repeating: 1.0))
                    } else {
                        func rtCurve(_ c: Float) -> Float {
                            let g = min(RollAnalyzer.linToSrgb(c) / 0.8854460194, 1.0)
                            return RollAnalyzer.srgbToLin(rtToneCurve2SplineCPU(g))
                        }
                        let wC = SIMD3<Float>(rtCurve(inv2020.x), rtCurve(inv2020.y), rtCurve(inv2020.z))
                        outPrimary = simd_clamp(RollAnalyzer.rec2020ToSrgbLin(wC), .zero, SIMD3<Float>(repeating: 1.0))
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
                    let luma = simd_dot(simd_clamp(outLin, .zero, SIMD3<Float>(repeating: 1.0)), srgbLuma)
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

    private func computeHistogram(from cgImage: CGImage) -> HistogramData {
        let histW = 160
        let histH = 120
        var rawBytes = Array<UInt8>(repeating: 0, count: histW * histH * 4)

        guard let context = CGContext(
            data: &rawBytes,
            width: histW,
            height: histH,
            bitsPerComponent: 8,
            bytesPerRow: histW * 4,
            space: displayColorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return .empty
        }

        context.draw(cgImage, in: CGRect(x: 0, y: 0, width: histW, height: histH))

        var rBins = Array<Float>(repeating: 0, count: 64)
        var gBins = Array<Float>(repeating: 0, count: 64)
        var bBins = Array<Float>(repeating: 0, count: 64)
        var lBins = Array<Float>(repeating: 0, count: 64)

        let x0 = Int(Double(histW) * 0.06)
        let x1 = Int(Double(histW) * 0.94)
        let y0 = Int(Double(histH) * 0.06)
        let y1 = Int(Double(histH) * 0.94)

        for y in y0..<y1 {
            for x in x0..<x1 {
                let idx = (y * histW + x) * 4
                let r = Int(rawBytes[idx]) >> 2
                let g = Int(rawBytes[idx + 1]) >> 2
                let b = Int(rawBytes[idx + 2]) >> 2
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

    // MARK: - Metal Compute Shader (Camera-Agnostic RawTherapee Rec.2020 Power-Law Engine)
    private static let metalShaderSource = """
    #include <metal_stdlib>
    using namespace metal;

    struct ShaderUniforms {
        float4 baseRGB;      // baseR, baseG, baseB, rtNorm995
        float4 medianRGB;    // medianR, medianG, medianB (linear Rec.2020 RefInput), hasCustomBase
        float4 spanRGB;      // spanR, spanG, spanB, redUnclippedRatio
        float4 expsRGB;      // expR, expG, expB, refExponent
        float4 fittedExps;   // fittedExpR, fittedExpG, fittedExpB, hasFittedReference
        float4 fittedLevels; // fittedLevelR, fittedLevelG, fittedLevelB, sharpness
        float4 tonal;        // exposure, contrast, highlights, shadows
        float4 color;        // blacks, temperature, tint, saturation
        float4 flags;        // inputIsLinear, autoPreviewSharp, isNeutralSilverBW, 0
        int4 modes;          // conversionModel, isConverted, flipHorizontal, rotationQuarterTurns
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
        float3 hi = 1.055f * pow(c, float3(1.0f / 2.4f)) - 0.055f;
        return select(hi, lo, c <= 0.0031308f);
    }

    inline float3 decodeNeg(float3 raw, float inputIsLinear) {
        return (inputIsLinear > 0.5f) ? safeFinite(raw) : srgbToLinExtended(raw);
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

    // RawTherapee 5.13 Exposure > Tone Curve 2 (natural cubic spline, DCT_Spline, in sRGB-gamma working space)
    // Control points: (0, 0), (0.0397505754, 0.0201717714), (0.5466974543, 0.6941997473), (1, 1)
    inline float rtToneCurve2Spline(float t) {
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

    inline float3 rtToneCurve2(float3 g) {
        return float3(rtToneCurve2Spline(g.x), rtToneCurve2Spline(g.y), rtToneCurve2Spline(g.z));
    }

    // Pre-clip monotonic Highlights recovery / boost + hue-preserving Shadows lift / deepen in linear light
    // Calibrated for RawTherapee's 1/24 (~0.042) median -> 0.76 clip working scale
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

        // Flip display-horizontally FIRST so "Flip Horizontal" always mirrors left<->right regardless of rotation
        uint gx = (u.modes.z == 1) ? ((outW - 1u) - gid.x) : gid.x;
        uint gy = gid.y;

        uint sx = gx;
        uint sy = gy;
        int turns = u.modes.w;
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

        float4 rawPixel = inTex.read(uint2(sx, sy));

        // Unconverted negative ("Before" view)
        if (u.modes.y == 0) {
            float3 safeRaw = safeFinite(rawPixel.rgb);
            float3 disp = (u.flags.x > 0.5f)
                ? linToSrgb(clamp(safeRaw, 0.0f, 1.0f))
                : clamp(safeRaw, 0.0f, 1.0f);
            outTex.write(float4(disp, 1.0f), gid);
            return;
        }

        // 1. Decode to extended linear sRGB (preserves >1.0 headroom & <0.0 wide-gamut colors)
        float3 negLin = decodeNeg(rawPixel.rgb, u.flags.x);

        // 2. Halo-controlled, luminance-weighted capture sharpening (skipped completely when sharpGain == 0)
        float userSharp = u.fittedLevels.w;
        float sharpGain = (userSharp >= 0.0f)
            ? (u.flags.y + userSharp * 0.55f)
            : max(u.flags.y + userSharp * 0.55f, -0.55f);
        float sharpenFactor = 1.0f;
        if (abs(sharpGain) > 1e-4f) {
            const float3 lw = float3(0.35f, 0.55f, 0.10f);
            float cL = max(dot(max(negLin, float3(0.0f)), lw), 1e-4f);
            float3 nL = decodeNeg(inTex.read(uint2(max(sx, 1u) - 1u, sy)).rgb, u.flags.x);
            float3 nR = decodeNeg(inTex.read(uint2(min(sx + 1u, inW - 1u), sy)).rgb, u.flags.x);
            float3 nU = decodeNeg(inTex.read(uint2(sx, max(sy, 1u) - 1u)).rgb, u.flags.x);
            float3 nD = decodeNeg(inTex.read(uint2(sx, min(sy + 1u, inH - 1u))).rgb, u.flags.x);
            float bL = max(0.25f * dot(max(nL + nR + nU + nD, float3(0.0f)), lw), 1e-4f);
            float logDetail = log(bL / cL);
            sharpenFactor = exp(0.22f * tanh(logDetail / 0.22f) * sharpGain);
        }

        // Precompute luminance-preserving White Balance gains (in Rec.2020) and Exposure
        const float3 r2020Luma = float3(0.2627f, 0.6780f, 0.0593f);
        const float3 srgbLuma  = float3(0.2126f, 0.7152f, 0.0722f);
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
            // Camera-agnostic Rec.2020 Working-Space Film Negative Inversion (RawTherapee 5.13 exact math):
            //   1. Linear sRGB -> Linear Rec.2020
            //   2. Per-channel power law normalised to frame (or roll) Rec.2020 median -> RefOutput = 1/24
            //   3. Linear-light WB, Exposure, Highlights (pre-clip recovery), Shadows (hue-preserving)
            //   4. Mode 0/2: RT Tone Curve 1 + Natural Cubic Spline Tone Curve 2 in sRGB-gamma Rec.2020
            //      Mode 1:   Soft filmic shoulder rolloff + gentle shadow toe (maximum highlight latitude)
            //   5. Linear Rec.2020 -> Linear sRGB
            float3 neg2020 = max(srgbLinToRec2020(negLin), float3(1e-6f));
            float3 refMed  = max(u.medianRGB.xyz, float3(1e-5f));
            float3 baseExps = (u.flags.z > 0.5f) ? float3(1.50f, 1.50f, 1.50f) : float3(2.04f, 1.50f, 1.29f);
            float3 rtExps  = baseExps * refExp;
            float3 inv2020 = ((1.0f / 24.0f) * sharpenFactor) * pow(neg2020 / refMed, -rtExps);
            inv2020 = min(safeFinite(inv2020), float3(1e4f));

            if (doWB) { inv2020 *= wbNorm; }
            inv2020 *= expGain;
            inv2020 = applyHighlightsShadows(inv2020, hAdj, sAdj, r2020Luma);

            float3 outPrimary;
            if (u.modes.x == 1) {
                // Mode 1: Colour (Soft) — smooth filmic highlight shoulder above 0.55 linear + gentle black anchor
                float3 over = max(inv2020 - float3(0.55f), float3(0.0f));
                float3 soft2020 = min(inv2020, float3(0.55f)) + over / (float3(1.0f) + over / 0.45f);
                float3 gSoft = linToSrgb(clamp(soft2020, 0.0f, 1.0f));
                gSoft = clamp((gSoft * gSoft / (gSoft + 0.025f)) * 1.025f, 0.0f, 1.0f);
                outPrimary = clamp(rec2020ToSrgbLin(srgbToLin(gSoft)), 0.0f, 1.0f);
            } else {
                // Mode 0 (Default) & Mode 2 (B&W): Exact RawTherapee Tone Curve 1 + Spline Tone Curve 2
                float3 g2020 = linToSrgb(clamp(inv2020, 0.0f, 1.0f));
                g2020 = min(g2020 / 0.8854460194f, float3(1.0f));
                g2020 = rtToneCurve2(g2020);
                outPrimary = clamp(rec2020ToSrgbLin(srgbToLin(g2020)), 0.0f, 1.0f);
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

        // 4. B&W Luminance or Linear-Light Saturation
        if (u.modes.x == 2) {
            float lumaLin = dot(clamp(outLin, 0.0f, 1.0f), srgbLuma);
            outLin = float3(lumaLin);
        } else if (abs(u.color.w) > 1e-5f) {
            float lumaLin = dot(clamp(outLin, 0.0f, 1.0f), srgbLuma);
            float satFactor = max(0.0f, 1.0f + u.color.w);
            outLin = max(mix(float3(lumaLin), outLin, satFactor), float3(0.0f));
        }

        // 5. Display sRGB encoding + mostly luminance-preserving Contrast S-curve
        float3 rgb = linToSrgb(clamp(outLin, 0.0f, 1.0f));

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
