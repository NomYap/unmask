import Foundation
import simd

public enum RollAnalyzer {

    /// Default film negative power-law exponents in linear Rec.2020 working space (G = 1.50, R = 1.50*1.36, B = 1.50*0.86)
    public static let defaultExpR: Float = 2.04
    public static let defaultExpG: Float = 1.50
    public static let defaultExpB: Float = 1.29

    /// Signed extended IEC 61966-2-1 sRGB → Linear sRGB (preserves headroom > 1.0 and wide-gamut values < 0.0).
    /// Identical to standard sRGB on [0, 1]; returns 0 for non-finite inputs.
    @inline(__always)
    public static func srgbToLin(_ c: Float) -> Float {
        guard c.isFinite else { return 0.0 }
        let a = abs(c)
        let v: Float = a <= 0.04045 ? (a / 12.92) : powf((a + 0.055) / 1.055, 2.4)
        return c < 0 ? -v : v
    }

    /// Standard display sRGB encoding clamped to [0, 1] (safe for UI swatches and 8/16-bit display output).
    @inline(__always)
    public static func linToSrgb(_ c: Float) -> Float {
        guard c.isFinite else { return 0.0 }
        let x = min(max(c, 0.0), 1.0)
        return x <= 0.0031308 ? (12.92 * x) : (1.055 * powf(x, 1.0 / 2.4) - 0.055)
    }

    /// Signed extended IEC 61966-2-1 Linear sRGB → Extended sRGB (no clamping at 0 or 1; lossless round-trip with `srgbToLin`).
    @inline(__always)
    public static func linToExtendedSrgb(_ c: Float) -> Float {
        guard c.isFinite else { return 0.0 }
        let a = abs(c)
        let v: Float = a <= 0.0031308 ? (12.92 * a) : (1.055 * powf(a, 1.0 / 2.4) - 0.055)
        return c < 0 ? -v : v
    }

    /// Linear sRGB → Linear Rec.2020 (D65)
    @inline(__always)
    public static func srgbLinToRec2020(_ s: SIMD3<Float>) -> SIMD3<Float> {
        SIMD3<Float>(
            0.6274040 * s.x + 0.3292820 * s.y + 0.0433136 * s.z,
            0.0690970 * s.x + 0.9195400 * s.y + 0.0113612 * s.z,
            0.0163916 * s.x + 0.0880132 * s.y + 0.8955950 * s.z
        )
    }

    /// Linear Rec.2020 → Linear sRGB (D65)
    @inline(__always)
    public static func rec2020ToSrgbLin(_ w: SIMD3<Float>) -> SIMD3<Float> {
        SIMD3<Float>(
            1.6604910 * w.x - 0.5876411 * w.y - 0.0728499 * w.z,
           -0.1245505 * w.x + 1.1328999 * w.y - 0.0083494 * w.z,
           -0.0181508 * w.x - 0.1005789 * w.y + 1.1187297 * w.z
        )
    }

