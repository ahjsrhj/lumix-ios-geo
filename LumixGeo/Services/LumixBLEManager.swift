import Combine
import CoreBluetooth
import Foundation
import UIKit

enum LumixBLEConnectionState: Equatable {
    case idle
    case waitingForCamera
    case connecting
    case discoveringServices
    case discoveringCharacteristics
    case handshaking
    case ready
    case paused
    case bluetoothUnavailable

    /// 蓝牙链路正在建立 / 握手中（UI 需要给出活动指示器）。
    var isHandshaking: Bool {
        switch self {
        case .connecting, .discoveringServices, .discoveringCharacteristics, .handshaking:
            return true
        default:
            return false
        }
    }

    var displayName: String {
        switch self {
        case .idle:
            return "未配置相机"
        case .waitingForCamera:
            return "等待相机开机"
        case .connecting:
            return "正在连接"
        case .discoveringServices:
            return "正在发现服务"
        case .discoveringCharacteristics:
            return "正在发现特征"
        case .handshaking:
            return "正在完成握手"
        case .ready:
            return "已连接"
        case .paused:
            return "已暂停连接"
        case .bluetoothUnavailable:
            return "蓝牙不可用"
        }
    }
}

enum LumixGPSAction: UInt8 {
    case start = 0x01
    case stop = 0x02
    case refresh = 0x03
}

struct LumixCameraIdentity: Equatable {
    var model: String?
    var firmwareVersion: String?
    var serialNumber: String?
}

struct LumixDiscoveredCamera: Identifiable, Equatable {
    let id: UUID
    let name: String
    let rawName: String?
    let rssi: Int
    let isPairingMode: Bool
    let hasLumixService: Bool
    let hasPanasonicManufacturerData: Bool
    let addressToken: String?
    let manufacturerDataHex: String?
    let lastSeen: Date
}

enum LumixBLEError: LocalizedError {
    case notConnected
    case notReady
    case missingCharacteristic(String)
    case invalidPayload(String)
    case handshakeFailed(String)
    case gattRequestTimedOut

    var errorDescription: String? {
        switch self {
        case .notConnected:
            return "相机未连接。"
        case .notReady:
            return "相机尚未完成握手。"
        case .missingCharacteristic(let name):
            return "相机缺少特征：\(name)。"
        case .invalidPayload(let message):
            return "BLE 载荷无效：\(message)。"
        case .handshakeFailed(let message):
            return "相机握手失败：\(message)。"
        case .gattRequestTimedOut:
            return "相机未在限定时间内完成 GATT 请求。"
        }
    }
}

@MainActor
protocol LumixBLEManagerDelegate: AnyObject {
    func bleManager(
        _ manager: LumixBLEManager,
        didChangeBluetoothState state: CBManagerState
    )
    func bleManager(
        _ manager: LumixBLEManager,
        didChangeConnectionState state: LumixBLEConnectionState
    )
    func bleManager(_ manager: LumixBLEManager, didChangeScanning isScanning: Bool)
    func bleManager(
        _ manager: LumixBLEManager,
        didUpdateDiscoveredCameras cameras: [LumixDiscoveredCamera]
    )
    func bleManager(
        _ manager: LumixBLEManager,
        didResolvePeripheralID id: UUID,
        addressToken: String?
    )
    func bleManagerDidCompleteHandshake(_ manager: LumixBLEManager)
    func bleManagerDidEndYield(_ manager: LumixBLEManager)
    func bleManager(
        _ manager: LumixBLEManager,
        didUpdateIdentity identity: LumixCameraIdentity
    )
    func bleManager(_ manager: LumixBLEManager, didReceiveGPSAction action: LumixGPSAction)
    func bleManager(_ manager: LumixBLEManager, didReceiveAPState state: UInt8)
    func bleManager(
        _ manager: LumixBLEManager,
        didReceiveActionModeResult result: UInt8
    )
    func bleManager(
        _ manager: LumixBLEManager,
        didReceiveShutterActionResult result: UInt8
    )
    func bleManager(
        _ manager: LumixBLEManager,
        didReceiveSDCardRemovedNotification data: Data
    )
    func bleManager(
        _ manager: LumixBLEManager,
        didReceiveCameraOperateNotification data: Data
    )
    func bleManager(_ manager: LumixBLEManager, didFailWithError error: Error)
    func bleManager(_ manager: LumixBLEManager, didLog message: String)
}

extension LumixBLEManagerDelegate {
    func bleManager(
        _ manager: LumixBLEManager,
        didReceiveActionModeResult result: UInt8
    ) {}
    func bleManager(
        _ manager: LumixBLEManager,
        didReceiveShutterActionResult result: UInt8
    ) {}
    func bleManager(
        _ manager: LumixBLEManager,
        didReceiveSDCardRemovedNotification data: Data
    ) {}
    func bleManager(
        _ manager: LumixBLEManager,
        didReceiveCameraOperateNotification data: Data
    ) {}
}

/// 面向控制页 / 相册页的次级事件订阅（与主 `delegate` 并存，互不影响定位协调器）。
@MainActor
protocol LumixBLEEventObserver: AnyObject {
    func bleManager(
        _ manager: LumixBLEManager,
        didChangeConnectionState state: LumixBLEConnectionState
    )
    func bleManagerDidCompleteHandshake(_ manager: LumixBLEManager)
    func bleManager(_ manager: LumixBLEManager, didReceiveAPState state: UInt8)
    func bleManager(
        _ manager: LumixBLEManager,
        didReceiveActionModeResult result: UInt8
    )
    func bleManager(
        _ manager: LumixBLEManager,
        didReceiveShutterActionResult result: UInt8
    )
    func bleManager(
        _ manager: LumixBLEManager,
        didReceiveSDCardRemovedNotification data: Data
    )
    func bleManager(
        _ manager: LumixBLEManager,
        didReceiveCameraOperateNotification data: Data
    )
}

extension LumixBLEEventObserver {
    func bleManager(
        _ manager: LumixBLEManager,
        didChangeConnectionState state: LumixBLEConnectionState
    ) {}
    func bleManagerDidCompleteHandshake(_ manager: LumixBLEManager) {}
    func bleManager(_ manager: LumixBLEManager, didReceiveAPState state: UInt8) {}
    func bleManager(
        _ manager: LumixBLEManager,
        didReceiveActionModeResult result: UInt8
    ) {}
    func bleManager(
        _ manager: LumixBLEManager,
        didReceiveShutterActionResult result: UInt8
    ) {}
    func bleManager(
        _ manager: LumixBLEManager,
        didReceiveSDCardRemovedNotification data: Data
    ) {}
    func bleManager(
        _ manager: LumixBLEManager,
        didReceiveCameraOperateNotification data: Data
    ) {}
}

private enum GATTRequestKind {
    case read(CBCharacteristic)
    case write(CBCharacteristic, Data, CBCharacteristicWriteType)
    case setNotify(CBCharacteristic, Bool)
}

private struct WeakObserver {
    weak var value: LumixBLEEventObserver?

    init(_ value: LumixBLEEventObserver) {
        self.value = value
    }
}

private struct GATTRequest {
    let id: UInt64
    let kind: GATTRequestKind
    let completion: (Result<Data?, Error>) -> Void
}

@MainActor
final class LumixBLEManager: NSObject, ObservableObject {
    @Published private(set) var bluetoothState: CBManagerState = .unknown
    @Published private(set) var connectionState: LumixBLEConnectionState = .idle
    @Published private(set) var cameraIdentity = LumixCameraIdentity()
    @Published private(set) var lensIdentity = LumixLensIdentity()
    @Published private(set) var sdCardSlots: [LumixSDCardSlot] = []
    @Published private(set) var wifiFrequencyBand: LumixWiFiFrequencyBand?
    @Published private(set) var cameraDestination: String?
    @Published private(set) var isScanning = false
    @Published private(set) var discoveredCameras: [LumixDiscoveredCamera] = []

    weak var delegate: LumixBLEManagerDelegate?

    private var eventObservers: [WeakObserver] = []

    func addEventObserver(_ observer: LumixBLEEventObserver) {
        eventObservers.removeAll { $0.value == nil || $0.value === observer }
        eventObservers.append(WeakObserver(observer))
    }

    func removeEventObserver(_ observer: LumixBLEEventObserver) {
        eventObservers.removeAll { $0.value == nil || $0.value === observer }
    }

    private func notifyObservers(_ body: (LumixBLEEventObserver) -> Void) {
        eventObservers.removeAll { $0.value == nil }
        for observer in eventObservers {
            guard let value = observer.value else {
                continue
            }
            body(value)
        }
    }

    /// 握手时从 `INITIAL_INFORM` 读取的 4 字节 XOR 会话密钥（断开时清空）。
    private(set) var sessionXORKey: Data?

    var isConnected: Bool {
        peripheral?.state == .connected
    }

    var isReady: Bool {
        connectionState == .ready && isConnected
    }

