import Combine
import CoreBluetooth
import CoreLocation
import Foundation

enum GPSSyncState: Equatable {
    case off
    case disabled
    case permissionRequired
    case waitingForCamera
    case starting
    case syncing
    case pausedByCamera
    case pausedForTransfer

    var displayName: String {
        switch self {
        case .off:
            return "已关闭"
        case .disabled:
            return "自动同步已关闭"
        case .permissionRequired:
            return "需要始终定位权限"
        case .waitingForCamera:
            return "等待相机连接"
        case .starting:
            return "等待定位结果"
        case .syncing:
            return "正在同步"
        case .pausedByCamera:
            return "相机已暂停 GPS"
        case .pausedForTransfer:
            return "已让出连接（供 Wi-Fi 传图）"
        }
    }
}

@MainActor
final class GeoSyncCoordinator: ObservableObject {
    let cameraStore: CameraStore
    let eventLog: EventLogStore
    let locationService: OnDemandLocationService
    let bleManager: LumixBLEManager
    let notificationService: NotificationService
    let sessionManager: CameraSessionManager
    let controlService: CameraControlService
    let wifiManager: CameraWiFiManager
    let albumService: CameraAlbumService
    let importedStore: ImportedAssetStore
    let liveViewService: CameraLiveViewService

    @Published private(set) var pairedCamera: PairedCamera?
    @Published private(set) var syncEnabled: Bool
    @Published private(set) var powerMode: LocationPowerMode
    @Published private(set) var autoTimeSyncEnabled: Bool
    @Published private(set) var notificationsEnabled: Bool
    @Published private(set) var autoYieldOnWiFiEnabled: Bool

    @Published private(set) var bluetoothState: CBManagerState = .unknown
    @Published private(set) var connectionState: LumixBLEConnectionState = .idle
    @Published private(set) var gpsState: GPSSyncState = .off
    @Published private(set) var locationAuthorization: CLAuthorizationStatus = .notDetermined
    @Published private(set) var cameraGPSEnabled = false

    @Published private(set) var lastWrittenLocation: CachedLocation?
    @Published private(set) var lastWriteDate: Date?
    @Published private(set) var lastPacketHex = ""
    @Published private(set) var lastPacketSummary = ""

    @Published private(set) var pairingError: String?
    @Published private(set) var isPickerVisible = false
    @Published private(set) var isScanning = false
    @Published private(set) var discoveredCameras: [LumixDiscoveredCamera] = []
    @Published private(set) var lastError: String?
    @Published private(set) var yieldResumeDate: Date?
    @Published private(set) var isLiveViewOwningSession = false
    @Published private(set) var isWiFiRemoteControlReady = false
    @Published private(set) var isDisconnectingCameraWiFi = false

    private var hasStarted = false
    private var pendingWriteTask: Task<Void, Never>?
    private var fallbackStartTask: Task<Void, Never>?
    private var heartbeatTask: Task<Void, Never>?
    private var yieldResumeWorkItem: DispatchWorkItem?
    private var hasLoggedIdentityThisConnection = false
    private var latestPendingLocation: CachedLocation?
    private var lastWriteTimestamp = Date.distantPast
    private var lastRoutineGPSLogTimestamp = Date.distantPast
    private var hasLoggedLiveGPSThisConnection = false
    private let minimumWriteInterval: TimeInterval = 2
    private let routineGPSLogInterval: TimeInterval = 30
    private let gpsHeartbeatInitialDelay: TimeInterval = 5
    private let gpsHeartbeatInterval: TimeInterval = 25
    private let appGPSStopEchoWindow: TimeInterval = 5
    private var hasNotifiedThisConnection = false
    private var cameraRequestedGPSOff = false
    private var appInitiatedGPSStopDeadline: Date?
    private var isRemovingCamera = false
    private var disconnectWiFiTask: Task<Void, Never>?
    private var cancellables: Set<AnyCancellable> = []

