import SwiftUI
import UIKit

/// iOS 26/27 Liquid Glass 统一视觉令牌与组件。
///
/// 设计层级遵循 Apple Liquid Glass HIG：
/// - 浮层导航、工具栏、胶囊控件与操作按钮采用原生 `.glassEffect(_:in:)` /
///   `GlassEffectContainer` / `.buttonStyle(.glass)`；
/// - 滚动内容卡片采用通透材质面板（`liquidGlassCard()`），避免“玻璃叠玻璃”破坏折射与可读性；
/// - 页面底图采用 `GlassAmbientCanvas` / `NightShootingCanvas`，确保玻璃折射有真实纵深与光影。
enum LiquidGlass {
    /// 功能卡片 / 分组面板圆角。
    static let cardCornerRadius: CGFloat = 24
    /// 卡片内部次级模块圆角。
    static let innerCornerRadius: CGFloat = 16
    /// 关联胶囊融合间距。
    static let capsuleSpacing: CGFloat = 10

    static var cardShape: RoundedRectangle {
        RoundedRectangle(cornerRadius: cardCornerRadius, style: .continuous)
    }

    static var innerShape: RoundedRectangle {
        RoundedRectangle(cornerRadius: innerCornerRadius, style: .continuous)
    }
}

extension Glass {
    /// 状态着色胶囊（蓝牙已连 `.blue`、Wi-Fi 相册就绪 `.green`、自动让出 `.orange`）。
    static func status(_ tint: Color) -> Glass {
        .regular.tint(tint)
    }
}

/// 通用环境光影画布：为悬浮玻璃顶栏、底部 Dock 与半透明卡片提供柔和的折射底色。
struct GlassAmbientCanvas: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    var body: some View {
        if reduceTransparency {
            Color(.systemGroupedBackground)
                .ignoresSafeArea()
        } else {
            ZStack {
                LinearGradient(
                    colors: colorScheme == .dark
                        ? [
                            Color(red: 0.05, green: 0.08, blue: 0.11),
                            Color(red: 0.04, green: 0.06, blue: 0.08),
                            Color(red: 0.06, green: 0.09, blue: 0.10)
                        ]
                        : [
                            Color(red: 0.93, green: 0.96, blue: 0.97),
                            Color(red: 0.96, green: 0.97, blue: 0.98),
                            Color(red: 0.93, green: 0.97, blue: 0.95)
                        ],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )

                RadialGradient(
                    colors: [
                        Color.accentColor.opacity(colorScheme == .dark ? 0.18 : 0.14),
                        .clear
                    ],
                    center: .topLeading,
                    startRadius: 20,
                    endRadius: 360
                )

                RadialGradient(
                    colors: [
                        Color.blue.opacity(colorScheme == .dark ? 0.14 : 0.10),
                        .clear
                    ],
                    center: .bottomTrailing,
                    startRadius: 20,
                    endRadius: 380
                )
            }
            .ignoresSafeArea()
        }
    }
}

/// 夜间 / 暗光拍摄画布：供「控制」页使用，避免浅色模式下屏幕强眩光干扰实拍。
struct NightShootingCanvas: View {
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    var body: some View {
        if reduceTransparency {
            Color(red: 0.07, green: 0.08, blue: 0.09)
                .ignoresSafeArea()
        } else {
            ZStack {
                LinearGradient(
                    colors: [
                        Color(red: 0.05, green: 0.06, blue: 0.08),
                        Color(red: 0.03, green: 0.04, blue: 0.05),
                        Color(red: 0.06, green: 0.07, blue: 0.09)
                    ],
                    startPoint: .top,
                    endPoint: .bottom
                )

                RadialGradient(
                    colors: [
                        Color.accentColor.opacity(0.14),
                        .clear
                    ],
                    center: .top,
                    startRadius: 10,
                    endRadius: 340
                )

                RadialGradient(
                    colors: [
                        Color.orange.opacity(0.08),
                        .clear
                    ],
                    center: .center,
                    startRadius: 10,
                    endRadius: 260
                )
            }
            .ignoresSafeArea()
        }
    }
}

