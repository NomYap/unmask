import SwiftUI

/// Direction B ("Darkroom Hardware") optical palette & machined geometry tokens
/// shared across native macOS views (strictly zero @State).
enum DarkroomTheme {
    /// Strictly neutral darkroom surround for accurate colour judging
    static let viewportBg = Color(red: 0.055, green: 0.055, blue: 0.062)
    static let chromeBg = Color(red: 0.085, green: 0.085, blue: 0.094)
    static let panelBg = Color(red: 0.105, green: 0.105, blue: 0.116)
    static let toolbarBg = Color(red: 0.120, green: 0.120, blue: 0.132)
    static let cardBg = Color(red: 0.088, green: 0.088, blue: 0.098)
    static let controlBg = Color(red: 0.145, green: 0.145, blue: 0.160)
    static let controlPressedBg = Color(red: 0.185, green: 0.185, blue: 0.205)

    static let borderHairline = Color.white.opacity(0.11)
    static let borderSubtle = Color.white.opacity(0.07)
    static let borderStrong = Color.white.opacity(0.18)

    /// Kodak Amber: negative scans, film rebate stencil codes, and active darkroom tools
    static let amber = Color(red: 0.922, green: 0.580, blue: 0.220)
    static let amberFill = Color(red: 0.769, green: 0.353, blue: 0.141)
    static let amberFillPressed = Color(red: 0.650, green: 0.285, blue: 0.105)
    static let amberSoft = Color(red: 0.922, green: 0.580, blue: 0.220).opacity(0.15)
    static let amberBorder = Color(red: 0.922, green: 0.580, blue: 0.220).opacity(0.52)

    /// Archival Teal: converted positive indicators and primary Export actions
    static let teal = Color(red: 0.353, green: 0.761, blue: 0.800)
    static let tealFill = Color(red: 0.122, green: 0.435, blue: 0.471)
    static let tealFillPressed = Color(red: 0.095, green: 0.355, blue: 0.388)
    static let tealSoft = Color(red: 0.353, green: 0.761, blue: 0.800).opacity(0.14)
    static let tealBorder = Color(red: 0.353, green: 0.761, blue: 0.800).opacity(0.46)

    static let inkOnFill = Color(red: 0.980, green: 0.973, blue: 0.957)

    static let radiusControl: CGFloat = 4
    static let radiusBadge: CGFloat = 3
}

/// Crisp machined 4pt hardware button style with subtle 1pt borders (zero @State).
struct DarkroomButtonStyle: ButtonStyle {
    enum Role {
        case neutral
        case amberActive
        case amberProminent
        case tealSubtle
        case tealProminent
    }

    @Environment(\.isEnabled) private var isEnabled

    let role: Role
    var compact: Bool = false
    var iconOnly: Bool = false
    var fillWidth: Bool = false

    func makeBody(configuration: Configuration) -> some View {
        let pressed = configuration.isPressed && isEnabled
        let hPad: CGFloat = iconOnly ? (compact ? 6 : 7) : (compact ? 8 : 10)
        let vPad: CGFloat = compact ? 4 : 5

        configuration.label
            .font(.system(size: compact ? 11 : 12, weight: labelWeight))
            .foregroundColor(foregroundColor)
            .padding(.horizontal, hPad)
            .padding(.vertical, vPad)
            .frame(maxWidth: fillWidth ? .infinity : nil)
            .background(
                RoundedRectangle(cornerRadius: DarkroomTheme.radiusControl)
                    .fill(backgroundColor(pressed: pressed))
            )
            .overlay(
                RoundedRectangle(cornerRadius: DarkroomTheme.radiusControl)
                    .stroke(borderColor, lineWidth: 1)
            )
            .opacity(isEnabled ? 1.0 : 0.42)
            .contentShape(RoundedRectangle(cornerRadius: DarkroomTheme.radiusControl))
    }

    private var labelWeight: Font.Weight {
        switch role {
        case .amberProminent, .tealProminent, .amberActive: return .semibold
        case .tealSubtle, .neutral: return .medium
        }
    }

    private var foregroundColor: Color {
        switch role {
        case .neutral: return Color.primary.opacity(0.92)
        case .amberActive: return DarkroomTheme.amber
        case .amberProminent, .tealProminent: return DarkroomTheme.inkOnFill
        case .tealSubtle: return DarkroomTheme.teal
        }
    }

