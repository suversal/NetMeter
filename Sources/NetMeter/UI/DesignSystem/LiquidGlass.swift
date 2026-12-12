import AppKit
import SwiftUI

// MARK: - 液态玻璃环境上下文键（遵循 Duoasa/Liquid-Glass-Design-Spec §4）

private struct LiquidGlassEnabledKey: EnvironmentKey {
    static let defaultValue: Bool = true
}

private struct LiquidGlassActiveKey: EnvironmentKey {
    static let defaultValue: Bool = true
}

private struct LiquidGlassColorSchemeKey: EnvironmentKey {
    static let defaultValue: ColorScheme = .dark
}

extension EnvironmentValues {
    var liquidGlassEnabled: Bool {
        get { self[LiquidGlassEnabledKey.self] }
        set { self[LiquidGlassEnabledKey.self] = newValue }
    }

    var liquidGlassActive: Bool {
        get { self[LiquidGlassActiveKey.self] }
        set { self[LiquidGlassActiveKey.self] = newValue }
    }

    var liquidGlassColorScheme: ColorScheme {
        get { self[LiquidGlassColorSchemeKey.self] }
        set { self[LiquidGlassColorSchemeKey.self] = newValue }
    }
}

// MARK: - 收敛后的 Liquid Glass Design Tokens（唯一数值真源，对应 tokens.json）

extension DS {
    enum Glass {
        /// 暗色表面柔和发光语义色（Luminous Pastels）
        enum Accent {
            static let blue = Color(red: 0.36, green: 0.58, blue: 0.98)       // #5C94FA
            static let emerald = Color(red: 0.30, green: 0.86, blue: 0.56)    // #4CDB90
            static let emeraldGlassTint = Color(red: 0.18, green: 0.86, blue: 0.48, opacity: 0.40)
            static let emeraldSolidFallback = Color(red: 0.16, green: 0.72, blue: 0.42) // #29B86B
            static let amber = Color(red: 0.98, green: 0.75, blue: 0.32)      // #FABE52
            static let violet = Color(red: 0.68, green: 0.56, blue: 1.00)     // #AD8FFF
            static let cyan = Color(red: 0.32, green: 0.82, blue: 0.92)       // #52D1EB
            static let coral = Color(red: 1.00, green: 0.48, blue: 0.46)      // #FF7A75

            static var upload: Color {
                switch DS.activePalette {
                case .classicOrangeBlue:
                    return amber
                case .istatPinkBlue:
                    return Color(red: 1.00, green: 0.44, blue: 0.68)
                }
            }

            static var download: Color {
                blue
            }
        }

        /// 暗色表面层级（常规 / 降低透明度回退）
        enum Surface {
            static func insetCard(reduceTransparency: Bool) -> Color {
                reduceTransparency
                    ? Color.black.opacity(0.42)
                    : Color(red: 0.05, green: 0.07, blue: 0.12, opacity: 0.24)
            }

            static func statusPill(reduceTransparency: Bool) -> Color {
                Color.black.opacity(reduceTransparency ? 0.46 : 0.22)
            }

            static func segmentTrack(reduceTransparency: Bool) -> Color {
                Color.black.opacity(reduceTransparency ? 0.50 : 0.26)
            }

            static func inputField(reduceTransparency: Bool) -> Color {
                Color.black.opacity(reduceTransparency ? 0.54 : 0.34)
            }

            static let scrimTop = Color(white: 0.075, opacity: 0.72)
            static let scrimBottom = Color(white: 0.085, opacity: 0.70)
            static let moduleFloorTint = Color(red: 0.06, green: 0.07, blue: 0.10, opacity: 0.44)
            static let moduleSolidFallback = Color(red: 0.09, green: 0.10, blue: 0.13, opacity: 0.96)
            static let moduleLegacyFallbackTint = Color(red: 0.06, green: 0.07, blue: 0.11, opacity: 0.64)
        }

        /// 暗色玻璃文字墨水
        enum Ink {
            static let primary = Color.white.opacity(0.96)
            static let secondary = Color.white.opacity(0.62)
            static let tertiary = Color.white.opacity(0.46)
            static let onPrimaryGlassButton = Color(white: 0.06) // #0F0F0F
        }

