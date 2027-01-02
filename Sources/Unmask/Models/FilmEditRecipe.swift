import Foundation
import simd

public enum ConversionModel: String, CaseIterable, Codable, Identifiable {
    // Raw values are persisted in saved recipe JSON files; use `displayName` in the UI.
    case calibratedC41 = "Auto C-41 (Calibrated)"
    case softPowerLaw = "Soft Power-Law"
    case blackAndWhite = "Black & White"

    public var id: String { rawValue }

    /// Short user-facing name for pickers.
    public var displayName: String {
        switch self {
        case .calibratedC41: return "Colour"
        case .softPowerLaw: return "Soft"
        case .blackAndWhite: return "B&W"
        }
    }

    public var subtitle: String {
        switch self {
        case .calibratedC41:
            return "Natural darkroom colour look with balanced blacks and smooth highlights."
        case .softPowerLaw:
            return "Luminous matte look with gentler contrast and extra highlight latitude. Good for harsh sun or further editing."
        case .blackAndWhite:
            return "Silver-gelatin black-and-white print look with rich blacks. Works with B&W film and colour negatives."
        }
    }

    public init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        if let exact = ConversionModel(rawValue: raw) {
            self = exact
        } else if raw.hasSuffix("Power-Law") {
            self = .softPowerLaw
        } else {
            self = .calibratedC41
        }
    }
}

public struct ChannelDensityStats: Codable, Equatable, Sendable {
    /// Film base (rebate) linear sRGB estimate. Used by the eyedropper/legacy paths and the UI swatch.
    public var baseR: Float = 1.000
    public var baseG: Float = 0.913
    public var baseB: Float = 0.503

    /// Per-channel negative transmittance median of the central 60% of the frame in linear Rec.2020.
    /// Inversion maps this median to a 1/24 linear midtone anchor in every channel.
    /// When Roll Analysis is active these are replaced by roll-balanced values (see `RollAnalyzer.applyRoll`).
    public var medianR: Float = 0.30
    public var medianG: Float = 0.13
    public var medianB: Float = 0.045
    /// True when `median*` were replaced by roll-level colour balance.
    public var rollBalanced: Bool = false

    /// Per-channel log-density span (P99.8 - P0.5 of d = -ln(neg/base))
    public var spanR: Float = 0.200
    public var spanG: Float = 1.350
    public var spanB: Float = 1.800

    /// Auto-computed relative channel density exponents (with G as reference; informational)
    public var expR: Float = 6.75
    public var expG: Float = 1.00
    public var expB: Float = 0.75

    /// How much unclipped Red headroom exists in the scan (0 = orange mask clipped R at 1.0, 1 = unclipped RAW)
    public var redUnclippedRatio: Float = 1.0

    /// Optional fitted exponents & levels from a reference positive image (`fit_exponents`)
    public var hasFittedReference: Bool = false
    public var fittedExpR: Float = 3.85
    public var fittedExpG: Float = 2.41
    public var fittedExpB: Float = 1.65
    public var fittedLevelR: Float = 0.037
    public var fittedLevelG: Float = 0.012
    public var fittedLevelB: Float = 0.016

    public init() {}
}

/// Roll-level analysis shared by all frames of a roll.
/// Colour balance is shared across the roll; each frame keeps its own exposure normalisation.
public struct RollAnalysis: Codable, Equatable, Sendable {
    /// Exposure-invariant log colour balance of the roll: e_R·ln(mR) - e_G·ln(mG) and e_B·ln(mB) - e_G·ln(mG)
    /// (robust median over frames, using default Rec.2020 power-law exponents 2.04/1.50/1.29).
    public var logBalanceR: Float = 0
    public var logBalanceB: Float = 0
    /// Roll film base (linear sRGB), median of per-frame estimates.
    public var baseR: Float = 1.0
    public var baseG: Float = 0.913
    public var baseB: Float = 0.503
    /// Number of frames that contributed.
    public var frameCount: Int = 0

    public init() {}
}

/// Non-destructive normalised crop rectangle in post-rotation, post-flip image space ([0, 1] x [0, 1]).
public struct CropRect: Codable, Equatable {
    public var x: Double
    public var y: Double
    public var w: Double
    public var h: Double

    public static let full = CropRect(x: 0.0, y: 0.0, w: 1.0, h: 1.0)

    public init(x: Double, y: Double, w: Double, h: Double) {
        self.x = x
        self.y = y
        self.w = w
        self.h = h
    }