    private func backgroundColor(pressed: Bool) -> Color {
        switch role {
        case .neutral:
            return pressed ? DarkroomTheme.controlPressedBg : DarkroomTheme.controlBg
        case .amberActive:
            return pressed ? DarkroomTheme.amber.opacity(0.24) : DarkroomTheme.amberSoft
        case .amberProminent:
            return pressed ? DarkroomTheme.amberFillPressed : DarkroomTheme.amberFill
        case .tealSubtle:
            return pressed ? DarkroomTheme.teal.opacity(0.22) : DarkroomTheme.tealSoft
        case .tealProminent:
            return pressed ? DarkroomTheme.tealFillPressed : DarkroomTheme.tealFill
        }
    }

    private var borderColor: Color {
        switch role {
        case .neutral: return DarkroomTheme.borderHairline
        case .amberActive: return DarkroomTheme.amberBorder
        case .amberProminent: return DarkroomTheme.amber.opacity(0.60)
        case .tealSubtle: return DarkroomTheme.tealBorder
        case .tealProminent: return DarkroomTheme.teal.opacity(0.55)
        }
    }
}

/// Machined 4pt darkroom hardware inspector card replacing soft rounded native GroupBox.
struct DarkroomCardStyle: GroupBoxStyle {
    func makeBody(configuration: Configuration) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            configuration.label
            configuration.content
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: DarkroomTheme.radiusControl)
                .fill(DarkroomTheme.cardBg)
        )
        .overlay(
            RoundedRectangle(cornerRadius: DarkroomTheme.radiusControl)
                .stroke(DarkroomTheme.borderHairline, lineWidth: 1)
        )
    }
}

public struct HistogramView: View {
    public let histogram: HistogramData
    public let stats: ChannelDensityStats
    public let hasCustomBase: Bool