    init() {
        cameraStore = CameraStore()
        eventLog = EventLogStore()
        locationService = OnDemandLocationService()
        bleManager = LumixBLEManager()
        notificationService = NotificationService()
        sessionManager = CameraSessionManager(
            bleManager: bleManager,
            eventLog: eventLog,
            clientUUID: cameraStore.clientUUID
        )
        controlService = CameraControlService(
            bleManager: bleManager,
            eventLog: eventLog
        )
        importedStore = ImportedAssetStore()
        wifiManager = CameraWiFiManager(
            sessionManager: sessionManager,
            eventLog: eventLog
        )
        albumService = CameraAlbumService(
            httpClient: wifiManager.httpClient,
            wifiManager: wifiManager,
            importedStore: importedStore,
            eventLog: eventLog
        )
        liveViewService = CameraLiveViewService(
            wifiManager: wifiManager,
            albumService: albumService,
            controlService: controlService,
            eventLog: eventLog
        )

        pairedCamera = cameraStore.camera
        syncEnabled = cameraStore.syncEnabled
        powerMode = cameraStore.powerMode
        autoTimeSyncEnabled = cameraStore.autoTimeSyncEnabled
        notificationsEnabled = cameraStore.notificationsEnabled
        autoYieldOnWiFiEnabled = cameraStore.autoYieldOnWiFiEnabled
        yieldResumeDate = cameraStore.yieldResumeDate
        locationAuthorization = locationService.authorizationStatus
        if cameraStore.camera == nil {
            gpsState = .off
        } else if !cameraStore.syncEnabled {
            gpsState = .disabled
        } else if cameraStore.yieldResumeDate != nil {
            gpsState = .pausedForTransfer
        } else if locationService.authorizationStatus != .authorizedAlways {
            gpsState = .permissionRequired
        } else {
            gpsState = .waitingForCamera
        }

        bleManager.delegate = self
        locationService.onLocationUpdate = { [weak self] location in
            self?.handleLocationUpdate(location)
        }
        locationService.onAuthorizationChange = { [weak self] status in
            self?.handleAuthorizationChange(status)
        }
        locationService.onError = { [weak self] error, isFatal in
            self?.handleLocationError(error, isFatal: isFatal)
        }
        locationService.isConnectionActive = { [weak self] in
            self?.bleManager.isConnected == true
        }
        // 低频同步监看会话归属给相册页，避免把高频帧或监看状态塞进全局 objectWillChange。
        liveViewService.onOwnershipChanged = { [weak self] owning in
            self?.isLiveViewOwningSession = owning
        }
        liveViewService.onRemoteControlAvailabilityChanged = { [weak self] ready in
            self?.isWiFiRemoteControlReady = ready
        }
        // Wi-Fi 监看活跃期间，DC-S9 忽略 BLE 快门指令；将遥控快门/Bulb/录像自动切到 HTTPS remote/camcmd。
        controlService.isWiFiRemoteControlActive = { [weak self] in
            self?.liveViewService.isActiveForRemoteCommands == true
        }
        controlService.wiFiRemoteCommandHandler = { [weak self] command in
            guard let self else {
                return false
            }
            return await self.liveViewService.sendRemoteCommand(command)
        }
        // Wi-Fi 断链时同步通知监看立即关停 UDP，避免在已死链路上盲等 HTTP stop-stream。
        wifiManager.onImmediateLinkDrop = { [weak self] in
            self?.liveViewService.handleImmediateLinkDrop()
        }
        // 严禁把 liveViewService.objectWillChange 加入 forwardChanges：
        // 监看状态由 LiveViewCard 局部观察，高频视频帧直写 CALayer，绝不触发全局重绘。
        forwardChanges(from: [
            sessionManager.objectWillChange,
            wifiManager.objectWillChange,
            controlService.objectWillChange,
            albumService.objectWillChange,
            importedStore.objectWillChange
        ])
    }

    private func forwardChanges(from publishers: [ObservableObjectPublisher]) {
        for publisher in publishers {
            publisher
                .receive(on: RunLoop.main)
                .sink { [weak self] _ in
                    self?.objectWillChange.send()
                }
                .store(in: &cancellables)
        }
    }

    func start(restoringBluetooth: Bool = false) {
        guard !hasStarted else {
            return
        }
        hasStarted = true

        eventLog.log(
            "应用启动；相机\(pairedCamera == nil ? "未绑定" : "已绑定")，自动同步\(syncEnabled ? "开启" : "关闭")。",
            category: "生命周期"
        )

        locationAuthorization = locationService.authorizationStatus
        if let yieldResumeDate, yieldResumeDate > Date() {
            scheduleYieldResumeTimer(until: yieldResumeDate)
        } else if yieldResumeDate != nil {
            cancelYieldTimer()
        }
        bleManager.start(
            targetPeripheralID: pairedCamera?.id,
            targetAddressToken: pairedCamera?.addressToken,
            clientUUID: cameraStore.clientUUID,
            shouldRestoreCentral: restoringBluetooth,
            isPaused: !syncEnabled,
            yieldUntil: yieldResumeDate
        )
    }

    func refreshLocationAuthorization() {
        if let yieldResumeDate, yieldResumeDate <= Date() {
            resumeFromYield()
        }
        locationAuthorization = locationService.authorizationStatus
        if locationAuthorization != .authorizedAlways,
           pairedCamera != nil,
           syncEnabled,
           !isYieldingConnection,
           gpsState == .waitingForCamera {
            gpsState = .permissionRequired
        }
    }

    func requestAlwaysLocation() {
        locationService.requestAlwaysAuthorization()
    }

    func startBluetoothScan() {
        pairingError = nil
        lastError = nil
        bleManager.startScanning()
    }

    func stopBluetoothScan() {
        bleManager.stopScanning()
    }

    func bindDiscoveredCamera(_ camera: LumixDiscoveredCamera) {
        cancelYieldTimer()
        let previousID = pairedCamera?.id
        cameraStore.bindCamera(
            id: camera.id,
            name: camera.name,
            addressToken: camera.addressToken,
            pairingMethod: .coreBluetooth
        )
        pairedCamera = cameraStore.camera
        pairingError = nil
        lastError = nil

        if previousID != camera.id {
            cameraGPSEnabled = false
            stopSyncing(state: idleGPSState)
        }

        bleManager.selectDiscoveredCamera(
            id: camera.id,
            clientUUID: cameraStore.clientUUID
        )
        eventLog.log(
            "已通过蓝牙绑定相机 \(camera.name)。",
            category: "配对"
        )

        if gpsState == .off {
            gpsState = idleGPSState
        }
    }

    func removeCamera() {
        guard let camera = pairedCamera else {
            return
        }

        clearBoundCamera()
        eventLog.log("已解除相机 \(camera.name) 绑定。", category: "配对")
    }

