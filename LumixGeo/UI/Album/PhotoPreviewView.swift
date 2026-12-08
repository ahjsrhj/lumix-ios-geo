import SwiftUI
import UIKit

/// 大图预览：全出血画布 + 悬浮玻璃控件栏。
struct PhotoPreviewView: View {
    @EnvironmentObject private var coordinator: GeoSyncCoordinator
    @Environment(\.dismiss) private var dismiss

    let item: CameraGalleryItem

    @State private var image: UIImage?
    @State private var areControlsVisible = true
    @State private var isDownloading = false

    var body: some View {
        NavigationStack {
            ZStack {
                Color.black.ignoresSafeArea()

                if let image {
                    Image(uiImage: image)
                        .resizable()
                        .scaledToFit()
                        .ignoresSafeArea()
                        .onTapGesture {
                            withAnimation(.snappy) {
                                areControlsVisible.toggle()
                            }
                        }
                } else {
                    ProgressView()
                        .tint(.white)
                }

                if areControlsVisible {
                    VStack {
                        Spacer()
                        controlBar
                    }
                }
            }
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button {
                        dismiss()
                    } label: {
                        Image(systemName: "xmark")
                    }
                }
            }
            .toolbarBackground(.hidden, for: .navigationBar)
            .task {
                guard let data = await coordinator.albumService.thumbnail(
                    for: item,
                    category: 0
                ) else {
                    return
                }
                image = UIImage(data: data)
            }
        }
    }

    private var controlBar: some View {
        HStack(spacing: 12) {
            if let mediaType = item.mediaType {
                Text(mediaType.displayName)
                    .font(.caption.weight(.semibold))
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .liquidGlassClearCapsule()
            }

            if let fileName = item.fileName {
                Text(fileName)
                    .font(.caption)
                    .lineLimit(1)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .liquidGlassClearCapsule()
            }

            Spacer(minLength: 0)

            Button {
                downloadAll()
            } label: {
                if isDownloading {
                    ProgressView()
                        .padding(.horizontal, 14)
                        .padding(.vertical, 10)
                } else {
                    Label("下载", systemImage: "arrow.down.circle.fill")
                        .font(.subheadline.weight(.semibold))
                        .padding(.horizontal, 14)
                        .padding(.vertical, 10)
                }
            }
            .buttonStyle(.plain)
            .liquidGlassClearCapsule(interactive: true)
            .disabled(isDownloading)
        }
        .padding(.horizontal)
        .padding(.bottom, 16)
    }

    private func downloadAll() {
        let requests = item.downloadRequests()
        guard !requests.isEmpty else {
            return
        }
        isDownloading = true
        Task {
            for request in requests {
                await coordinator.albumService.download(
                    request,
                    item: item,
                    saveToPhotoLibrary: true
                )
            }
            isDownloading = false
        }
    }
}