    /// Analyzes a negative scan in extended linear light:
    /// 1. Computes central-60% per-channel linear Rec.2020 transmittance medians,
    ///    excluding dead-black film holders and neutral white backlight holes if they intrude into the centre.
    /// 2. Detects the unexposed film base (rebate) across the full scan (including the border strip) while
    ///    filtering out black film holders and light-table sprocket holes.
    /// 3. Computes per-channel optical density spans and detects heavily clipped 8-bit JPEG scans.
    public static func analyzeFrame(
        width: Int,
        height: Int,
        pixelsSRGBA: [Float],
        borderBufferPercent: Double = 15.0,
        customBase: SIMD3<Float>? = nil,
        linearInput: Bool = false
    ) -> ChannelDensityStats {
        guard width >= 1, height >= 1, pixelsSRGBA.count >= width * height * 4 else {
            return ChannelDensityStats()
        }

        @inline(__always)
        func toLin(_ c: Float) -> Float {
            if linearInput {
                return c.isFinite ? max(c, 0.0) : 0.0
            }
            return srgbToLin(c)
        }

        let step = max(1, min(width, height) / 240)

        // --- Pass 1: Central 60% linear Rec.2020 transmittance medians ---
        let mx0 = min(width - 1, Int(Double(width) * 0.20))
        let mx1 = min(width, max(mx0 + 1, Int(Double(width) * 0.80)))
        let my0 = min(height - 1, Int(Double(height) * 0.20))
        let my1 = min(height, max(my0 + 1, Int(Double(height) * 0.80)))

        var rawR: [Float] = []
        var rawG: [Float] = []
        var rawB: [Float] = []
        var rawMaxCh: [Float] = []
        var medRawR: [Float] = []
        var medRawG: [Float] = []
        var medRawB: [Float] = []

        let estMedCount = ((my1 - my0) / step + 1) * ((mx1 - mx0) / step + 1)
        rawR.reserveCapacity(estMedCount)
        rawG.reserveCapacity(estMedCount)
        rawB.reserveCapacity(estMedCount)
        rawMaxCh.reserveCapacity(estMedCount)
        medRawR.reserveCapacity(estMedCount)
        medRawG.reserveCapacity(estMedCount)
        medRawB.reserveCapacity(estMedCount)

        for y in stride(from: my0, to: my1, by: step) {
            for x in stride(from: mx0, to: mx1, by: step) {
                let idx = (y * width + x) * 4
                let r = toLin(pixelsSRGBA[idx])
                let g = toLin(pixelsSRGBA[idx + 1])
                let b = toLin(pixelsSRGBA[idx + 2])
                rawR.append(r)
                rawG.append(g)
                rawB.append(b)
                rawMaxCh.append(max(r, max(g, b)))
                let v2020 = srgbLinToRec2020(SIMD3<Float>(r, g, b))
                medRawR.append(v2020.x)
                medRawG.append(v2020.y)
                medRawB.append(v2020.z)
            }
        }

        let cMax95 = max(percentile(rawMaxCh, 95.0), 1e-4)
        let deadFloor = min(Float(0.003), cMax95 * 0.015)

        // Probe outer 4% perimeter to detect an actual black film holder (including flare-lifted holders ~0.008-0.02 linear)
        // so borderless crops never mistake dense highlights for a film holder.
        var borderMaxs: [Float] = []
        var borderMins: [Float] = []
        let bStep = max(step * 2, 1)
        let bxL = max(1, Int(Double(width) * 0.04))
        let bxR = min(width - 1, Int(Double(width) * 0.96))
        let byT = max(1, Int(Double(height) * 0.04))
        let byB = min(height - 1, Int(Double(height) * 0.96))
        for y in stride(from: 0, to: height, by: bStep) {
            let isTopOrBot = (y < byT || y >= byB)
            for x in stride(from: 0, to: width, by: bStep) {
                if !isTopOrBot && x >= bxL && x < bxR { continue }
                let idx = (y * width + x) * 4
                let r = toLin(pixelsSRGBA[idx])
                let g = toLin(pixelsSRGBA[idx + 1])
                let b = toLin(pixelsSRGBA[idx + 2])
                borderMaxs.append(max(r, max(g, b)))
                borderMins.append(min(r, min(g, b)))
            }
        }
        let borderP50Max = borderMaxs.isEmpty ? Float(1.0) : percentile(borderMaxs, 50.0)
        let borderP50Min = borderMins.isEmpty ? Float(0.0) : percentile(borderMins, 50.0)
        let hasDarkBorderHolder = !borderMaxs.isEmpty
            && borderP50Max < min(Float(0.035), max(cMax95 * 0.06, 0.005))
            && (borderP50Max < 0.004 || borderP50Min > borderP50Max * 0.40)
        let holderCeiling = hasDarkBorderHolder
            ? max(deadFloor, borderP50Max * 1.35 + 0.002)
            : deadFloor

        // Determine if central non-dark pixels carry a C-41 orange mask (scale-invariant)
        var nonDarkR: [Float] = []
        var nonDarkG: [Float] = []
        var nonDarkB: [Float] = []
        let ndFloor = max(holderCeiling, cMax95 * 0.05)
        for i in 0..<rawR.count where rawMaxCh[i] > ndFloor {
            nonDarkR.append(rawR[i])
            nonDarkG.append(rawG[i])
            nonDarkB.append(rawB[i])
        }
        let c41Central: Bool
        if nonDarkR.count >= 32 {
            let ndMR = percentile(nonDarkR, 50.0)
            let ndMG = percentile(nonDarkG, 50.0)
            let ndMB = percentile(nonDarkB, 50.0)
            c41Central = (ndMR > ndMB * 1.6 && ndMR > ndMG * 1.15)
        } else {
            c41Central = false
        }

        var medFilR: [Float] = []
        var medFilG: [Float] = []
        var medFilB: [Float] = []
        medFilR.reserveCapacity(rawR.count)
        medFilG.reserveCapacity(rawR.count)
        medFilB.reserveCapacity(rawR.count)

        let useFlareHolderFilter = hasDarkBorderHolder && (c41Central || borderP50Max < 0.004)
        let backlightFloor = max(cMax95 * 0.35, Float(0.05))
        for i in 0..<rawR.count {
            let r = rawR[i], g = rawG[i], b = rawB[i]
            let maxCh = rawMaxCh[i]
            let minCh = min(r, min(g, b))

            let isDeadHolder = (maxCh < deadFloor)
                || (useFlareHolderFilter && maxCh <= holderCeiling && (maxCh < 0.004 || minCh > maxCh * 0.50))
            let isWhiteBacklight = c41Central
                ? (b > r * 0.72 && g > r * 0.72 && maxCh > backlightFloor)
                : (r > 0.96 && g > 0.96 && b > 0.96 && minCh > maxCh * 0.90)
            if !isDeadHolder && !isWhiteBacklight {
                medFilR.append(medRawR[i])
                medFilG.append(medRawG[i])
                medFilB.append(medRawB[i])
            }
        }

        // Allow up to ~38% wide black surround before falling back to unfiltered central samples
        let useFilteredMed = medFilR.count >= max(32, medRawR.count / 12)
        let mR = max(percentile(useFilteredMed ? medFilR : medRawR, 50.0), 1e-5)
        let mG = max(percentile(useFilteredMed ? medFilG : medRawG, 50.0), 1e-5)
        let mB = max(percentile(useFilteredMed ? medFilB : medRawB, 50.0), 1e-5)

        // --- Pass 2: Full-frame rebate/film-base detection + inner-frame density spans ---
        let fx0 = min(width - 1, Int(Double(width) * 0.02))
        let fx1 = min(width, max(fx0 + 1, Int(Double(width) * 0.98)))
        let fy0 = min(height - 1, Int(Double(height) * 0.02))
        let fy1 = min(height, max(fy0 + 1, Int(Double(height) * 0.98)))

        let ix0 = min(width - 1, Int(Double(width) * 0.14))
        let ix1 = min(width, max(ix0 + 1, Int(Double(width) * 0.86)))
        let iy0 = min(height - 1, Int(Double(height) * 0.10))
        let iy1 = min(height, max(iy0 + 1, Int(Double(height) * 0.80)))

        var rebateR: [Float] = []
        var rebateG: [Float] = []
        var rebateB: [Float] = []

        var innerR: [Float] = []
        var innerG: [Float] = []
        var innerB: [Float] = []
        var innerCount = 0
        var redAtCeilingCount = 0

        // Scale-invariant C-41 orange film floor (handles -3 EV dark scans through +3 EV bright scans)
        let rOrangeFloor = min(Float(0.12), max(cMax95 * 0.12, Float(0.005)))
        let gOrangeFloor = rOrangeFloor * 0.08
        let bOrangeFloor = rOrangeFloor * 0.008
        let nonOrangeSumFloor = min(Float(0.06), max(cMax95 * 0.06, Float(0.003)))

        for y in stride(from: fy0, to: fy1, by: step) {
            let inInnerY = (y >= iy0 && y < iy1)
            for x in stride(from: fx0, to: fx1, by: step) {
                let idx = (y * width + x) * 4
                let sr = pixelsSRGBA[idx]
                let r = toLin(sr)
                let g = toLin(pixelsSRGBA[idx + 1])
                let b = toLin(pixelsSRGBA[idx + 2])

                // C-41 orange film strip (includes unexposed border rebate, excludes black holder & white sprocket holes)
                let isOrangeFilm = (r > rOrangeFloor && g > gOrangeFloor && b > bOrangeFloor && b < g * 0.85 && g < r * 0.95)
                if isOrangeFilm {
                    rebateR.append(r)
                    rebateG.append(g)
                    rebateB.append(b)
                }

                if inInnerY && x >= ix0 && x < ix1 {
                    innerCount += 1
                    // Detect 8-bit ceiling clipping (pinned right at 1.0 sRGB, NOT extended HDR > 1.01)
                    if sr.isFinite && sr >= 0.985 && sr <= 1.005 {
                        redAtCeilingCount += 1
                    }
                    if isOrangeFilm {
                        innerR.append(r)
                        innerG.append(g)
                        innerB.append(b)
                    }
                }
            }
        }

        // Fallback for Black & White or non-orange negatives
        if rebateR.count < 64 {
            rebateR.removeAll(keepingCapacity: true)
            rebateG.removeAll(keepingCapacity: true)
            rebateB.removeAll(keepingCapacity: true)
            for y in stride(from: fy0, to: fy1, by: step) {
                for x in stride(from: fx0, to: fx1, by: step) {
                    let idx = (y * width + x) * 4
                    let r = toLin(pixelsSRGBA[idx])
                    let g = toLin(pixelsSRGBA[idx + 1])
                    let b = toLin(pixelsSRGBA[idx + 2])
                    if (r + g + b) > nonOrangeSumFloor && !(r > 0.96 && g > 0.96 && b > 0.96) {
                        rebateR.append(r)
                        rebateG.append(g)
                        rebateB.append(b)
                    }
                }
            }
        }

        if innerR.count < 64 {
            innerR.removeAll(keepingCapacity: true)
            innerG.removeAll(keepingCapacity: true)
            innerB.removeAll(keepingCapacity: true)
            for y in stride(from: iy0, to: iy1, by: step) {
                for x in stride(from: ix0, to: ix1, by: step) {
                    let idx = (y * width + x) * 4
                    let r = toLin(pixelsSRGBA[idx])
                    let g = toLin(pixelsSRGBA[idx + 1])
                    let b = toLin(pixelsSRGBA[idx + 2])
                    if (r + g + b) > nonOrangeSumFloor && !(r > 0.96 && g > 0.96 && b > 0.96) {
                        innerR.append(r)
                        innerG.append(g)
                        innerB.append(b)
                    }
                }
            }
        }

        if innerR.count < 16 {
            let strideStep = max(4, (width * height / 256) * 4)
            let limit = width * height * 4
            for i in stride(from: 0, to: limit, by: strideStep) {
                let r = max(toLin(pixelsSRGBA[i]), 1e-4)
                let g = max(toLin(pixelsSRGBA[i + 1]), 1e-4)
                let b = max(toLin(pixelsSRGBA[i + 2]), 1e-4)
                innerR.append(r)
                innerG.append(g)
                innerB.append(b)
            }
        }
        if rebateR.count < 16 {
            rebateR = innerR
            rebateG = innerG
            rebateB = innerB
        }

        var stats = ChannelDensityStats()
        stats.medianR = mR
        stats.medianG = mG
        stats.medianB = mB
        stats.rollBalanced = false

        // Film base (rebate): 99.5th percentile across the film strip including border, or user override
        if let customBase = customBase {
            stats.baseR = max(customBase.x.isFinite ? customBase.x : 1.0, 0.001)
            stats.baseG = max(customBase.y.isFinite ? customBase.y : 0.913, 0.001)
            stats.baseB = max(customBase.z.isFinite ? customBase.z : 0.503, 0.001)
        } else {
            stats.baseR = max(percentile(rebateR, 99.5), 0.001)
            stats.baseG = max(percentile(rebateG, 99.5), 0.001)
            stats.baseB = max(percentile(rebateB, 99.5), 0.001)
        }

        // Density above base: d = -ln(clip(neg_lin / base, 1e-4, 1.0))
        let dR = innerR.map { -log(min(max($0 / stats.baseR, 1e-4), 1.0)) }
        let dG = innerG.map { -log(min(max($0 / stats.baseG, 1e-4), 1.0)) }
        let dB = innerB.map { -log(min(max($0 / stats.baseB, 1e-4), 1.0)) }

        let span96R = max(percentile(dR, 96.0) - percentile(dR, 2.0), 0.02)
        let span96G = max(percentile(dG, 96.0) - percentile(dG, 2.0), 0.10)
        let span96B = max(percentile(dB, 96.0) - percentile(dB, 2.0), 0.10)

        let rgRatio = span96R / span96G
        let redCeilingFrac = innerCount > 0 ? Float(redAtCeilingCount) / Float(innerCount) : 0.0

        // Only treat a frame as a clipped-Red 8-bit JPEG scan when BOTH the Red density span collapsed
        // AND a significant fraction of pixels are pinned at the 8-bit 1.0 ceiling (never triggers on RAW scans).
        if rgRatio > 0.30 || redCeilingFrac < 0.20 {
            stats.redUnclippedRatio = 1.0
            stats.spanR = max(percentile(dR, 99.8) - percentile(dR, 0.5), 0.10)
            stats.spanG = max(percentile(dG, 99.8) - percentile(dG, 0.5), 0.10)
            stats.spanB = max(percentile(dB, 99.8) - percentile(dB, 0.5), 0.10)
        } else {
            let redClipped = min(max((0.25 - rgRatio) / 0.15, 0.0), 1.0)
            stats.redUnclippedRatio = 1.0 - redClipped
            stats.spanR = max(span96R, 0.04)
            stats.spanG = span96G
            stats.spanB = span96B
        }

        stats.expR = min(stats.spanG / stats.spanR, 16.0)
        stats.expG = 1.0
        stats.expB = stats.spanG / stats.spanB

        return stats
    }

