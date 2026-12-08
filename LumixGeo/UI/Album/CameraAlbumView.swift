import SwiftUI
import UIKit

/// 「相册」Tab：BLE 触发 Wi-Fi -> 浏览相机卡 / 管理本地已导入。
struct CameraAlbumView: View {
    @EnvironmentObject private var coordinator: GeoSyncCoordinator
    @Environment(\.scenePhase) private var scenePhase

    @Binding var showingPairing: Bool
    @Binding var showingDiagnostics: Bool

    @Namespace private var albumNamespace
    @State private var segment: AlbumSegment = .cameraCard
    @State private var selection: Set<String> = []
    @State private var isSelecting = false
    @State private var previewItem: CameraGalleryItem?
    @State private var burstItem: CameraGalleryItem?
    @State private var preferredJPEGSize: CameraImageSize = .original
    @State private var saveToPhotoLibrary = true
    @State private var showingProtocolNotice = false

    private let columns = [
        GridItem(.flexible(), spacing: 2),
        GridItem(.flexible(), spacing: 2),
        GridItem(.flexible(), spacing: 2)
    ]

    var body: some View {
        NavigationStack {
            ZStack(alignment: .bottom) {
                content

                if isSelecting, segment == .cameraCard {
                    floatingSelectionBar
                }
            }
            .background(Color.clear.ignoresSafeArea())
            .navigationTitle("相册")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar(.hidden, for: .navigationBar)
            .sheet(item: $previewItem) { item in
                PhotoPreviewView(item: item)
                    .environmentObject(coordinator)
            }
            .sheet(item: $burstItem) { item in
                BurstGroupView(item: item)
                    .environmentObject(coordinator)
            }
            .alert("相机卡只读", isPresented: $showingProtocolNotice) {
                Button("知道了", role: .cancel) {}
            } message: {
                Text("Panasonic LUMIX Lab 协议未开放相机存储卡写入 / 删除指令，App 只能浏览与下载。删除卡内原片需在相机机身操作。")
            }
            .onChange(of: scenePhase) { _, phase in
                if phase == .active {
                    coordinator.wifiManager.resumeAfterManualJoin()
                }
            }
        }
    }

    // MARK: - 内容

    @ViewBuilder
    private var content: some View {
        ScrollView {
            VStack(spacing: 14) {
                GlassTopBar(
                    showingPairing: $showingPairing,
                    showingDiagnostics: $showingDiagnostics
                )

                segmentControl

                switch segment {
                case .cameraCard:
                    cameraCardSection
                case .imported:
                    ImportedAlbumView()
                        .environmentObject(coordinator)
                }
            }
            .padding(.horizontal)
            .padding(.top, 8)
            .padding(.bottom, isSelecting ? 96 : 24)
        }
    }

