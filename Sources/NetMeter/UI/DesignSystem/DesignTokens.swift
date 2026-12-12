import AppKit
import SwiftUI
import os

private struct DSPaletteEnvironmentKey: EnvironmentKey {
    static let defaultValue: AccentPalette = .classicOrangeBlue
}

private struct DSBandwidthUnitEnvironmentKey: EnvironmentKey {
    static let defaultValue: BandwidthUnitFormat = .bytesPerSec
}

extension EnvironmentValues {
    var dsPalette: AccentPalette {
        get { self[DSPaletteEnvironmentKey.self] }
        set { self[DSPaletteEnvironmentKey.self] = newValue }
    }

    var dsBandwidthUnit: BandwidthUnitFormat {
        get { self[DSBandwidthUnitEnvironmentKey.self] }
        set { self[DSBandwidthUnitEnvironmentKey.self] = newValue }
    }
}

/// B2 统一视觉设计系统 Token（所有页面必须引用 DS.*，支持「经典橙蓝」与「iStat 霓虹粉蓝」双主题实时联动 + 无障碍减弱动态效果）
enum DS {
    private static let paletteLock = OSAllocatedUnfairLock(initialState: AccentPalette.classicOrangeBlue)

    /// 当前激活的主题配色（线程安全原子锁存储，配合 SwiftUI Environment 实现全界面零延迟重绘）
    static var activePalette: AccentPalette {
        get { paletteLock.withLock { $0 } }
        set { paletteLock.withLock { $0 = newValue } }
    }

    /// 统一语义动效层（自动遵循 macOS「减弱动态效果」无障碍偏好）
    enum Motion {
        static var shouldReduceMotion: Bool {
            NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        }

        static var snappySpring: Animation? {
            shouldReduceMotion ? nil : .spring(response: 0.22, dampingFraction: 0.86)
        }

        static var panelTransition: Animation? {
            shouldReduceMotion ? nil : .easeOut(duration: 0.18)
        }

        static var hoverMicro: Animation? {
            shouldReduceMotion ? nil : .easeOut(duration: 0.12)
        }

        static var metricTick: Animation? {
            (shouldReduceMotion || !NSApp.isActive) ? nil : .easeOut(duration: 0.20)
        }

        /// 遵循 Duoasa/Liquid-Glass-Design-Spec motion.disclosure (cubic-bezier(0.22, 1, 0.36, 1), 0.24s)
        static var disclosure: Animation? {
            shouldReduceMotion ? nil : .timingCurve(0.22, 1.0, 0.36, 1.0, duration: 0.24)
        }

        /// 页签与局部视图平滑切换曲线
        static var stageTransition: Animation? {
            shouldReduceMotion ? nil : .timingCurve(0.22, 1.0, 0.36, 1.0, duration: 0.26)
        }

        /// 液态玻璃浮窗弹性入场曲线（对应 motion.numericSpring）
        static var glassPopIn: Animation? {
            shouldReduceMotion ? nil : .spring(response: 0.28, dampingFraction: 0.84)
        }

        /// AppKit NSAnimationContext 专用丝滑减速曲线 (0.22, 1, 0.36, 1)
        static var smoothEaseOutTimingFunction: CAMediaTimingFunction {
            CAMediaTimingFunction(controlPoints: 0.22, 1.0, 0.36, 1.0)
        }
    }

    /// 8pt 基准间距网格（4 / 8 / 12 / 16 / 24 / 32）
    enum Space {
        static let xxs: CGFloat = 4
        static let xs: CGFloat = 8
        static let sm: CGFloat = 12
        static let md: CGFloat = 16
        static let lg: CGFloat = 24
        static let xl: CGFloat = 32
    }

    /// 圆角规范（卡片 12，控件 8，胶囊 999）
    enum Radius {
        static let card: CGFloat = 12
        static let control: CGFloat = 8
        static let pill: CGFloat = 999
    }

    /// 全局语义颜色 Token
    enum Colors {
        // 上传主色（经典橙 #FF9F0A -> #FF6B00  |  iStat 玫粉 #FF4F9A -> #FF2D78）
        static var upload: Color {
            switch DS.activePalette {
            case .classicOrangeBlue:
                return Color(red: 1.0, green: 0.54, blue: 0.04)
            case .istatPinkBlue:
                return Color(red: 1.0, green: 0.31, blue: 0.604)
            }
        }