        /// 暗色玻璃描边与发丝线
        enum Border {
            static func windowTopLitGradient(highContrast: Bool) -> LinearGradient {
                LinearGradient(
                    colors: highContrast
                        ? [Color.white.opacity(0.44), Color.white.opacity(0.20), Color.white.opacity(0.04)]
                        : [Color.white.opacity(0.24), Color.white.opacity(0.08), Color.white.opacity(0.04)],
                    startPoint: .top,
                    endPoint: .bottom
                )
            }

            static let cardSubtle = Color.white.opacity(0.07)
            static let hairlineDivider = Color.white.opacity(0.07)
            static let focusRing = Color.white.opacity(0.38)
            static let highContrastStroke = Color.white.opacity(0.30)
            static let legacyGlassStroke = Color.white.opacity(0.24)
            static let solidFallbackStroke = Color.white.opacity(0.12)
        }

        /// 收敛后的连续圆角标尺
        enum Radius {
            static let xs: CGFloat = 8
            static let sm: CGFloat = 10
            static let md: CGFloat = 12
            static let lg: CGFloat = 14
            static let xl: CGFloat = 16
            static let xxl: CGFloat = 22
            static let xxxl: CGFloat = 24
            static let xxxxl: CGFloat = 26
            static let full: CGFloat = 9999
        }

        /// 收敛后的 4 档控件高度
        enum ControlHeight {
            static let xs: CGFloat = 20
            static let sm: CGFloat = 28
            static let md: CGFloat = 36
            static let lg: CGFloat = 44
        }

        /// 玻璃按钮白染参数（Rest / Hover / Press / Disabled）
        enum ButtonWhiteTint {
            static let secondaryRest: Double = 0.06
            static let secondaryHover: Double = 0.12
            static let secondaryPressed: Double = 0.18
            static let secondaryDisabled: Double = 0.03

            static let primaryRest: Double = 0.92
            static let primaryHover: Double = 0.98
            static let primaryPressed: Double = 0.80
        }

        static let groupSpacing: CGFloat = 8
    }
}

// MARK: - 可调深色羽化渐变曲线（遵循 liquid-glass.md §2.4，不写死单一曲线）

struct LiquidGlassFeatherCurve: Equatable, Sendable {
    var startOpacity: Double
    var floorOpacity: Double
    var anchorFraction: Double
    var featherFraction: Double
    var steepness: Double

    /// 单壳无镂空液态玻璃标准曲线（配合 .hudWindow 强虚化 + .regular 液态玻璃，彻底隔绝底层密集文字并保留边缘高光与通透感）
    static let unifiedShell = LiquidGlassFeatherCurve(
        startOpacity: 0.66,
        floorOpacity: 0.58,
        anchorFraction: 0.08,
        featherFraction: 0.68,
        steepness: 1.5
    )

    /// 兼容别名，统一指向单壳标准曲线
    static let modularClear = unifiedShell
    static let airyTop = unifiedShell
    static let pillClear = unifiedShell

    func stops(samples: Int = 10) -> [Gradient.Stop] {
        let count = max(3, samples)
        let clampedAnchor = min(max(0, anchorFraction), 0.95)
        let clampedFeather = min(max(0.05, featherFraction), 1.0 - clampedAnchor)
        let clampedStart = min(max(0, startOpacity), 1.0)
        let clampedFloor = min(max(0, floorOpacity), 0.55)
        let p = max(0.5, steepness)

        var result: [Gradient.Stop] = []
        result.reserveCapacity(count + 2)
        result.append(.init(color: Color.black.opacity(clampedStart), location: 0))

        if clampedAnchor > 0.001 {
            result.append(.init(color: Color.black.opacity(clampedStart), location: clampedAnchor))
        }

        for i in 1...count {
            let t = Double(i) / Double(count)
            // Hermite smoothstep + 幂次衰减，平滑无色带断层
            let smooth = t * t * (3.0 - 2.0 * t)
            let decay = pow(1.0 - smooth, p)
            let alpha = clampedFloor + (clampedStart - clampedFloor) * decay
            let loc = clampedAnchor + clampedFeather * t
            result.append(.init(color: Color.black.opacity(alpha), location: min(1.0, loc)))
        }

        if clampedAnchor + clampedFeather < 0.999 {
            result.append(.init(color: Color.black.opacity(clampedFloor), location: 1.0))
        }
        return result
    }
}

// MARK: - 1. 玻璃表面文字可读性投影（遵循 liquid-glass.md §2.5）