    private var central: CBCentralManager?
    private var peripheral: CBPeripheral?
    private var pendingCancelPeripherals: [CBPeripheral] = []
    private var discoveredPeripherals: [UUID: CBPeripheral] = [:]
    private var discoveredByID: [UUID: LumixDiscoveredCamera] = [:]
    private var loggedDiscoveryIDs: Set<UUID> = []
    private var wantsScan = false
    private var isStandbyScanActive = false
    private var standbyResumeWorkItem: DispatchWorkItem?
    private var standbyLoggedIDs: Set<UUID> = []
    private var primaryService: CBService?
    private var characteristics: [CBUUID: CBCharacteristic] = [:]
    private var targetPeripheralID: UUID?
    private var targetAddressToken: String?
    private var clientUUID: UUID?

    private var pendingRequests: [GATTRequest] = []
    private var activeRequest: GATTRequest?
    private var activeRequestTimeout: DispatchWorkItem?
    private var nextRequestID: UInt64 = 0
    private let gattTimeout: TimeInterval = 20

    private var reconnectWorkItem: DispatchWorkItem?
    private var nextReconnectDelay: TimeInterval = 0
    private var isFailingConnection = false
    private var isPaused = false
    private var yieldUntil: Date?

    private var isYielding: Bool {
        guard let yieldUntil else {
            return false
        }
        return Date() < yieldUntil
    }

    private func expireYieldIfNeeded() {
        guard let yieldUntil, Date() >= yieldUntil else {
            return
        }
        self.yieldUntil = nil
        delegate?.bleManagerDidEndYield(self)
    }

    func start(
        targetPeripheralID: UUID?,
        targetAddressToken: String? = nil,
        clientUUID: UUID,
        shouldRestoreCentral: Bool = false,
        isPaused: Bool = false,
        yieldUntil: Date? = nil
    ) {
        self.targetPeripheralID = targetPeripheralID
        self.targetAddressToken = targetAddressToken
        self.clientUUID = clientUUID
        self.isPaused = isPaused
        if let yieldUntil, yieldUntil > Date() {
            self.yieldUntil = yieldUntil
        } else {
            self.yieldUntil = nil
        }

        if targetPeripheralID == nil {
            if shouldRestoreCentral {
                ensureCentral()
            }
            setConnectionState(.idle)
        } else if isPaused {
            if shouldRestoreCentral {
                ensureCentral()
            }
            setConnectionState(.paused)
        } else if isYielding {
            ensureCentral()
            setConnectionState(.paused)
            refreshConnection()
        } else {
            ensureCentral()
            refreshConnection()
        }
    }

    func setPaused(_ paused: Bool, reason: String? = nil) {
        if paused {
            yieldUntil = nil
        }
        guard isPaused != paused else {
            return
        }
        isPaused = paused

        if paused {
            stopStandbyScan()
            cancelReconnect()
            isFailingConnection = false
            nextReconnectDelay = 0
            if let peripheral, let central, central.state == .poweredOn {
                central.cancelPeripheralConnection(peripheral)
            } else if let peripheral {
                pendingCancelPeripherals.append(peripheral)
            }
            resetPeripheralSession()
            setConnectionState(targetPeripheralID == nil ? .idle : .paused)
            if let reason, !reason.isEmpty {
                log("已断开蓝牙并暂停自动重连（\(reason)）。")
            } else {
                log("已断开蓝牙并暂停自动重连。")
            }
        } else {
            if let reason, !reason.isEmpty {
                log("已恢复蓝牙自动连接（\(reason)）。")
            } else {
                log("已恢复蓝牙自动连接。")
            }
            guard targetPeripheralID != nil else {
                setConnectionState(.idle)
                return
            }
            ensureCentral()
            refreshConnection()
        }
    }

    /// 临时让出 BLE 连接（用于 Wi-Fi 传图）：
    /// 立刻断开 BLE 且不发起 `connect()`，但保留硬件层被动广播监听，
    /// 满期后即使 App 在后台/被挂起，相机开机或切换随机地址时也能自动唤醒并恢复重连。
    func setYieldUntil(_ until: Date?, reason: String? = nil) {
        if let until, until > Date() {
            yieldUntil = until
            cancelReconnect()
            isFailingConnection = false
            nextReconnectDelay = 0
            if let peripheral, let central, central.state == .poweredOn {
                central.cancelPeripheralConnection(peripheral)
            } else if let peripheral {
                pendingCancelPeripherals.append(peripheral)
            }
            resetPeripheralSession()
            setConnectionState(targetPeripheralID == nil ? .idle : .paused)
            if let reason, !reason.isEmpty {
                log("已断开蓝牙并临时让出（\(reason)），到期后将在后台自动恢复重连。")
            } else {
                log("已断开蓝牙并临时让出，到期后将在后台自动恢复重连。")
            }
            if !isPaused, targetPeripheralID != nil {
                ensureCentral()
                startStandbyScan()
            }
        } else {
            let hadYield = yieldUntil != nil
            yieldUntil = nil
            guard !isPaused else {
                return
            }
            if hadYield {
                // 让出期间被动扫描已收到过相机的新随机地址，CoreBluetooth 默认去重不会重复回调；
                // 恢复连接前主动停掉旧扫描，确保 `refreshConnection()` 重启扫描以清空去重缓存。
                stopStandbyScan()
                if let reason, !reason.isEmpty {
                    log("已结束让出并恢复蓝牙自动连接（\(reason)）。")
                } else {
                    log("已结束让出并恢复蓝牙自动连接。")
                }
            }
            guard targetPeripheralID != nil else {
                setConnectionState(.idle)
                return
            }
            ensureCentral()
            refreshConnection()
        }
    }

    func updateTarget(
        peripheralID: UUID?,
        addressToken: String? = nil,
        clientUUID: UUID
    ) {
        stopScanning()
        let targetChanged = targetPeripheralID != peripheralID
        if targetChanged {
            cameraIdentity = LumixCameraIdentity()
            if connectionState != .idle {
                setConnectionState(.waitingForCamera)
            }
        }
        self.clientUUID = clientUUID
        targetPeripheralID = peripheralID
        targetAddressToken = addressToken

        guard let peripheralID else {
            clearTarget()
            return
        }

        ensureCentral()

        if targetChanged, let currentPeripheral = peripheral,
           currentPeripheral.identifier != peripheralID {
            cancelReconnect()
            central?.cancelPeripheralConnection(currentPeripheral)
            peripheral = nil
            resetPeripheralSession()
        }

        refreshConnection()
    }

    func clearTarget() {
        stopStandbyScan()
        stopScanning()
        yieldUntil = nil
        targetPeripheralID = nil
        targetAddressToken = nil
        cameraIdentity = LumixCameraIdentity()
        cancelReconnect()
        isFailingConnection = false
        nextReconnectDelay = 0

        if let peripheral {
            central?.cancelPeripheralConnection(peripheral)
        }
        peripheral = nil
        resetPeripheralSession()
        setConnectionState(.idle)
    }

    func reconnectNow() {
        guard targetPeripheralID != nil else {
            return
        }
        isPaused = false
        yieldUntil = nil
        ensureCentral()
        cancelReconnect()

        if let central,
           central.state == .poweredOn,
           let peripheral,
           peripheral.state == .connecting {
            log("正在重置挂起中的 BLE 连接请求。")
            central.cancelPeripheralConnection(peripheral)
            scheduleReconnect(after: 0.5)
            return
        }

        refreshConnection()
    }

    func startScanning() {
        stopStandbyScan()
        ensureCentral()
        discoveredPeripherals.removeAll()
        discoveredByID.removeAll()
        loggedDiscoveryIDs.removeAll()
        publishDiscoveredCameras()
        wantsScan = true

        guard let central else {
            return
        }

        if central.state == .poweredOn {
            beginCentralScan(central)
        } else {
            log("正在等待蓝牙就绪后开始扫描 LUMIX 相机。")
        }
    }

    func stopScanning() {
        wantsScan = false
        if let central, central.state == .poweredOn, central.isScanning {
            central.stopScan()
        }
        if isScanning {
            isScanning = false
            delegate?.bleManager(self, didChangeScanning: false)
        }
    }

    @discardableResult
    func selectDiscoveredCamera(
        id: UUID,
        clientUUID: UUID
    ) -> LumixDiscoveredCamera? {
        let discovered = discoveredByID[id]
        let scannedPeripheral = discoveredPeripherals[id]

        stopScanning()
        isPaused = false
        yieldUntil = nil
        cameraIdentity = LumixCameraIdentity()
        self.clientUUID = clientUUID
        targetPeripheralID = id
        targetAddressToken = discovered?.addressToken
        ensureCentral()

        if let currentPeripheral = peripheral,
           currentPeripheral.identifier != id {
            cancelReconnect()
            central?.cancelPeripheralConnection(currentPeripheral)
            peripheral = nil
            resetPeripheralSession()
        }

        if let scannedPeripheral, let central {
            peripheral = scannedPeripheral
            scannedPeripheral.delegate = self
            if central.state == .poweredOn {
                usePeripheral(scannedPeripheral, central: central)
            } else {
                setConnectionState(.bluetoothUnavailable)
            }
        } else {
            refreshConnection()
        }

        return discovered
    }