    func setSyncEnabled(_ enabled: Bool) {
        guard syncEnabled != enabled else {
            return
        }

        syncEnabled = enabled
        cameraStore.setSyncEnabled(enabled)
        eventLog.log(
            "自动同步已\(enabled ? "开启" : "关闭")。",
            category: "设置"
        )

        guard enabled else {
            cancelYieldTimer()
            cameraGPSEnabled = false
            stopSyncing(state: .disabled)
            bleManager.setPaused(true, reason: "自动同步已关闭")
            return
        }

        cancelYieldTimer()
        bleManager.setPaused(false, reason: "自动同步已开启")

        if cameraRequestedGPSOff {
            gpsState = .pausedByCamera
        } else if bleManager.isReady {
            startSyncing(reason: "用户开启自动同步")
        } else {
            gpsState = idleGPSState
        }
    }

    func pauseConnectionForTransfer(
        minutes: Int = 15,
        reason: String? = nil
    ) {
        guard pairedCamera != nil else {
            return
        }
        let duration = TimeInterval(max(1, minutes) * 60)
        cancelYieldTimer()
        let resumeAt = Date().addingTimeInterval(duration)
        yieldResumeDate = resumeAt
        cameraStore.setYieldResumeDate(resumeAt)
        cameraGPSEnabled = false
        stopSyncing(state: .pausedForTransfer)
        let yieldReason = reason ?? "让出给 Wi-Fi 传图 \(minutes) 分钟"
        bleManager.setYieldUntil(resumeAt, reason: yieldReason)
        scheduleYieldResumeTimer(until: resumeAt)
    }

    func resumeFromYield() {
        guard yieldResumeDate != nil || yieldResumeWorkItem != nil else {
            return
        }
        cancelYieldTimer()
        guard pairedCamera != nil else {
            return
        }
        guard syncEnabled else {
            gpsState = .disabled
            return
        }
        gpsState = idleGPSState
        bleManager.setYieldUntil(nil, reason: "让出时间结束或用户恢复")
    }

    // MARK: - App 内相机 Wi-Fi 工作流

    /// 连接相机 Wi-Fi（控制页实时监看与相册页共用同一建链流程）。
    func connectCameraWiFi() {
        connectCameraAlbum()
    }

    /// 连接相机相册（BLE 触发相机 Wi-Fi -> 入网 -> HTTPS 鉴权）。
    func connectCameraAlbum() {
        guard !isDisconnectingCameraWiFi else {
            return
        }
        guard pairedCamera != nil else {
            lastError = "尚未绑定相机。"
            return
        }
        if isYieldingConnection {
            // 用户主动使用相册时，立即结束自动让出并恢复蓝牙。
            resumeFromYield()
        }
        wifiManager.connect()
    }

    /// 断开相机 Wi-Fi 并自动恢复 BLE 定位同步（单飞异步收口：先停监看再拆 Wi-Fi）。
    func disconnectCameraAlbum() {
        guard !isDisconnectingCameraWiFi, disconnectWiFiTask == nil else {
            return
        }
        isDisconnectingCameraWiFi = true
        disconnectWiFiTask = Task { @MainActor [weak self] in
            guard let self else {
                return
            }
            defer {
                self.isDisconnectingCameraWiFi = false
                self.disconnectWiFiTask = nil
            }
            await self.liveViewService.stopForUserDisconnect()
            self.controlService.disarmIfNeeded()
            await self.wifiManager.disconnectAndWait()
            self.albumService.resetSession()
            if self.syncEnabled, self.bleManager.isReady {
                self.startSyncing(reason: "相册 Wi-Fi 已断开，恢复定位同步")
            }
        }
    }