        static var uploadBright: Color {
            switch DS.activePalette {
            case .classicOrangeBlue:
                return Color(red: 1.0, green: 0.64, blue: 0.12)
            case .istatPinkBlue:
                return Color(red: 1.0, green: 0.42, blue: 0.68)
            }
        }

        static var uploadDeep: Color {
            switch DS.activePalette {
            case .classicOrangeBlue:
                return Color(red: 0.96, green: 0.39, blue: 0.0)
            case .istatPinkBlue:
                return Color(red: 1.0, green: 0.176, blue: 0.471)
            }
        }

        // 下载主色（经典蓝 #0A84FF -> #5AC8FA  |  iStat 电光蓝 #2E8BFF -> #5AC8FA）
        static var download: Color {
            switch DS.activePalette {
            case .classicOrangeBlue:
                return Color(red: 0.06, green: 0.54, blue: 1.0)
            case .istatPinkBlue:
                return Color(red: 0.18, green: 0.545, blue: 1.0)
            }
        }

        static var downloadBright: Color {
            switch DS.activePalette {
            case .classicOrangeBlue:
                return Color(red: 0.30, green: 0.74, blue: 0.98)
            case .istatPinkBlue:
                return Color(red: 0.38, green: 0.78, blue: 1.0)
            }
        }

        static var downloadDeep: Color {
            switch DS.activePalette {
            case .classicOrangeBlue:
                return Color(red: 0.0, green: 0.36, blue: 0.80)
            case .istatPinkBlue:
                return Color(red: 0.08, green: 0.38, blue: 0.84)
            }
        }

        /// 主操作实底渐变（针对白色小字专门收敛明度，实测最亮端对比度 ≥ 4.65:1、深端 ≥ 6.2:1，严格达标 WCAG AA）
        static var ctaBlueTop: Color {
            switch DS.activePalette {
            case .classicOrangeBlue:
                return Color(red: 0.02, green: 0.43, blue: 0.88)
            case .istatPinkBlue:
                return Color(red: 0.09, green: 0.42, blue: 0.88)
            }
        }

        static var ctaBlueBottom: Color {
            switch DS.activePalette {
            case .classicOrangeBlue:
                return Color(red: 0.0, green: 0.33, blue: 0.76)
            case .istatPinkBlue:
                return Color(red: 0.05, green: 0.33, blue: 0.78)
            }
        }

        static func previewUpload(for palette: AccentPalette) -> Color {
            switch palette {
            case .classicOrangeBlue:
                return Color(red: 1.0, green: 0.54, blue: 0.04)
            case .istatPinkBlue:
                return Color(red: 1.0, green: 0.31, blue: 0.604)
            }
        }

        static func previewDownload(for palette: AccentPalette) -> Color {
            switch palette {
            case .classicOrangeBlue:
                return Color(red: 0.06, green: 0.54, blue: 1.0)
            case .istatPinkBlue:
                return Color(red: 0.18, green: 0.545, blue: 1.0)
            }
        }

        // 局域网紫
        static let lan = Color(red: 0.56, green: 0.50, blue: 0.90)

        // 未归类灰
        static let unclassified = Color(nsColor: .systemGray)

        // 三级状态色：正常绿 / 警示黄 / 异常红
        static let statusNormal = Color(red: 0.18, green: 0.78, blue: 0.44)
        static let statusNotice = Color(red: 0.96, green: 0.68, blue: 0.12)
        static let statusAnomaly = Color(red: 0.96, green: 0.28, blue: 0.26)

        // 分类与服务扩展品牌色 Token（统一收口在 DesignSystem）
        static let brandNavyTop = Color(red: 0.14, green: 0.20, blue: 0.34)
        static let brandNavyBottom = Color(red: 0.07, green: 0.10, blue: 0.19)
        static let categoryBrowser = Color(red: 0.18, green: 0.65, blue: 0.95)
        static let categoryAI = Color(red: 0.62, green: 0.42, blue: 0.96)
        static let categoryVideo = Color(red: 0.95, green: 0.36, blue: 0.52)
        static let serviceMicrosoft = Color(red: 0.0, green: 0.47, blue: 0.84)
        static let serviceSteam = Color(red: 0.24, green: 0.56, blue: 0.78)

