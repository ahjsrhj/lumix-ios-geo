import Combine
import CoreBluetooth
import Foundation

/// 共享相机会话层：集中承载 BLE 会话态、Wi-Fi 工作流锁与相机遥测，供定位 / 控制 / 相册三页共用。
@MainActor
final class CameraSessionManager: ObservableObject {
    let bleManager: LumixBLEManager
    let eventLog: EventLogStore
    /// 持久化的客户端 UUID（`/auth` 鉴权复用）。
    let clientUUID: UUID

    @Published private(set) var wifiWorkflowState: WiFiWorkflowState = .idle
    @Published private(set) var apState: UInt8?
    @Published private(set) var wifiCredentials: LumixWiFiCredentials?
    @Published private(set) var lastCameraOperateNotification: Data?

    /// 主动断开相机 Wi-Fi（`wifioff`）后的 AP 关机过渡宽限截止时间。
    ///
    /// DC-S9 真机实测：发完 `wifioff` 后约 330ms，相机关热点过程会依次推送 `AP_STATE 03 → 01 → 00`；
    /// 若 `endInAppWiFiWorkflow` 立刻恢复自动让出，会把关机尾包 `AP_STATE=0x01` 误判为“相机主动开热点”，
    /// 导致刚断开 Wi-Fi 就把蓝牙踢进 15 分钟自动让出。
    private var postWiFiTeardownGraceUntil: Date?
    private let postWiFiTeardownGraceInterval: TimeInterval = 10

    var isWithinPostWiFiTeardownGrace: Bool {
        guard let until = postWiFiTeardownGraceUntil else {
            return false
        }
        return Date() < until
    }

    var isReady: Bool { bleManager.isReady }
    var isConnected: Bool { bleManager.isConnected }
    var connectionState: LumixBLEConnectionState { bleManager.connectionState }

    var lensIdentity: LumixLensIdentity { bleManager.lensIdentity }
    var sdCardSlots: [LumixSDCardSlot] { bleManager.sdCardSlots }
    var wifiFrequencyBand: LumixWiFiFrequencyBand? { bleManager.wifiFrequencyBand }
    var cameraDestination: String? { bleManager.cameraDestination }

    private var cancellables: Set<AnyCancellable> = []

    init(bleManager: LumixBLEManager, eventLog: EventLogStore, clientUUID: UUID) {
        self.bleManager = bleManager
        self.eventLog = eventLog
        self.clientUUID = clientUUID

        bleManager.addEventObserver(self)

        // 透传 BLE 层的遥测变更，保证控制页 / 相册页通过会话层即可刷新。
        bleManager.objectWillChange
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.objectWillChange.send()
            }
            .store(in: &cancellables)
    }

    // MARK: - Wi-Fi 工作流锁

    func beginInAppWiFiWorkflow(reason: String) {
        postWiFiTeardownGraceUntil = nil
        guard wifiWorkflowState != .connectingInApp else {
            return
        }
        wifiWorkflowState = .connectingInApp
        eventLog.log(
            "已开启 App 内 Wi-Fi 工作流（\(reason)），暂停相机 Wi-Fi 自动让出。",
            category: "会话"
        )
    }

    func markInAppWiFiConnected(reason: String) {
        postWiFiTeardownGraceUntil = nil
        guard wifiWorkflowState != .connectedInApp else {
            return
        }
        wifiWorkflowState = .connectedInApp
        eventLog.log("相机 Wi-Fi 已就绪（\(reason)）。", category: "会话")
    }

    func endInAppWiFiWorkflow(reason: String, startGraceWindow: Bool = true) {
        guard wifiWorkflowState != .idle else {
            return
        }
        wifiWorkflowState = .idle
        if startGraceWindow {
            postWiFiTeardownGraceUntil = Date().addingTimeInterval(postWiFiTeardownGraceInterval)
        } else {
            postWiFiTeardownGraceUntil = nil
        }
        eventLog.log(
            "已结束 App 内 Wi-Fi 工作流（\(reason)），\(startGraceWindow ? "10 秒 AP 关闭宽限后" : "")恢复相机 Wi-Fi 自动让出策略。",
            category: "会话"
        )
    }

    // MARK: - 凭证读取

    func refreshWiFiCredentials(
        completion: @escaping (Result<LumixWiFiCredentials, Error>) -> Void
    ) {
        bleManager.readWiFiCredentials { [weak self] result in
            switch result {
            case .success(let credentials):
                self?.wifiCredentials = credentials
                completion(.success(credentials))
            case .failure(let error):
                completion(.failure(error))
            }
        }
    }

    func refreshControlTelemetry() {
        bleManager.refreshControlTelemetry()
    }

    func refreshSDCardSlots() {
        bleManager.refreshSDCardSlots()
    }

    func setWiFiFrequencyBand(
        _ band: LumixWiFiFrequencyBand,
        completion: ((Result<Void, Error>) -> Void)? = nil
    ) {
        bleManager.setWiFiFrequencyBand(band) { [weak self] result in
            switch result {
            case .success:
                self?.eventLog.log(
                    "已将相机 Wi-Fi 频段切换为 \(band.displayName)。",
                    category: "控制"
                )
                completion?(.success(()))
            case .failure(let error):
                self?.eventLog.log(
                    "切换 Wi-Fi 频段失败：\(error.localizedDescription)",
                    level: .error,
                    category: "控制"
                )
                completion?(.failure(error))
            }
        }
    }
}

extension CameraSessionManager: LumixBLEEventObserver {
    func bleManager(
        _ manager: LumixBLEManager,
        didChangeConnectionState state: LumixBLEConnectionState
    ) {
        switch state {
        case .idle, .paused, .bluetoothUnavailable, .waitingForCamera, .connecting:
            apState = nil
            wifiCredentials = nil
            if wifiWorkflowState != .idle {
                endInAppWiFiWorkflow(reason: "蓝牙连接已中断", startGraceWindow: false)
            }
        default:
            break
        }
    }

    func bleManager(_ manager: LumixBLEManager, didReceiveAPState state: UInt8) {
        apState = state
        if state == 0x00 {
            // 相机确认 Wi-Fi AP 已完全关闭，可提前结束关机过渡宽限期。
            postWiFiTeardownGraceUntil = nil
        }
    }

    func bleManager(
        _ manager: LumixBLEManager,
        didReceiveCameraOperateNotification data: Data
    ) {
        lastCameraOperateNotification = data
    }
}