    private func scheduleYieldResumeTimer(until resumeAt: Date) {
        yieldResumeWorkItem?.cancel()
        let remaining = max(0, resumeAt.timeIntervalSinceNow)
        let workItem = DispatchWorkItem { [weak self] in
            self?.resumeFromYield()
        }
        yieldResumeWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + remaining, execute: workItem)
    }

    private func cancelYieldTimer() {
        yieldResumeWorkItem?.cancel()
        yieldResumeWorkItem = nil
        yieldResumeDate = nil
        cameraStore.setYieldResumeDate(nil)
    }

    func setPowerMode(_ mode: LocationPowerMode) {
        guard powerMode != mode else {
            return
        }
        powerMode = mode
        cameraStore.setPowerMode(mode)
        locationService.apply(powerMode: mode)
        eventLog.log("定位档位切换为\(mode.displayName)。", category: "设置")
    }

    func setAutoTimeSyncEnabled(_ enabled: Bool) {
        guard autoTimeSyncEnabled != enabled else {
            return
        }
        autoTimeSyncEnabled = enabled
        cameraStore.setAutoTimeSyncEnabled(enabled)
        eventLog.log(
            "相机自动对时已\(enabled ? "开启" : "关闭")。",
            category: "设置"
        )
        if enabled {
            sendCameraTimeIfEnabled()
        }
    }

    func setNotificationsEnabled(_ enabled: Bool) {
        guard notificationsEnabled != enabled else {
            return
        }

        guard enabled else {
            notificationsEnabled = false
            cameraStore.setNotificationsEnabled(false)
            return
        }

        notificationService.requestAuthorization { [weak self] granted in
            guard let self else {
                return
            }
            self.notificationsEnabled = granted
            self.cameraStore.setNotificationsEnabled(granted)
            if !granted {
                self.lastError = "通知权限未授予，无法发送同步提示。"
            }
        }
    }

    func setAutoYieldOnWiFiEnabled(_ enabled: Bool) {
        guard autoYieldOnWiFiEnabled != enabled else {
            return
        }
        autoYieldOnWiFiEnabled = enabled
        cameraStore.setAutoYieldOnWiFiEnabled(enabled)
        eventLog.log(
            "相机开启 Wi-Fi 时自动让出已\(enabled ? "开启" : "关闭")。",
            category: "设置"
        )
    }

    func reconnectNow() {
        guard pairedCamera != nil else {
            startBluetoothScan()
            return
        }
        if isYieldingConnection {
            resumeFromYield()
            return
        }
        if !syncEnabled {
            setSyncEnabled(true)
            return
        }
        bleManager.reconnectNow()
    }

    /// 用户手动关闭错误横幅：一次性瞬时错误不应长期占据首屏。
    func clearLastError() {
        lastError = nil
    }

    func resendLatestLocation() {
        guard bleManager.isReady else {
            lastError = "相机尚未连接完成，暂时无法补发坐标。"
            return
        }
        guard syncEnabled else {
            lastError = "自动同步已关闭。"
            return
        }

        if let cached = bestCachedLocation() {
            let refreshed = CachedLocation(
                latitude: cached.latitude,
                longitude: cached.longitude,
                altitude: cached.altitude,
                horizontalAccuracy: cached.horizontalAccuracy,
                timestamp: Date()
            )
            transmit(
                refreshed,
                reason: "手动补发",
                markSyncing: isActivelySyncing
            )
        } else {
            requestOneShotAndSend(reason: "手动定位补发")
        }
    }

    func sendCameraTimeNow() {
        guard bleManager.isReady else {
            lastError = "相机尚未连接完成，无法写入时间。"
            return
        }

        do {
            let packet = LumixTimePacket(date: Date(), timeZone: .current)
            try bleManager.writeCameraTime(packet.encoded)
            eventLog.log(
                "已提交相机时间：\(packet.encoded.lumixHexString)",
                category: "对时"
            )
        } catch {
            lastError = error.localizedDescription
            eventLog.log(
                "写入相机时间失败：\(error.localizedDescription)",
                level: .error,
                category: "对时"
            )
        }
    }

    var isPaired: Bool {
        pairedCamera != nil
    }

    var isYieldingConnection: Bool {
        yieldResumeDate != nil
    }

    var yieldResumeTimeText: String {
        guard let yieldResumeDate else {
            return ""
        }
        return yieldResumeDate.formatted(date: .omitted, time: .shortened)
    }

    var cameraStatusText: String {
        pairedCamera?.name ?? "尚未绑定"
    }

    var cameraModelText: String? {
        guard let camera = pairedCamera else {
            return nil
        }
        return [camera.model, camera.firmwareVersion]
            .compactMap { $0 }
            .filter { !$0.isEmpty }
            .joined(separator: " · ")
            .nilIfEmpty
    }

    var bluetoothStateText: String {
        switch bluetoothState {
        case .poweredOn:
            return "已开启"
        case .poweredOff:
            return "已关闭"
        case .unauthorized:
            return "未授权"
        case .unsupported:
            return "不支持"
        case .resetting:
            return "正在重置"
        case .unknown:
            return "未知"
        @unknown default:
            return "未知"
        }
    }

    var connectionStateText: String {
        connectionState.displayName
    }

    var gpsStateText: String {
        gpsState.displayName
    }

    var locationPermissionText: String {
        switch locationAuthorization {
        case .authorizedAlways:
            return "始终允许"
        case .authorizedWhenInUse:
            return "使用期间"
        case .denied:
            return "已拒绝"
        case .restricted:
            return "受限制"
        case .notDetermined:
            return "未请求"
        @unknown default:
            return "未知"
        }
    }

    var lastWriteText: String {
        guard let lastWriteDate else {
            return "尚未写入"
        }
        return lastWriteDate.formatted(date: .omitted, time: .standard)
    }

    var lastCoordinateText: String {
        guard let lastWrittenLocation else {
            return "尚无坐标"
        }
        return String(
            format: "%.6f, %.6f · ±%.0f m",
            lastWrittenLocation.latitude,
            lastWrittenLocation.longitude,
            lastWrittenLocation.horizontalAccuracy
        )
    }

    var isActivelySyncing: Bool {
        (gpsState == .starting || gpsState == .syncing) &&
            syncEnabled &&
            cameraGPSEnabled &&
            bleManager.isReady &&
            bleManager.isConnected
    }

    private func bindAccessory(_ accessory: AccessorySetupAccessory) {
        stopBluetoothScan()
        let previousID = pairedCamera?.id
        cameraStore.bindCamera(
            id: accessory.id,
            name: accessory.displayName,
            pairingMethod: .accessorySetupKit
        )
        pairedCamera = cameraStore.camera
        pairingError = nil

        if previousID != accessory.id {
            cameraGPSEnabled = false
            stopSyncing(state: idleGPSState)
            bleManager.updateTarget(
                peripheralID: accessory.id,
                clientUUID: cameraStore.clientUUID
            )
            eventLog.log(
                "已绑定相机 \(accessory.displayName)。",
                category: "配对"
            )
        } else {
            bleManager.updateTarget(
                peripheralID: accessory.id,
                clientUUID: cameraStore.clientUUID
            )
        }

        if gpsState == .off {
            gpsState = idleGPSState
        }
    }

    private func handleAccessoriesChanged(_ accessories: [AccessorySetupAccessory]) {
        if let current = pairedCamera {
            guard current.pairingMethod == .accessorySetupKit else {
                return
            }
            if let match = accessories.first(where: { $0.id == current.id }) {
                cameraStore.bindCamera(
                    id: match.id,
                    name: match.displayName,
                    pairingMethod: .accessorySetupKit
                )
                pairedCamera = cameraStore.camera
            } else {
                clearBoundCamera()
                eventLog.log(
                    "系统配件库中已无已绑定相机，停止自动重连。",
                    level: .warning,
                    category: "配对"
                )
            }
            return
        }

        guard !isRemovingCamera,
              let firstAuthorized = accessories.first(where: { $0.isAuthorized }) else {
            return
        }
        bindAccessory(firstAuthorized)
    }

    private func handleAccessoryRemoved(_ identifier: UUID?) {
        isRemovingCamera = false
        guard let current = pairedCamera else {
            return
        }
        if let identifier {
            guard current.id == identifier else {
                return
            }
        } else if current.pairingMethod != .accessorySetupKit {
            return
        }
        clearBoundCamera()
        eventLog.log("系统配件已移除。", category: "配对")
    }

    private func clearBoundCamera() {
        cancelYieldTimer()
        clearAppInitiatedGPSStopEcho()
        cameraRequestedGPSOff = false
        cameraGPSEnabled = false
        stopSyncing(state: .off)
        bleManager.clearTarget()
        cameraStore.clearCamera()
        pairedCamera = nil
        lastWrittenLocation = nil
        lastWriteDate = nil
        lastPacketHex = ""
        lastPacketSummary = ""
        lastRoutineGPSLogTimestamp = .distantPast
        gpsState = .off
    }

    private func handlePairingError(_ message: String) {
        pairingError = message
        eventLog.log(message, level: .warning, category: "配对")
    }

    private var idleGPSState: GPSSyncState {
        if pairedCamera == nil {
            return .off
        }
        if !syncEnabled {
            return .disabled
        }
        if isYieldingConnection {
            return .pausedForTransfer
        }
        if locationAuthorization != .authorizedAlways {
            return .permissionRequired
        }
        return .waitingForCamera
    }

    private func startSyncing(
        reason: String,
        sendStartCommand: Bool = true
    ) {
        guard pairedCamera != nil else {
            gpsState = .off
            return
        }
        guard !cameraRequestedGPSOff else {
            cameraGPSEnabled = false
            gpsState = .pausedByCamera
            return
        }
        guard syncEnabled else {
            sendGPSStopCommandFromApp()
            cameraGPSEnabled = false
            gpsState = .disabled
            return
        }
        guard bleManager.isReady, bleManager.isConnected else {
            gpsState = .waitingForCamera
            return
        }
        guard locationAuthorization == .authorizedAlways else {
            gpsState = .permissionRequired
            return
        }

        let enteringSync = gpsState != .starting && gpsState != .syncing

        guard locationService.start(powerMode: powerMode) else {
            cameraGPSEnabled = false
            lastError = locationService.lastError ?? "无法启动定位。"
            gpsState = .permissionRequired
            return
        }

        cameraGPSEnabled = true
        if sendStartCommand {
            bleManager.sendGPSStartCommand()
        }

        if enteringSync {
            lastWriteTimestamp = .distantPast
            hasLoggedLiveGPSThisConnection = false
            pendingWriteTask?.cancel()
            pendingWriteTask = nil
            latestPendingLocation = nil
            gpsState = .starting
            eventLog.log("开始定位：\(reason)。", category: "GPS")
            sendCachedLocationIfAvailable()
            startGPSHeartbeat()
        }
    }

    private func stopSyncing(state: GPSSyncState) {
        fallbackStartTask?.cancel()
        fallbackStartTask = nil
        heartbeatTask?.cancel()
        heartbeatTask = nil
        pendingWriteTask?.cancel()
        pendingWriteTask = nil
        latestPendingLocation = nil
        locationService.stop()
        gpsState = state
    }

    private func startGPSHeartbeat() {
        heartbeatTask?.cancel()
        heartbeatTask = Task { @MainActor [weak self] in
            guard let self else {
                return
            }
            try? await Task.sleep(
                nanoseconds: UInt64(gpsHeartbeatInitialDelay * 1_000_000_000)
            )
            while !Task.isCancelled {
                guard isActivelySyncing else {
                    break
                }
                if let cached = bestCachedLocation() {
                    let refreshed = CachedLocation(
                        latitude: cached.latitude,
                        longitude: cached.longitude,
                        altitude: cached.altitude,
                        horizontalAccuracy: cached.horizontalAccuracy,
                        timestamp: Date()
                    )
                    transmit(refreshed, reason: "周期保活", markSyncing: true)
                }
                try? await Task.sleep(
                    nanoseconds: UInt64(gpsHeartbeatInterval * 1_000_000_000)
                )
            }
        }
    }

    private func sendCachedLocationIfAvailable() {
        guard let cached = bestCachedLocation() else {
            return
        }
        transmit(cached, reason: "缓存坐标", markSyncing: false)
    }

    private func bestCachedLocation() -> CachedLocation? {
        let liveCache = locationService
            .freshestLocation(maxAge: 300, maxAccuracy: 100)
            .map(CachedLocation.init(location:))
        let storedCache = cameraStore.usableCachedLocation(
            maxAge: 300,
            maxAccuracy: 100
        )

        switch (liveCache, storedCache) {
        case let (live?, stored?):
            return live.timestamp >= stored.timestamp ? live : stored
        case let (live?, nil):
            return live
        case let (nil, stored?):
            return stored
        case (nil, nil):
            return nil
        }
    }

    private func handleLocationUpdate(_ location: CLLocation) {
        guard gpsState == .starting || gpsState == .syncing else {
            return
        }
        guard bleManager.isReady, bleManager.isConnected else {
            cameraGPSEnabled = false
            stopSyncing(state: .waitingForCamera)
            return
        }

        let cached = CachedLocation(location: location)
        guard cached.isUsable(maxAge: 300, maxAccuracy: 100) else {
            return
        }
        scheduleWrite(cached, force: gpsState == .starting)
    }

    private func scheduleWrite(_ location: CachedLocation, force: Bool) {
        guard isActivelySyncing else {
            return
        }

        let elapsed = Date().timeIntervalSince(lastWriteTimestamp)
        if force || elapsed >= minimumWriteInterval {
            pendingWriteTask?.cancel()
            pendingWriteTask = nil
            latestPendingLocation = nil
            transmit(location, reason: "定位更新", markSyncing: true)
            return
        }

        latestPendingLocation = location
        pendingWriteTask?.cancel()

        let delay = minimumWriteInterval - elapsed
        pendingWriteTask = Task { @MainActor [weak self] in
            try? await Task.sleep(
                nanoseconds: UInt64(max(delay, 0) * 1_000_000_000)
            )
            guard !Task.isCancelled, let self else {
                return
            }
            pendingWriteTask = nil
            guard isActivelySyncing, let latest = latestPendingLocation else {
                return
            }
            latestPendingLocation = nil
            transmit(latest, reason: "节流补写", markSyncing: true)
        }
    }

    private func transmit(
        _ location: CachedLocation,
        reason: String,
        markSyncing: Bool
    ) {
        guard bleManager.isReady else {
            return
        }

        let packet = LumixGPSPacket(
            date: location.timestamp,
            latitude: location.latitude,
            longitude: location.longitude,
            altitude: location.altitude
        )

        let packetHex = packet.encoded.lumixHexString
        let isRoutineUpdate =
            reason == "定位更新" || reason == "节流补写" || reason == "周期保活"
        let isFirstLiveWrite = reason == "定位更新" && !hasLoggedLiveGPSThisConnection
        let shouldLogNow =
            !isRoutineUpdate ||
            isFirstLiveWrite ||
            Date().timeIntervalSince(lastRoutineGPSLogTimestamp) >= routineGPSLogInterval

        do {
            try bleManager.writeGPS(packet.encoded) { [weak self] result in
                guard let self else {
                    return
                }
                switch result {
                case .success(let writeType):
                    if shouldLogNow {
                        let mode = writeType == .withResponse ? "WithResp" : "NoResp"
                        self.eventLog.log(
                            "\(reason)[\(mode)]：\(packetHex)",
                            level: .debug,
                            category: "GPS"
                        )
                    }
                case .failure(let error):
                    self.eventLog.log(
                        "GPS 写入被相机拒绝：\(error.localizedDescription)",
                        level: .error,
                        category: "GPS"
                    )
                }
            }
        } catch {
            lastError = error.localizedDescription
            eventLog.log(
                "写入 GPS 失败：\(error.localizedDescription)",
                level: .error,
                category: "GPS"
            )
            return
        }

        cameraStore.saveCachedLocation(location)
        lastWrittenLocation = location
        lastWriteDate = Date()
        lastWriteTimestamp = lastWriteDate ?? Date()
        lastPacketHex = packetHex
        lastPacketSummary = String(
            format: "Epoch %d · %.6f, %.6f · %.0f m · 0x41",
            Int(packet.gpsEpochSeconds),
            location.latitude,
            location.longitude,
            location.altitude
        )
        if markSyncing {
            gpsState = .syncing
        }
        if isFirstLiveWrite {
            hasLoggedLiveGPSThisConnection = true
        }
        lastError = nil

        if shouldLogNow {
            lastRoutineGPSLogTimestamp = Date()
            eventLog.log(
                "\(reason)：\(lastPacketSummary)",
                level: .debug,
                category: "GPS"
            )
        }

        if notificationsEnabled, !hasNotifiedThisConnection {
            hasNotifiedThisConnection = true
            notificationService.notifySyncEstablished(
                cameraName: pairedCamera?.name ?? "LUMIX 相机"
            )
        }
    }

    private func requestOneShotAndSend(reason: String) {
        locationService.requestOneShotLocation { [weak self] result in
            Task { @MainActor [weak self] in
                guard let self else {
                    return
                }
                switch result {
                case .success(let location):
                    let cached = CachedLocation(location: location)
                    guard cached.isUsable(maxAge: 60, maxAccuracy: 100) else {
                        lastError = "当前定位精度不足，未写入相机。"
                        return
                    }
                    cameraStore.saveCachedLocation(cached)
                    transmit(
                        cached,
                        reason: reason,
                        markSyncing: isActivelySyncing
                    )

                case .failure(let error):
                    lastError = error.localizedDescription
                    eventLog.log(
                        "单次定位失败：\(error.localizedDescription)",
                        level: .warning,
                        category: "GPS"
                    )
                }
            }
        }
    }

    private func sendCameraTimeIfEnabled() {
        guard autoTimeSyncEnabled, bleManager.isReady else {
            return
        }
        sendCameraTimeNow()
    }

    private func sendGPSStopCommandFromApp() {
        guard bleManager.isReady else {
            return
        }
        appInitiatedGPSStopDeadline = Date().addingTimeInterval(
            appGPSStopEchoWindow
        )
        bleManager.sendGPSStopCommand()
    }

    private func consumeAppInitiatedGPSStopEcho() -> Bool {
        guard let deadline = appInitiatedGPSStopDeadline else {
            return false
        }
        appInitiatedGPSStopDeadline = nil
        return Date() <= deadline
    }

    private func clearAppInitiatedGPSStopEcho() {
        appInitiatedGPSStopDeadline = nil
    }

    private func handleGPSAction(_ action: LumixGPSAction) {
        switch action {
        case .start:
            cancelFallbackStart()
            clearAppInitiatedGPSStopEcho()
            cameraRequestedGPSOff = false
            cameraGPSEnabled = true
            eventLog.log("相机请求开启 GPS。", category: "GPS")
            startSyncing(reason: "相机请求开启", sendStartCommand: false)

        case .stop:
            cancelFallbackStart()
            if consumeAppInitiatedGPSStopEcho() {
                eventLog.log(
                    "已忽略 App 主动关闭 GPS 的相机回执。",
                    category: "GPS"
                )
                if !syncEnabled {
                    cameraGPSEnabled = false
                    stopSyncing(state: .disabled)
                }
                return
            }
            cameraRequestedGPSOff = true
            cameraGPSEnabled = false
            eventLog.log("相机请求关闭 GPS。", category: "GPS")
            stopSyncing(state: syncEnabled ? .pausedByCamera : .disabled)

        case .refresh:
            cancelFallbackStart()
            clearAppInitiatedGPSStopEcho()
            cameraRequestedGPSOff = false
            cameraGPSEnabled = true
            eventLog.log("相机请求刷新坐标。", category: "GPS")
            if isActivelySyncing {
                if let cached = bestCachedLocation() {
                    transmit(cached, reason: "相机请求刷新", markSyncing: true)
                } else {
                    requestOneShotAndSend(reason: "相机请求刷新")
                }
            } else {
                startSyncing(reason: "相机请求刷新")
            }
        }
    }

    private func handleAuthorizationChange(_ status: CLAuthorizationStatus) {
        locationAuthorization = status
        eventLog.log("定位权限变更为 \(locationPermissionText)。", category: "权限")

        guard status == .authorizedAlways else {
            if gpsState == .starting || gpsState == .syncing {
                cameraGPSEnabled = false
                stopSyncing(state: .permissionRequired)
            } else if pairedCamera != nil, syncEnabled {
                gpsState = .permissionRequired
            }
            return
        }

        if syncEnabled, !cameraRequestedGPSOff, bleManager.isReady {
            startSyncing(reason: "始终定位权限已就绪")
        } else if pairedCamera != nil, !cameraRequestedGPSOff {
            gpsState = idleGPSState
        }
    }

    private func handleLocationError(_ error: Error, isFatal: Bool) {
        lastError = error.localizedDescription
        eventLog.log(
            "定位错误：\(error.localizedDescription)",
            level: .warning,
            category: "GPS"
        )
        if isFatal, gpsState == .starting || gpsState == .syncing {
            cameraGPSEnabled = false
            stopSyncing(state: .permissionRequired)
        }
    }
}