        // 渐变
        static var uploadGradient: LinearGradient {
            LinearGradient(colors: [uploadBright, uploadDeep], startPoint: .topLeading, endPoint: .bottomTrailing)
        }

        /// 高对比度主操作按钮填充渐变（确保白色文字全程对比度 ≥ 4.65:1，满足 WCAG AA 商业可读标准）
        static var downloadGradient: LinearGradient {
            LinearGradient(colors: [ctaBlueTop, ctaBlueBottom], startPoint: .topLeading, endPoint: .bottomTrailing)
        }

        /// 图表柱体/面积专用亮色渐变
        static var downloadChartGradient: LinearGradient {
            LinearGradient(colors: [download, downloadBright], startPoint: .bottom, endPoint: .top)
        }

        static var uploadAreaGradient: LinearGradient {
            LinearGradient(colors: [upload.opacity(0.32), upload.opacity(0.02)], startPoint: .top, endPoint: .bottom)
        }

        static var downloadAreaGradient: LinearGradient {
            LinearGradient(colors: [download.opacity(0.30), download.opacity(0.02)], startPoint: .top, endPoint: .bottom)
        }

        // 表面与边框色（深色模式与状态栏暗色微极光液态玻璃严格同源，提亮通透度避免偏暗发闷）
        static func cardSurface(_ scheme: ColorScheme) -> Color {
            scheme == .dark
                ? Color(red: 0.118, green: 0.148, blue: 0.222, opacity: 0.68)
                : Color(white: 1.0, opacity: 0.96)
        }

        static func cardSurfaceGradient(_ scheme: ColorScheme) -> LinearGradient {
            if scheme == .dark {
                return LinearGradient(
                    colors: [
                        Color(red: 0.135, green: 0.168, blue: 0.252, opacity: 0.72),
                        Color(red: 0.098, green: 0.122, blue: 0.188, opacity: 0.64)
                    ],
                    startPoint: .top,
                    endPoint: .bottom
                )
            } else {
                return LinearGradient(
                    colors: [
                        Color(white: 1.0, opacity: 0.99),
                        Color(red: 0.985, green: 0.988, blue: 0.995, opacity: 0.95)
                    ],
                    startPoint: .top,
                    endPoint: .bottom
                )
            }
        }

        static func cardHoverSurface(_ scheme: ColorScheme) -> Color {
            scheme == .dark
                ? Color(red: 0.160, green: 0.198, blue: 0.295, opacity: 0.82)
                : Color(white: 1.0, opacity: 1.0)
        }

        static func cardBorder(_ scheme: ColorScheme) -> Color {
            scheme == .dark
                ? Color.white.opacity(0.12)
                : Color.black.opacity(0.065)
        }

        static func cardBorderGradient(_ scheme: ColorScheme, hovered: Bool = false) -> LinearGradient {
            if scheme == .dark {
                return LinearGradient(
                    colors: [
                        Color.white.opacity(hovered ? 0.28 : 0.17),
                        Color.white.opacity(hovered ? 0.12 : 0.06)
                    ],
                    startPoint: .top,
                    endPoint: .bottom
                )
            } else {
                return LinearGradient(
                    colors: [
                        Color.black.opacity(hovered ? 0.11 : 0.065),
                        Color.black.opacity(hovered ? 0.14 : 0.085)
                    ],
                    startPoint: .top,
                    endPoint: .bottom
                )
            }
        }

        static func controlTrack(_ scheme: ColorScheme) -> Color {
            scheme == .dark
                ? Color(red: 0.05, green: 0.075, blue: 0.135, opacity: 0.44)
                : Color.black.opacity(0.055)
        }

        static func controlThumb(_ scheme: ColorScheme) -> Color {
            scheme == .dark
                ? Color(red: 0.21, green: 0.29, blue: 0.45, opacity: 0.94)
                : Color.white
        }

        static func subtleFill(_ scheme: ColorScheme) -> Color {
            scheme == .dark
                ? Color(red: 0.60, green: 0.76, blue: 1.0, opacity: 0.10)
                : Color.black.opacity(0.042)
        }

        static func primaryText(_ scheme: ColorScheme) -> Color {
            scheme == .dark
                ? Color(white: 0.94, opacity: 1.0)
                : Color(white: 0.10, opacity: 1.0)
        }