    // MARK: - Roll-Level Analysis (Shared Colour Balance & Film Base)

    @inline(__always)
    private static func isLikelyOrangeC41(_ s: ChannelDensityStats) -> Bool {
        s.baseR > s.baseB * 1.6 && s.baseR > s.baseG * 1.05
    }

    /// True when the scan shows no C-41 orange mask and uniform monochrome density across R/G/B
    /// (e.g., Tri-X / HP5 / T-Max true silver B&W negatives). Never triggers on C-41 colour negatives.
    public static func isNeutralSilverBW(_ s: ChannelDensityStats) -> Bool {
        guard s.redUnclippedRatio > 0.95,
              s.baseR.isFinite, s.baseG.isFinite, s.baseB.isFinite,
              s.medianR.isFinite, s.medianG.isFinite, s.medianB.isFinite,
              s.spanR.isFinite, s.spanG.isFinite, s.spanB.isFinite else {
            return false
        }
        let bMax = max(s.baseR, max(s.baseG, s.baseB))
        let bMin = max(min(s.baseR, min(s.baseG, s.baseB)), 1e-5)
        let mMax = max(s.medianR, max(s.medianG, s.medianB))
        let mMin = max(min(s.medianR, min(s.medianG, s.medianB)), 1e-5)
        let sMax = max(s.spanR, max(s.spanG, s.spanB))
        let sMin = max(min(s.spanR, min(s.spanG, s.spanB)), 1e-3)
        return (bMax / bMin < 1.35) && (mMax / mMin < 1.35) && (sMax / sMin < 1.35)
    }

