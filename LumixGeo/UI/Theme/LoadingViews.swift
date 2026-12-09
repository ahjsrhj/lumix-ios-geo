import SwiftUI

/// 骨架块：用于网格 / 列表占位，支持轻量级同步呼吸闪烁。
///
/// 相比每个网格 Cell 挂独立 `GeometryReader + repeatForever` 流光，
/// 使用 `PhaseAnimator` 统一驱动透明度呼吸，避免 50 格同时滚动的布局与渲染抖动；
/// 「减少动态效果」开启时自动退化为静态占位。
struct SkeletonBlock: View {
    var cornerRadius: CGFloat = 8

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let baseShape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        if reduceMotion {
            baseShape
                .fill(.quaternary)
                .accessibilityHidden(true)
        } else {
            PhaseAnimator([false, true]) { pulsing in
                baseShape
                    .fill(.quaternary)
                    .overlay {
                        baseShape
                            .fill(
                                colorScheme == .dark
                                    ? Color.white.opacity(pulsing ? 0.08 : 0.02)
                                    : Color.white.opacity(pulsing ? 0.45 : 0.12)
                            )
                    }
            } animation: { _ in
                .easeInOut(duration: 0.9)
            }
            .accessibilityHidden(true)
        }
    }
}

/// 照片网格骨架屏：正方形占位 + 玻璃状态说明胶囊。
struct PhotoGridSkeleton: View {
    let columns: [GridItem]
    let message: String
    var count = 9

    var body: some View {
        VStack(spacing: 16) {
            LazyVGrid(columns: columns, spacing: 2) {
                ForEach(0..<count, id: \.self) { _ in
                    SkeletonBlock(cornerRadius: 0)
                        .aspectRatio(1, contentMode: .fit)
                }
            }

            HStack(spacing: 8) {
                ProgressView()
                Text(message)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .liquidGlassCapsule()
            .accessibilityElement(children: .combine)
            .accessibilityLabel(message)
        }
    }
}