        static func secondaryText(_ scheme: ColorScheme) -> Color {
            scheme == .dark
                ? Color(white: 0.65, opacity: 1.0)
                : Color(white: 0.44, opacity: 1.0)
        }

        static func inspectorSurface(_ scheme: ColorScheme) -> Color {
            scheme == .dark
                ? Color(red: 0.095, green: 0.120, blue: 0.185, opacity: 0.78)
                : Color(white: 0.975, opacity: 1.0)
        }

        static func floatingPopoverSurface(_ scheme: ColorScheme) -> Color {
            scheme == .dark
                ? Color(red: 0.145, green: 0.150, blue: 0.168, opacity: 0.96)
                : Color(white: 0.995, opacity: 0.97)
        }

        static var chartGrid: Color {
            Color.primary.opacity(0.07)
        }
    }

    enum NSColors {
        static let statusAnomaly = NSColor(calibratedRed: 0.96, green: 0.28, blue: 0.26, alpha: 1.0)

        static var upload: NSColor {
            switch DS.activePalette {
            case .classicOrangeBlue:
                return NSColor(srgbRed: 1.0, green: 0.58, blue: 0.05, alpha: 1.0)
            case .istatPinkBlue:
                return NSColor(srgbRed: 1.0, green: 0.31, blue: 0.604, alpha: 1.0)
            }
        }

        static var download: NSColor {
            switch DS.activePalette {
            case .classicOrangeBlue:
                return NSColor(srgbRed: 0.08, green: 0.56, blue: 1.0, alpha: 1.0)
            case .istatPinkBlue:
                return NSColor(srgbRed: 0.18, green: 0.545, blue: 1.0, alpha: 1.0)
            }
        }
    }

    /// 字体规范（正文 13pt，次要 11pt secondary，大数字 SF Pro Rounded Semibold）
    enum Typography {
        static let pageTitle = Font.system(size: 20, weight: .bold)
        static let sectionTitle = Font.system(size: 14, weight: .semibold)
        static let body = Font.system(size: 13, weight: .regular)
        static let bodyMedium = Font.system(size: 13, weight: .medium)
        static let secondary = Font.system(size: 11, weight: .regular)
        static let secondaryMedium = Font.system(size: 11, weight: .medium)
        static let monoSmall = Font.system(size: 11, weight: .regular, design: .monospaced)
        static let monoCaption = Font.system(size: 10, weight: .regular, design: .monospaced)

        static func metricNumber(size: CGFloat) -> Font {
            .system(size: size, weight: .semibold, design: .rounded)
        }

        static func metricUnit(size: CGFloat) -> Font {
            .system(size: max(10, round(size * 0.50)), weight: .medium, design: .rounded)
        }
    }
}

/// 拆分数值与单位函数（如 "0.92 GB" -> ("0.92", "GB")，"407 KB/s" -> ("407", "KB/s")）
enum MetricTextSplitter {
    static func splitBytes(_ bytes: UInt64) -> (number: String, unit: String) {
        splitFormatted(Fmt.bytes(bytes))
    }

    static func splitRate(_ bytesPerSec: Double, unit: BandwidthUnitFormat = Fmt.activeBandwidthUnit) -> (number: String, unit: String) {
        splitFormatted(Fmt.rate(bytesPerSec, useBits: unit == .bitsPerSec))
    }

    static func splitFormatted(_ str: String) -> (number: String, unit: String) {
        let parts = str.split(separator: " ", maxSplits: 1).map(String.init)
        if parts.count == 2 {
            return (parts[0], parts[1])
        }
        return (str, "")
    }
}

/// B2 标准大数字组件：SF Pro Rounded Semibold，数字与单位分开排版，单位缩小一号并变灰，固定单行行高杜绝 numericText 过渡高度抖动
struct DSMetricBytesText: View {
    let bytes: UInt64
    var size: CGFloat = 24
    var color: Color = .primary
    var prefix: String = ""
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dsPalette) private var dsPalette

    var body: some View {
        let _ = dsPalette
        let sp = MetricTextSplitter.splitBytes(bytes)
        let allowAnim = !reduceMotion && !DS.Motion.shouldReduceMotion && NSApp.isActive
        HStack(alignment: .firstTextBaseline, spacing: 3) {
            if !prefix.isEmpty {
                Text(verbatim: prefix)
                    .font(DS.Typography.metricUnit(size: size))
                    .foregroundStyle(color.opacity(0.85))
            }
            Text(verbatim: sp.number)
                .font(DS.Typography.metricNumber(size: size))
                .monospacedDigit()
                .foregroundStyle(color)
                .contentTransition(allowAnim ? .numericText() : .identity)
                .animation(allowAnim ? .easeOut(duration: 0.20) : nil, value: sp.number)
            if !sp.unit.isEmpty {
                Text(verbatim: sp.unit)
                    .font(DS.Typography.metricUnit(size: size))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
        }
        .lineLimit(1)
        .minimumScaleFactor(0.75)
        .frame(height: ceil(size * 1.22))
    }
}