    @inline(__always)
    private static func isLikelyNeutralBW(_ s: ChannelDensityStats) -> Bool {
        s.baseR < s.baseB * 1.35 && s.baseG < s.baseB * 1.25 && s.medianR < s.medianB * 1.35
    }

    /// Computes a shared roll-wide colour balance and film base across all frames of a roll.
    /// Excludes explicitly B&W frames when ≥2 colour frames are present so mixed rolls keep accurate colour balance.
    public static func analyzeRoll(_ items: [FilmItem]) -> RollAnalysis {
        let colorItems = items.filter { $0.recipe.conversionModel != .blackAndWhite }
        let source = colorItems.count >= 2 ? colorItems : items
        return analyzeRoll(stats: source.map { $0.frameStats })
    }

    /// Overload operating directly on `[ChannelDensityStats]` (thread-safe snapshot friendly).
    public static func analyzeRoll(stats allStats: [ChannelDensityStats]) -> RollAnalysis {
        let validAll = allStats.filter {
            $0.medianR.isFinite && $0.medianG.isFinite && $0.medianB.isFinite &&
            $0.baseR.isFinite && $0.baseG.isFinite && $0.baseB.isFinite &&
            $0.medianR > 1e-5 && $0.medianG > 1e-5 && $0.medianB > 1e-5
        }
        let unclipped = validAll.filter { $0.redUnclippedRatio > 0.5 }
        let basePool = unclipped.isEmpty ? validAll : unclipped
        // When C-41 orange-mask frames dominate a mixed roll, don't let neutral silver B&W frames skew roll colour balance
        let c41Only = basePool.filter { isLikelyOrangeC41($0) }
        let pool = c41Only.count >= 2 ? c41Only : basePool

        var roll = RollAnalysis()
        roll.frameCount = pool.count
        guard !pool.isEmpty else { return roll }

        // Pure silver B&W rolls use equal (1.50, 1.50, 1.50) exponents so Roll Analysis is exposure-invariant
        let poolIsNeutralBW = c41Only.isEmpty && pool.allSatisfy { isNeutralSilverBW($0) }
        let eR = poolIsNeutralBW ? defaultExpG : defaultExpR
        let eB = poolIsNeutralBW ? defaultExpG : defaultExpB

        var uR: [Float] = []
        var uB: [Float] = []
        var bR: [Float] = []
        var bG: [Float] = []
        var bB: [Float] = []
        uR.reserveCapacity(pool.count)
        uB.reserveCapacity(pool.count)
        bR.reserveCapacity(pool.count)
        bG.reserveCapacity(pool.count)
        bB.reserveCapacity(pool.count)

        for s in pool {
            let lg = log(s.medianG)
            uR.append(eR * log(s.medianR) - defaultExpG * lg)
            uB.append(eB * log(s.medianB) - defaultExpG * lg)
            bR.append(s.baseR)
            bG.append(s.baseG)
            bB.append(s.baseB)
        }

        roll.logBalanceR = percentile(uR, 50.0)
        roll.logBalanceB = percentile(uB, 50.0)
        roll.baseR = max(percentile(bR, 50.0), 0.001)
        roll.baseG = max(percentile(bG, 50.0), 0.001)
        roll.baseB = max(percentile(bB, 50.0), 0.001)
        return roll
    }

