import Foundation
import AppKit
import ImageIO
import CoreGraphics
import CoreImage
import Metal

public enum RAWDecoder {

    public static let supportedRAWExtensions: Set<String> = [
        "cr2", "cr3", "arw", "nef", "nrw", "raf", "orf", "rw2",
        "pef", "dng", "srw", "erf", "3fr", "fff", "iiq", "mos", "rwl"
    ]

    public static let supportedAllExtensions: Set<String> = supportedRAWExtensions.union([
        "tif", "tiff", "png", "jpg", "jpeg", "heic", "heif", "webp"
    ])

    /// Guardrails against malformed TIFF/image dimension bombs (32768px max edge, 120 MP max area).
    public static let maxImageDimension: Int = 32768
    public static let maxImagePixels: Int64 = 120_000_000

    @inline(__always)
    internal static func areDimensionsWithinLimits(width: Int, height: Int) -> Bool {
        width >= 1 && height >= 1
            && width <= maxImageDimension && height <= maxImageDimension
            && Int64(width) * Int64(height) <= maxImagePixels
    }

    private static let srgbSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
    private static let extendedSRGBSpace = CGColorSpace(name: CGColorSpace.extendedSRGB) ?? srgbSpace
    private static let linearSRGBSpace = CGColorSpace(name: CGColorSpace.extendedLinearSRGB) ?? CGColorSpaceCreateDeviceRGB()

    /// Thread-safe shared CIContext. Falls back to software rendering only when no Metal device is available.
    private static let rawCIContext: CIContext = {
        var opts: [CIContextOption: Any] = [
            .workingColorSpace: linearSRGBSpace,
            .outputColorSpace: linearSRGBSpace,
            .cacheIntermediates: false
        ]
        if MTLCreateSystemDefaultDevice() == nil {
            opts[.useSoftwareRenderer] = true
        }
        return CIContext(options: opts)
    }()

    /// Bounds-checked ICC v2/v4 TRC parser matching Web Studio's `isLinearICCProfile`:
    /// detects gamma ~1.0 linear ICC profiles (`curv` count 0, count 1 u8Fixed8 in [0.98, 1.05],
    /// LittleCMS/ImageMagick 2-entry identity `[0, 65535]`, and `para` type 0 with `g` in [0.98, 1.05])
    /// across `rTRC`/`gTRC`/`bTRC` (or grayscale `kTRC`).
    public static func isLinearICCProfile(_ data: Data) -> Bool {
        data.withUnsafeBytes { buf in
            let len = buf.count
            guard len >= 132 else { return false }

            func u16BE(_ off: Int) -> UInt16 {
                (UInt16(buf[off]) << 8) | UInt16(buf[off + 1])
            }
            func u32BE(_ off: Int) -> UInt32 {
                (UInt32(buf[off]) << 24)
                    | (UInt32(buf[off + 1]) << 16)
                    | (UInt32(buf[off + 2]) << 8)
                    | UInt32(buf[off + 3])
            }
            func i32BE(_ off: Int) -> Int32 {
                Int32(bitPattern: u32BE(off))
            }
            func sig(_ off: Int) -> String {
                String(bytes: [buf[off], buf[off + 1], buf[off + 2], buf[off + 3]], encoding: .ascii) ?? ""
            }

            let tagCount = Int(u32BE(128))
            guard tagCount > 0, tagCount <= 4096, 132 + tagCount * 12 <= len else { return false }

            var trcs: [String: (off: Int, size: Int)] = [:]
            for i in 0..<tagCount {
                let entry = 132 + i * 12
                let tagSig = sig(entry)
                if tagSig == "rTRC" || tagSig == "gTRC" || tagSig == "bTRC" || tagSig == "kTRC" {
                    let off = Int(u32BE(entry + 4))
                    let size = Int(u32BE(entry + 8))
                    trcs[tagSig] = (off, size)
                }
            }

            func isLinearTRC(_ ref: (off: Int, size: Int)) -> Bool {
                let off = ref.off
                let size = ref.size
                guard off >= 128, size >= 12, off + size <= len else { return false }
                let typeSig = sig(off)
                if typeSig == "curv" {
                    let cnt = Int(u32BE(off + 8))
                    if cnt == 0 { return true }
                    if cnt == 1 {
                        guard size >= 14 else { return false }
                        let gamma = Double(u16BE(off + 12)) / 256.0
                        return gamma >= 0.98 && gamma <= 1.05
                    }
                    if cnt == 2 {
                        guard size >= 16 else { return false }
                        return u16BE(off + 12) == 0 && u16BE(off + 14) == 65535
                    }
                    return false
                }
                if typeSig == "para" {
                    guard size >= 16 else { return false }
                    let funcType = u16BE(off + 8)
                    guard funcType == 0 else { return false }
                    let g = Double(i32BE(off + 12)) / 65536.0
                    return g >= 0.98 && g <= 1.05
                }
                return false
            }

            if let r = trcs["rTRC"], let g = trcs["gTRC"], let b = trcs["bTRC"] {
                return isLinearTRC(r) && isLinearTRC(g) && isLinearTRC(b)
            }
            if let k = trcs["kTRC"] {
                return isLinearTRC(k)
            }
            return false
        }
    }

