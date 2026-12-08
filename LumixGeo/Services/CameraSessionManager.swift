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
        guard wifiWorkflowState != .connectedInApp else {
            return
        }
        wifiWorkflowState = .connectedInApp
        eventLog.log("相机 Wi-Fi 已就绪（\(reason)）。", category: "会话")
    }

    func endInAppWiFiWorkflow(reason: String) {
        guard wifiWorkflowState != .idle else {
            return
        }
        wifiWorkflowState = .idle
        eventLog.log(
            "已结束 App 内 Wi-Fi 工作流（\(reason)），恢复相机 Wi-Fi 自动让出策略。",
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
                endInAppWiFiWorkflow(reason: "蓝牙连接已中断")
            }
        default:
            break
        }
    }

    func bleManager(_ manager: LumixBLEManager, didReceiveAPState state: UInt8) {
        apState = state
    }

    func bleManager(
        _ manager: LumixBLEManager,
        didReceiveCameraOperateNotification data: Data
    ) {
        lastCameraOperateNotification = data
    }
}