    /// Applies shared roll-wide colour balance & film base to a single frame's stats.
    /// Keeps the frame's own exposure anchor (`medianG`) and any fitted reference intact.
    /// No-op when `roll.frameCount < 2` or when applying a C-41 orange-mask roll balance to a true neutral B&W negative.
    public static func applyRoll(_ roll: RollAnalysis, to stats: ChannelDensityStats) -> ChannelDensityStats {
        guard roll.frameCount >= 2,
              stats.medianG.isFinite, stats.medianG > 1e-5,
              roll.logBalanceR.isFinite, roll.logBalanceB.isFinite else {
            return stats
        }
        // Do not inject a C-41 orange-mask colour balance onto a neutral silver B&W negative mixed into the same roll
        let rollIsOrangeC41 = roll.baseR > roll.baseB * 1.6 && roll.baseR > roll.baseG * 1.05
        if rollIsOrangeC41 && isLikelyNeutralBW(stats) {
            return stats
        }

        let rbMax = max(roll.baseR, max(roll.baseG, roll.baseB))
        let rbMin = max(min(roll.baseR, min(roll.baseG, roll.baseB)), 1e-5)
        let useNeutralExps = !rollIsOrangeC41 && (rbMax / rbMin < 1.35) && isNeutralSilverBW(stats)
        let eR = useNeutralExps ? defaultExpG : defaultExpR
        let eB = useNeutralExps ? defaultExpG : defaultExpB

        var out = stats
        let lg = log(stats.medianG)
        let mr = expf((defaultExpG * lg + roll.logBalanceR) / eR)
        let mb = expf((defaultExpG * lg + roll.logBalanceB) / eB)
        out.medianR = mr.isFinite ? max(mr, 1e-5) : stats.medianR
        out.medianG = stats.medianG
        out.medianB = mb.isFinite ? max(mb, 1e-5) : stats.medianB
        out.baseR = roll.baseR
        out.baseG = roll.baseG
        out.baseB = roll.baseB
        out.rollBalanced = true
        return out
    }