    func sendGPSStartCommand() {
        writeGPSCommand(0x01)
    }

    func sendGPSStopCommand() {
        writeGPSCommand(0x02)
    }

    // MARK: - 通用 GATT 读写（控制页 / 相册页按需调用）

    /// 读取任意特征原始数据。
    func readCharacteristic(
        _ uuid: CBUUID,
        completion: @escaping (Result<Data, Error>) -> Void
    ) {
        guard isReady else {
            completion(.failure(LumixBLEError.notReady))
            return
        }
        guard let characteristic = characteristics[uuid] else {
            completion(.failure(LumixBLEError.missingCharacteristic(
                LumixBLEUUIDs.displayName(for: uuid)
            )))
            return
        }
        enqueue(.read(characteristic)) { result in
            switch result {
            case .success(let data):
                completion(.success(data ?? Data()))
            case .failure(let error):
                completion(.failure(error))
            }
        }
    }

    /// 读取 UTF-8 文本特征（自动去除尾部空字节与首尾空白）。
    func readStringCharacteristic(
        _ uuid: CBUUID,
        completion: @escaping (Result<String, Error>) -> Void
    ) {
        readCharacteristic(uuid) { result in
            completion(result.map { Self.decodeString($0) ?? "" })
        }
    }

    /// 写入任意特征；写入方式按特征真实属性自适应（DC-S9 实测优先 `.withResponse`）。
    @discardableResult
    func writeCharacteristic(
        _ uuid: CBUUID,
        data: Data,
        preferWithResponse: Bool = true,
        completion: ((Result<CBCharacteristicWriteType, Error>) -> Void)? = nil
    ) -> Bool {
        guard isReady else {
            completion?(.failure(LumixBLEError.notReady))
            return false
        }
        guard let characteristic = characteristics[uuid] else {
            completion?(.failure(LumixBLEError.missingCharacteristic(
                LumixBLEUUIDs.displayName(for: uuid)
            )))
            return false
        }

        let writeType = preferredWriteType(
            for: characteristic,
            preferWithResponse: preferWithResponse
        )
        enqueue(.write(characteristic, data, writeType)) { [weak self] result in
            switch result {
            case .success:
                completion?(.success(writeType))
            case .failure(let error):
                completion?(.failure(error))
                self?.report(error)
            }
        }
        return true
    }

    /// 特征是否存在于当前连接（用于 UI 判断能力是否可用）。
    func hasCharacteristic(_ uuid: CBUUID) -> Bool {
        characteristics[uuid] != nil
    }

    /// 特征真实 CoreBluetooth 属性描述（用于真机探测日志与 UI 提示）。
    func describeProperties(for uuid: CBUUID) -> String? {
        guard let characteristic = characteristics[uuid] else {
            return nil
        }
        return Self.describeProperties(characteristic.properties)
    }

    /// 刷新镜头 / SD 卡槽 / Wi-Fi 频段 / 地区码等控制页遥测。
    func refreshControlTelemetry() {
        guard isReady else {
            return
        }

        readIdentityCharacteristic(LumixBLEUUIDs.lensName, name: "LENS_NAME") { [weak self] value in
            self?.lensIdentity.name = value
        }
        readIdentityCharacteristic(
            LumixBLEUUIDs.lensFirmwareVersion,
            name: "LENS_FM_VERSION"
        ) { [weak self] value in
            self?.lensIdentity.firmwareVersion = value
        }
        readIdentityCharacteristic(
            LumixBLEUUIDs.lensSerialNumber,
            name: "LENS_SERIAL_NUMBER"
        ) { [weak self] value in
            self?.lensIdentity.serialNumber = value
        }
        readStringCharacteristic(LumixBLEUUIDs.cameraDestination) { [weak self] result in
            if case .success(let value) = result, !value.isEmpty {
                self?.cameraDestination = value
            }
        }
        refreshSDCardSlots()
        refreshWiFiFrequencyBand()
    }

    func refreshSDCardSlots() {
        readStringCharacteristic(LumixBLEUUIDs.sdCardSlotsInfo) { [weak self] result in
            guard let self else {
                return
            }
            switch result {
            case .success(let raw):
                let slots = Self.parseSDCardSlots(raw)
                self.sdCardSlots = slots
                if slots.isEmpty, !raw.isEmpty {
                    self.log("无法解析 SD_CARD_SLOTS_INFO：\(raw)")
                }
            case .failure(let error):
                self.log("读取 SD_CARD_SLOTS_INFO 失败：\(error.localizedDescription)")
            }
        }
    }

    func refreshWiFiFrequencyBand() {
        readCharacteristic(LumixBLEUUIDs.readWiFiFrequencyBand) { [weak self] result in
            guard let self else {
                return
            }
            switch result {
            case .success(let data):
                guard let raw = data.first,
                      let band = LumixWiFiFrequencyBand(rawValue: raw) else {
                    self.log("无法解析 READ_WIFI_FREQUENCY_BAND：\(data.lumixHexString)")
                    return
                }
                self.wifiFrequencyBand = band
            case .failure(let error):
                self.log("读取 Wi-Fi 频段失败：\(error.localizedDescription)")
            }
        }
    }

    @discardableResult
    func setWiFiFrequencyBand(
        _ band: LumixWiFiFrequencyBand,
        completion: ((Result<Void, Error>) -> Void)? = nil
    ) -> Bool {
        writeCharacteristic(
            LumixBLEUUIDs.setWiFiFrequencyBand,
            data: Data([band.rawValue])
        ) { [weak self] result in
            switch result {
            case .success:
                self?.wifiFrequencyBand = band
                completion?(.success(()))
            case .failure(let error):
                completion?(.failure(error))
            }
        }
    }

    /// 触发相机动作模式（`ACTION_MODE`），相册能力用 `0x01` 拉起相机 Wi-Fi AP。
    ///
    /// LUMIX Lab 3.1.0 写该特征时强制 `setWriteType(1)`（`WRITE_TYPE_NO_RESPONSE`），
    /// 见 `CameraWifiConnectFragment.java:490`。相机不保证对带应答的写入回 ACK，
    /// 等待应答会与相机推送 `ACTION_MODE_RESULT` 通知的时序冲突。
    @discardableResult
    func writeActionMode(
        _ value: UInt8,
        completion: ((Result<Void, Error>) -> Void)? = nil
    ) -> Bool {
        writeCharacteristic(
            LumixBLEUUIDs.actionMode,
            data: Data([value]),
            preferWithResponse: false
        ) { result in
            completion?(result.map { _ in () })
        }
    }

    /// 读取相机 Wi-Fi 凭证（SSID / XOR 密码）与 HTTPS 证书指纹。
    func readWiFiCredentials(
        completion: @escaping (Result<LumixWiFiCredentials, Error>) -> Void
    ) {
        guard isReady else {
            completion(.failure(LumixBLEError.notReady))
            return
        }
        guard let key = sessionXORKey else {
            completion(.failure(LumixBLEError.handshakeFailed("缺少会话 XOR 密钥")))
            return
        }

        readStringCharacteristic(LumixBLEUUIDs.wifiSSID) { [weak self] ssidResult in
            guard let self else {
                return
            }
            switch ssidResult {
            case .failure(let error):
                completion(.failure(error))
            case .success(let ssid):
                guard !ssid.isEmpty else {
                    completion(.failure(LumixBLEError.invalidPayload("WIFI_SSID 为空")))
                    return
                }
                self.readCharacteristic(LumixBLEUUIDs.wifiPassword) { passwordResult in
                    switch passwordResult {
                    case .failure(let error):
                        completion(.failure(error))
                    case .success(let encrypted):
                        do {
                            let password = try LumixHandshakeCodec.decodeWiFiPassword(
                                encrypted,
                                key: key
                            )
                            self.readStringCharacteristic(
                                LumixBLEUUIDs.certificateFingerprint
                            ) { fingerprintResult in
                                switch fingerprintResult {
                                case .failure(let error):
                                    completion(.failure(error))
                                case .success(let fingerprintText):
                                    do {
                                        let fingerprint = try LumixHandshakeCodec
                                            .parseCertificateFingerprint(fingerprintText)
                                        completion(.success(
                                            LumixWiFiCredentials(
                                                ssid: ssid,
                                                password: password,
                                                certificateFingerprint: fingerprint
                                            )
                                        ))
                                    } catch {
                                        completion(.failure(error))
                                    }
                                }
                            }
                        } catch {
                            completion(.failure(error))
                        }
                    }
                }
            }
        }
    }

    static func parseSDCardSlots(_ raw: String) -> [LumixSDCardSlot] {
        LumixControlParser.parseSDCardSlots(raw)
    }

