import AppKit
import SwiftUI

/// B1 原生 AppKit NSVisualEffectView 桥接（用于侧边栏 .sidebar 毛玻璃材质与浮动面板）
struct DSVisualEffectView: NSViewRepresentable {
    var material: NSVisualEffectView.Material = .sidebar
    var blendingMode: NSVisualEffectView.BlendingMode = .behindWindow
    var state: NSVisualEffectView.State = .followsWindowActiveState

    func makeNSView(context: Context) -> NSVisualEffectView {
        let v = NSVisualEffectView()
        v.material = material
        v.blendingMode = blendingMode
        v.state = state
        return v
    }

    func updateNSView(_ nsView: NSVisualEffectView, context: Context) {
        nsView.material = material
        nsView.blendingMode = blendingMode
        nsView.state = state
    }
}

/// B2 标准圆角卡片（12pt 圆角、1px 半透明描边、极淡阴影、可选克制 hover 抬升动效）
struct DSCard<Content: View>: View {
    var padding: CGFloat
    var hoverable: Bool
    let content: Content

    @Environment(\.colorScheme) private var colorScheme
    @State private var isHovered = false

    init(
        padding: CGFloat = DS.Space.md,
        hoverable: Bool = false,
        @ViewBuilder content: () -> Content
    ) {
        self.padding = padding
        self.hoverable = hoverable
        self.content = content()
    }

    var body: some View {
        content
            .padding(padding)
            .background(
                RoundedRectangle(cornerRadius: DS.Radius.card, style: .continuous)
                    .fill(hoverable && isHovered ? DS.Colors.cardHoverSurface(colorScheme) : DS.Colors.cardSurface(colorScheme))
            )
            .overlay(
                RoundedRectangle(cornerRadius: DS.Radius.card, style: .continuous)
                    .strokeBorder(DS.Colors.cardBorder(colorScheme), lineWidth: 1)
            )
            .shadow(
                color: Color.black.opacity(colorScheme == .dark ? 0.18 : 0.04),
                radius: hoverable && isHovered ? 8 : 4,
                x: 0,
                y: hoverable && isHovered ? 3 : 1
            )
            .offset(y: (hoverable && isHovered) ? -1 : 0)
            .animation(.easeOut(duration: 0.2), value: isHovered)
            .onHover { hovering in
                if hoverable { isHovered = hovering }
            }
    }
}

/// B2 三级结论状态圆点与胶囊标签（正常绿 / 留意黄 / 异常红）
enum InsightLevel: String, Codable, Sendable {
    case normal = "正常"
    case notice = "留意"
    case anomaly = "异常"

    var color: Color {
        switch self {
        case .normal: return DS.Colors.statusNormal
        case .notice: return DS.Colors.statusNotice
        case .anomaly: return DS.Colors.statusAnomaly
        }
    }
}

struct DSStatusDot: View {
    let level: InsightLevel
    var size: CGFloat = 8

    var body: some View {
        Circle()
            .fill(level.color)
            .frame(width: size, height: size)
            .shadow(color: level.color.opacity(0.45), radius: 3, x: 0, y: 0)
    }
}

struct DSStatusBadge: View {
    let level: InsightLevel
    var customText: String? = nil

    var body: some View {
        HStack(spacing: 5) {
            DSStatusDot(level: level, size: 7)
            Text(verbatim: customText ?? level.rawValue)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(level.color)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
        .background(level.color.opacity(0.13), in: Capsule())
        .fixedSize(horizontal: true, vertical: false)
    }
}

/// B2 统一空数据占位组件（SF Symbol 插画 + 一句说明 + 可选引导按钮）
struct DSEmptyStateView: View {
    let symbol: String
    let title: String
    let message: String
    var actionTitle: String? = nil
    var action: (() -> Void)? = nil