    /// Decodes a RAW (.NEF, .CR3, .ARW, .DNG) in true unclipped extended linear light via CIRAWFilter,
    /// or a standard image file (TIFF, PNG, JPEG, HEIC) with full EXIF orientation and 32-bit float precision.
    /// Thread-safe: may be called concurrently from background queues.
    public static func loadFilmItem(from url: URL) -> FilmItem? {
        autoreleasepool {
            let ext = url.pathExtension.lowercased()
            let maxWorkingDim = 2560.0
            let maxAnalysisDim = 512.0

            var origW = 0
            var origH = 0
            var fullW = 0
            var fullH = 0
            var fullPixels: [Float] = []
            var analysisW = 0
            var analysisH = 0
            var analysisPixels: [Float] = []
            var hasAutoLinearizedICC = false

            // 1. Prefer CIRAWFilter for camera RAW files (.NEF, .CR3, .ARW, .DNG, etc.)
            //    Disabling boostAmount & gamutMapping prevents Apple's default tone curve from clipping the C-41 orange mask.
            if supportedRAWExtensions.contains(ext),
               var rawDecoded = decodeLinearRAWFloats(from: url, maxDimension: maxWorkingDim) {
                origW = rawDecoded.nativeWidth
                origH = rawDecoded.nativeHeight
                fullW = rawDecoded.width
                fullH = rawDecoded.height

                // Downsample directly in LINEAR light via area averaging (zero aliasing, exact photometric box filter)
                let analysisScale = min(1.0, maxAnalysisDim / Double(max(fullW, fullH)))
                analysisW = max(1, Int(round(Double(fullW) * analysisScale)))
                analysisH = max(1, Int(round(Double(fullH) * analysisScale)))
                var analysisLin = downsampleAreaRGBA(
                    src: rawDecoded.linearRGBA,
                    srcW: fullW,
                    srcH: fullH,
                    dstW: analysisW,
                    dstH: analysisH
                )

                // Encode both working and analysis buffers in-place to extended sRGB (preserves >1 headroom & <0 wide gamut)
                encodeLinearToExtendedSRGBInPlace(&rawDecoded.linearRGBA)
                encodeLinearToExtendedSRGBInPlace(&analysisLin)
                fullPixels = rawDecoded.linearRGBA
                analysisPixels = analysisLin
            } else if let std = decodeStandardImagePair(from: url, maxWorkingDim: maxWorkingDim, maxAnalysisDim: maxAnalysisDim) {
                origW = std.nativeWidth
                origH = std.nativeHeight
                fullW = std.fullWidth
                fullH = std.fullHeight
                fullPixels = std.fullPixelsSRGBA
                analysisW = std.analysisWidth
                analysisH = std.analysisHeight
                analysisPixels = std.analysisPixelsSRGBA
                hasAutoLinearizedICC = std.hasAutoLinearizedICC
            } else {
                return nil
            }

            guard origW >= 1, origH >= 1,
                  fullW >= 1, fullH >= 1, fullPixels.count >= fullW * fullH * 4,
                  analysisW >= 1, analysisH >= 1, analysisPixels.count >= analysisW * analysisH * 4 else {
                return nil
            }

            let recipe = FilmEditRecipe()
            // Analyze on the unblurred working buffer (strided ~240x160 samples, ~2ms) so sharp repeating textures
            // don't suffer box-filter median shift relative to full-resolution transmittance statistics.
            let stats = RollAnalyzer.analyzeFrame(
                width: fullW,
                height: fullH,
                pixelsSRGBA: fullPixels
            )

            let badge = ext.isEmpty ? "RAW" : ext.uppercased()
            let dimDesc = "\(origW) × \(origH)"

            let item = FilmItem(
                sourceURL: url,
                title: url.deletingPathExtension().lastPathComponent,
                isSyntheticSample: false,
                fileFormatBadge: badge,
                dimensionsDescription: dimDesc,
                hasAutoLinearizedICC: hasAutoLinearizedICC,
                nativeWidth: origW,
                nativeHeight: origH,
                fullWidth: fullW,
                fullHeight: fullH,
                fullPixelsRGBA: fullPixels,
                analysisWidth: analysisW,
                analysisHeight: analysisH,
                analysisPixelsRGBA: analysisPixels,
                frameStats: stats,
                recipe: recipe
            )

            item.loadSidecarIfAvailable()
            return item
        }
    }