    func writeGPS(
        _ data: Data,
        completion: ((Result<CBCharacteristicWriteType, Error>) -> Void)? = nil
    ) throws {
        guard data.count == 16 else {
            throw LumixBLEError.invalidPayload("GPS_INFORMATION 必须为 16 字节")
        }
        guard isReady else {
            throw LumixBLEError.notReady
        }
        guard let characteristic = characteristics[LumixBLEUUIDs.gpsInformation] else {
            throw LumixBLEError.missingCharacteristic("GPS_INFORMATION")
        }

        let writeType = preferredWriteType(
            for: characteristic,
            preferWithResponse: true
        )
        enqueue(.write(characteristic, data, writeType)) { [weak self] result in
            switch result {
            case .success:
                completion?(.success(writeType))
            case .failure(let error):
                completion?(.failure(error))
                self?.report(error)
            }
        }
    }

    func writeCameraTime(_ data: Data) throws {
        guard data.count == 10 else {
            throw LumixBLEError.invalidPayload("TIME_INFORMATION 必须为 10 字节")
        }
        guard isReady else {
            throw LumixBLEError.notReady
        }
        guard let characteristic = characteristics[LumixBLEUUIDs.timeInformation] else {
            throw LumixBLEError.missingCharacteristic("TIME_INFORMATION")
        }

        let writeType = preferredWriteType(
            for: characteristic,
            preferWithResponse: true
        )
        enqueue(.write(characteristic, data, writeType)) { [weak self] result in
            if case .failure(let error) = result {
                self?.report(error)
            }
        }
    }

    private func ensureCentral() {
        guard central == nil else {
            return
        }

        central = CBCentralManager(
            delegate: self,
            queue: .main,
            options: [
                CBCentralManagerOptionRestoreIdentifierKey:
                    LumixBLEConstants.restoreIdentifier,
                CBCentralManagerOptionShowPowerAlertKey: false
            ]
        )
    }

    private func refreshConnection() {
        guard let central else {
            return
        }
        guard central.state == .poweredOn else {
            setConnectionState(.bluetoothUnavailable)
            return
        }
        guard let targetPeripheralID else {
            setConnectionState(.idle)
            return
        }
        if isPaused {
            stopStandbyScan()
            cancelReconnect()
            if let peripheral, central.state == .poweredOn {
                central.cancelPeripheralConnection(peripheral)
            }
            resetPeripheralSession()
            setConnectionState(.paused)
            return
        }
        expireYieldIfNeeded()
        if isYielding {
            cancelReconnect()
            if let peripheral, central.state == .poweredOn {
                central.cancelPeripheralConnection(peripheral)
            }
            resetPeripheralSession()
            setConnectionState(.paused)
            startStandbyScan()
            return
        }

        cancelReconnect()

        if let peripheral, peripheral.identifier == targetPeripheralID {
            usePeripheral(peripheral, central: central)
            return
        }

        let retrieved =
            central.retrieveConnectedPeripherals(withServices: [
                LumixBLEUUIDs.gattService,
                LumixBLEUUIDs.advertisingService
            ]).first(where: { $0.identifier == targetPeripheralID }) ??
            central.retrievePeripherals(withIdentifiers: [targetPeripheralID]).first

        guard let retrieved else {
            setConnectionState(.waitingForCamera)
            log("尚未从系统缓存取回相机，开启低功耗服务过滤等待相机广播。")
            startStandbyScan()
            return
        }

        peripheral = retrieved
        retrieved.delegate = self
        let shortID = String(retrieved.identifier.uuidString.prefix(8))
        log(
            "已取回相机外设（name=\(retrieved.name ?? "无"), id=\(shortID), state=\(retrieved.state.rawValue)）。"
        )
        usePeripheral(retrieved, central: central)
    }

    private func usePeripheral(_ peripheral: CBPeripheral, central: CBCentralManager) {
        guard central.state == .poweredOn else {
            setConnectionState(.bluetoothUnavailable)
            return
        }

        switch peripheral.state {
        case .connected:
            beginConnection(with: peripheral)
        case .connecting:
            setConnectionState(.waitingForCamera)
            startStandbyScan()
        case .disconnecting:
            setConnectionState(.waitingForCamera)
            scheduleReconnect(after: 1)
        case .disconnected:
            setConnectionState(.waitingForCamera)
            log("已发起 BLE 连接请求。")
            central.connect(peripheral, options: nil)
            startStandbyScan()
        @unknown default:
            setConnectionState(.waitingForCamera)
            scheduleReconnect(after: 2)
        }
    }

    private func beginConnection(with peripheral: CBPeripheral) {
        guard self.peripheral === peripheral else {
            return
        }

        switch connectionState {
        case .discoveringServices, .discoveringCharacteristics, .handshaking, .ready:
            return
        default:
            break
        }

        peripheral.delegate = self
        stopStandbyScan()
        isFailingConnection = false
        nextReconnectDelay = 0
        resetPeripheralSession()
        setConnectionState(.discoveringServices)
        peripheral.discoverServices([LumixBLEUUIDs.gattService])
    }

    private func resetPeripheralSession() {
        activeRequestTimeout?.cancel()
        activeRequestTimeout = nil
        primaryService = nil
        characteristics.removeAll()
        pendingRequests.removeAll()
        activeRequest = nil
        sessionXORKey = nil
        lensIdentity = LumixLensIdentity()
        sdCardSlots = []
        wifiFrequencyBand = nil
        cameraDestination = nil
    }

    private func setConnectionState(_ state: LumixBLEConnectionState) {
        guard connectionState != state else {
            return
        }
        connectionState = state
        delegate?.bleManager(self, didChangeConnectionState: state)
        notifyObservers { $0.bleManager(self, didChangeConnectionState: state) }
    }