    private var segmentControl: some View {
        GlassEffectContainer(spacing: 10) {
            HStack(spacing: 10) {
                ForEach(AlbumSegment.allCases) { item in
                    Button {
                        withAnimation(.snappy) {
                            segment = item
                            selection.removeAll()
                            isSelecting = false
                        }
                    } label: {
                        Text(item.displayName)
                            .font(.subheadline.weight(.semibold))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 10)
                    }
                    .buttonStyle(.plain)
                    .liquidGlassCapsule(
                        tint: segment == item ? .accentColor : nil
                    )
                    .glassEffectID(item.rawValue, in: albumNamespace)
                }
            }
        }
    }

    // MARK: - 相机卡

    @ViewBuilder
    private var cameraCardSection: some View {
        switch coordinator.wifiManager.state {
        case .ready:
            filterBar
            grid
                .task(id: coordinator.wifiManager.state) {
                    // 鉴权成功后自动加载首屏，避免用户必须先手动选卡槽才看到照片。
                    await coordinator.albumService.loadInitialIfNeeded()
                }
        case .manualJoinRequired:
            manualJoinCard
        case .idle, .failed:
            connectCard
        default:
            progressCard
        }
    }

    private var connectCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            GlassCardHeader("连接相机相册", systemImage: "wifi")

            Text("通过蓝牙读取相机 Wi-Fi 凭证并拉起相机热点，随后使用 HTTPS 浏览相机存储卡。连接期间不会触发「相机开 Wi-Fi 自动让出蓝牙」。")
                .font(.subheadline)
                .foregroundStyle(.secondary)

            if let lastError = coordinator.wifiManager.lastError {
                Label(lastError, systemImage: "exclamationmark.triangle.fill")
                    .font(.footnote)
                    .foregroundStyle(.red)
            }

            Button {
                coordinator.connectCameraAlbum()
            } label: {
                Label("连接相机相册", systemImage: "wifi.router")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .disabled(coordinator.connectionState != .ready)

            Button {
                showingProtocolNotice = true
            } label: {
                Label("为什么不能删除相机照片？", systemImage: "info.circle")
                    .font(.footnote)
            }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
        }
        .padding()
        .liquidGlassCard()
    }

    private var progressCard: some View {
        VStack(spacing: 14) {
            ProgressView()
            Text(coordinator.wifiManager.state.displayName)
                .font(.subheadline)
                .foregroundStyle(.secondary)
            Button("取消") {
                coordinator.disconnectCameraAlbum()
            }
            .buttonStyle(.bordered)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 28)
        .padding(.horizontal)
        .liquidGlassCard()
    }

    private var manualJoinCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            GlassCardHeader("请手动连接相机 Wi-Fi", systemImage: "wifi.exclamationmark")

            Text("当前构建未获得 HotspotConfiguration 权限，无法自动加入热点。请按下方信息在「系统设置 > Wi-Fi」中连接，然后切回本 App。")
                .font(.subheadline)
                .foregroundStyle(.secondary)

            if let credentials = coordinator.wifiManager.credentials {
                GlassStatusRow(
                    title: "SSID",
                    value: credentials.ssid,
                    systemImage: "network"
                )
                GlassStatusRow(
                    title: "密码",
                    value: credentials.password,
                    systemImage: "key"
                )

                Button {
                    UIPasteboard.general.string = credentials.password
                } label: {
                    Label("复制密码", systemImage: "doc.on.doc")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)

                Button {
                    openSystemSettings()
                } label: {
                    Label("打开系统设置", systemImage: "gear")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
            }

            Button {
                coordinator.wifiManager.resumeAfterManualJoin()
            } label: {
                Label("已连接，继续", systemImage: "arrow.right.circle")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
        }
        .padding()
        .liquidGlassCard()
    }

    private var filterBar: some View {
        VStack(spacing: 10) {
            HStack(spacing: 10) {
                Menu {
                    ForEach(coordinator.albumService.availableSlots, id: \.self) { slot in
                        Button {
                            Task {
                                await coordinator.albumService.selectSD(slot)
                            }
                        } label: {
                            if coordinator.albumService.currentSD == slot {
                                Label(slot, systemImage: "checkmark")
                            } else {
                                Text(slot)
                            }
                        }
                    }
                } label: {
                    Label(
                        coordinator.albumService.currentSD ?? "选择卡槽",
                        systemImage: "memorychip"
                    )
                    .font(.subheadline.weight(.semibold))
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                }
                .buttonStyle(.plain)
                .liquidGlassClearCapsule(interactive: true)

                Menu {
                    Button("全部") {
                        Task { await coordinator.albumService.setFilter(.all) }
                    }
                    Button("照片") {
                        Task { await coordinator.albumService.setFilter(.photos) }
                    }
                    Button("RAW") {
                        Task { await coordinator.albumService.setFilter(.raw) }
                    }
                    Button("视频") {
                        Task { await coordinator.albumService.setFilter(.videos) }
                    }
                    Menu("评分") {
                        ForEach(1...5, id: \.self) { star in
                            Button("\(star) 星") {
                                Task {
                                    await coordinator.albumService.setFilter(
                                        .rating([star])
                                    )
                                }
                            }
                        }
                    }
                } label: {
                    Label(filterTitle, systemImage: "line.3.horizontal.decrease.circle")
                        .font(.subheadline.weight(.semibold))
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                }
                .buttonStyle(.plain)
                .liquidGlassClearCapsule(interactive: true)

                Spacer(minLength: 0)

                Button {
                    withAnimation(.snappy) {
                        isSelecting.toggle()
                        if !isSelecting {
                            selection.removeAll()
                        }
                    }
                } label: {
                    Image(systemName: isSelecting ? "xmark" : "checklist")
                        .font(.body.weight(.semibold))
                        .frame(width: 34, height: 34)
                }
                .buttonStyle(.plain)
                .liquidGlassClearCapsule(interactive: true)
                .accessibilityLabel(isSelecting ? "取消多选" : "多选")
            }

            HStack(spacing: 10) {
                Text("共 \(coordinator.albumService.totalCount) 项")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                Spacer()

                Menu {
                    Toggle("JPEG 保存压缩小图", isOn: Binding(
                        get: { preferredJPEGSize == .compressed },
                        set: { preferredJPEGSize = $0 ? .compressed : .original }
                    ))
                    Toggle("下载后写入系统相册", isOn: $saveToPhotoLibrary)
                } label: {
                    Label("下载选项", systemImage: "ellipsis.circle")
                        .font(.caption.weight(.semibold))
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
            }
        }
    }

    private var filterTitle: String {
        switch coordinator.albumService.filter {
        case .all:
            return "全部"
        case .photos:
            return "照片"
        case .raw:
            return "RAW"
        case .videos:
            return "视频"
        case .rating(let values):
            return values.sorted().map { "\($0)★" }.joined(separator: " ")
        }
    }

    @ViewBuilder
    private var grid: some View {
        if coordinator.albumService.isLoading {
            ProgressView()
                .frame(maxWidth: .infinity)
                .padding(.vertical, 40)
        } else if coordinator.albumService.items.isEmpty {
            Text("相机卡内暂无匹配的照片。")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 40)
        } else {
            LazyVGrid(columns: columns, spacing: 2) {
                ForEach(coordinator.albumService.items) { item in
                    AlbumGridCell(
                        item: item,
                        isSelected: selection.contains(item.imageID),
                        isSelecting: isSelecting
                    )
                    .onTapGesture {
                        handleTap(item)
                    }
                    .onAppear {
                        if item.imageID == coordinator.albumService.items.last?.imageID {
                            Task {
                                await coordinator.albumService.loadMore()
                            }
                        }
                    }
                }
            }

            if coordinator.albumService.canLoadMore {
                Button {
                    Task {
                        await coordinator.albumService.loadMore()
                    }
                } label: {
                    Label("加载更多", systemImage: "arrow.down.circle")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .padding(.top, 8)
            }
        }
    }

    private var floatingSelectionBar: some View {
        GlassEffectContainer(spacing: 12) {
            HStack(spacing: 12) {
                Button {
                    selection = Set(coordinator.albumService.items.map(\.imageID))
                } label: {
                    Label("全选", systemImage: "checkmark.circle")
                        .font(.subheadline.weight(.semibold))
                        .padding(.horizontal, 14)
                        .padding(.vertical, 10)
                }
                .buttonStyle(.plain)
                .liquidGlassClearCapsule(interactive: true)
                .glassEffectID("selectAll", in: albumNamespace)

                Button {
                    let items = coordinator.albumService.items.filter {
                        selection.contains($0.imageID)
                    }
                    Task {
                        await coordinator.albumService.download(
                            items: items,
                            preferredJPEGSize: preferredJPEGSize,
                            saveToPhotoLibrary: saveToPhotoLibrary
                        )
                        selection.removeAll()
                        isSelecting = false
                    }
                } label: {
                    Label("下载 \(selection.count)", systemImage: "arrow.down.circle.fill")
                        .font(.subheadline.weight(.semibold))
                        .padding(.horizontal, 14)
                        .padding(.vertical, 10)
                }
                .buttonStyle(.plain)
                .liquidGlassClearCapsule(interactive: true)
                .glassEffectID("download", in: albumNamespace)
                .disabled(selection.isEmpty)

                Button {
                    selection.removeAll()
                    isSelecting = false
                } label: {
                    Label("取消", systemImage: "xmark.circle")
                        .font(.subheadline.weight(.semibold))
                        .padding(.horizontal, 14)
                        .padding(.vertical, 10)
                }
                .buttonStyle(.plain)
                .liquidGlassClearCapsule(interactive: true)
                .glassEffectID("cancel", in: albumNamespace)
            }
            .padding(.horizontal)
            .padding(.bottom, 8)
        }
    }

    // MARK: - 辅助

    private func handleTap(_ item: CameraGalleryItem) {
        if isSelecting {
            if selection.contains(item.imageID) {
                selection.remove(item.imageID)
            } else {
                selection.insert(item.imageID)
            }
            return
        }

        if item.isBurst {
            burstItem = item
        } else {
            previewItem = item
        }
    }

    private func openSystemSettings() {
        guard let url = URL(string: UIApplication.openSettingsURLString) else {
            return
        }
        UIApplication.shared.open(url)
    }
}