    var body: some View {
        VStack(spacing: DS.Space.sm) {
            ZStack {
                Circle()
                    .fill(DS.Colors.download.opacity(0.10))
                    .frame(width: 52, height: 52)
                Image(systemName: symbol)
                    .font(.system(size: 22, weight: .medium))
                    .foregroundStyle(DS.Colors.download)
            }
            Text(verbatim: title)
                .font(DS.Typography.sectionTitle)
                .foregroundStyle(.primary)
            Text(verbatim: message)
                .font(DS.Typography.secondary)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 340)
            if let actionTitle, let action {
                Button(action: action) {
                    Text(verbatim: actionTitle)
                        .font(.system(size: 12, weight: .medium))
                        .padding(.horizontal, DS.Space.sm)
                        .padding(.vertical, 5)
                }
                .buttonStyle(.borderedProminent)
                .padding(.top, DS.Space.xxs)
            }
        }
        .frame(maxWidth: .infinity, minHeight: 200)
        .padding(DS.Space.lg)
    }
}

/// B3 配额进度圆环
struct DSProgressRing: View {
    let progress: Double   // 0.0 ... 1.0+
    var size: CGFloat = 38
    var lineWidth: CGFloat = 4.5
    var tint: Color = DS.Colors.upload

    var body: some View {
        let clamped = min(max(progress, 0), 1.0)
        ZStack {
            Circle()
                .stroke(Color.primary.opacity(0.10), lineWidth: lineWidth)
            Circle()
                .trim(from: 0, to: clamped)
                .stroke(tint, style: StrokeStyle(lineWidth: lineWidth, lineCap: .round))
                .rotationEffect(.degrees(-90))
                .animation(.easeOut(duration: 0.25), value: clamped)
            Text(String(format: "%.0f%%", min(999, progress * 100)))
                .font(.system(size: 9, weight: .semibold, design: .rounded))
                .monospacedDigit()
                .foregroundStyle(.secondary)
        }
        .frame(width: size, height: size)
    }
}

/// B2 图表浮动十字提示气泡（比例槽位响应外层钳制宽度、单行等宽数字、零布局重排且绝不越界）
struct DSChartTooltipChip: View {
    enum Style {
        case regular   // 238 × 22 pt（适配概览、历史、Popover 60s）
        case compact   // 132 × 20 pt（适配右侧窄栏 Inspector 迷你图，即使最小 224pt 栏宽也不越过 plotRect）

        var totalWidth: CGFloat {
            switch self {
            case .regular: return 238
            case .compact: return 132
            }
        }

        var height: CGFloat {
            switch self {
            case .regular: return 22
            case .compact: return 20
            }
        }

        var fontSize: CGFloat {
            switch self {
            case .regular: return 10
            case .compact: return 8.6
            }
        }
    }

    let title: String
    let uploadText: String
    let downloadText: String
    var style: Style = .regular
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let font = Font.system(size: style.fontSize, weight: .medium, design: .monospaced)
        let hPad: CGFloat = style == .regular ? 8 : 5
        let spacing: CGFloat = style == .regular ? 4 : 3

        GeometryReader { geo in
            let innerW = max(54, geo.size.width - hPad * 2 - spacing * 2)
            let titleW = floor(innerW * (style == .regular ? 0.28 : 0.23))
            let valW = max(16, floor((innerW - titleW) / 2))

            HStack(spacing: spacing) {
                Text(verbatim: title)
                    .font(font)
                    .monospacedDigit()
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
                    .foregroundStyle(.secondary)
                    .frame(width: titleW, alignment: .leading)

                Text(verbatim: "↑\(uploadText)")
                    .font(font)
                    .monospacedDigit()
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
                    .foregroundStyle(DS.Colors.upload)
                    .frame(width: valW, alignment: .trailing)

                Text(verbatim: "↓\(downloadText)")
                    .font(font)
                    .monospacedDigit()
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
                    .foregroundStyle(DS.Colors.download)
                    .frame(width: valW, alignment: .trailing)
            }
            .padding(.horizontal, hPad)
            .frame(width: geo.size.width, height: geo.size.height)
        }
        .background(DS.Colors.cardHoverSurface(colorScheme), in: Capsule())
        .overlay(Capsule().strokeBorder(DS.Colors.cardBorder(colorScheme), lineWidth: 1))
        .shadow(color: .black.opacity(0.14), radius: 4, x: 0, y: 2)
        .allowsHitTesting(false)
    }
}