extension GeoSyncCoordinator: LumixBLEManagerDelegate {
    func bleManager(
        _ manager: LumixBLEManager,
        didChangeBluetoothState state: CBManagerState
    ) {
        bluetoothState = state
        eventLog.log("蓝牙状态：\(bluetoothStateText)。", category: "BLE")
    }

    func bleManager(_ manager: LumixBLEManager, didChangeScanning isScanning: Bool) {
        self.isScanning = isScanning
    }

    func bleManager(
        _ manager: LumixBLEManager,
        didUpdateDiscoveredCameras cameras: [LumixDiscoveredCamera]
    ) {
        discoveredCameras = cameras
    }

    func bleManager(
        _ manager: LumixBLEManager,
        didResolvePeripheralID id: UUID,
        addressToken: String?
    ) {
        cameraStore.updatePeripheralID(id, addressToken: addressToken)
        pairedCamera = cameraStore.camera
    }

    func bleManager(
        _ manager: LumixBLEManager,
        didChangeConnectionState state: LumixBLEConnectionState
    ) {
        connectionState = state
        eventLog.log("连接状态：\(state.displayName)。", category: "BLE")

        switch state {
        case .ready:
            // BLE 短暂抖动时 CameraSessionManager 会清空 wifiWorkflowState；
            // 若 App 内相机 Wi-Fi 仍存活，蓝牙恢复后必须重新上锁，防止后续 AP_STATE=0x01 误触发自动让出。
            if wifiManager.isReady {
                sessionManager.markInAppWiFiConnected(reason: "蓝牙重连恢复，续锁已就绪的相机 Wi-Fi")
            }

        case .discoveringServices, .discoveringCharacteristics, .handshaking:
            cancelFallbackStart()
            clearAppInitiatedGPSStopEcho()
            cameraRequestedGPSOff = false
            if gpsState == .starting ||
                gpsState == .syncing ||
                gpsState == .pausedByCamera {
                cameraGPSEnabled = false
                stopSyncing(state: idleGPSState)
            }

        case .idle, .paused, .bluetoothUnavailable:
            cancelFallbackStart()
            clearAppInitiatedGPSStopEcho()
            cameraRequestedGPSOff = false
            cameraGPSEnabled = false
            hasLoggedIdentityThisConnection = false
            stopSyncing(state: idleGPSState)

        case .waitingForCamera,
             .connecting:
            cancelFallbackStart()
            clearAppInitiatedGPSStopEcho()
            hasLoggedIdentityThisConnection = false
            if gpsState == .starting ||
                gpsState == .syncing ||
                gpsState == .pausedByCamera ||
                locationService.isUpdating {
                cameraGPSEnabled = false
                stopSyncing(state: idleGPSState)
            }
        }
    }

