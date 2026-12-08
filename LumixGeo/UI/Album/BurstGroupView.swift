import SwiftUI
import UIKit

/// 连拍组展开：逐帧预览与挑选下载。
struct BurstGroupView: View {
    @EnvironmentObject private var coordinator: GeoSyncCoordinator
    @Environment(\.dismiss) private var dismiss

    let item: CameraGalleryItem

    @State private var frames: [CameraGalleryItem] = []
    @State private var selection: Set<String> = []
    @State private var isLoading = true
    @State private var isDownloading = false

    private let columns = [
        GridItem(.flexible(), spacing: 2),
        GridItem(.flexible(), spacing: 2),
        GridItem(.flexible(), spacing: 2)
    ]

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 14) {
                    if isLoading {
                        ProgressView()
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 40)
                    } else if frames.isEmpty {
                        Text("未能读取连拍帧。")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .padding(.vertical, 40)
                    } else {
                        LazyVGrid(columns: columns, spacing: 2) {
                            ForEach(frames) { frame in
                                AlbumGridCell(
                                    item: frame,
                                    isSelected: selection.contains(frame.imageID),
                                    isSelecting: true
                                )
                                .onTapGesture {
                                    if selection.contains(frame.imageID) {
                                        selection.remove(frame.imageID)
                                    } else {
                                        selection.insert(frame.imageID)
                                    }
                                }
                            }
                        }
                    }
                }
                .padding(.bottom, 24)
            }
            .background(Color.clear.ignoresSafeArea())
            .navigationTitle("连拍组（\(frames.count) 帧）")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("完成") {
                        dismiss()
                    }
                }
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        downloadSelection()
                    } label: {
                        if isDownloading {
                            ProgressView()
                        } else {
                            Label("下载 \(selection.count)", systemImage: "arrow.down.circle")
                        }
                    }
                    .disabled(selection.isEmpty || isDownloading)
                }
            }
            .task {
                let loaded = await coordinator.albumService.fetchBurstFrames(
                    for: item,
                    startIndex: 0,
                    limit: max(item.burstCount ?? 50, 50)
                )
                frames = loaded
                isLoading = false
            }
        }
    }

    private func downloadSelection() {
        let selected = frames.filter { selection.contains($0.imageID) }
        guard !selected.isEmpty else {
            return
        }
        isDownloading = true
        Task {
            await coordinator.albumService.download(
                items: selected,
                saveToPhotoLibrary: true
            )
            isDownloading = false
            selection.removeAll()
        }
    }
}
