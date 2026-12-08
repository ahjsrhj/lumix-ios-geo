import SwiftUI

/// iOS 26/27 Liquid Glass 统一视觉令牌。
///
/// 最低部署目标为 iOS 26.0+，因此直接使用原生 `.glassEffect(_:in:)` /
/// `GlassEffectContainer` / `glassEffectID`，不保留任何旧版 `Material` 回退分支。
enum LiquidGlass {
    /// 功能卡片 / 分组面板圆角。
    static let cardCornerRadius: CGFloat = 22
    /// 关联胶囊融合间距。
    static let capsuleSpacing: CGFloat = 12

    static var cardShape: RoundedRectangle {
        RoundedRectangle(cornerRadius: cardCornerRadius, style: .continuous)
    }
}

extension Glass {
    /// 状态着色胶囊（蓝牙已连 `.blue`、Wi-Fi 相册就绪 `.green`、自动让出 `.orange`）。
    static func status(_ tint: Color) -> Glass {
        .regular.tint(tint)
    }
}

private struct LiquidGlassCardModifier: ViewModifier {
    @Environment(\.appearsActive) private var appearsActive

    func body(content: Content) -> some View {
        content
            .glassEffect(.regular, in: LiquidGlass.cardShape)
            .opacity(appearsActive ? 1 : 0.72)
    }
}

private struct LiquidGlassCapsuleModifier: ViewModifier {
    @Environment(\.appearsActive) private var appearsActive
    let tint: Color?

    func body(content: Content) -> some View {
        let glass: Glass = tint.map { .status($0) } ?? .regular
        content
            .glassEffect(glass, in: .capsule)
            .opacity(appearsActive ? 1 : 0.72)
    }
}

private struct LiquidGlassClearCapsuleModifier: ViewModifier {
    let interactive: Bool

    func body(content: Content) -> some View {
        content.glassEffect(
            interactive ? .clear.interactive() : .clear,
            in: .capsule
        )
    }
}

private struct LiquidGlassClearCardModifier: ViewModifier {
    let interactive: Bool

    func body(content: Content) -> some View {
        content.glassEffect(
            interactive ? .clear.interactive() : .clear,
            in: LiquidGlass.cardShape
        )
    }
}

extension View {
    /// 标准功能卡片玻璃面板。
    func liquidGlassCard() -> some View {
        modifier(LiquidGlassCardModifier())
    }

    /// 状态着色玻璃胶囊。
    func liquidGlassCapsule(tint: Color? = nil) -> some View {
        modifier(LiquidGlassCapsuleModifier(tint: tint))
    }

    /// 媒体 / 暗光场景的高通透悬浮胶囊。
    func liquidGlassClearCapsule(interactive: Bool = false) -> some View {
        modifier(LiquidGlassClearCapsuleModifier(interactive: interactive))
    }

    /// 媒体 / 暗光场景的高通透悬浮卡片。
    func liquidGlassClearCard(interactive: Bool = false) -> some View {
        modifier(LiquidGlassClearCardModifier(interactive: interactive))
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