/// 单序列浮动提示胶囊（用于热力图单元格与事件单曲线悬停，严格服从外层 effectiveW 钳制宽高）
struct DSSingleMetricTooltipChip: View {
    let title: String
    let valueText: String
    var width: CGFloat = 196
    var height: CGFloat = 22
    var accent: Color = DS.Colors.upload
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let font = Font.system(size: height <= 20 ? 9.4 : 10, weight: .medium, design: .monospaced)
        let hPad: CGFloat = 8
        let spacing: CGFloat = 5

        GeometryReader { geo in
            let innerW = max(50, geo.size.width - hPad * 2 - spacing)
            let valW = min(74, floor(innerW * 0.47))
            let titleW = max(20, innerW - valW)

            HStack(spacing: spacing) {
                Text(verbatim: title)
                    .font(font)
                    .monospacedDigit()
                    .lineLimit(1)
                    .minimumScaleFactor(0.78)
                    .foregroundStyle(.secondary)
                    .frame(width: titleW, alignment: .leading)

                Text(verbatim: valueText)
                    .font(font)
                    .monospacedDigit()
                    .lineLimit(1)
                    .minimumScaleFactor(0.78)
                    .foregroundStyle(accent)
                    .frame(width: valW, alignment: .trailing)
            }
            .padding(.horizontal, hPad)
            .frame(width: geo.size.width, height: geo.size.height)
        }
        .background(DS.Colors.cardHoverSurface(colorScheme), in: Capsule())
        .overlay(Capsule().strokeBorder(DS.Colors.cardBorder(colorScheme), lineWidth: 1))
        .shadow(color: .black.opacity(0.14), radius: 4, x: 0, y: 2)
        .allowsHitTesting(false)
    }
}

/// 图表绘图区内边界钳制浮动定位容器：确保左边缘/右边缘悬停时气泡 100% 保持在 plotRect 内且绝不触发父布局重排
struct DSPlotFloatingTooltip<Content: View>: View {
    let plotRect: CGRect
    let anchorX: CGFloat
    var anchorY: CGFloat? = nil
    let chipWidth: CGFloat
    let chipHeight: CGFloat
    let content: Content

    init(
        plotRect: CGRect,
        anchorX: CGFloat,
        anchorY: CGFloat? = nil,
        chipWidth: CGFloat,
        chipHeight: CGFloat,
        @ViewBuilder content: () -> Content
    ) {
        self.plotRect = plotRect
        self.anchorX = anchorX
        self.anchorY = anchorY
        self.chipWidth = chipWidth
        self.chipHeight = chipHeight
        self.content = content()
    }

    var body: some View {
        let margin: CGFloat = 3
        let effectiveW = min(chipWidth, max(76, plotRect.width - margin * 2))
        let halfW = effectiveW / 2
        let halfH = chipHeight / 2
        let rawX = plotRect.minX + anchorX
        let minX = plotRect.minX + halfW + margin
        let maxX = max(minX, plotRect.maxX - halfW - margin)
        let clampedX = min(max(rawX, minX), maxX)

        let rawY: CGFloat = {
            if let ay = anchorY {
                let above = plotRect.minY + ay - halfH - 8
                if above - halfH >= plotRect.minY + 2 {
                    return above
                }
                return min(plotRect.maxY - halfH - 4, plotRect.minY + ay + halfH + 8)
            }
            return plotRect.minY + halfH + 4
        }()
        let minY = plotRect.minY + halfH + 2
        let maxY = max(minY, plotRect.maxY - halfH - 2)
        let clampedY = min(max(rawY, minY), maxY)

        content
            .frame(width: effectiveW, height: chipHeight)
            .position(x: clampedX, y: clampedY)
            .allowsHitTesting(false)
    }
}