    private func scheduleReconnect(after delay: TimeInterval) {
        cancelReconnect()
        guard targetPeripheralID != nil, !isPaused, !isYielding else {
            return
        }
        guard delay > 0 else {
            refreshConnection()
            return
        }

        let workItem = DispatchWorkItem { [weak self] in
            self?.refreshConnection()
        }
        reconnectWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: workItem)
    }

    private func cancelReconnect() {
        reconnectWorkItem?.cancel()
        reconnectWorkItem = nil
    }

    private func startStandbyScan() {
        standbyResumeWorkItem?.cancel()
        standbyResumeWorkItem = nil

        guard let central,
              central.state == .poweredOn,
              targetPeripheralID != nil,
              !isPaused,
              !isConnected,
              !wantsScan else {
            return
        }

        if isStandbyScanActive && central.isScanning {
            return
        }

        isStandbyScanActive = true
        standbyLoggedIDs.removeAll()
        central.scanForPeripherals(
            withServices: [LumixBLEUUIDs.advertisingService],
            options: nil
        )
        log("已开启低功耗后台广播监听，等待相机开机自动重连。")
    }

    private func scheduleStandbyScanResume(after delay: TimeInterval) {
        standbyResumeWorkItem?.cancel()
        let workItem = DispatchWorkItem { [weak self] in
            guard let self else {
                return
            }
            self.standbyResumeWorkItem = nil
            guard self.targetPeripheralID != nil,
                  !self.isPaused,
                  !self.isConnected,
                  !self.wantsScan else {
                return
            }
            self.startStandbyScan()
        }
        standbyResumeWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: workItem)
    }

    private func stopStandbyScan() {
        standbyResumeWorkItem?.cancel()
        standbyResumeWorkItem = nil
        if isStandbyScanActive {
            isStandbyScanActive = false
            if !wantsScan, let central, central.state == .poweredOn, central.isScanning {
                central.stopScan()
            }
        }
    }

    private func failConnection(_ error: Error) {
        guard !isFailingConnection else {
            return
        }
        isFailingConnection = true
        nextReconnectDelay = 3
        report(error)
        setConnectionState(.waitingForCamera)
        resetPeripheralSession()

        if let peripheral {
            central?.cancelPeripheralConnection(peripheral)
            scheduleReconnect(after: nextReconnectDelay)
        } else {
            isFailingConnection = false
            scheduleReconnect(after: nextReconnectDelay)
        }
    }

    private func report(_ error: Error) {
        delegate?.bleManager(self, didFailWithError: error)
    }

    private func log(_ message: String) {
        delegate?.bleManager(self, didLog: message)
    }

    private func enqueue(
        _ kind: GATTRequestKind,
        completion: @escaping (Result<Data?, Error>) -> Void
    ) {
        guard let peripheral, peripheral.state == .connected else {
            completion(.failure(LumixBLEError.notConnected))
            return
        }

        nextRequestID += 1
        pendingRequests.append(
            GATTRequest(id: nextRequestID, kind: kind, completion: completion)
        )
        pumpRequests()
    }

    private func pumpRequests() {
        guard activeRequest == nil,
              pendingRequests.isEmpty == false,
              let peripheral,
              peripheral.state == .connected else {
            return
        }

        let request = pendingRequests.removeFirst()
        activeRequest = request
        armRequestTimeout(for: request)

        switch request.kind {
        case .read(let characteristic):
            peripheral.readValue(for: characteristic)

        case .write(let characteristic, let data, let type):
            peripheral.writeValue(data, for: characteristic, type: type)
            if type == .withoutResponse {
                completeActiveRequest(with: .success(nil))
            }

        case .setNotify(let characteristic, let enabled):
            if characteristic.isNotifying == enabled {
                completeActiveRequest(with: .success(nil))
            } else {
                peripheral.setNotifyValue(enabled, for: characteristic)
            }
        }
    }

    private func completeActiveRequest(with result: Result<Data?, Error>) {
        guard let request = activeRequest else {
            return
        }

        activeRequestTimeout?.cancel()
        activeRequestTimeout = nil
        activeRequest = nil
        request.completion(result)
        pumpRequests()
    }

    private func armRequestTimeout(for request: GATTRequest) {
        activeRequestTimeout?.cancel()
        let workItem = DispatchWorkItem { [weak self] in
            guard let self, self.activeRequest?.id == request.id else {
                return
            }
            self.activeRequestTimeout = nil
            self.completeActiveRequest(
                with: .failure(LumixBLEError.gattRequestTimedOut)
            )
        }
        activeRequestTimeout = workItem
        DispatchQueue.main.asyncAfter(
            deadline: .now() + gattTimeout,
            execute: workItem
        )
    }

    private func writeGPSCommand(_ value: UInt8) {
        guard let characteristic = characteristics[LumixBLEUUIDs.gpsActionStartCommand] else {
            log("相机未提供 GPS_ACTION_START_CMD。")
            return
        }

        let writeType = preferredWriteType(
            for: characteristic,
            preferWithResponse: true
        )
        enqueue(.write(characteristic, Data([value]), writeType)) { [weak self] result in
            if case .failure(let error) = result {
                self?.report(error)
            }
        }
    }

    /// 根据相机实际声明的 GATT 属性选择写入方式，切勿按 Android 反编译硬编码 `.withoutResponse`：
    /// DC-S9（FW 2.01）实测 `GPS_INFORMATION` / `GPS_ACTION_START_CMD` / `TIME_INFORMATION` 仅声明 `.write`（无 `.writeWithoutResponse`），
    /// iOS CoreBluetooth 对仅 `.write` 的特征传 `.withoutResponse` 会静默丢包，而 `.withResponse` 约 60 ms 即可收到相机确认。
    private func preferredWriteType(
        for characteristic: CBCharacteristic,
        preferWithResponse: Bool
    ) -> CBCharacteristicWriteType {
        let props = characteristic.properties
        if preferWithResponse {
            if props.contains(.write) {
                return .withResponse
            }
            if props.contains(.writeWithoutResponse) {
                return .withoutResponse
            }
            return .withResponse
        } else {
            if props.contains(.writeWithoutResponse) {
                return .withoutResponse
            }
            return .withResponse
        }
    }

    private static func describeProperties(_ props: CBCharacteristicProperties) -> String {
        var flags: [String] = []
        if props.contains(.read) { flags.append("R") }
        if props.contains(.writeWithoutResponse) { flags.append("WNR") }
        if props.contains(.write) { flags.append("W") }
        if props.contains(.notify) { flags.append("N") }
        if props.contains(.indicate) { flags.append("I") }
        return flags.isEmpty ? "0x\(String(format: "%02X", props.rawValue))" : flags.joined(separator: "/")
    }

    private func beginHandshake() {
        guard let initialInform = characteristics[LumixBLEUUIDs.initialInform] else {
            failConnection(
                LumixBLEError.missingCharacteristic("INITIAL_INFORM")
            )
            return
        }

        enqueue(.read(initialInform)) { [weak self] result in
            guard let self else {
                return
            }

            switch result {
            case .failure(let error):
                self.failConnection(error)
            case .success(let data):
                guard let data, data.count >= 4 else {
                    self.failConnection(
                        LumixBLEError.handshakeFailed("INITIAL_INFORM 长度不足 4 字节")
                    )
                    return
                }
                let key = Data(data.prefix(4))
                self.sessionXORKey = key
                self.log("已读取 INITIAL_INFORM 密钥（\(key.count) 字节），开始写入身份信息。")
                self.performIdentityHandshake(key: key)
            }
        }
    }

    private func performIdentityHandshake(key: Data) {
        guard let clientUUID else {
            failConnection(LumixBLEError.handshakeFailed("客户端 UUID 尚未加载"))
            return
        }

        let appUUIDData: Data
        let friendlyNameData: Data
        do {
            appUUIDData = try LumixHandshakeCodec.encodeAppUUID(clientUUID, key: key)
            friendlyNameData = try LumixHandshakeCodec.encodeFriendlyName(
                LumixBLEConstants.clientFriendlyName,
                key: key
            )
        } catch {
            failConnection(error)
            return
        }

        writeWithResponse(
            characteristicUUID: LumixBLEUUIDs.appUUID,
            name: "APP_UUID",
            data: appUUIDData
        ) { [weak self] result in
            guard let self else {
                return
            }
            if case .failure(let error) = result {
                self.failConnection(error)
                return
            }

            self.writeWithResponse(
                characteristicUUID: LumixBLEUUIDs.appInfo,
                name: "APP_INFO",
                data: LumixHandshakeCodec.appInfo()
            ) { [weak self] result in
                guard let self else {
                    return
                }
                if case .failure(let error) = result {
                    self.failConnection(error)
                    return
                }

                self.writeWithResponse(
                    characteristicUUID: LumixBLEUUIDs.friendlyName,
                    name: "FRIENDLY_NAME",
                    data: friendlyNameData
                ) { [weak self] result in
                    guard let self else {
                        return
                    }
                    if case .failure(let error) = result {
                        self.failConnection(error)
                        return
                    }
                    self.completeHandshake()
                }
            }
        }
    }

    private func writeWithResponse(
        characteristicUUID: CBUUID,
        name: String,
        data: Data,
        completion: @escaping (Result<Void, Error>) -> Void
    ) {
        guard let characteristic = characteristics[characteristicUUID] else {
            completion(.failure(LumixBLEError.missingCharacteristic(name)))
            return
        }

        enqueue(.write(characteristic, data, .withResponse)) { result in
            switch result {
            case .success:
                completion(.success(()))
            case .failure(let error):
                completion(.failure(error))
            }
        }
    }

    private func completeHandshake() {
        guard isConnected, connectionState == .handshaking else {
            return
        }

        setConnectionState(.ready)
        readCameraIdentity()
        refreshControlTelemetry()
        delegate?.bleManagerDidCompleteHandshake(self)
        notifyObservers { $0.bleManagerDidCompleteHandshake(self) }
    }

    private func readCameraIdentity() {
        readIdentityCharacteristic(
            LumixBLEUUIDs.cameraModelName,
            name: "CAMERA_MODEL_NAME"
        ) { [weak self] value in
            self?.cameraIdentity.model = value
        }
        readIdentityCharacteristic(
            LumixBLEUUIDs.cameraFirmwareVersion,
            name: "CAMERA_FM_VERSION"
        ) { [weak self] value in
            self?.cameraIdentity.firmwareVersion = value
        }
        readIdentityCharacteristic(
            LumixBLEUUIDs.cameraSerialNumber,
            name: "CAMERA_SERIAL_NUMBER"
        ) { [weak self] value in
            self?.cameraIdentity.serialNumber = value
        }
    }

    private func readIdentityCharacteristic(
        _ uuid: CBUUID,
        name: String,
        apply: @escaping (String?) -> Void
    ) {
        guard let characteristic = characteristics[uuid] else {
            return
        }

        enqueue(.read(characteristic)) { [weak self] result in
            guard let self else {
                return
            }
            switch result {
            case .failure(let error):
                self.log("读取 \(name) 失败：\(error.localizedDescription)")
            case .success(let data):
                guard let data else {
                    return
                }
                apply(Self.decodeString(data))
                self.delegate?.bleManager(self, didUpdateIdentity: self.cameraIdentity)
            }
        }
    }

    private static func decodeString(_ data: Data) -> String? {
        guard var string = String(data: data, encoding: .utf8) else {
            return nil
        }
        string = string.trimmingCharacters(in: .whitespacesAndNewlines)
        string = string.replacingOccurrences(of: "\0", with: "")
        return string.isEmpty ? nil : string
    }

    private func handleNotification(
        characteristic: CBCharacteristic,
        error: Error?
    ) {
        if let error {
            log("接收 \(characteristic.uuid.uuidString) 通知失败：\(error.localizedDescription)")
            return
        }

        guard let value = characteristic.value, let firstByte = value.first else {
            log("收到空通知：\(characteristic.uuid.uuidString)")
            return
        }

        switch characteristic.uuid {
        case LumixBLEUUIDs.gpsActionNotification:
            guard let action = LumixGPSAction(rawValue: firstByte) else {
                log("未知 GPS 动作：0x\(String(format: "%02X", firstByte))")
                return
            }
            delegate?.bleManager(self, didReceiveGPSAction: action)

        case LumixBLEUUIDs.timeActionNotification:
            log("相机已处理时间同步。")

        case LumixBLEUUIDs.actionModeResult:
            log("相机动作模式结果：\(value.lumixHexString)")
            delegate?.bleManager(self, didReceiveActionModeResult: firstByte)
            notifyObservers { $0.bleManager(self, didReceiveActionModeResult: firstByte) }

        case LumixBLEUUIDs.apState:
            log("收到相机状态通知 AP_STATE：\(value.lumixHexString)")
            delegate?.bleManager(self, didReceiveAPState: firstByte)
            notifyObservers { $0.bleManager(self, didReceiveAPState: firstByte) }

        case LumixBLEUUIDs.shutterActionResult:
            log("收到快门武装结果 SHUTTER_ACTION_RESULT：\(value.lumixHexString)")
            delegate?.bleManager(self, didReceiveShutterActionResult: firstByte)
            notifyObservers { $0.bleManager(self, didReceiveShutterActionResult: firstByte) }

        case LumixBLEUUIDs.sdCardRemovedNotify:
            log("收到 SD 卡移除通知：\(value.lumixHexString)")
            refreshSDCardSlots()
            delegate?.bleManager(self, didReceiveSDCardRemovedNotification: value)
            notifyObservers { $0.bleManager(self, didReceiveSDCardRemovedNotification: value) }

        case LumixBLEUUIDs.cameraOperateNotification:
            log("收到相机操作通知 CAMERA_OPERATE_NOTIFICATION：\(value.lumixHexString)")
            delegate?.bleManager(self, didReceiveCameraOperateNotification: value)
            notifyObservers { $0.bleManager(self, didReceiveCameraOperateNotification: value) }

        case LumixBLEUUIDs.autoTransferStartNotify,
             LumixBLEUUIDs.imageTransferNotification:
            log("收到相机状态通知 \(LumixBLEUUIDs.displayName(for: characteristic.uuid))：\(value.lumixHexString)")

        default:
            log("收到未处理通知 \(LumixBLEUUIDs.displayName(for: characteristic.uuid))：\(value.lumixHexString)")
        }
    }
    private func handleCentralDidUpdateState(_ central: CBCentralManager) {
        bluetoothState = central.state
        delegate?.bleManager(self, didChangeBluetoothState: central.state)

        switch central.state {
        case .poweredOn:
            if !pendingCancelPeripherals.isEmpty {
                let toCancel = pendingCancelPeripherals
                pendingCancelPeripherals.removeAll()
                for stalePeripheral in toCancel {
                    central.cancelPeripheralConnection(stalePeripheral)
                }
            }
            if targetPeripheralID == nil {
                setConnectionState(.idle)
            } else {
                refreshConnection()
            }
            if wantsScan {
                beginCentralScan(central)
            }

        case .poweredOff, .resetting, .unauthorized, .unsupported:
            stopStandbyScan()
            stopScanning()
            cancelReconnect()
            isFailingConnection = false
            nextReconnectDelay = 0
            resetPeripheralSession()
            peripheral = nil
            pendingCancelPeripherals.removeAll()
            setConnectionState(.bluetoothUnavailable)

        case .unknown:
            setConnectionState(.bluetoothUnavailable)

        @unknown default:
            setConnectionState(.bluetoothUnavailable)
        }
    }

    private func beginCentralScan(_ central: CBCentralManager) {
        guard central.state == .poweredOn else {
            return
        }
        central.scanForPeripherals(
            withServices: nil,
            options: [CBCentralManagerScanOptionAllowDuplicatesKey: true]
        )
        if !isScanning {
            isScanning = true
            delegate?.bleManager(self, didChangeScanning: true)
            log("已开始扫描附近的 LUMIX 相机。")
        }
    }

    private func handleDidDiscover(
        _ central: CBCentralManager,
        peripheral: CBPeripheral,
        advertisementData: [String: Any],
        rssi: NSNumber
    ) {
        if wantsScan {
            handleManualScanDiscover(
                central,
                peripheral: peripheral,
                advertisementData: advertisementData,
                rssi: rssi
            )
            return
        }

        if isStandbyScanActive || (targetPeripheralID != nil && !isConnected) {
            handleStandbyDiscover(
                central,
                peripheral: peripheral,
                advertisementData: advertisementData,
                rssi: rssi
            )
        }
    }

    private func handleManualScanDiscover(
        _ central: CBCentralManager,
        peripheral: CBPeripheral,
        advertisementData: [String: Any],
        rssi: NSNumber
    ) {

        let serviceUUIDs =
            (advertisementData[CBAdvertisementDataServiceUUIDsKey] as? [CBUUID] ?? []) +
            (advertisementData[CBAdvertisementDataOverflowServiceUUIDsKey] as? [CBUUID] ?? [])
        let hasLumixService = serviceUUIDs.contains(LumixBLEUUIDs.primaryService)

        let manufacturerData =
            advertisementData[CBAdvertisementDataManufacturerDataKey] as? Data
        let panasonicInfo = Self.parsePanasonicManufacturerData(manufacturerData)
        let hasPanasonicManufacturerData = panasonicInfo.isPanasonic
        let isPairingMode = panasonicInfo.isPairingMode
        let addressToken = panasonicInfo.addressToken

        let rawLocalName = advertisementData[CBAdvertisementDataLocalNameKey] as? String
        let rawName = rawLocalName ?? peripheral.name
        let cleanedName = Self.cleanAdvertisedName(rawName)
        let upperName = (cleanedName ?? rawName ?? "").uppercased()
        let nameLooksLikeLumix =
            upperName.contains("LUMIX") ||
            upperName.hasPrefix("DC-S") ||
            upperName.hasPrefix("DC-G") ||
            upperName.hasPrefix("DC-B")

        guard hasLumixService || hasPanasonicManufacturerData || nameLooksLikeLumix else {
            return
        }

        let rssiValue = rssi.intValue == 127 ? -100 : rssi.intValue
        let item = LumixDiscoveredCamera(
            id: peripheral.identifier,
            name: cleanedName ?? "LUMIX 相机",
            rawName: rawName,
            rssi: rssiValue,
            isPairingMode: isPairingMode,
            hasLumixService: hasLumixService,
            hasPanasonicManufacturerData: hasPanasonicManufacturerData,
            addressToken: addressToken,
            manufacturerDataHex: manufacturerData?.lumixHexString,
            lastSeen: Date()
        )

        discoveredPeripherals[peripheral.identifier] = peripheral
        discoveredByID[peripheral.identifier] = item
        publishDiscoveredCameras()

        if loggedDiscoveryIDs.insert(peripheral.identifier).inserted {
            let serviceList = serviceUUIDs.map(\.uuidString).joined(separator: ",")
            let mfgSummary = manufacturerData?.lumixHexString ?? "无"
            log(
                "发现相机 \(item.name) · RSSI \(rssiValue) dBm · 配对态=\(isPairingMode) · 服务=[\(serviceList)] · 厂商=[\(mfgSummary)]"
            )
        }
    }

    private func handleStandbyDiscover(
        _ central: CBCentralManager,
        peripheral: CBPeripheral,
        advertisementData: [String: Any],
        rssi: NSNumber
    ) {
        guard targetPeripheralID != nil, !isPaused, !isConnected else {
            stopStandbyScan()
            return
        }

        let serviceUUIDs =
            (advertisementData[CBAdvertisementDataServiceUUIDsKey] as? [CBUUID] ?? []) +
            (advertisementData[CBAdvertisementDataOverflowServiceUUIDsKey] as? [CBUUID] ?? [])
        let manufacturerData =
            advertisementData[CBAdvertisementDataManufacturerDataKey] as? Data
        let panasonicInfo = Self.parsePanasonicManufacturerData(manufacturerData)
        let connectable =
            (advertisementData[CBAdvertisementDataIsConnectable] as? NSNumber)?.boolValue
        let rawName =
            (advertisementData[CBAdvertisementDataLocalNameKey] as? String) ?? peripheral.name
        let cleanName = Self.cleanAdvertisedName(rawName) ?? rawName ?? "无"
        let shortID = String(peripheral.identifier.uuidString.prefix(8))

        let matchedByID = peripheral.identifier == targetPeripheralID
        let matchedByToken =
            targetAddressToken != nil &&
            panasonicInfo.addressToken == targetAddressToken
        let matchedByUnboundASK =
            targetAddressToken == nil &&
            serviceUUIDs.contains(LumixBLEUUIDs.advertisingService) &&
            panasonicInfo.isPanasonic
        let isLumixAdvertisement =
            matchedByID ||
            matchedByToken ||
            matchedByUnboundASK ||
            serviceUUIDs.contains(LumixBLEUUIDs.advertisingService) ||
            panasonicInfo.isPanasonic
        if isLumixAdvertisement, standbyLoggedIDs.insert(peripheral.identifier).inserted {
            let serviceList = serviceUUIDs.map(\.uuidString).joined(separator: ",")
            let mfgSummary = manufacturerData?.lumixHexString ?? "无"
            log(
                "后台监听发现相机 id=\(shortID) name=\(cleanName) connectable=\(connectable.map(String.init) ?? "nil") RSSI=\(rssi.intValue) services=[\(serviceList)] mfg=[\(mfgSummary)]"
            )
        }

        guard matchedByID || matchedByToken || matchedByUnboundASK else {
            return
        }

        let discoveredToken = panasonicInfo.addressToken
        if let until = yieldUntil {
            if Date() < until {
                // 让出期间不发起连接，但仍同步更新相机轮换后的最新随机地址，
                // 避免用户手动恢复连接或让出到期时对着旧地址空等。
                if let discoveredToken, targetAddressToken != discoveredToken {
                    targetAddressToken = discoveredToken
                }
                if !matchedByID || discoveredToken != nil {
                    targetPeripheralID = peripheral.identifier
                    delegate?.bleManager(
                        self,
                        didResolvePeripheralID: peripheral.identifier,
                        addressToken: discoveredToken
                    )
                    if !matchedByID {
                        log("让出期间已记录相机新随机地址，恢复连接时将直接重连。")
                    }
                }
                return
            }
            yieldUntil = nil
            log("让出时间已满，后台检测到目标相机广播，自动恢复连接。")
            delegate?.bleManagerDidEndYield(self)
        }

        stopStandbyScan()
        if let previous = self.peripheral, previous.identifier != peripheral.identifier {
            central.cancelPeripheralConnection(previous)
        }
        if let discoveredToken, targetAddressToken != discoveredToken {
            targetAddressToken = discoveredToken
        }
        if !matchedByID || discoveredToken != nil {
            targetPeripheralID = peripheral.identifier
            delegate?.bleManager(
                self,
                didResolvePeripheralID: peripheral.identifier,
                addressToken: discoveredToken
            )
            if !matchedByID {
                log("相机切换随机地址，已通过广播自动认回。")
            }
        }
        self.peripheral = peripheral
        peripheral.delegate = self
        if peripheral.state == .connected {
            beginConnection(with: peripheral)
        } else {
            log("发现目标相机，自动发起 BLE 连接。")
            central.connect(peripheral, options: nil)
            scheduleStandbyScanResume(after: 10)
        }
    }

    private static func parsePanasonicManufacturerData(
        _ data: Data?
    ) -> (isPanasonic: Bool, isPairingMode: Bool, addressToken: String?) {
        guard let data, data.count >= 2 else {
            return (false, false, nil)
        }
        let base = data.startIndex
        let companyID = UInt16(data[base]) | (UInt16(data[base + 1]) << 8)
        guard companyID == LumixBLEConstants.panasonicCompanyIdentifier else {
            return (false, false, nil)
        }

        let payload = data.dropFirst(2)
        let isPairingMode = payload.contains(0x03)
        let token: String?
        if payload.count == 6 {
            let suffix = Data(payload.dropFirst(2))
            token = suffix.lumixHexString
        } else {
            token = nil
        }
        return (true, isPairingMode, token)
    }

    private func publishDiscoveredCameras() {
        let sorted = discoveredByID.values.sorted { lhs, rhs in
            let lhsStrong = lhs.hasLumixService || lhs.hasPanasonicManufacturerData
            let rhsStrong = rhs.hasLumixService || rhs.hasPanasonicManufacturerData
            if lhsStrong != rhsStrong {
                return lhsStrong
            }
            if lhs.isPairingMode != rhs.isPairingMode {
                return lhs.isPairingMode
            }
            if lhs.rssi != rhs.rssi {
                return lhs.rssi > rhs.rssi
            }
            return lhs.name < rhs.name
        }
        discoveredCameras = sorted
        delegate?.bleManager(self, didUpdateDiscoveredCameras: sorted)
    }

    private static func cleanAdvertisedName(_ rawName: String?) -> String? {
        guard let rawName, !rawName.isEmpty else {
            return nil
        }

        var bytes = Array(rawName.utf8)
        // LUMIX 相机广播的 Local Name 末尾常附带 0x0A ('\n') + 1 字节状态/机型码。
        if bytes.count >= 2, bytes[bytes.count - 2] == 0x0A {
            bytes.removeLast(2)
        }

        let decoded = String(bytes: bytes, encoding: .utf8) ?? rawName
        let cleaned = decoded
            .replacingOccurrences(of: "\0", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return cleaned.isEmpty ? nil : cleaned
    }

    private func handleWillRestoreState(
        _ central: CBCentralManager,
        dict: [String: Any]
    ) {
        if let restoredScanServices = dict[
            CBCentralManagerRestoredStateScanServicesKey
        ] as? [CBUUID], !restoredScanServices.isEmpty {
            isStandbyScanActive = true
            log("已接管系统恢复的后台蓝牙广播监听。")
        }

        guard let restored = dict[
            CBCentralManagerRestoredStatePeripheralsKey
        ] as? [CBPeripheral], !restored.isEmpty else {
            return
        }

        guard let targetPeripheralID,
              let selected = restored.first(where: {
                  $0.identifier == targetPeripheralID
              }) else {
            log("系统恢复的外设与已绑定相机不匹配，等待蓝牙就绪后取消恢复连接。")
            if central.state == .poweredOn {
                for restoredPeripheral in restored {
                    central.cancelPeripheralConnection(restoredPeripheral)
                }
                scheduleReconnect(after: 1)
            } else {
                pendingCancelPeripherals.append(contentsOf: restored)
            }
            return
        }

        let unmatched = restored.filter { $0.identifier != targetPeripheralID }
        if !unmatched.isEmpty {
            if central.state == .poweredOn {
                for extraPeripheral in unmatched {
                    central.cancelPeripheralConnection(extraPeripheral)
                }
            } else {
                pendingCancelPeripherals.append(contentsOf: unmatched)
            }
        }

        peripheral = selected
        selected.delegate = self
        log("已接管系统恢复的相机连接。")

        expireYieldIfNeeded()
        if isPaused || isYielding {
            if central.state == .poweredOn {
                central.cancelPeripheralConnection(selected)
                if isPaused {
                    stopStandbyScan()
                } else {
                    startStandbyScan()
                }
            } else {
                pendingCancelPeripherals.append(selected)
            }
            setConnectionState(.paused)
            return
        }

        if central.state == .poweredOn {
            usePeripheral(selected, central: central)
        }
    }

    private func handleDidConnect(
        _ central: CBCentralManager,
        peripheral: CBPeripheral
    ) {
        expireYieldIfNeeded()
        guard peripheral.identifier == targetPeripheralID, !isPaused, !isYielding else {
            central.cancelPeripheralConnection(peripheral)
            return
        }

        self.peripheral = peripheral
        log("BLE 物理链路已连接，开始发现 GATT 服务。")
        beginConnection(with: peripheral)
    }

    private func handleDidFailToConnect(
        _ central: CBCentralManager,
        peripheral: CBPeripheral,
        error: Error?
    ) {
        guard peripheral.identifier == targetPeripheralID else {
            return
        }

        if let error {
            report(error)
        }
        isFailingConnection = false
        expireYieldIfNeeded()
        if isPaused || isYielding {
            setConnectionState(.paused)
            if isYielding {
                startStandbyScan()
            }
            return
        }
        setConnectionState(.waitingForCamera)
        scheduleReconnect(after: 2)
    }

    private func handleDidDisconnect(
        _ central: CBCentralManager,
        peripheral: CBPeripheral,
        error: Error?
    ) {
        guard peripheral.identifier == targetPeripheralID else {
            return
        }

        resetPeripheralSession()
        isFailingConnection = false
        expireYieldIfNeeded()

        if isPaused {
            setConnectionState(.paused)
            log("蓝牙连接已释放，保持暂停状态。")
            return
        }

        if isYielding {
            setConnectionState(.paused)
            startStandbyScan()
            log("蓝牙连接已让出，保留低功耗被动监听等待到期自动恢复。")
            return
        }

        setConnectionState(.waitingForCamera)

        if let error {
            log("相机断开：\(error.localizedDescription)")
        } else {
            log("相机已断开，重新挂起系统级连接。")
        }

        guard targetPeripheralID != nil else {
            setConnectionState(.idle)
            return
        }

        let delay = nextReconnectDelay
        nextReconnectDelay = 0
        scheduleReconnect(after: delay)
    }

    private func handleDidDiscoverServices(
        _ peripheral: CBPeripheral,
        error: Error?
    ) {
        guard self.peripheral === peripheral else {
            return
        }
        if let error {
            failConnection(error)
            return
        }

        guard let service = peripheral.services?.first(where: {
            $0.uuid == LumixBLEUUIDs.gattService
        }) else {
            let discoveredList = (peripheral.services ?? [])
                .map(\.uuid.uuidString)
                .joined(separator: ",")
            failConnection(
                LumixBLEError.handshakeFailed(
                    "未发现 LUMIX GATT 服务（已发现：\(discoveredList.isEmpty ? "无" : discoveredList)）"
                )
            )
            return
        }

        primaryService = service
        log("已发现 LUMIX GATT 服务，开始发现特征。")
        setConnectionState(.discoveringCharacteristics)
        peripheral.discoverCharacteristics(nil, for: service)
    }

    private func handleDidDiscoverCharacteristics(
        _ peripheral: CBPeripheral,
        service: CBService,
        error: Error?
    ) {
        guard self.peripheral === peripheral,
              service.uuid == LumixBLEUUIDs.gattService else {
            return
        }
        if let error {
            failConnection(error)
            return
        }

        characteristics.removeAll()
        for characteristic in service.characteristics ?? [] {
            characteristics[characteristic.uuid] = characteristic
        }

        let required: [(CBUUID, String)] = [
            (LumixBLEUUIDs.initialInform, "INITIAL_INFORM"),
            (LumixBLEUUIDs.appUUID, "APP_UUID"),
            (LumixBLEUUIDs.appInfo, "APP_INFO"),
            (LumixBLEUUIDs.friendlyName, "FRIENDLY_NAME"),
            (LumixBLEUUIDs.gpsActionNotification, "GPS_ACTION_NOTIFICATION"),
            (LumixBLEUUIDs.gpsActionStartCommand, "GPS_ACTION_START_CMD"),
            (LumixBLEUUIDs.gpsInformation, "GPS_INFORMATION")
        ]
        for (uuid, name) in required where characteristics[uuid] == nil {
            failConnection(LumixBLEError.missingCharacteristic(name))
            return
        }

        log("已发现 \(characteristics.count) 个 GATT 特征，开始开启通知与身份握手。")
        let inspectList: [(CBUUID, String)] = [
            (LumixBLEUUIDs.gpsInformation, "GPS_INFO"),
            (LumixBLEUUIDs.gpsActionStartCommand, "GPS_CMD"),
            (LumixBLEUUIDs.gpsActionNotification, "GPS_NOTIFY"),
            (LumixBLEUUIDs.timeInformation, "TIME_INFO"),
            (LumixBLEUUIDs.apState, "AP_STATE"),
            (LumixBLEUUIDs.cameraOperateNotification, "CAM_OP"),
            (LumixBLEUUIDs.currentSSID, "CURRENT_SSID"),
            (LumixBLEUUIDs.actionMode, "ACTION_MODE"),
            (LumixBLEUUIDs.actionModeResult, "ACTION_MODE_RESULT"),
            (LumixBLEUUIDs.shutterActionCommand, "SHUTTER_CMD"),
            (LumixBLEUUIDs.shutterActionResult, "SHUTTER_RESULT"),
            (LumixBLEUUIDs.sdCardSlotsInfo, "SD_SLOTS"),
            (LumixBLEUUIDs.sdCardRemovedNotify, "SD_REMOVED"),
            (LumixBLEUUIDs.wifiSSID, "WIFI_SSID"),
            (LumixBLEUUIDs.wifiPassword, "WIFI_PASSWORD"),
            (LumixBLEUUIDs.certificateFingerprint, "CER_FINGERPRINT")
        ]
        let propSummary = inspectList.compactMap { uuid, label -> String? in
            guard let char = characteristics[uuid] else { return nil }
            return "\(label)=\(Self.describeProperties(char.properties))"
        }.joined(separator: ", ")
        if !propSummary.isEmpty {
            log("特征属性：\(propSummary)")
        }
        setConnectionState(.handshaking)
        enableNotifications()
        beginHandshake()
    }

    private func enableNotifications() {
        let notifyCharacteristics = characteristics.values
            .filter {
                $0.properties.contains(.notify) ||
                $0.properties.contains(.indicate)
            }
            .sorted { $0.uuid.uuidString < $1.uuid.uuidString }

        for characteristic in notifyCharacteristics {
            let uuid = characteristic.uuid
            enqueue(.setNotify(characteristic, true)) { [weak self] result in
                if case .failure(let error) = result {
                    let isMissingCCCD = (error as? CBATTError)?.code == .attributeNotFound
                    if !isMissingCCCD {
                        self?.log(
                            "开启 \(LumixBLEUUIDs.displayName(for: uuid)) 通知失败：\(error.localizedDescription)"
                        )
                    }
                }
            }
        }
    }

    private func handleDidUpdateValue(
        _ peripheral: CBPeripheral,
        characteristic: CBCharacteristic,
        error: Error?
    ) {
        guard self.peripheral === peripheral else {
            return
        }

        if let request = activeRequest,
           case .read(let activeCharacteristic) = request.kind,
           activeCharacteristic.uuid == characteristic.uuid {
            if let error {
                completeActiveRequest(with: .failure(error))
            } else {
                completeActiveRequest(with: .success(characteristic.value))
            }
            return
        }

        handleNotification(characteristic: characteristic, error: error)
    }

    private func handleDidWriteValue(
        _ peripheral: CBPeripheral,
        characteristic: CBCharacteristic,
        error: Error?
    ) {
        guard self.peripheral === peripheral,
              let request = activeRequest,
              case .write(let activeCharacteristic, _, let type) = request.kind,
              type == .withResponse,
              activeCharacteristic.uuid == characteristic.uuid else {
            return
        }

        if let error {
            completeActiveRequest(with: .failure(error))
        } else {
            completeActiveRequest(with: .success(nil))
        }
    }

    private func handleDidUpdateNotificationState(
        _ peripheral: CBPeripheral,
        characteristic: CBCharacteristic,
        error: Error?
    ) {
        guard self.peripheral === peripheral,
              let request = activeRequest,
              case .setNotify(let activeCharacteristic, _) = request.kind,
              activeCharacteristic.uuid == characteristic.uuid else {
            return
        }

        if let error {
            completeActiveRequest(with: .failure(error))
        } else {
            completeActiveRequest(with: .success(nil))
        }
    }
}