struct LiquidGlassTextShadowModifier: ViewModifier {
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.liquidGlassEnabled) private var glassEnabled
    @Environment(\.liquidGlassColorScheme) private var glassScheme

    func body(content: Content) -> some View {
        let active = glassEnabled && !reduceTransparency
        let shadowColor: Color = {
            guard active else { return .clear }
            return glassScheme == .dark
                ? Color.black.opacity(0.32)
                : Color.white.opacity(0.45)
        }()
        content.shadow(color: shadowColor, radius: active ? 2 : 0, x: 0, y: active ? 0.5 : 0)
    }
}

extension View {
    func liquidGlassTextShadow() -> some View {
        modifier(LiquidGlassTextShadowModifier())
    }
}

// MARK: - 2. 相邻玻璃控件光学编组（macOS 26+ GlassEffectContainer，旧系统无痛透传）

struct LiquidGlassControlGroup<Content: View>: View {
    var spacing: CGFloat = DS.Glass.groupSpacing
    @ViewBuilder let content: () -> Content

    var body: some View {
        if #available(macOS 26.0, *) {
            GlassEffectContainer(spacing: spacing) {
                content()
            }
        } else {
            content()
        }
    }
}

// MARK: - 3. 原生解析形状液态玻璃模块外壳（严格四态降级：macOS 26+ .clear -> macOS 14-15 material -> 降透明实心 -> 减弱动效）

struct LiquidGlassModuleModifier<S: InsettableShape>: ViewModifier {
    let shape: S
    var curve: LiquidGlassFeatherCurve = .modularClear
    var accentTint: Color? = nil
    var accentTintOpacity: Double = 0.14
    var interactive: Bool = false

    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.liquidGlassEnabled) private var glassEnabled

    private var isHighContrast: Bool {
        contrast == .increased
    }

    @ViewBuilder
    func body(content: Content) -> some View {
        let useGlass = glassEnabled && !reduceTransparency

        if useGlass {
            if #available(macOS 26.0, *) {
                content
                    .background {
                        ZStack {
                            // Layer 1: hudWindow behindWindow 强虚化底座（彻底化开底层终端/网页白字）
                            DSVisualEffectView(
                                material: .hudWindow,
                                blendingMode: .behindWindow,
                                state: .active
                            )

                            // Layer 2: 规范 darkSurface.scrimTop -> scrimBottom 柔和深炭底幕（不再用纯黑压死光影）
                            LinearGradient(
                                colors: [DS.Glass.Surface.scrimTop, DS.Glass.Surface.scrimBottom],
                                startPoint: .top,
                                endPoint: .bottom
                            )

                            // Layer 3: 规范 auroraPresets.brandBlue 暗色微极光氛围光 + 顶部径向高光（静态零帧开销）
                            LiquidGlassAuroraBackdrop()

                            if let accentTint {
                                shape.fill(accentTint.opacity(accentTintOpacity))
                            }
                        }
                        .clipShape(shape)
                        .allowsHitTesting(false)
                    }
                    .glassEffect(
                        interactive ? .clear.interactive(true) : .clear,
                        in: shape
                    )
                    .overlay {
                        if isHighContrast {
                            shape.strokeBorder(DS.Glass.Border.highContrastStroke, lineWidth: 0.75)
                        } else {
                            shape.strokeBorder(
                                DS.Glass.Border.windowTopLitGradient(highContrast: false),
                                lineWidth: 0.75
                            )
                        }
                    }
            } else {
                // Tier 2: macOS 14–15 回退 .hudWindow + 微极光
                content
                    .background {
                        ZStack {
                            DSVisualEffectView(
                                material: .hudWindow,
                                blendingMode: .behindWindow,
                                state: .active
                            )
                            shape.fill(DS.Glass.Surface.moduleLegacyFallbackTint)
                            LiquidGlassAuroraBackdrop()
                            if let accentTint {
                                shape.fill(accentTint.opacity(accentTintOpacity))
                            }
                        }
                    }
                    .overlay {
                        shape.strokeBorder(
                            isHighContrast ? DS.Glass.Border.highContrastStroke : DS.Glass.Border.legacyGlassStroke,
                            lineWidth: 0.5
                        )
                    }
                    .clipShape(shape)
            }
        } else {
            // Tier 3: 降低透明度 / 关闭液态玻璃 -> 实心填充
            content
                .background {
                    ZStack {
                        shape.fill(DS.Glass.Surface.moduleSolidFallback)
                        if let accentTint {
                            shape.fill(accentTint.opacity(accentTintOpacity * 1.25))
                        }
                    }
                }
                .overlay {
                    shape.strokeBorder(
                        reduceTransparency ? DS.Glass.Border.highContrastStroke : DS.Glass.Border.solidFallbackStroke,
                        lineWidth: 0.5
                    )
                }
                .clipShape(shape)
        }
    }
}