enum AlbumSegment: String, CaseIterable, Identifiable {
    case cameraCard
    case imported

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .cameraCard:
            return "相机卡"
        case .imported:
            return "已导入"
        }
    }
}

/// 网格单元：缩略图 + 类型角标 + 连拍标记。
struct AlbumGridCell: View {
    @EnvironmentObject private var coordinator: GeoSyncCoordinator

    let item: CameraGalleryItem
    let isSelected: Bool
    let isSelecting: Bool

    @State private var thumbnail: UIImage?

    var body: some View {
        ZStack(alignment: .topTrailing) {
            Rectangle()
                .fill(Color.black.opacity(0.08))
                .aspectRatio(1, contentMode: .fit)
                .overlay {
                    if let thumbnail {
                        Image(uiImage: thumbnail)
                            .resizable()
                            .scaledToFill()
                    } else {
                        ProgressView()
                    }
                }
                .clipped()

            HStack(spacing: 4) {
                if let mediaType = item.mediaType {
                    Text(mediaType.displayName)
                        .font(.caption2.weight(.semibold))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 3)
                        .liquidGlassClearCapsule()
                }

                if item.isBurst {
                    Image(systemName: "square.stack.3d.up.fill")
                        .font(.caption2)
                        .padding(5)
                        .liquidGlassClearCapsule()
                }

                if isSelecting {
                    Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                        .font(.title3)
                        .foregroundStyle(isSelected ? Color.accentColor : Color.white)
                        .padding(4)
                        .liquidGlassClearCapsule()
                }
            }
            .padding(4)
        }
        .task(id: item.imageID) {
            guard let data = await coordinator.albumService.thumbnail(for: item),
                  let image = UIImage(data: data) else {
                return
            }
            thumbnail = image
        }
    }
}