    /// Samples a 5x5 average in extended linear sRGB around normalized coordinate (u, v) in [0, 1] for the Film Base Eyedropper
    public static func sampleFilmBase(
        width: Int,
        height: Int,
        pixelsSRGBA: [Float],
        normalizedU: Double,
        normalizedV: Double,
        linearInput: Bool = false
    ) -> SIMD3<Float> {
        guard width > 0, height > 0, pixelsSRGBA.count >= width * height * 4,
              normalizedU.isFinite, normalizedV.isFinite else {
            return SIMD3<Float>(1.0, 0.67, 0.14)
        }
        let u = min(max(normalizedU, 0.0), 1.0)
        let v = min(max(normalizedV, 0.0), 1.0)
        let cx = min(max(Int(u * Double(width)), 0), width - 1)
        let cy = min(max(Int(v * Double(height)), 0), height - 1)

        @inline(__always)
        func toLin(_ c: Float) -> Float {
            if linearInput { return c.isFinite ? max(c, 0.0) : 0.0 }
            return srgbToLin(c)
        }

        var sumR: Float = 0
        var sumG: Float = 0
        var sumB: Float = 0
        var count: Float = 0

        for dy in -2...2 {
            for dx in -2...2 {
                let x = min(max(cx + dx, 0), width - 1)
                let y = min(max(cy + dy, 0), height - 1)
                let idx = (y * width + x) * 4
                sumR += toLin(pixelsSRGBA[idx])
                sumG += toLin(pixelsSRGBA[idx + 1])
                sumB += toLin(pixelsSRGBA[idx + 2])
                count += 1
            }
        }

        // Preserve dark/dense linear blue accuracy down to 1e-4 (clamping to 0.01 skewed dense frames)
        return SIMD3<Float>(
            max(sumR / count, 1e-4),
            max(sumG / count, 1e-4),
            max(sumB / count, 1e-4)
        )
    }