extension View {
    /// 仅接受 SwiftUI 原生解析形状（RoundedRectangle(style: .continuous) / Capsule / Circle）
    func liquidGlassModule<S: InsettableShape>(
        in shape: S,
        curve: LiquidGlassFeatherCurve = .modularClear,
        accentTint: Color? = nil,
        accentTintOpacity: Double = 0.14,
        interactive: Bool = false
    ) -> some View {
        modifier(
            LiquidGlassModuleModifier(
                shape: shape,
                curve: curve,
                accentTint: accentTint,
                accentTintOpacity: accentTintOpacity,
                interactive: interactive
            )
        )
    }
}

// MARK: - 3b. 暗色微极光氛围光层（遵循 tokens.json auroraPresets.brandBlue，静态径向光晕，零持续渲染开销）

struct LiquidGlassAuroraBackdrop: View {
    var intensity: Double = 1.0

    var body: some View {
        ZStack {
            // 顶部居中径向光晕（accent.blue @ 0.20）
            RadialGradient(
                colors: [
                    DS.Glass.Accent.blue.opacity(0.20 * intensity),
                    DS.Glass.Accent.blue.opacity(0.05 * intensity),
                    Color.clear
                ],
                center: UnitPoint(x: 0.5, y: 0.0),
                startRadius: 8,
                endRadius: 270
            )

            // 左上主光（brandBlue stop0: deep cobalt）
            RadialGradient(
                colors: [
                    Color(red: 0.15, green: 0.39, blue: 0.92).opacity(0.20 * intensity),
                    Color.clear
                ],
                center: UnitPoint(x: 0.12, y: 0.16),
                startRadius: 10,
                endRadius: 250
            )

            // 右上冰青高光（brandBlue stop1: ice cyan）
            RadialGradient(
                colors: [
                    Color(red: 0.22, green: 0.74, blue: 0.97).opacity(0.14 * intensity),
                    Color.clear
                ],
                center: UnitPoint(x: 0.90, y: 0.22),
                startRadius: 10,
                endRadius: 240
            )

            // 中下左侧钴蓝漫射（避免中下段内嵌卡发黑）
            RadialGradient(
                colors: [
                    Color(red: 0.15, green: 0.39, blue: 0.92).opacity(0.18 * intensity),
                    Color.clear
                ],
                center: UnitPoint(x: 0.16, y: 0.64),
                startRadius: 12,
                endRadius: 310
            )

            // 右下冰青-靛蓝柔光（托亮底部排行与操作栏）
            RadialGradient(
                colors: [
                    Color(red: 0.24, green: 0.54, blue: 0.96).opacity(0.20 * intensity),
                    Color(red: 0.31, green: 0.27, blue: 0.90).opacity(0.10 * intensity),
                    Color.clear
                ],
                center: UnitPoint(x: 0.84, y: 0.86),
                startRadius: 12,
                endRadius: 320
            )
        }
        .allowsHitTesting(false)
    }
}

// MARK: - 4. 交互玻璃控件表面（用于顶栏圆键、底部快捷胶囊、分段滑块，遵守四态降级）

