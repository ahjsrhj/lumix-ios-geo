import SwiftUI

/// App 内轻提示（toast）的级别。
enum ToastKind: Equatable {
    case success
    case failure
    case info

    var systemImage: String {
        switch self {
        case .success:
            return "checkmark.circle.fill"
        case .failure:
            return "exclamationmark.triangle.fill"
        case .info:
            return "info.circle.fill"
        }
    }

    var tint: Color {
        switch self {
        case .success:
            return .green
        case .failure:
            return .red
        case .info:
            return .blue
        }
    }
}

/// 一条待展示的 toast。
struct ToastMessage: Identifiable, Equatable {
    let id = UUID()
    let kind: ToastKind
    let text: String
}

/// 悬浮玻璃 toast：自动消失，不打断操作，支持轻点提前收起。
struct ToastView: View {
    let toast: ToastMessage

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: toast.kind.systemImage)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(toast.kind.tint)
                .padding(.top, 1)
            Text(toast.text)
                .font(.subheadline)
                .foregroundStyle(.primary)
                .lineLimit(3)
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .liquidGlassCapsule(tint: toast.kind.tint, interactive: true)
        .shadow(color: .black.opacity(0.14), radius: 12, y: 4)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(toast.kind.accessibilityPrefix)，\(toast.text)")
        .accessibilityHint("轻点可关闭提示")
        .accessibilityAddTraits(.isStaticText)
    }
}

extension ToastKind {
    /// VoiceOver 朗读时补上结果语义，避免只读出正文。
    var accessibilityPrefix: String {
        switch self {
        case .success:
            return "成功"
        case .failure:
            return "失败"
        case .info:
            return "提示"
        }
    }
}

/// toast 自动消失时长：下载结果需要足够时间读完，但不应阻塞操作。
private enum ToastTiming {
    static let visible: Duration = .seconds(3.2)
}

/// 绑定相册服务 toast 并在展示后自动消失。
private struct AlbumToastModifier: ViewModifier {
    @ObservedObject var service: CameraAlbumService
    let isActive: Bool
    let topPadding: CGFloat

    @State private var dismissTask: Task<Void, Never>?

    private var binding: Binding<ToastMessage?> {
        Binding(
            get: { isActive ? service.toast : nil },
            set: { service.toast = $0 }
        )
    }

    func body(content: Content) -> some View {
        content
            .onChange(of: service.toast?.id) { _, id in
                guard isActive, id != nil else {
                    return
                }
                scheduleDismiss(for: id)
            }
            .onChange(of: isActive) { _, active in
                if !active {
                    dismissTask?.cancel()
                } else if let id = service.toast?.id {
                    scheduleDismiss(for: id)
                }
            }
            .onDisappear {
                dismissTask?.cancel()
            }
            .modifier(ToastOverlayModifier(toast: binding, topPadding: topPadding))
    }

    private func scheduleDismiss(for id: UUID?) {
        dismissTask?.cancel()
        dismissTask = Task { @MainActor in
            try? await Task.sleep(for: ToastTiming.visible)
            guard !Task.isCancelled, service.toast?.id == id else {
                return
            }
            withAnimation(.snappy) {
                service.toast = nil
            }
        }
    }
}

/// 顶部悬浮的 toast：位于安全区顶部（或顶栏下方），绝不与底部多选/预览工具栏或 Dock 重叠。
private struct ToastOverlayModifier: ViewModifier {
    @Binding var toast: ToastMessage?
    let topPadding: CGFloat

    func body(content: Content) -> some View {
        content
            .overlay(alignment: .top) {
                if let toast {
                    ToastView(toast: toast)
                        .transition(.move(edge: .top).combined(with: .opacity))
                        .padding(.horizontal, 16)
                        .padding(.top, topPadding)
                        .onTapGesture {
                            withAnimation(.snappy) {
                                self.toast = nil
                            }
                        }
                }
            }
            .animation(.snappy, value: toast?.id)
            // toast 是瞬时反馈，VoiceOver 不应在其出现时抢走焦点。
            .accessibilityElement(children: .contain)
    }
}

extension View {
    /// 在视图顶部叠加一条自动消失的玻璃 toast。
    func toast(
        _ toast: Binding<ToastMessage?>,
        topPadding: CGFloat = 10
    ) -> some View {
        modifier(ToastOverlayModifier(toast: toast, topPadding: topPadding))
    }

    /// 订阅相册服务的 toast：展示后自动消失，支持弹窗打开时抑制底层重复渲染。
    func albumToast(
        _ service: CameraAlbumService,
        isActive: Bool = true,
        topPadding: CGFloat = 10
    ) -> some View {
        modifier(
            AlbumToastModifier(
                service: service,
                isActive: isActive,
                topPadding: topPadding
            )
        )
    }
}