    /// Clamps to valid bounds (x, y in [0, 0.95], w, h >= 0.05, x + w <= 1, y + h <= 1).
    /// Returns nil when non-finite or effectively full-frame.
    public func normalized() -> CropRect? {
        guard x.isFinite, y.isFinite, w.isFinite, h.isFinite else { return nil }
        let cx = min(max(x, 0.0), 0.95)
        let cy = min(max(y, 0.0), 0.95)
        var cw = min(max(w, 0.05), 1.0 - cx)
        var ch = min(max(h, 0.05), 1.0 - cy)
        if cx + cw > 1.0 { cw = max(0.05, 1.0 - cx) }
        if cy + ch > 1.0 { ch = max(0.05, 1.0 - cy) }
        if cx <= 0.001 && cy <= 0.001 && cw >= 0.999 && ch >= 0.999 {
            return nil
        }
        return CropRect(x: cx, y: cy, w: cw, h: ch)
    }

    /// Mirrors crop horizontally when Flip Horizontal is toggled.
    public func flippedHorizontally() -> CropRect? {
        guard let c = normalized() else { return nil }
        return CropRect(x: 1.0 - c.x - c.w, y: c.y, w: c.w, h: c.h).normalized()
    }

    /// Rotates crop by `deltaTurns` 90-degree clockwise quarter-turns.
    public func rotated(byQuarterTurns deltaTurns: Int) -> CropRect? {
        guard let c = normalized() else { return nil }
        switch ((deltaTurns % 4) + 4) % 4 {
        case 1: return CropRect(x: 1.0 - c.y - c.h, y: c.x, w: c.h, h: c.w).normalized()
        case 2: return CropRect(x: 1.0 - c.x - c.w, y: 1.0 - c.y - c.h, w: c.w, h: c.h).normalized()
        case 3: return CropRect(x: c.y, y: 1.0 - c.x - c.w, w: c.h, h: c.w).normalized()
        default: return c
        }
    }

    /// Maps a crop rect from one frame's display orientation into another frame's display orientation
    /// so the same physical negative region is framed across rotated or flipped frames in a roll.
    public func transformed(
        fromTurns srcTurns: Int,
        fromFlip srcFlip: Bool,
        toTurns dstTurns: Int,
        toFlip dstFlip: Bool
    ) -> CropRect? {
        guard var c = normalized() else { return nil }
        if srcFlip {
            guard let flipped = c.flippedHorizontally() else { return nil }
            c = flipped
        }
        let delta = (((dstTurns - srcTurns) % 4) + 4) % 4
        if delta != 0 {
            guard let rotated = c.rotated(byQuarterTurns: delta) else { return nil }
            c = rotated
        }
        if dstFlip {
            guard let flipped = c.flippedHorizontally() else { return nil }
            c = flipped
        }
        return c.normalized()
    }

    public func isEffectivelyEqual(to other: CropRect?) -> Bool {
        let a = self.normalized()
        let b = other?.normalized()
        switch (a, b) {
        case (nil, nil): return true
        case let (ca?, cb?):
            return abs(ca.x - cb.x) <= 1e-4
                && abs(ca.y - cb.y) <= 1e-4
                && abs(ca.w - cb.w) <= 1e-4
                && abs(ca.h - cb.h) <= 1e-4
        default: return false
        }
    }
}

public struct FilmEditRecipe: Codable, Equatable {
    public var isConverted: Bool = true
    public var conversionModel: ConversionModel = .calibratedC41

    // Film Base (Rebate) override via Eyedropper: when set, renders the sampled film base neutral
    public var hasCustomFilmBase: Bool = false
    public var customFilmBaseR: Float = 1.000
    public var customFilmBaseG: Float = 0.913
    public var customFilmBaseB: Float = 0.503

    // Basic Right-Hand Panel Adjustments
    /// Multiplier on the density exponents (1.0 = default calibrated emulsion contrast)
    public var refExponent: Double = 1.0
    /// Exposure (slider -100 to +100 = -2.0 to +2.0 stops)
    public var exposure: Double = 0.0
    /// Contrast (-100 to +100)
    public var contrast: Double = 0.0
    /// Highlights (-100 to +100); negative values recover highlight detail
    public var highlights: Double = 0.0
    /// Shadows (-100 to +100)
    public var shadows: Double = 0.0
    /// Black point offset (-100 to +100)
    public var blacks: Double = 0.0
    /// Capture sharpness (-100 to +100, 0 = neutral calibrated optical capture sharpness)
    public var sharpness: Double = 0.0

    // Color Balance
    /// Warmth / Coolness (shifts Red vs Blue ratio, -100 to +100)
    public var temperature: Double = 0.0
    /// Green / Magenta Tint (-100 to +100)
    public var tint: Double = 0.0
    /// Color Saturation (-100 to +100)
    public var saturation: Double = 0.0

    // Geometry & Input Encoding
    public var flipHorizontal: Bool = false
    public var rotationQuarterTurns: Int = 0
    public var crop: CropRect? = nil
    /// Fine tilt straightening in degrees (-10.0 to +10.0, clockwise positive, auto-inscribed).
    public var straightenDegrees: Double = 0.0
    /// True for untagged gamma-1.0 linear scanner TIFFs (skips sRGB linearization).
    public var linearInput: Bool = false