struct LiquidGlassControlSurface<S: InsettableShape>: ViewModifier {
    let shape: S
    var tint: Color = .white
    var tintOpacity: Double = DS.Glass.ButtonWhiteTint.secondaryRest
    var solidFallback: Color? = nil
    var isHovered: Bool = false
    var isPressed: Bool = false
    var scaleOnInteract: Bool = true
    var interactive: Bool = true

    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.liquidGlassEnabled) private var glassEnabled

    private var effectiveScale: CGFloat {
        guard scaleOnInteract && !reduceMotion && !DS.Motion.shouldReduceMotion else { return 1.0 }
        if isPressed { return 0.96 }
        if isHovered { return 1.02 }
        return 1.0
    }

    func body(content: Content) -> some View {
        let useGlass = glassEnabled && !reduceTransparency
        let baseOpacity = max(0.08, tintOpacity)
        let effectiveOpacity = min(0.95, baseOpacity + (isPressed ? 0.14 : (isHovered ? 0.08 : 0)))

        // 严格遵守「禁止玻璃叠玻璃（No Glass-on-Glass）」：
        // 模块内部按钮不再嵌套第二层 .glassEffect（避免透镜重影畸变），改用干净的半透明高光表面 + 顶部受光细边
        content
            .background {
                if useGlass {
                    shape.fill(tint.opacity(effectiveOpacity))
                } else {
                    shape.fill(solidFallback ?? tint.opacity(max(0.14, effectiveOpacity * 1.4)))
                }
            }
            .overlay {
                if useGlass {
                    shape.strokeBorder(
                        contrast == .increased
                            ? DS.Glass.Border.highContrastStroke
                            : Color.white.opacity(isHovered ? 0.30 : 0.16),
                        lineWidth: 0.5
                    )
                } else {
                    shape.strokeBorder(
                        reduceTransparency ? DS.Glass.Border.highContrastStroke : DS.Glass.Border.solidFallbackStroke,
                        lineWidth: 0.5
                    )
                }
            }
            .clipShape(shape)
            .scaleEffect(effectiveScale)
            .animation(
                (reduceMotion || DS.Motion.shouldReduceMotion) ? nil : .easeOut(duration: 0.12),
                value: isHovered
            )
    }
}

extension View {
    func liquidGlassControl<S: InsettableShape>(
        in shape: S,
        tint: Color = .white,
        tintOpacity: Double = DS.Glass.ButtonWhiteTint.secondaryRest,
        solidFallback: Color? = nil,
        isHovered: Bool = false,
        isPressed: Bool = false,
        scaleOnInteract: Bool = true,
        interactive: Bool = true
    ) -> some View {
        modifier(
            LiquidGlassControlSurface(
                shape: shape,
                tint: tint,
                tintOpacity: tintOpacity,
                solidFallback: solidFallback,
                isHovered: isHovered,
                isPressed: isPressed,
                scaleOnInteract: scaleOnInteract,
                interactive: interactive
            )
        )
    }
}

// MARK: - 5. 单层暗色哑光内嵌卡与发丝线（禁止玻璃叠玻璃，遵循 components.md §4）

struct LiquidGlassInsetCard<Content: View>: View {
    var cornerRadius: CGFloat = DS.Glass.Radius.lg
    var padding: CGFloat = 9
    @ViewBuilder let content: () -> Content

    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        content()
            .padding(padding)
            .background {
                ZStack {
                    shape.fill(DS.Glass.Surface.insetCard(reduceTransparency: reduceTransparency))
                    if !reduceTransparency {
                        shape.fill(Color.white.opacity(0.035))
                    }
                }
            }
            .overlay(
                shape.strokeBorder(
                    contrast == .increased
                        ? AnyShapeStyle(DS.Glass.Border.highContrastStroke)
                        : AnyShapeStyle(
                            LinearGradient(
                                colors: [Color.white.opacity(0.13), Color.white.opacity(0.05)],
                                startPoint: .top,
                                endPoint: .bottom
                            )
                        ),
                    lineWidth: 0.5
                )
            )
    }
}

struct LiquidGlassHairlineDivider: View {
    var horizontalInset: CGFloat = 10

    var body: some View {
        Rectangle()
            .fill(DS.Glass.Border.hairlineDivider)
            .frame(height: 0.5)
            .padding(.horizontal, horizontalInset)
    }
}

// MARK: - 6. 液态玻璃分段切换器（暗色凹槽轨道 + 清透玻璃高亮滑块）

