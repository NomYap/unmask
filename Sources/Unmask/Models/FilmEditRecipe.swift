import Foundation
import simd

public enum ConversionModel: String, CaseIterable, Codable, Identifiable {
    // Raw values are persisted in saved recipe JSON files (including legacy sidecars) — never change them; use `displayName` in the UI.
    case calibratedC41 = "Auto C-41 (Calibrated)"
    case rawTherapeePowerLaw = "RawTherapee Power-Law"
    case blackAndWhite = "Black & White"

    public var id: String { rawValue }

    /// Short user-facing name for pickers.
    public var displayName: String {
        switch self {
        case .calibratedC41: return "Colour"
        case .rawTherapeePowerLaw: return "Colour (Soft)"
        case .blackAndWhite: return "Black & White"
        }
    }

    public var subtitle: String {
        switch self {
        case .calibratedC41:
            return "RawTherapee film-negative look: per-channel power law normalised to the frame median, RT tone curves"
        case .rawTherapeePowerLaw:
            return "Same colour, gentler contrast with protected highlights and shadows (more latitude for editing)"
        case .blackAndWhite:
            return "Monochrome inversion (luminance of the colour conversion)"
        }
    }

    public init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        self = ConversionModel(rawValue: raw) ?? .calibratedC41
    }
}

public struct ChannelDensityStats: Codable, Equatable {
    /// Film base (rebate) linear sRGB estimate. Used by the eyedropper/legacy paths and the UI swatch.
    public var baseR: Float = 1.000
    public var baseG: Float = 0.913
    public var baseB: Float = 0.503

    /// Per-channel reference input of the negative (RawTherapee "RefInput"): median of the central 60 % of the frame,
    /// in LINEAR REC.2020. The conversion maps this value to 1/24 (RT "RefOutput" = 65535/24) in every channel.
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

    /// Auto-computed RawTherapee exponents (with G as reference) — informational
    public var expR: Float = 6.75
    public var expG: Float = 1.00
    public var expB: Float = 0.75

    /// 99.5th percentile exposure normalizer (legacy)
    public var rtNorm995: Float = 0.015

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

/// Roll-level analysis shared by all frames of a roll (NLP-style "Roll Analysis").
/// Colour balance is shared across the roll; each frame keeps its own exposure normalisation.
public struct RollAnalysis: Codable, Equatable {
    /// Exposure-invariant log colour balance of the roll: e_R·ln(mR) − e_G·ln(mG) and e_B·ln(mB) − e_G·ln(mG)
    /// (robust median over frames, e = RT exponents 2.04/1.5/1.29).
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

public struct FilmEditRecipe: Codable, Equatable {
    public var isConverted: Bool = true
    public var conversionModel: ConversionModel = .calibratedC41

    // Film Base (Rebate) override via Eyedropper — when set, the film base is rendered neutral (colour balance from the rebate)
    public var hasCustomFilmBase: Bool = false
    public var customFilmBaseR: Float = 1.000
    public var customFilmBaseG: Float = 0.913
    public var customFilmBaseB: Float = 0.503

    // Basic Right-Hand Panel Adjustments
    /// Multiplier on the density exponents (1.0 = RawTherapee default contrast)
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
    /// Capture sharpness (-100 to +100, 0 = calibrated default matching RawTherapee capture sharpening)
    public var sharpness: Double = 0.0

    // Color Balance
    /// Warmth / Coolness (shifts Red vs Blue ratio, -100 to +100)
    public var temperature: Double = 0.0
    /// Green / Magenta Tint (-100 to +100)
    public var tint: Double = 0.0
    /// Color Saturation (-100 to +100)
    public var saturation: Double = 0.0

    // Geometry
    public var flipHorizontal: Bool = false
    public var rotationQuarterTurns: Int = 0

    public init() {}

    private enum CodingKeys: String, CodingKey {
        case isConverted, conversionModel, hasCustomFilmBase, customFilmBaseR, customFilmBaseG, customFilmBaseB
        case refExponent, exposure, contrast, highlights, shadows, blacks, sharpness
        case temperature, tint, saturation, flipHorizontal, rotationQuarterTurns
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