extension LumixBLEManager: ShutterCommandTransport {
    var isShutterSupported: Bool {
        hasCharacteristic(LumixBLEUUIDs.shutterActionCommand)
    }

    var shutterCommandProperties: String? {
        describeProperties(for: LumixBLEUUIDs.shutterActionCommand)
    }

    @discardableResult
    func sendShutterCommand(
        _ command: LumixShutterCommand,
        completion: @escaping (Result<Void, Error>) -> Void
    ) -> Bool {
        writeCharacteristic(
            LumixBLEUUIDs.shutterActionCommand,
            data: Data([command.rawValue])
        ) { result in
            completion(result.map { _ in () })
        }
    }
}

extension LumixBLEManager: CBCentralManagerDelegate {
    nonisolated func centralManagerDidUpdateState(_ central: CBCentralManager) {
        MainActor.assumeIsolated {
            handleCentralDidUpdateState(central)
        }
    }

    nonisolated func centralManager(
        _ central: CBCentralManager,
        willRestoreState dict: [String: Any]
    ) {
        MainActor.assumeIsolated {
            handleWillRestoreState(central, dict: dict)
        }
    }

    nonisolated func centralManager(
        _ central: CBCentralManager,
        didDiscover peripheral: CBPeripheral,
        advertisementData: [String: Any],
        rssi RSSI: NSNumber
    ) {
        MainActor.assumeIsolated {
            handleDidDiscover(
                central,
                peripheral: peripheral,
                advertisementData: advertisementData,
                rssi: RSSI
            )
        }
    }