/// 滚动内容区卡片：采用通透材质 + 极细高光描边，避免与内部按钮/胶囊产生“玻璃叠玻璃”。
private struct LiquidGlassCardModifier: ViewModifier {
    @Environment(\.appearsActive) private var appearsActive
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    func body(content: Content) -> some View {
        content
            .background {
                if reduceTransparency {
                    LiquidGlass.cardShape
                        .fill(Color(.secondarySystemGroupedBackground))
                } else {
                    LiquidGlass.cardShape
                        .fill(.regularMaterial)
                }
            }
            .overlay {
                LiquidGlass.cardShape
                    .strokeBorder(
                        colorScheme == .dark
                            ? Color.white.opacity(0.14)
                            : Color.white.opacity(0.65),
                        lineWidth: 0.75
                    )
            }
            .shadow(
                color: .black.opacity(colorScheme == .dark ? 0.25 : 0.06),
                radius: 14,
                y: 6
            )
            .opacity(appearsActive ? 1 : 0.78)
    }
}

private struct LiquidGlassCapsuleModifier: ViewModifier {
    @Environment(\.appearsActive) private var appearsActive
    let tint: Color?
    let interactive: Bool

    func body(content: Content) -> some View {
        let base: Glass = tint.map { .status($0) } ?? .regular
        let glass: Glass = interactive ? base.interactive() : base
        content
            .glassEffect(glass, in: .capsule)
            .opacity(appearsActive ? 1 : 0.72)
    }
}

private struct LiquidGlassCircleModifier: ViewModifier {
    @Environment(\.appearsActive) private var appearsActive
    let tint: Color?
    let interactive: Bool
    let clear: Bool

    func body(content: Content) -> some View {
        let base: Glass = clear
            ? (tint.map { .clear.tint($0) } ?? .clear)
            : (tint.map { .status($0) } ?? .regular)
        let glass: Glass = interactive ? base.interactive() : base
        content
            .glassEffect(glass, in: .circle)
            .opacity(appearsActive ? 1 : 0.72)
    }
}

private struct LiquidGlassClearCapsuleModifier: ViewModifier {
    @Environment(\.appearsActive) private var appearsActive
    let tint: Color?
    let interactive: Bool

    func body(content: Content) -> some View {
        let base: Glass = tint.map { .clear.tint($0) } ?? .clear
        let glass: Glass = interactive ? base.interactive() : base
        content
            .glassEffect(glass, in: .capsule)
            .opacity(appearsActive ? 1 : 0.72)
    }
}

private struct LiquidGlassClearCardModifier: ViewModifier {
    @Environment(\.appearsActive) private var appearsActive
    let interactive: Bool

    func body(content: Content) -> some View {
        content
            .glassEffect(
                interactive ? .clear.interactive() : .clear,
                in: LiquidGlass.cardShape
            )
            .opacity(appearsActive ? 1 : 0.72)
    }
}

/// 在指定值变为非空时向 VoiceOver 主动播报（替代不存在的 SwiftUI `accessibilityLiveRegion`）。
private struct AccessibilityAnnouncementModifier<Value: Equatable>: ViewModifier {
    let value: Value?
    let message: (Value) -> String

    func body(content: Content) -> some View {
        content
            .onAppear {
                if let value {
                    UIAccessibility.post(notification: .announcement, argument: message(value))
                }
            }
            .onChange(of: value) { _, newValue in
                if let newValue {
                    UIAccessibility.post(notification: .announcement, argument: message(newValue))
                }
            }
    }
}

extension View {
    /// 标准功能卡片面板（通透材质 + 玻璃质感高光描边）。
    func liquidGlassCard() -> some View {
        modifier(LiquidGlassCardModifier())
    }