    func bleManagerDidEndYield(_ manager: LumixBLEManager) {
        cancelYieldTimer()
        if pairedCamera != nil, syncEnabled, gpsState == .pausedForTransfer {
            gpsState = idleGPSState
        }
    }

    func bleManagerDidCompleteHandshake(_ manager: LumixBLEManager) {
        hasNotifiedThisConnection = false
        hasLoggedIdentityThisConnection = false
        lastError = nil
        eventLog.log("相机握手完成。", category: "BLE")
        sendCameraTimeIfEnabled()

        guard syncEnabled else {
            sendGPSStopCommandFromApp()
            cameraGPSEnabled = false
            gpsState = .disabled
            return
        }

        if cameraRequestedGPSOff {
            cameraGPSEnabled = false
            gpsState = .pausedByCamera
            eventLog.log("相机已声明 GPS 关闭，等待相机再次请求。", category: "GPS")
        } else {
            scheduleFallbackStart()
        }
    }

    func bleManager(
        _ manager: LumixBLEManager,
        didUpdateIdentity identity: LumixCameraIdentity
    ) {
        cameraStore.updateCameraIdentity(
            model: identity.model,
            serialNumber: identity.serialNumber,
            firmwareVersion: identity.firmwareVersion
        )
        pairedCamera = cameraStore.camera
        if !hasLoggedIdentityThisConnection,
           let model = identity.model,
           let fw = identity.firmwareVersion,
           let serial = identity.serialNumber {
            hasLoggedIdentityThisConnection = true
            eventLog.log(
                "相机信息：\(model) · FW \(fw) · SN \(serial)",
                level: .debug,
                category: "BLE"
            )
        }
    }