    public init(histogram: HistogramData, stats: ChannelDensityStats, hasCustomBase: Bool) {
        self.histogram = histogram
        self.stats = stats
        self.hasCustomBase = hasCustomBase
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ZStack {
                RoundedRectangle(cornerRadius: DarkroomTheme.radiusControl)
                    .fill(DarkroomTheme.viewportBg)
                    .overlay(
                        RoundedRectangle(cornerRadius: DarkroomTheme.radiusControl)
                            .stroke(DarkroomTheme.borderHairline, lineWidth: 1)
                    )

                GeometryReader { geo in
                    Path { path in
                        for i in 1...3 {
                            let x = geo.size.width * CGFloat(i) / 4.0
                            path.move(to: CGPoint(x: x, y: 0))
                            path.addLine(to: CGPoint(x: x, y: geo.size.height))
                        }
                        let midY = geo.size.height * 0.5
                        path.move(to: CGPoint(x: 0, y: midY))
                        path.addLine(to: CGPoint(x: geo.size.width, y: midY))
                    }
                    .stroke(Color.white.opacity(0.055), lineWidth: 1)
                }

                Canvas { context, size in
                    drawChannel(context: context, size: size, bins: histogram.redBins, color: Color(red: 1.0, green: 0.28, blue: 0.28))
                    drawChannel(context: context, size: size, bins: histogram.greenBins, color: Color(red: 0.25, green: 0.92, blue: 0.45))
                    drawChannel(context: context, size: size, bins: histogram.blueBins, color: Color(red: 0.30, green: 0.58, blue: 1.0))
                    drawChannelStroke(context: context, size: size, bins: histogram.lumaBins, color: Color.white.opacity(0.68))
                }
                .padding(4)
            }
            .frame(height: 88)

            HStack(spacing: 6) {
                let bR = stats.baseR.isFinite ? stats.baseR : 1.0
                let bG = stats.baseG.isFinite ? stats.baseG : 0.91
                let bB = stats.baseB.isFinite ? stats.baseB : 0.50
                let baseTooltip = String(format: "Film base linear RGB: base(%.2f, %.2f, %.2f)", bR, bG, bB)

                HStack(spacing: 5) {
                    RoundedRectangle(cornerRadius: 2)
                        .fill(
                            Color(
                                red: Double(RollAnalyzer.linToSrgb(bR)),
                                green: Double(RollAnalyzer.linToSrgb(bG)),
                                blue: Double(RollAnalyzer.linToSrgb(bB))
                            )
                        )
                        .frame(width: 10, height: 10)
                        .overlay(
                            RoundedRectangle(cornerRadius: 2).stroke(
                                hasCustomBase ? DarkroomTheme.amber : Color.white.opacity(0.35),
                                lineWidth: hasCustomBase ? 1.5 : 0.8
                            )
                        )

                    Text("Film Base")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundColor(hasCustomBase ? DarkroomTheme.amber : .secondary)
                        .lineLimit(1)
                }
                .help(baseTooltip)

                Spacer()

                if hasCustomBase {
                    statusBadge(
                        "Custom Base",
                        fg: DarkroomTheme.amber,
                        bg: DarkroomTheme.amberSoft,
                        border: DarkroomTheme.amberBorder
                    )
                    .help(baseTooltip)
                } else if stats.rollBalanced {
                    statusBadge(
                        "Roll Balance",
                        fg: DarkroomTheme.teal,
                        bg: DarkroomTheme.tealSoft,
                        border: DarkroomTheme.tealBorder
                    )
                    .help("Shared roll-wide colour balance active")
                } else if RollAnalyzer.isNeutralSilverBW(stats) {
                    statusBadge(
                        "Silver B&W",
                        fg: Color.primary.opacity(0.88),
                        bg: Color.white.opacity(0.08),
                        border: Color.white.opacity(0.22)
                    )
                    .help("Neutral silver black-and-white negative detected")
                } else if stats.redUnclippedRatio < 0.95 {
                    statusBadge(
                        "Clipped-Red 8-bit",
                        fg: DarkroomTheme.amber,
                        bg: DarkroomTheme.amberSoft,
                        border: DarkroomTheme.amberBorder
                    )
                    .help("Red channel clipped in 8-bit scan · highlight reconstruction active")
                } else {
                    statusBadge(
                        "Auto Frame",
                        fg: DarkroomTheme.teal,
                        bg: DarkroomTheme.tealSoft,
                        border: DarkroomTheme.tealBorder
                    )
                    .help(baseTooltip)
                }
            }
        }
    }

    private func statusBadge(_ text: String, fg: Color, bg: Color, border: Color) -> some View {
        Text(text)
            .font(.system(size: 9, weight: .semibold, design: .monospaced))
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(
                RoundedRectangle(cornerRadius: DarkroomTheme.radiusBadge)
                    .fill(bg)
            )
            .overlay(
                RoundedRectangle(cornerRadius: DarkroomTheme.radiusBadge)
                    .stroke(border, lineWidth: 1)
            )
            .foregroundColor(fg)
    }

    private func drawChannel(context: GraphicsContext, size: CGSize, bins: [Float], color: Color) {
        guard bins.count > 1 else { return }
        var path = Path()
        path.move(to: CGPoint(x: 0, y: size.height))
        for (index, val) in bins.enumerated() {
            let safeVal = val.isFinite ? min(max(val, 0), 1) : 0
            let x = size.width * CGFloat(index) / CGFloat(bins.count - 1)
            let y = size.height * (1.0 - CGFloat(safeVal))
            path.addLine(to: CGPoint(x: x, y: y))
        }
        path.addLine(to: CGPoint(x: size.width, y: size.height))
        path.closeSubpath()
        context.fill(path, with: .color(color.opacity(0.28)))
        context.stroke(path, with: .color(color.opacity(0.75)), lineWidth: 1.1)
    }

    private func drawChannelStroke(context: GraphicsContext, size: CGSize, bins: [Float], color: Color) {
        guard bins.count > 1 else { return }
        var path = Path()
        for (index, val) in bins.enumerated() {
            let safeVal = val.isFinite ? min(max(val, 0), 1) : 0
            let x = size.width * CGFloat(index) / CGFloat(bins.count - 1)
            let y = size.height * (1.0 - CGFloat(safeVal))
            if index == 0 {
                path.move(to: CGPoint(x: x, y: y))
            } else {
                path.addLine(to: CGPoint(x: x, y: y))
            }
        }
        context.stroke(path, with: .color(color), lineWidth: 1.0)
    }
}