    /// Samples a `(2*radius+1) x (2*radius+1)` patch (default `9x9`) around normalized source coordinates `(u, v)`
    /// and returns per-channel median linear sRGB (grain- and dust-resistant for 1-click neutral white balance).
    public static func sampleSourcePatchMedian(
        width: Int,
        height: Int,
        pixelsSRGBA: [Float],
        normalizedU: Double,
        normalizedV: Double,
        radius: Int = 4,
        linearInput: Bool = false
    ) -> SIMD3<Float>? {
        guard width >= 1, height >= 1, pixelsSRGBA.count >= width * height * 4,
              normalizedU.isFinite, normalizedV.isFinite else {
            return nil
        }
        let rad = min(max(radius, 0), 16)
        let u = min(max(normalizedU, 0.0), 1.0)
        let v = min(max(normalizedV, 0.0), 1.0)
        let cx = min(max(Int(floor(u * Double(width))), 0), width - 1)
        let cy = min(max(Int(floor(v * Double(height))), 0), height - 1)
        let cap = (2 * rad + 1) * (2 * rad + 1)
        var rs: [Float] = []
        var gs: [Float] = []
        var bs: [Float] = []
        rs.reserveCapacity(cap)
        gs.reserveCapacity(cap)
        bs.reserveCapacity(cap)

        @inline(__always)
        func toLin(_ c: Float) -> Float {
            if linearInput { return c.isFinite ? max(c, 0.0) : 0.0 }
            return srgbToLin(c)
        }

        for dy in -rad...rad {
            let y = min(max(cy + dy, 0), height - 1)
            let rowOff = y * width
            for dx in -rad...rad {
                let x = min(max(cx + dx, 0), width - 1)
                let idx = (rowOff + x) * 4
                rs.append(toLin(pixelsSRGBA[idx]))
                gs.append(toLin(pixelsSRGBA[idx + 1]))
                bs.append(toLin(pixelsSRGBA[idx + 2]))
            }
        }
        return SIMD3<Float>(
            percentile(rs, 50.0),
            percentile(gs, 50.0),
            percentile(bs, 50.0)
        )
    }