    /// 状态着色玻璃胶囊。
    ///
    /// - Parameter interactive: 作为可点击控件使用时必须为 `true`（禁用时传 `false`）。
    func liquidGlassCapsule(
        tint: Color? = nil,
        interactive: Bool = false
    ) -> some View {
        modifier(LiquidGlassCapsuleModifier(tint: tint, interactive: interactive))
    }

    /// 圆形玻璃控件（用于悬浮图标钮、快门主控等）。
    func liquidGlassCircle(
        tint: Color? = nil,
        clear: Bool = false,
        interactive: Bool = false
    ) -> some View {
        modifier(LiquidGlassCircleModifier(tint: tint, interactive: interactive, clear: clear))
    }

    /// 媒体 / 暗光场景的高通透悬浮胶囊。
    func liquidGlassClearCapsule(
        tint: Color? = nil,
        interactive: Bool = false
    ) -> some View {
        modifier(LiquidGlassClearCapsuleModifier(tint: tint, interactive: interactive))
    }

    /// 媒体 / 暗光场景的高通透悬浮卡片。
    func liquidGlassClearCard(interactive: Bool = false) -> some View {
        modifier(LiquidGlassClearCardModifier(interactive: interactive))
    }

    /// 在值变为非空时触发 VoiceOver 朗读通知。
    func announceOnChange<Value: Equatable>(
        of value: Value?,
        message: @escaping (Value) -> String
    ) -> some View {
        modifier(AccessibilityAnnouncementModifier(value: value, message: message))
    }

    /// 拦截底部悬浮操作栏内禁用按钮或按钮间距的点击，防止事件透传到底层相册网格。
    func blocksBackgroundTaps() -> some View {
        background {
            Color.clear
                .contentShape(Rectangle())
                .onTapGesture {}
        }
    }
}

/// 顶部玻璃状态胶囊：展示「已连接 BLE / Wi-Fi 已就绪 / 等待相机 / 已让出」。
struct GlassStatusCapsule: View {
    let title: String
    let systemImage: String
    let tint: Color

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: systemImage)
                .font(.caption.weight(.semibold))
            Text(title)
                .font(.caption.weight(.semibold))
                .lineLimit(1)
        }
        .foregroundStyle(.primary)
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .liquidGlassCapsule(tint: tint)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(title)
    }
}

/// 玻璃卡片标题行。
struct GlassCardHeader: View {
    let title: String
    let systemImage: String
    var trailing: AnyView?

    init(
        _ title: String,
        systemImage: String,
        @ViewBuilder trailing: () -> some View = { EmptyView() }
    ) {
        self.title = title
        self.systemImage = systemImage
        self.trailing = AnyView(trailing())
    }

    var body: some View {
        HStack(spacing: 10) {
            Label(title, systemImage: systemImage)
                .font(.headline)
            Spacer(minLength: 8)
            trailing
        }
    }
}

/// 玻璃面板内的键值行。
struct GlassStatusRow: View {
    let title: String
    let value: String
    let systemImage: String

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Label(title, systemImage: systemImage)
                .foregroundStyle(.secondary)
            Spacer(minLength: 12)
            Text(value)
                .multilineTextAlignment(.trailing)
                .foregroundStyle(.primary)
        }
        .font(.subheadline)
    }
}

/// 玻璃可交互筛选胶囊（用于相册筛选与诊断日志筛选条）。
struct GlassFilterChip: View {
    let title: String
    var systemImage: String?
    let isSelected: Bool
    var tint: Color = .accentColor
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Group {
                if let systemImage {
                    Label(title, systemImage: systemImage)
                } else {
                    Text(title)
                }
            }
            .font(.caption.weight(.semibold))
            .foregroundStyle(isSelected ? Color.primary : Color.secondary)
            .padding(.horizontal, 12)
            .frame(minHeight: 36)
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .liquidGlassCapsule(
            tint: isSelected ? tint : nil,
            interactive: true
        )
        .accessibilityAddTraits(isSelected ? [.isSelected] : [])
    }
}