    nonisolated func centralManager(
        _ central: CBCentralManager,
        didConnect peripheral: CBPeripheral
    ) {
        MainActor.assumeIsolated {
            handleDidConnect(central, peripheral: peripheral)
        }
    }

    nonisolated func centralManager(
        _ central: CBCentralManager,
        didFailToConnect peripheral: CBPeripheral,
        error: Error?
    ) {
        MainActor.assumeIsolated {
            handleDidFailToConnect(central, peripheral: peripheral, error: error)
        }
    }

    nonisolated func centralManager(
        _ central: CBCentralManager,
        didDisconnectPeripheral peripheral: CBPeripheral,
        error: Error?
    ) {
        MainActor.assumeIsolated {
            handleDidDisconnect(central, peripheral: peripheral, error: error)
        }
    }
}

extension LumixBLEManager: CBPeripheralDelegate {
    nonisolated func peripheral(
        _ peripheral: CBPeripheral,
        didDiscoverServices error: Error?
    ) {
        MainActor.assumeIsolated {
            handleDidDiscoverServices(peripheral, error: error)
        }
    }

    nonisolated func peripheral(
        _ peripheral: CBPeripheral,
        didDiscoverCharacteristicsFor service: CBService,
        error: Error?
    ) {
        MainActor.assumeIsolated {
            handleDidDiscoverCharacteristics(
                peripheral,
                service: service,
                error: error
            )
        }
    }

    nonisolated func peripheral(
        _ peripheral: CBPeripheral,
        didUpdateValueFor characteristic: CBCharacteristic,
        error: Error?
    ) {
        MainActor.assumeIsolated {
            handleDidUpdateValue(
                peripheral,
                characteristic: characteristic,
                error: error
            )
        }
    }

    nonisolated func peripheral(
        _ peripheral: CBPeripheral,
        didWriteValueFor characteristic: CBCharacteristic,
        error: Error?
    ) {
        MainActor.assumeIsolated {
            handleDidWriteValue(
                peripheral,
                characteristic: characteristic,
                error: error
            )
        }
    }

    nonisolated func peripheral(
        _ peripheral: CBPeripheral,
        didUpdateNotificationStateFor characteristic: CBCharacteristic,
        error: Error?
    ) {
        MainActor.assumeIsolated {
            handleDidUpdateNotificationState(
                peripheral,
                characteristic: characteristic,
                error: error
            )
        }
    }
}