/// A1/B5 诊断结论悬浮完整预览卡（不改变父视图尺寸、高不透明度毛玻璃衬底、完整展示多句结论与全部规则明细）
struct DSInsightPreviewOverlayCard: View {
    let insight: DailyInsightSummary
    var footerHint: String? = "点击卡片可打开主窗口概览"
    var maxHeight: CGFloat = 360
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        ViewThatFits(in: .vertical) {
            styledCardShell {
                cardContent
                    .fixedSize(horizontal: false, vertical: true)
            }
            styledCardShell {
                ScrollView(.vertical, showsIndicators: true) {
                    cardContent
                }
                .frame(maxHeight: maxHeight)
            }
        }
        .frame(maxHeight: maxHeight, alignment: .top)
        .allowsHitTesting(false)
    }

    private func styledCardShell<Body: View>(@ViewBuilder _ inner: () -> Body) -> some View {
        inner()
            .background {
                ZStack {
                    RoundedRectangle(cornerRadius: DS.Radius.card, style: .continuous)
                        .fill(.ultraThickMaterial)
                    RoundedRectangle(cornerRadius: DS.Radius.card, style: .continuous)
                        .fill(DS.Colors.floatingPopoverSurface(colorScheme))
                }
            }
            .overlay(
                RoundedRectangle(cornerRadius: DS.Radius.card, style: .continuous)
                    .strokeBorder(insight.level.color.opacity(colorScheme == .dark ? 0.38 : 0.30), lineWidth: 1)
            )
            .shadow(
                color: Color.black.opacity(colorScheme == .dark ? 0.46 : 0.16),
                radius: 14,
                x: 0,
                y: 8
            )
    }

    private var cardContent: some View {
        VStack(alignment: .leading, spacing: DS.Space.xs + 2) {
            HStack(spacing: DS.Space.xs) {
                DSStatusBadge(level: insight.level)
                Text("今日上行诊断详情")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Spacer(minLength: 0)
            }

            Text(verbatim: insight.headline)
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundStyle(.primary)
                .lineSpacing(3)
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)

            if !insight.items.isEmpty {
                Divider().opacity(0.65)
                VStack(alignment: .leading, spacing: DS.Space.xs) {
                    ForEach(insight.items) { item in
                        HStack(alignment: .top, spacing: 7) {
                            DSStatusDot(level: item.level, size: 6.5)
                                .padding(.top, 4.5)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(verbatim: item.title)
                                    .font(.system(size: 11.5, weight: .semibold))
                                    .foregroundStyle(.primary.opacity(0.92))
                                    .fixedSize(horizontal: false, vertical: true)
                                Text(verbatim: item.detail)
                                    .font(.system(size: 11))
                                    .foregroundStyle(.secondary)
                                    .lineSpacing(2)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            Spacer(minLength: 0)
                        }
                    }
                }
            }

            if let footerHint, !footerHint.isEmpty {
                Divider().opacity(0.5)
                HStack(spacing: 4) {
                    Image(systemName: "arrow.up.right.square")
                        .font(.system(size: 9.5))
                    Text(verbatim: footerHint)
                        .font(.system(size: 10))
                        .lineLimit(1)
                    Spacer(minLength: 0)
                }
                .foregroundStyle(.tertiary)
            }
        }
        .padding(DS.Space.sm)
    }
}

/// B2 骨架屏占位条
struct DSSkeletonBar: View {
    var width: CGFloat? = nil
    var height: CGFloat = 14
    @State private var pulse = false

    var body: some View {
        RoundedRectangle(cornerRadius: 4, style: .continuous)
            .fill(Color.primary.opacity(pulse ? 0.10 : 0.05))
            .frame(width: width, height: height)
            .onAppear {
                withAnimation(.easeInOut(duration: 0.9).repeatForever(autoreverses: true)) {
                    pulse = true
                }
            }
    }
}