struct LiquidGlassSegmentedControl<Value: Hashable>: View {
    @Binding var selection: Value
    let options: [DSSegmentedOption<Value>]
    var height: CGFloat = 26
    var fontSize: CGFloat = 11
    var horizontalPadding: CGFloat = 10
    var fillWidth: Bool = false

    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.liquidGlassEnabled) private var glassEnabled
    @Namespace private var thumbNamespace

    var body: some View {
        let outerShape = Capsule(style: .continuous)

        HStack(spacing: 2) {
            ForEach(options) { option in
                let isSelected = (selection == option.value)
                Button {
                    guard selection != option.value else { return }
                    let anim: Animation? = (reduceMotion || DS.Motion.shouldReduceMotion)
                        ? nil
                        : .spring(response: 0.24, dampingFraction: 0.86)
                    withAnimation(anim) {
                        selection = option.value
                    }
                } label: {
                    HStack(spacing: 4) {
                        if let icon = option.icon {
                            Image(systemName: icon)
                                .font(.system(size: max(9, fontSize - 0.5), weight: .semibold))
                        }
                        Text(option.label)
                            .font(.system(size: fontSize, weight: isSelected ? .semibold : .medium))
                            .lineLimit(1)
                            .minimumScaleFactor(0.85)
                    }
                    .foregroundStyle(isSelected ? DS.Glass.Ink.primary : DS.Glass.Ink.secondary)
                    .padding(.horizontal, horizontalPadding)
                    .frame(maxWidth: fillWidth ? .infinity : nil)
                    .frame(height: max(16, height - 4))
                    .background {
                        if isSelected {
                            let thumbShape = Capsule(style: .continuous)
                            thumbShape
                                .fill(Color.white.opacity((glassEnabled && !reduceTransparency) ? 0.20 : 0.24))
                                .overlay(
                                    thumbShape.strokeBorder(
                                        Color.white.opacity((glassEnabled && !reduceTransparency) ? 0.28 : 0.34),
                                        lineWidth: 0.5
                                    )
                                )
                                .matchedGeometryEffect(id: "lgSegThumb", in: thumbNamespace)
                        }
                    }
                    .contentShape(Capsule(style: .continuous))
                }
                .buttonStyle(.plain)
                .dsPointingHand()
            }
        }
        .padding(2)
        .frame(height: height)
        .background(DS.Glass.Surface.segmentTrack(reduceTransparency: reduceTransparency), in: outerShape)
        .overlay(
            outerShape.strokeBorder(DS.Glass.Border.cardSubtle, lineWidth: 0.5)
        )
    }
}

// MARK: - 8. 通用暗色微极光玻璃下拉菜单（替代风格割裂的系统原生 Menu，支持自动避让屏幕边界与平滑展开/收起动效）

struct DSAuroraMenuItem: Identifiable {
    let id: String
    let title: String
    var subtitle: String? = nil
    var icon: String? = nil
    var isSelected: Bool = false
    var isDividerBefore: Bool = false
    let action: () -> Void
}

@MainActor
final class DSAuroraDropdownPresenter {
    static let shared = DSAuroraDropdownPresenter()

    private var panel: NSPanel?
    private var globalMonitor: Any?
    private var localMonitor: Any?
    private var activeOwnerID: UUID?
    private var onCloseCallback: (() -> Void)?
    private var token: Int = 0

    func isOpen(for ownerID: UUID) -> Bool {
        activeOwnerID == ownerID && (panel?.isVisible ?? false)
    }

    func toggle(
        ownerID: UUID,
        anchorView: NSView,
        width: CGFloat,
        alignTrailing: Bool,
        items: [DSAuroraMenuItem],
        onClose: @escaping () -> Void
    ) {
        if isOpen(for: ownerID) {
            dismiss()
            return
        }
        dismiss(immediate: true)
        guard let anchorWin = anchorView.window else { return }

        token &+= 1
        activeOwnerID = ownerID
        onCloseCallback = onClose

        let anchorRectInWin = anchorView.convert(anchorView.bounds, to: nil)
        let anchorScreenRect = anchorWin.convertToScreen(anchorRectInWin)
        let screen = anchorWin.screen ?? NSScreen.main ?? NSScreen.screens.first
        let visible = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)

        let rowH: CGFloat = 28
        let dividerCount = items.filter(\.isDividerBefore).count
        let rawH = CGFloat(items.count) * rowH + CGFloat(dividerCount) * 9 + 16
        let maxMenuH = min(320, max(120, visible.height - 40))
        let contentH = min(rawH, maxMenuH)
        let needsScroll = rawH > maxMenuH
        let panelW = max(140, width)
        let panelH = contentH + 20 // 留出柔和投影空间

        let targetX: CGFloat = alignTrailing
            ? (anchorScreenRect.maxX - panelW + 10)
            : (anchorScreenRect.minX - 10)
        let clampedX = min(max(visible.minX + 6, targetX), visible.maxX - panelW - 6)

        let spaceBelow = anchorScreenRect.minY - visible.minY
        let openAbove = (spaceBelow < panelH + 6) && (visible.maxY - anchorScreenRect.maxY > spaceBelow)
        let targetY: CGFloat = openAbove
            ? min(visible.maxY - panelH - 4, anchorScreenRect.maxY - 6)
            : max(visible.minY + 4, anchorScreenRect.minY - panelH + 6)

