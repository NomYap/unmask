import SwiftUI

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
                RoundedRectangle(cornerRadius: 6)
                    .fill(Color(red: 0.07, green: 0.07, blue: 0.08))
                    .overlay(
                        RoundedRectangle(cornerRadius: 6)
                            .stroke(Color.white.opacity(0.10), lineWidth: 1)
                    )

                GeometryReader { geo in
                    Path { path in
                        for i in 1...3 {
                            let x = geo.size.width * CGFloat(i) / 4.0
                            path.move(to: CGPoint(x: x, y: 0))
                            path.addLine(to: CGPoint(x: x, y: geo.size.height))
                        }
                    }
                    .stroke(Color.white.opacity(0.06), lineWidth: 1)
                }

                Canvas { context, size in
                    drawChannel(context: context, size: size, bins: histogram.redBins, color: Color(red: 1.0, green: 0.28, blue: 0.28))
                    drawChannel(context: context, size: size, bins: histogram.greenBins, color: Color(red: 0.25, green: 0.92, blue: 0.45))
                    drawChannel(context: context, size: size, bins: histogram.blueBins, color: Color(red: 0.30, green: 0.58, blue: 1.0))
                    drawChannelStroke(context: context, size: size, bins: histogram.lumaBins, color: Color.white.opacity(0.65))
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
                    Circle()
                        .fill(
                            Color(
                                red: Double(RollAnalyzer.linToSrgb(bR)),
                                green: Double(RollAnalyzer.linToSrgb(bG)),
                                blue: Double(RollAnalyzer.linToSrgb(bB))
                            )
                        )
                        .frame(width: 10, height: 10)
                        .overlay(
                            Circle().stroke(
                                hasCustomBase ? Color.orange : Color.white.opacity(0.4),
                                lineWidth: hasCustomBase ? 1.5 : 0.5
                            )
                        )

                    Text("Film Base")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundColor(hasCustomBase ? .orange : .secondary)
                        .lineLimit(1)
                }
                .help(baseTooltip)

                Spacer()

                if hasCustomBase {
                    Text("Custom Base")
                        .font(.system(size: 9, weight: .semibold))
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(Color.orange.opacity(0.2))
                        .foregroundColor(.orange)
                        .cornerRadius(3)
                        .help(baseTooltip)
                } else if stats.rollBalanced {
                    Text("Roll Balance")
                        .font(.system(size: 9, weight: .semibold))
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(Color.blue.opacity(0.22))
                        .foregroundColor(.blue)
                        .cornerRadius(3)
                        .help("Shared roll-wide colour balance active")
                } else if RollAnalyzer.isNeutralSilverBW(stats) {
                    Text("Silver B&W")
                        .font(.system(size: 9, weight: .semibold))
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(Color.white.opacity(0.12))
                        .foregroundColor(.primary.opacity(0.85))
                        .cornerRadius(3)
                        .help("Neutral silver black-and-white negative detected")
                } else if stats.redUnclippedRatio < 0.95 {
                    Text("Clipped-Red 8-bit")
                        .font(.system(size: 9, weight: .semibold))
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(Color.yellow.opacity(0.18))
                        .foregroundColor(.yellow)
                        .cornerRadius(3)
                        .help("Red channel clipped in 8-bit scan · highlight reconstruction active")
                } else {
                    Text("Auto Frame")
                        .font(.system(size: 9, weight: .medium))
                        .foregroundColor(.secondary)
                        .help(baseTooltip)
                }
            }
        }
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