    func bleManager(
        _ manager: LumixBLEManager,
        didReceiveGPSAction action: LumixGPSAction
    ) {
        handleGPSAction(action)
    }

    func bleManager(
        _ manager: LumixBLEManager,
        didReceiveAPState state: UInt8
    ) {
        // DC-S9 FW 2.01 实测：相机手动开启 Wi-Fi 进入连接/待配对时推送 AP_STATE = 0x01；
        // 若继续占用 BLE，其他设备通过 Wi-Fi 配对（req_acc_e）会收到 err_others_requesting。
        //
        // 但 LUMIX Lab 使用 App 内部 Wi-Fi 连接相机时 BLE 保持连接不主动断开，
        // 因此 App 内相册工作流期间必须抑制自动让出，避免「自己建链」与「自动让出」自相残杀。
        let inAppSessionOrGrace = wifiManager.isReady || sessionManager.isWithinPostWiFiTeardownGrace
        guard WiFiWorkflowState.shouldAutoYield(
            wifiWorkflow: sessionManager.wifiWorkflowState,
            apState: state,
            autoYieldEnabled: autoYieldOnWiFiEnabled,
            syncEnabled: syncEnabled,
            isAlreadyYielding: isYieldingConnection,
            isInAppSessionAlive: inAppSessionOrGrace
        ) else {
            if sessionManager.wifiWorkflowState.suppressesAutoYield || wifiManager.isReady {
                eventLog.log(
                    "App 内 Wi-Fi 会话进行中（工作流：\(sessionManager.wifiWorkflowState.displayName)，"
                        + "Wi-Fi：\(wifiManager.state.displayName)），"
                        + "保持蓝牙连接，忽略 AP_STATE=\(String(format: "0x%02X", state)) 自动让出。",
                    category: "BLE"
                )
            } else if sessionManager.isWithinPostWiFiTeardownGrace {
                eventLog.log(
                    "相机 Wi-Fi 刚断开处于 AP 关闭过渡宽限期，保持蓝牙连接，忽略尾包 AP_STATE=\(String(format: "0x%02X", state))。",
                    category: "BLE"
                )
            } else {
                eventLog.log(
                    "收到 AP_STATE=\(String(format: "0x%02X", state))，"
                        + "当前无需自动让出（自动让出=\(autoYieldOnWiFiEnabled ? "开" : "关")，"
                        + "同步=\(syncEnabled ? "开" : "关")，已在让出=\(isYieldingConnection ? "是" : "否")）。",
                    level: .debug,
                    category: "BLE"
                )
            }
            return
        }
        eventLog.log(
            "检测到相机已开启 Wi-Fi（AP_STATE=0x01），自动让出蓝牙连接 15 分钟。",
            category: "BLE"
        )
        pauseConnectionForTransfer(
            minutes: 15,
            reason: "检测到相机开启 Wi-Fi，自动让出 15 分钟"
        )
    }

    func bleManager(
        _ manager: LumixBLEManager,
        didFailWithError error: Error
    ) {
        lastError = error.localizedDescription
        eventLog.log(
            error.localizedDescription,
            level: .error,
            category: "BLE"
        )
    }

    func bleManager(_ manager: LumixBLEManager, didLog message: String) {
        eventLog.log(message, level: .debug, category: "BLE")
    }

    private func scheduleFallbackStart() {
        cancelFallbackStart()
        fallbackStartTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            guard !Task.isCancelled, let self else {
                return
            }
            fallbackStartTask = nil
            guard bleManager.isReady,
                  syncEnabled,
                  !cameraRequestedGPSOff,
                  gpsState != .syncing,
                  gpsState != .starting else {
                return
            }
            startSyncing(reason: "相机未主动通知，发送开启命令")
        }
    }

    private func cancelFallbackStart() {
        fallbackStartTask?.cancel()
        fallbackStartTask = nil
    }
}

private extension String {
    var nilIfEmpty: String? {
        isEmpty ? nil : self
    }
}