        let p = NSPanel(
            contentRect: NSRect(x: round(clampedX), y: round(targetY), width: round(panelW), height: round(panelH)),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = false
        p.level = NSWindow.Level(rawValue: NSWindow.Level.popUpMenu.rawValue + 2)
        p.collectionBehavior = [.transient, .ignoresCycle, .moveToActiveSpace]
        p.appearance = NSAppearance(named: .darkAqua)

        let menuView = DSAuroraDropdownContentView(
            items: items,
            needsScroll: needsScroll,
            contentHeight: contentH,
            onSelect: { [weak self] item in
                self?.dismiss()
                item.action()
            }
        )
        let hv = NSHostingView(rootView: menuView)
        hv.wantsLayer = true
        hv.layer?.backgroundColor = NSColor.clear.cgColor
        p.contentView = hv
        self.panel = p

        installMonitors()

        if DS.Motion.shouldReduceMotion {
            p.alphaValue = 1
            p.orderFront(nil)
        } else {
            let endFrame = p.frame
            let startFrame = NSRect(
                x: endFrame.origin.x,
                y: endFrame.origin.y + (openAbove ? -5 : 5),
                width: endFrame.width,
                height: endFrame.height
            )
            p.setFrame(startFrame, display: false)
            p.alphaValue = 0
            p.orderFront(nil)
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.16
                ctx.timingFunction = DS.Motion.smoothEaseOutTimingFunction
                p.animator().alphaValue = 1
                p.animator().setFrame(endFrame, display: true)
            }
        }
    }

    func dismiss(immediate: Bool = false) {
        token &+= 1
        let curToken = token
        removeMonitors()
        let cb = onCloseCallback
        onCloseCallback = nil
        activeOwnerID = nil
        cb?()

        guard let p = panel else { return }
        if immediate || DS.Motion.shouldReduceMotion || !p.isVisible {
            p.orderOut(nil)
            panel = nil
        } else {
            NSAnimationContext.runAnimationGroup({ ctx in
                ctx.duration = 0.11
                ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
                p.animator().alphaValue = 0
            }, completionHandler: { [weak self, weak p] in
                Task { @MainActor [weak self, weak p] in
                    guard let self, self.token == curToken else { return }
                    p?.orderOut(nil)
                    if self.panel === p {
                        self.panel = nil
                    }
                }
            })
        }
    }

    private func installMonitors() {
        removeMonitors()
        globalMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.dismiss()
            }
        }
        localMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .keyDown]) { [weak self] event in
            guard let self else { return event }
            if event.type == .keyDown {
                if event.keyCode == 53 { // Esc
                    self.dismiss()
                    return nil
                }
                return event
            }
            let loc = NSEvent.mouseLocation
            if let frame = self.panel?.frame, frame.contains(loc) {
                return event
            }
            self.dismiss()
            return event
        }
    }

    private func removeMonitors() {
        if let m = globalMonitor { NSEvent.removeMonitor(m); globalMonitor = nil }
        if let m = localMonitor { NSEvent.removeMonitor(m); localMonitor = nil }
    }
}