    /// Direct Swift port of `fit_exponents(neg_lin, ref_lin, base)` using quantile alignment + 4-iteration 2-sigma outlier rejection
    public static func fitExponentsFromReference(
        negWidth: Int,
        negHeight: Int,
        negPixelsSRGBA: [Float],
        refWidth: Int,
        refHeight: Int,
        refPixelsSRGBA: [Float],
        base: SIMD3<Float>,
        linearInput: Bool = false
    ) -> (exponents: SIMD3<Float>, levels: SIMD3<Float>) {
        var outExps = SIMD3<Float>(3.5, 1.5, 1.45)
        var outLevels = SIMD3<Float>(0.025, 0.032, 0.035)
        guard negWidth > 0, negHeight > 0, negPixelsSRGBA.count >= negWidth * negHeight * 4,
              refWidth > 0, refHeight > 0, refPixelsSRGBA.count >= refWidth * refHeight * 4 else {
            return (outExps, outLevels)
        }

        @inline(__always)
        func negToLin(_ c: Float) -> Float {
            guard c.isFinite else { return 0.0 }
            return linearInput ? max(c, 0.0) : max(srgbToLin(c), 0.0)
        }

        var negCh: [[Float]] = [[], [], []]
        var refCh: [[Float]] = [[], [], []]

        let nStep = max(1, min(negWidth, negHeight) / 160)
        let ny0 = min(negHeight - 1, Int(Double(negHeight) * 0.15))
        let ny1 = min(negHeight, max(ny0 + 1, Int(Double(negHeight) * 0.78)))
        let nx0 = min(negWidth - 1, Int(Double(negWidth) * 0.16))
        let nx1 = min(negWidth, max(nx0 + 1, Int(Double(negWidth) * 0.84)))
        for y in stride(from: ny0, to: ny1, by: nStep) {
            for x in stride(from: nx0, to: nx1, by: nStep) {
                let i = (y * negWidth + x) * 4
                negCh[0].append(max(negToLin(negPixelsSRGBA[i]), 1e-5))
                negCh[1].append(max(negToLin(negPixelsSRGBA[i + 1]), 1e-5))
                negCh[2].append(max(negToLin(negPixelsSRGBA[i + 2]), 1e-5))
            }
        }

        let rStep = max(1, min(refWidth, refHeight) / 160)
        let ry0 = min(refHeight - 1, Int(Double(refHeight) * 0.15))
        let ry1 = min(refHeight, max(ry0 + 1, Int(Double(refHeight) * 0.78)))
        let rx0 = min(refWidth - 1, Int(Double(refWidth) * 0.16))
        let rx1 = min(refWidth, max(rx0 + 1, Int(Double(refWidth) * 0.84)))
        for y in stride(from: ry0, to: ry1, by: rStep) {
            for x in stride(from: rx0, to: rx1, by: rStep) {
                let i = (y * refWidth + x) * 4
                let r = max(srgbToLin(refPixelsSRGBA[i]), 0)
                let g = max(srgbToLin(refPixelsSRGBA[i + 1]), 0)
                let b = max(srgbToLin(refPixelsSRGBA[i + 2]), 0)
                if !(r > 0.94 && g > 0.94 && b > 0.94) {
                    refCh[0].append(r)
                    refCh[1].append(g)
                    refCh[2].append(b)
                }
            }
        }

        for c in 0..<3 {
            negCh[c].sort()
            refCh[c].sort()
        }

        let bases = [
            base.x.isFinite ? base.x : 1.0,
            base.y.isFinite ? base.y : 0.913,
            base.z.isFinite ? base.z : 0.503
        ]

        for c in 0..<3 {
            guard !negCh[c].isEmpty, !refCh[c].isEmpty else { continue }
            var xs: [Double] = []
            var ys: [Double] = []
            for pStep in 2...98 {
                let pPos = Double(pStep)
                let pNeg = 100.0 - pPos
                let nVal = percentileSorted(negCh[c], pNeg)
                let rVal = percentileSorted(refCh[c], pPos)
                let t = Double(min(max(nVal / max(bases[c], 0.01), 1e-4), 1.0))
                if t < 0.992 && rVal > 0.004 && rVal < 0.92 {
                    xs.append(log(t))
                    ys.append(log(Double(rVal) + 1e-4))
                }
            }
            guard xs.count >= 6 else { continue }

            var mask = Array(repeating: true, count: xs.count)
            var slope = -1.5
            var intercept = -3.5

            for _ in 0..<5 {
                var sumX = 0.0, sumY = 0.0, count = 0.0
                for i in 0..<xs.count where mask[i] {
                    sumX += xs[i]; sumY += ys[i]; count += 1.0
                }
                guard count >= 4 else { break }
                let mX = sumX / count
                let mY = sumY / count
                var num = 0.0, den = 0.0
                for i in 0..<xs.count where mask[i] {
                    num += (xs[i] - mX) * (ys[i] - mY)
                    den += (xs[i] - mX) * (xs[i] - mX)
                }
                slope = num / max(den, 1e-9)
                intercept = mY - slope * mX

                var resSq = 0.0
                for i in 0..<xs.count {
                    let r = ys[i] - (intercept + slope * xs[i])
                    resSq += r * r
                }
                let std = max(sqrt(resSq / Double(xs.count)), 1e-4)
                for i in 0..<xs.count {
                    mask[i] = abs(ys[i] - (intercept + slope * xs[i])) < 2.0 * std
                }
            }

            if slope.isFinite && intercept.isFinite {
                outExps[c] = Float(max(0.2, min(-slope, 25.0)))
                outLevels[c] = Float(max(0.001, min(exp(intercept), 0.25)))
            }
        }

        return (outExps, outLevels)
    }

    public static func percentile(_ arr: [Float], _ p: Double) -> Float {
        // Filter out any NaN/Inf before sorting so Swift's sort never traps on non-finite values
        let clean = arr.allSatisfy(\.isFinite) ? arr : arr.filter(\.isFinite)
        guard !clean.isEmpty else { return 0.5 }
        let s = clean.sorted()
        return percentileSorted(s, p)
    }

    public static func percentileSorted(_ s: [Float], _ p: Double) -> Float {
        guard !s.isEmpty else { return 0.5 }
        let clampedP = min(max(p / 100.0, 0.0), 1.0)
        let idx = clampedP * Double(s.count - 1)
        let lower = Int(floor(idx))
        let upper = Int(ceil(idx))
        if lower == upper { return s[lower] }
        let weight = Float(idx - Double(lower))
        return s[lower] * (1.0 - weight) + s[upper] * weight
    }
}
