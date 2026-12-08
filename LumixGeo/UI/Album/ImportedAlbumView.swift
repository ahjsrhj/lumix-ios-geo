import SwiftUI
import UIKit

/// 「已导入」视图：本地文件管理、系统相册写入、分享与删除。
struct ImportedAlbumView: View {
    @EnvironmentObject private var coordinator: GeoSyncCoordinator

    @State private var shareItem: ImportedAsset?
    @State private var errorMessage: String?

    private let columns = [
        GridItem(.flexible(), spacing: 2),
        GridItem(.flexible(), spacing: 2),
        GridItem(.flexible(), spacing: 2)
    ]

    var body: some View {
        VStack(spacing: 14) {
            summaryCard

            if coordinator.importedStore.assets.isEmpty {
                Text("尚未导入任何照片。")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 40)
            } else {
                LazyVGrid(columns: columns, spacing: 2) {
                    ForEach(coordinator.importedStore.assets) { asset in
                        importedCell(asset)
                    }
                }
            }
        }
        .sheet(item: $shareItem) { asset in
            ActivityShareSheet(url: coordinator.importedStore.fileURL(for: asset))
        }
        .alert("操作失败", isPresented: Binding(
            get: { errorMessage != nil },
            set: { if !$0 { errorMessage = nil } }
        )) {
            Button("知道了", role: .cancel) {}
        } message: {
            Text(errorMessage ?? "")
        }
    }

    private var summaryCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            GlassCardHeader("本地已导入", systemImage: "tray.full")

            GlassStatusRow(
                title: "文件数",
                value: "\(coordinator.importedStore.assets.count)",
                systemImage: "photo.stack"
            )
            GlassStatusRow(
                title: "占用空间",
                value: ByteCountFormatter.string(
                    fromByteCount: Int64(coordinator.importedStore.totalBytes),
                    countStyle: .file
                ),
                systemImage: "internaldrive"
            )

            if !coordinator.importedStore.assets.isEmpty {
                Button(role: .destructive) {
                    coordinator.importedStore.removeAll()
                } label: {
                    Label("清空本地缓存", systemImage: "trash")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
            }
        }
        .padding()
        .liquidGlassCard()
    }

    @ViewBuilder
    private func importedCell(_ asset: ImportedAsset) -> some View {
        let image = coordinator.importedStore.image(for: asset)
        ZStack(alignment: .bottomLeading) {
            Rectangle()
                .fill(Color.black.opacity(0.08))
                .aspectRatio(1, contentMode: .fit)
                .overlay {
                    if let image {
                        Image(uiImage: image)
                            .resizable()
                            .scaledToFill()
                    } else {
                        VStack(spacing: 6) {
                            Image(systemName: asset.cameraMediaType?.isVideo == true
                                  ? "film"
                                  : "doc")
                                .font(.title3)
                            Text(asset.cameraMediaType?.displayName ?? "文件")
                                .font(.caption2)
                        }
                        .foregroundStyle(.secondary)
                    }
                }
                .clipped()

            Text(asset.fileName)
                .font(.caption2)
                .lineLimit(1)
                .padding(.horizontal, 6)
                .padding(.vertical, 3)
                .liquidGlassClearCapsule()
                .padding(4)
        }
        .contextMenu {
            Button {
                shareItem = asset
            } label: {
                Label("分享 / AirDrop", systemImage: "square.and.arrow.up")
            }

            if !asset.savedToPhotoLibrary {
                Button {
                    coordinator.importedStore.saveToPhotoLibrary(asset) { result in
                        if case .failure(let error) = result {
                            errorMessage = error.localizedDescription
                        }
                    }
                } label: {
                    Label("保存到系统相册", systemImage: "photo.badge.arrow.down")
                }
            }

            Button(role: .destructive) {
                coordinator.importedStore.remove(asset)
            } label: {
                Label("删除本地文件", systemImage: "trash")
            }
        }
    }
}

/// 系统分享面板（支持 AirDrop 导出 `.rw2` 等原片）。
struct ActivityShareSheet: UIViewControllerRepresentable {
    let url: URL

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: [url], applicationActivities: nil)
    }

    func updateUIViewController(
        _ uiViewController: UIActivityViewController,
        context: Context
    ) {}
}