struct DSMetricRateText: View {
    let bytesPerSec: Double
    var size: CGFloat = 22
    var color: Color = .primary
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dsBandwidthUnit) private var envUnit
    @Environment(\.dsPalette) private var dsPalette

    var body: some View {
        let _ = dsPalette
        let sp = MetricTextSplitter.splitRate(bytesPerSec, unit: envUnit)
        let allowAnim = !reduceMotion && !DS.Motion.shouldReduceMotion && NSApp.isActive
        HStack(alignment: .firstTextBaseline, spacing: 3) {
            Text(verbatim: sp.number)
                .font(DS.Typography.metricNumber(size: size))
                .monospacedDigit()
                .foregroundStyle(color)
                .contentTransition(allowAnim ? .numericText() : .identity)
                .animation(allowAnim ? .easeOut(duration: 0.18) : nil, value: sp.number)
            if !sp.unit.isEmpty {
                Text(verbatim: sp.unit)
                    .font(DS.Typography.metricUnit(size: size))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
        }
        .lineLimit(1)
        .minimumScaleFactor(0.75)
        .frame(height: ceil(size * 1.22))
    }
}

/// 表格专用数值/单位分层排版组件：数字突出、单位降阶变灰、零值静默化为「—」，消除满屏等宽报表的工科嘈杂感
struct DSTableBytesText: View {
    let bytes: UInt64
    var color: Color = .primary
    var fontSize: CGFloat = 12
    var weight: Font.Weight = .semibold
    var mutedWhenZero: Bool = true
    @Environment(\.dsPalette) private var dsPalette

    var body: some View {
        let _ = dsPalette
        if mutedWhenZero && bytes == 0 {
            Text("—")
                .font(.system(size: fontSize - 0.5, weight: .regular, design: .rounded))
                .foregroundStyle(.quaternary)
                .lineLimit(1)
        } else {
            let sp = MetricTextSplitter.splitBytes(bytes)
            HStack(alignment: .firstTextBaseline, spacing: 2.5) {
                Text(verbatim: sp.number)
                    .font(.system(size: fontSize, weight: weight, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(color)
                if !sp.unit.isEmpty {
                    Text(verbatim: sp.unit)
                        .font(.system(size: max(9.5, fontSize - 2), weight: .medium, design: .rounded))
                        .foregroundStyle(.secondary)
                }
            }
            .lineLimit(1)
            .minimumScaleFactor(0.8)
        }
    }
}

struct DSTableRateText: View {
    let bytesPerSec: Double
    var color: Color = .primary
    var fontSize: CGFloat = 11.5
    var weight: Font.Weight = .semibold
    var mutedWhenZero: Bool = true
    @Environment(\.dsBandwidthUnit) private var envUnit
    @Environment(\.dsPalette) private var dsPalette

    var body: some View {
        let _ = dsPalette
        if mutedWhenZero && bytesPerSec < 1.0 {
            Text("—")
                .font(.system(size: fontSize - 0.5, weight: .regular, design: .rounded))
                .foregroundStyle(.quaternary)
                .lineLimit(1)
        } else {
            let sp = MetricTextSplitter.splitFormatted(Fmt.menuRate(bytesPerSec, unit: envUnit))
            HStack(alignment: .firstTextBaseline, spacing: 2.5) {
                Text(verbatim: sp.number)
                    .font(.system(size: fontSize, weight: weight, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(color)
                if !sp.unit.isEmpty {
                    Text(verbatim: sp.unit)
                        .font(.system(size: max(9.5, fontSize - 2), weight: .medium, design: .rounded))
                        .foregroundStyle(.secondary)
                }
            }
            .lineLimit(1)
            .minimumScaleFactor(0.8)
        }
    }
}