    // Optional fitted exponents & levels from a reference positive image (`fit_exponents`)
    public var hasFittedReference: Bool = false
    public var fittedExpR: Float = 3.85
    public var fittedExpG: Float = 2.41
    public var fittedExpB: Float = 1.65
    public var fittedLevelR: Float = 0.037
    public var fittedLevelG: Float = 0.012
    public var fittedLevelB: Float = 0.016

    public init() {}

    private enum CodingKeys: String, CodingKey {
        case isConverted, conversionModel, hasCustomFilmBase, customFilmBaseR, customFilmBaseG, customFilmBaseB
        case refExponent, exposure, contrast, highlights, shadows, blacks, sharpness
        case temperature, tint, saturation, flipHorizontal, rotationQuarterTurns, crop, straightenDegrees, linearInput
        case hasFittedReference, fittedExpR, fittedExpG, fittedExpB, fittedLevelR, fittedLevelG, fittedLevelB
    }

    /// Tolerant decoding: any missing or non-finite key keeps its default, so older/corrupt sidecars always load safely.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = FilmEditRecipe()
        func finiteDouble(_ key: CodingKeys, fallback: Double) -> Double {
            guard let v = try? c.decodeIfPresent(Double.self, forKey: key), v.isFinite else { return fallback }
            return v
        }
        func finiteFloat(_ key: CodingKeys, fallback: Float) -> Float {
            guard let v = try? c.decodeIfPresent(Float.self, forKey: key), v.isFinite else { return fallback }
            return v
        }
        isConverted = (try? c.decodeIfPresent(Bool.self, forKey: .isConverted)) ?? d.isConverted
        conversionModel = (try? c.decodeIfPresent(ConversionModel.self, forKey: .conversionModel)) ?? d.conversionModel
        hasCustomFilmBase = (try? c.decodeIfPresent(Bool.self, forKey: .hasCustomFilmBase)) ?? d.hasCustomFilmBase
        customFilmBaseR = finiteFloat(.customFilmBaseR, fallback: d.customFilmBaseR)
        customFilmBaseG = finiteFloat(.customFilmBaseG, fallback: d.customFilmBaseG)
        customFilmBaseB = finiteFloat(.customFilmBaseB, fallback: d.customFilmBaseB)
        refExponent = finiteDouble(.refExponent, fallback: d.refExponent)
        exposure = finiteDouble(.exposure, fallback: d.exposure)
        contrast = finiteDouble(.contrast, fallback: d.contrast)
        highlights = finiteDouble(.highlights, fallback: d.highlights)
        shadows = finiteDouble(.shadows, fallback: d.shadows)
        blacks = finiteDouble(.blacks, fallback: d.blacks)
        sharpness = finiteDouble(.sharpness, fallback: d.sharpness)
        temperature = finiteDouble(.temperature, fallback: d.temperature)
        tint = finiteDouble(.tint, fallback: d.tint)
        saturation = finiteDouble(.saturation, fallback: d.saturation)
        flipHorizontal = (try? c.decodeIfPresent(Bool.self, forKey: .flipHorizontal)) ?? d.flipHorizontal
        let rawTurns = (try? c.decodeIfPresent(Int.self, forKey: .rotationQuarterTurns)) ?? d.rotationQuarterTurns
        rotationQuarterTurns = ((rawTurns % 4) + 4) % 4
        crop = (try? c.decodeIfPresent(CropRect.self, forKey: .crop))?.normalized()
        let rawStraighten = finiteDouble(.straightenDegrees, fallback: d.straightenDegrees)
        straightenDegrees = min(max(rawStraighten, -10.0), 10.0)
        linearInput = (try? c.decodeIfPresent(Bool.self, forKey: .linearInput)) ?? d.linearInput
        hasFittedReference = (try? c.decodeIfPresent(Bool.self, forKey: .hasFittedReference)) ?? d.hasFittedReference
        fittedExpR = finiteFloat(.fittedExpR, fallback: d.fittedExpR)
        fittedExpG = finiteFloat(.fittedExpG, fallback: d.fittedExpG)
        fittedExpB = finiteFloat(.fittedExpB, fallback: d.fittedExpB)
        fittedLevelR = finiteFloat(.fittedLevelR, fallback: d.fittedLevelR)
        fittedLevelG = finiteFloat(.fittedLevelG, fallback: d.fittedLevelG)
        fittedLevelB = finiteFloat(.fittedLevelB, fallback: d.fittedLevelB)
    }

    public mutating func resetAdjustments() {
        refExponent = 1.0
        exposure = 0.0
        contrast = 0.0
        highlights = 0.0
        shadows = 0.0
        blacks = 0.0
        sharpness = 0.0
        temperature = 0.0
        tint = 0.0
        saturation = 0.0
    }
}