private struct DSAuroraDropdownContentView: View {
    let items: [DSAuroraMenuItem]
    let needsScroll: Bool
    let contentHeight: CGFloat
    let onSelect: (DSAuroraMenuItem) -> Void
    @State private var hoveredID: String? = nil

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: DS.Glass.Radius.lg, style: .continuous)
        let listBody = VStack(alignment: .leading, spacing: 2) {
            ForEach(items) { item in
                if item.isDividerBefore {
                    LiquidGlassHairlineDivider(horizontalInset: 6)
                        .padding(.vertical, 3)
                }
                let isHov = (hoveredID == item.id)
                Button {
                    onSelect(item)
                } label: {
                    HStack(spacing: 6) {
                        if let icon = item.icon {
                            Image(systemName: icon)
                                .font(.system(size: 10.5, weight: .medium))
                                .foregroundStyle(item.isSelected ? DS.Glass.Accent.blue : DS.Glass.Ink.secondary)
                                .frame(width: 14)
                        }
                        VStack(alignment: .leading, spacing: 0.5) {
                            Text(verbatim: item.title)
                                .font(.system(size: 11.5, weight: item.isSelected ? .semibold : .medium))
                                .foregroundStyle(item.isSelected ? DS.Glass.Ink.primary : DS.Glass.Ink.primary.opacity(0.88))
                                .lineLimit(1)
                            if let sub = item.subtitle, !sub.isEmpty {
                                Text(verbatim: sub)
                                    .font(.system(size: 9.5, design: .monospaced))
                                    .foregroundStyle(DS.Glass.Ink.tertiary)
                                    .lineLimit(1)
                            }
                        }
                        Spacer(minLength: 6)
                        if item.isSelected {
                            Image(systemName: "checkmark")
                                .font(.system(size: 9.5, weight: .bold))
                                .foregroundStyle(DS.Glass.Accent.blue)
                        }
                    }
                    .padding(.horizontal, 9)
                    .frame(height: 26)
                    .background(
                        RoundedRectangle(cornerRadius: DS.Glass.Radius.xs, style: .continuous)
                            .fill(
                                item.isSelected
                                    ? DS.Glass.Accent.blue.opacity(0.24)
                                    : (isHov ? Color.white.opacity(0.09) : Color.clear)
                            )
                    )
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .dsPointingHand()
                .onHover { h in
                    hoveredID = h ? item.id : (hoveredID == item.id ? nil : hoveredID)
                }
            }
        }
        .padding(6)

        Group {
            if needsScroll {
                ScrollView(.vertical, showsIndicators: true) {
                    listBody
                }
            } else {
                listBody
            }
        }
        .frame(height: contentHeight, alignment: .top)
        .background(
            ZStack {
                shape.fill(Color(red: 0.068, green: 0.092, blue: 0.155, opacity: 0.96))
                LiquidGlassAuroraBackdrop(intensity: 0.72)
                    .clipShape(shape)
            }
        )
        .overlay(
            shape.strokeBorder(DS.Glass.Border.windowTopLitGradient(highContrast: false), lineWidth: 0.75)
        )
        .shadow(color: Color.black.opacity(0.45), radius: 10, x: 0, y: 5)
        .padding(10)
    }
}

private struct DSAuroraAnchorBridge: NSViewRepresentable {
    let onResolve: (NSView) -> Void

    func makeNSView(context: Context) -> NSView {
        let v = NSView(frame: .zero)
        DispatchQueue.main.async { onResolve(v) }
        return v
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        DispatchQueue.main.async { onResolve(nsView) }
    }
}

struct DSAuroraDropdownMenu<Label: View>: View {
    let items: [DSAuroraMenuItem]
    var width: CGFloat = 196
    var alignTrailing: Bool = false
    @ViewBuilder let label: (_ isOpen: Bool) -> Label

    @State private var ownerID = UUID()
    @State private var isOpen = false
    @State private var anchorNSView: NSView? = nil

    var body: some View {
        Button {
            guard let anchor = anchorNSView else { return }
            DSAuroraDropdownPresenter.shared.toggle(
                ownerID: ownerID,
                anchorView: anchor,
                width: width,
                alignTrailing: alignTrailing,
                items: items,
                onClose: {
                    withAnimation(DS.Motion.hoverMicro) {
                        isOpen = false
                    }
                }
            )
            withAnimation(DS.Motion.hoverMicro) {
                isOpen = DSAuroraDropdownPresenter.shared.isOpen(for: ownerID)
            }
        } label: {
            label(isOpen)
        }
        .buttonStyle(.plain)
        .dsPointingHand()
        .background(
            DSAuroraAnchorBridge { view in
                if anchorNSView !== view {
                    anchorNSView = view
                }
            }
        )
        .onDisappear {
            if DSAuroraDropdownPresenter.shared.isOpen(for: ownerID) {
                DSAuroraDropdownPresenter.shared.dismiss(immediate: true)
            }
        }
    }
}

// MARK: - 7. 液态玻璃微胶囊徽章（Luminous Glass Micro-Badge，遵循 components.md §3）

struct LiquidGlassMicroBadge: View {
    let text: String
    var tint: Color = DS.Glass.Accent.blue
    var fontSize: CGFloat = 8.5

    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.liquidGlassEnabled) private var glassEnabled

    var body: some View {
        let shape = Capsule(style: .continuous)
        Text(verbatim: text)
            .font(.system(size: fontSize, weight: .semibold, design: .monospaced))
            .foregroundStyle(DS.Glass.Ink.primary)
            .lineLimit(1)
            .padding(.horizontal, 5)
            .padding(.vertical, 1.5)
            .background(
                shape.fill(tint.opacity((glassEnabled && !reduceTransparency) ? 0.28 : 0.42))
            )
            .overlay(
                shape.strokeBorder(tint.opacity(0.45), lineWidth: 0.5)
            )
            .clipShape(shape)
    }
}