    /// Reads EXIF orientation (1..8) from top-level ImageIO properties or nested TIFF dictionary.
    public static func readEXIFOrientation(from props: [CFString: Any]?) -> CGImagePropertyOrientation {
        if let raw = (props?[kCGImagePropertyOrientation] as? NSNumber)?.uint32Value,
           let orient = CGImagePropertyOrientation(rawValue: raw) {
            return orient
        }
        if let tiff = props?[kCGImagePropertyTIFFDictionary] as? [CFString: Any],
           let raw = (tiff[kCGImagePropertyTIFFOrientation] as? NSNumber)?.uint32Value,
           let orient = CGImagePropertyOrientation(rawValue: raw) {
            return orient
        }
        return .up
    }

    @inline(__always)
    private static func orientationSwapsAxes(_ orient: CGImagePropertyOrientation) -> Bool {
        switch orient {
        case .left, .leftMirrored, .right, .rightMirrored:
            return true
        default:
            return false
        }
    }

    /// Decodes a standard image (JPEG, TIFF, PNG, HEIC, etc.) into an EXIF-oriented 32-bit extended sRGB float buffer.
    /// Used by `MetalFilmProcessor.exportProcessedImage` so export matches preview orientation & aspect ratio identically.
    public static func decodeStandardImageFloats(
        from url: URL,
        scaleFactor: Double = 1.0
    ) -> (pixelsSRGBA: [Float], width: Int, height: Int, nativeWidth: Int, nativeHeight: Int)? {
        autoreleasepool {
            let sourceOptions: [CFString: Any] = [
                kCGImageSourceShouldCache: false,
                kCGImageSourceShouldAllowFloat: true
            ]
            guard let imageSource = CGImageSourceCreateWithURL(url as CFURL, sourceOptions as CFDictionary) else {
                return nil
            }
            let props = CGImageSourceCopyPropertiesAtIndex(imageSource, 0, nil) as? [CFString: Any]
            if let pw = (props?[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue,
               let ph = (props?[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue,
               pw > 0, ph > 0, !areDimensionsWithinLimits(width: pw, height: ph) {
                return nil
            }
            let orient = readEXIFOrientation(from: props)

            let decodeOptions: [CFString: Any] = [
                kCGImageSourceShouldCacheImmediately: true,
                kCGImageSourceShouldAllowFloat: true
            ]
            guard let cgImage = CGImageSourceCreateImageAtIndex(imageSource, 0, decodeOptions as CFDictionary),
                  areDimensionsWithinLimits(width: cgImage.width, height: cgImage.height) else {
                return nil
            }

            let swapped = orientationSwapsAxes(orient)
            let nativeW = swapped ? cgImage.height : cgImage.width
            let nativeH = swapped ? cgImage.width : cgImage.height

            let clampedScale = min(max(scaleFactor, 0.01), 1.0)
            let dstW = max(1, Int(round(Double(nativeW) * clampedScale)))
            let dstH = max(1, Int(round(Double(nativeH) * clampedScale)))
            let pixels = extractFloatRGBA(from: cgImage, orientation: orient, width: dstW, height: dstH)
            return (pixels, dstW, dstH, nativeW, nativeH)
        }
    }

    private static func decodeStandardImagePair(
        from url: URL,
        maxWorkingDim: Double,
        maxAnalysisDim: Double
    ) -> (
        fullPixelsSRGBA: [Float], fullWidth: Int, fullHeight: Int,
        analysisPixelsSRGBA: [Float], analysisWidth: Int, analysisHeight: Int,
        nativeWidth: Int, nativeHeight: Int,
        hasAutoLinearizedICC: Bool
    )? {
        autoreleasepool {
            let sourceOptions: [CFString: Any] = [
                kCGImageSourceShouldCache: false,
                kCGImageSourceShouldAllowFloat: true
            ]
            guard let imageSource = CGImageSourceCreateWithURL(url as CFURL, sourceOptions as CFDictionary) else {
                return nil
            }
            let props = CGImageSourceCopyPropertiesAtIndex(imageSource, 0, nil) as? [CFString: Any]
            if let pw = (props?[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue,
               let ph = (props?[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue,
               pw > 0, ph > 0, !areDimensionsWithinLimits(width: pw, height: ph) {
                return nil
            }
            let orient = readEXIFOrientation(from: props)

            let decodeOptions: [CFString: Any] = [
                kCGImageSourceShouldCacheImmediately: true,
                kCGImageSourceShouldAllowFloat: true
            ]
            guard let validCGImage = CGImageSourceCreateImageAtIndex(imageSource, 0, decodeOptions as CFDictionary),
                  areDimensionsWithinLimits(width: validCGImage.width, height: validCGImage.height) else {
                return nil
            }

            let hasAutoLinearizedICC: Bool = {
                guard let iccCF = validCGImage.colorSpace?.copyICCData() else { return false }
                return isLinearICCProfile(iccCF as Data)
            }()

            let swapped = orientationSwapsAxes(orient)
            let origW = swapped ? validCGImage.height : validCGImage.width
            let origH = swapped ? validCGImage.width : validCGImage.height

            let workScale = min(1.0, maxWorkingDim / Double(max(origW, origH)))
            let fullW = max(1, Int(round(Double(origW) * workScale)))
            let fullH = max(1, Int(round(Double(origH) * workScale)))
            let fullPixels = extractFloatRGBA(from: validCGImage, orientation: orient, width: fullW, height: fullH)

            let analysisScale = min(1.0, maxAnalysisDim / Double(max(fullW, fullH)))
            let analysisW = max(1, Int(round(Double(fullW) * analysisScale)))
            let analysisH = max(1, Int(round(Double(fullH) * analysisScale)))
            // Resample directly from full CGImage with high-quality CoreGraphics filter (alias-free thumbnails & stats)
            let analysisPixels = extractFloatRGBA(from: validCGImage, orientation: orient, width: analysisW, height: analysisH)

            return (fullPixels, fullW, fullH, analysisPixels, analysisW, analysisH, origW, origH, hasAutoLinearizedICC)
        }
    }

    /// Decodes a camera RAW file with CIRAWFilter in true unclipped extended linear sRGB floats (no sRGB encoding step).
    /// Returns EXIF-oriented `nativeWidth`/`nativeHeight` matching `outputImage.extent`.
    /// Used directly by full-res GPU export (avoids 72M CPU powf calls) and by `loadFilmItem`.
    public static func decodeLinearRAWFloats(
        from url: URL,
        maxDimension: Double?
    ) -> (linearRGBA: [Float], width: Int, height: Int, nativeWidth: Int, nativeHeight: Int)? {
        autoreleasepool {
            guard let rawFilter = CIRAWFilter(imageURL: url) else {
                return nil
            }

            let rawNative = rawFilter.nativeSize
            guard rawNative.width.isFinite, rawNative.height.isFinite,
                  rawNative.width >= 1, rawNative.height >= 1,
                  rawNative.width <= 32768, rawNative.height <= 32768 else {
                return nil
            }

            // `CIRAWFilter.nativeSize` is in unrotated sensor coordinates while `outputImage` applies `rawFilter.orientation`.
            let rawW = max(1, Int(round(rawNative.width)))
            let rawH = max(1, Int(round(rawNative.height)))
            let swapped = orientationSwapsAxes(rawFilter.orientation)
            let nativeW = swapped ? rawH : rawW
            let nativeH = swapped ? rawW : rawH

            rawFilter.boostAmount = 0.0
            rawFilter.boostShadowAmount = 0.0
            rawFilter.isGamutMappingEnabled = false
            rawFilter.baselineExposure = 0.0
            rawFilter.exposure = -1.5

            // Preserve optical resolution and fine film grain (full optical capture sharpness after demosaic)
            if rawFilter.isLuminanceNoiseReductionSupported {
                rawFilter.luminanceNoiseReductionAmount = 0.0
            }
            if rawFilter.isColorNoiseReductionSupported {
                rawFilter.colorNoiseReductionAmount = 0.10
            }
            if rawFilter.isSharpnessSupported {
                rawFilter.sharpnessAmount = 1.0
            }
            if rawFilter.isDetailSupported {
                rawFilter.detailAmount = 1.0
            }

            if let maxDim = maxDimension {
                let scale = min(1.0, maxDim / Double(max(nativeW, nativeH)))
                rawFilter.scaleFactor = Float(max(0.25, scale))
            } else {
                rawFilter.scaleFactor = 1.0
            }

            guard let outCI = rawFilter.outputImage else {
                return nil
            }

            let extent = outCI.extent
            guard !extent.isEmpty, !extent.isInfinite,
                  extent.origin.x.isFinite, extent.origin.y.isFinite,
                  extent.width.isFinite, extent.height.isFinite,
                  extent.width >= 1, extent.height >= 1,
                  extent.width <= 32768, extent.height <= 32768 else {
                return nil
            }

            let ciW = max(1, Int(round(extent.width)))
            let ciH = max(1, Int(round(extent.height)))

            // Direct render without secondary CGContext resample when native or already within maxDimension
            if maxDimension.map({ Double(max(ciW, ciH)) <= $0 * 1.08 }) ?? true {
                var linearFloats = Array<Float>(repeating: 0.0, count: ciW * ciH * 4)
                let rowBytes = ciW * 4 * MemoryLayout<Float>.size
                rawCIContext.render(
                    outCI,
                    toBitmap: &linearFloats,
                    rowBytes: rowBytes,
                    bounds: CGRect(x: extent.origin.x, y: extent.origin.y, width: CGFloat(ciW), height: CGFloat(ciH)),
                    format: .RGBAf,
                    colorSpace: linearSRGBSpace
                )
                sanitizeFiniteAndOpaqueAlpha(&linearFloats)
                return (linearFloats, ciW, ciH, nativeW, nativeH)
            }

            guard let linearCG = rawCIContext.createCGImage(outCI, from: extent, format: .RGBAf, colorSpace: linearSRGBSpace) else {
                return nil
            }

            var targetW = linearCG.width
            var targetH = linearCG.height
            if let maxDim = maxDimension, Double(max(targetW, targetH)) > maxDim * 1.05 {
                let s = min(1.0, maxDim / Double(max(targetW, targetH)))
                targetW = max(1, Int(round(Double(targetW) * s)))
                targetH = max(1, Int(round(Double(targetH) * s)))
            }

            var linearFloats = Array<Float>(repeating: 0.0, count: targetW * targetH * 4)
            let floatInfo = CGBitmapInfo.floatComponents.rawValue
                | CGBitmapInfo.byteOrder32Little.rawValue
                | CGImageAlphaInfo.premultipliedLast.rawValue

            let success = linearFloats.withUnsafeMutableBytes { rawBuf -> Bool in
                guard let base = rawBuf.baseAddress,
                      let ctx = CGContext(
                          data: base,
                          width: targetW,
                          height: targetH,
                          bitsPerComponent: 32,
                          bytesPerRow: targetW * 4 * MemoryLayout<Float>.size,
                          space: linearSRGBSpace,
                          bitmapInfo: floatInfo
                      ) else {
                    return false
                }
                ctx.interpolationQuality = .high
                ctx.draw(linearCG, in: CGRect(x: 0, y: 0, width: targetW, height: targetH))
                return true
            }
            guard success else { return nil }

            sanitizeFiniteAndOpaqueAlpha(&linearFloats)
            return (linearFloats, targetW, targetH, nativeW, nativeH)
        }
    }

    /// Decodes a camera RAW file with CIRAWFilter in unclipped linear light and encodes to 32-bit extended sRGB floats
    /// (preserving both >1.0 highlight headroom and <0.0 wide-gamut values without clamping).
    public static func decodeLinearRAWToSRGBFloats(
        from url: URL,
        maxDimension: Double?
    ) -> (pixelsSRGBA: [Float], width: Int, height: Int, nativeWidth: Int, nativeHeight: Int)? {
        guard var decoded = decodeLinearRAWFloats(from: url, maxDimension: maxDimension) else {
            return nil
        }
        encodeLinearToExtendedSRGBInPlace(&decoded.linearRGBA)
        return (decoded.linearRGBA, decoded.width, decoded.height, decoded.nativeWidth, decoded.nativeHeight)
    }

    /// Extracts 32-bit floating-point extended sRGB RGBA values with optional EXIF orientation (1..8).
    /// Composites any alpha over opaque black (0, 0, 0, 1) so transparent margins behave consistently like film-holder borders.
    public static func extractFloatRGBA(
        from cgImage: CGImage,
        orientation: CGImagePropertyOrientation = .up,
        width: Int,
        height: Int
    ) -> [Float] {
        guard width >= 1, height >= 1 else { return [] }
        var floatPixels = Array<Float>(repeating: 0.0, count: width * height * 4)
        let bitmapInfo = CGBitmapInfo.floatComponents.rawValue
            | CGBitmapInfo.byteOrder32Little.rawValue
            | CGImageAlphaInfo.premultipliedLast.rawValue

        let (transform, drawRect) = orientationTransform(orientation, outWidth: CGFloat(width), outHeight: CGFloat(height))

        let drewFloat = floatPixels.withUnsafeMutableBytes { rawBuf -> Bool in
            guard let base = rawBuf.baseAddress,
                  let ctx = CGContext(
                      data: base,
                      width: width,
                      height: height,
                      bitsPerComponent: 32,
                      bytesPerRow: width * 4 * MemoryLayout<Float>.size,
                      space: extendedSRGBSpace,
                      bitmapInfo: bitmapInfo
                  ) else {
                return false
            }
            // Fill opaque black before drawing so PNGs/TIFFs with alpha composite deterministically
            ctx.setFillColor(red: 0, green: 0, blue: 0, alpha: 1)
            ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
            ctx.concatenate(transform)
            ctx.interpolationQuality = .high
            ctx.draw(cgImage, in: drawRect)
            return true
        }

        if drewFloat {
            sanitizeFiniteAndOpaqueAlpha(&floatPixels)
            return floatPixels
        }

        // Fallback 8-bit path if float context unsupported
        var rawBytes = Array<UInt8>(repeating: 0, count: width * height * 4)
        rawBytes.withUnsafeMutableBytes { rawBuf in
            guard let base = rawBuf.baseAddress,
                  let ctx = CGContext(
                      data: base,
                      width: width,
                      height: height,
                      bitsPerComponent: 8,
                      bytesPerRow: width * 4,
                      space: srgbSpace,
                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                  ) else {
                return
            }
            ctx.setFillColor(red: 0, green: 0, blue: 0, alpha: 1)
            ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
            ctx.concatenate(transform)
            ctx.interpolationQuality = .high
            ctx.draw(cgImage, in: drawRect)
        }

        for i in 0..<(width * height) {
            floatPixels[i * 4 + 0] = Float(rawBytes[i * 4 + 0]) / 255.0
            floatPixels[i * 4 + 1] = Float(rawBytes[i * 4 + 1]) / 255.0
            floatPixels[i * 4 + 2] = Float(rawBytes[i * 4 + 2]) / 255.0
            floatPixels[i * 4 + 3] = 1.0
        }
        return floatPixels
    }

    /// Backwards-compatible overload (defaults to `.up`).
    public static func extractFloatRGBA(from cgImage: CGImage, width: Int, height: Int) -> [Float] {
        extractFloatRGBA(from: cgImage, orientation: .up, width: width, height: height)
    }

    /// Returns the CoreGraphics (bottom-left origin) transform and draw rect that applies EXIF orientation 1..8
    /// exactly matching `CIImage(cgImage:).oriented(orientation)`.
    private static func orientationTransform(
        _ orientation: CGImagePropertyOrientation,
        outWidth: CGFloat,
        outHeight: CGFloat
    ) -> (CGAffineTransform, CGRect) {
        let swapped = orientationSwapsAxes(orientation)
        let drawRect = CGRect(
            x: 0,
            y: 0,
            width: swapped ? outHeight : outWidth,
            height: swapped ? outWidth : outHeight
        )
        var t = CGAffineTransform.identity
        switch orientation {
        case .up:
            break
        case .upMirrored:
            t = t.translatedBy(x: outWidth, y: 0).scaledBy(x: -1, y: 1)
        case .down:
            t = t.translatedBy(x: outWidth, y: outHeight).rotated(by: .pi)
        case .downMirrored:
            t = t.translatedBy(x: 0, y: outHeight).scaledBy(x: 1, y: -1)
        case .leftMirrored:
            t = t.translatedBy(x: outWidth, y: outHeight).rotated(by: -.pi / 2).scaledBy(x: 1, y: -1)
        case .right:
            t = t.translatedBy(x: 0, y: outHeight).rotated(by: -.pi / 2)
        case .rightMirrored:
            t = t.rotated(by: .pi / 2).scaledBy(x: 1, y: -1)
        case .left:
            t = t.translatedBy(x: outWidth, y: 0).rotated(by: .pi / 2)
        @unknown default:
            break
        }
        return (t, drawRect)
    }

    private static func sanitizeFiniteAndOpaqueAlpha(_ rgba: inout [Float]) {
        let count = rgba.count / 4
        rgba.withUnsafeMutableBufferPointer { buf in
            for i in 0..<count {
                let idx = i * 4
                if !buf[idx].isFinite     { buf[idx] = 0.0 }
                if !buf[idx + 1].isFinite { buf[idx + 1] = 0.0 }
                if !buf[idx + 2].isFinite { buf[idx + 2] = 0.0 }
                buf[idx + 3] = 1.0
            }
        }
    }

    private static func encodeLinearToExtendedSRGBInPlace(_ rgba: inout [Float]) {
        let count = rgba.count / 4
        rgba.withUnsafeMutableBufferPointer { buf in
            for i in 0..<count {
                let idx = i * 4
                buf[idx]     = RollAnalyzer.linToExtendedSrgb(buf[idx])
                buf[idx + 1] = RollAnalyzer.linToExtendedSrgb(buf[idx + 1])
                buf[idx + 2] = RollAnalyzer.linToExtendedSrgb(buf[idx + 2])
                buf[idx + 3] = 1.0
            }
        }
    }

    /// Area-averaged (box filter) downsampling in linear RGBA float space (eliminates nearest-neighbour aliasing).
    private static func downsampleAreaRGBA(src: [Float], srcW: Int, srcH: Int, dstW: Int, dstH: Int) -> [Float] {
        guard srcW >= 1, srcH >= 1, dstW >= 1, dstH >= 1, src.count >= srcW * srcH * 4 else { return [] }
        var dst = Array<Float>(repeating: 0, count: dstW * dstH * 4)
        src.withUnsafeBufferPointer { sBuf in
            dst.withUnsafeMutableBufferPointer { dBuf in
                for dy in 0..<dstH {
                    let y0 = (dy * srcH) / dstH
                    let y1 = min(srcH, max(y0 + 1, ((dy + 1) * srcH) / dstH))
                    for dx in 0..<dstW {
                        let x0 = (dx * srcW) / dstW
                        let x1 = min(srcW, max(x0 + 1, ((dx + 1) * srcW) / dstW))
                        var sr: Float = 0
                        var sg: Float = 0
                        var sb: Float = 0
                        var n: Float = 0
                        for sy in y0..<y1 {
                            let rowOff = sy * srcW
                            for sx in x0..<x1 {
                                let sIdx = (rowOff + sx) * 4
                                sr += sBuf[sIdx]
                                sg += sBuf[sIdx + 1]
                                sb += sBuf[sIdx + 2]
                                n += 1
                            }
                        }
                        let invN = 1.0 / max(n, 1.0)
                        let dIdx = (dy * dstW + dx) * 4
                        dBuf[dIdx]     = sr * invN
                        dBuf[dIdx + 1] = sg * invN
                        dBuf[dIdx + 2] = sb * invN
                        dBuf[dIdx + 3] = 1.0
                    }
                }
            }
        }
        return dst
    }
}
