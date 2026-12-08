import Combine
import Foundation
import Network
import NetworkExtension
import UIKit

enum CameraWiFiState: Equatable {
    case idle
    case readingCredentials
    case requestingAP
    case joiningHotspot
    case manualJoinRequired
    case probingGateway
    case authenticating
    case ready
    case failed(String)

    var displayName: String {
        switch self {
        case .idle:
            return "未连接"
        case .readingCredentials:
            return "读取相机 Wi-Fi 凭证"
        case .requestingAP:
            return "请求相机开启 Wi-Fi"
        case .joiningHotspot:
            return "正在加入相机热点"
        case .manualJoinRequired:
            return "需手动连接相机 Wi-Fi"
        case .probingGateway:
            return "正在探测相机地址"
        case .authenticating:
            return "正在鉴权"
        case .ready:
            return "相机 Wi-Fi 已就绪"
        case .failed(let message):
            return message
        }
    }
}

/// BLE 触发相机 Wi-Fi + 双轨入网（`NEHotspotConfigurationManager` 自动 / 无权限手动引导）。
@MainActor
final class CameraWiFiManager: ObservableObject {
    let sessionManager: CameraSessionManager
    let eventLog: EventLogStore
    let httpClient: CameraHTTPSClient

    @Published private(set) var state: CameraWiFiState = .idle
    @Published private(set) var credentials: LumixWiFiCredentials?
    @Published private(set) var gatewayHost: String?
    @Published private(set) var lastError: String?
    @Published private(set) var requiresManualJoin = false

    /// `ACTION_MODE = 0x01`：拉起相机 Wi-Fi AP。
    private let actionModeEnableWiFi: UInt8 = 0x01
    private let apStateEnabled: UInt8 = 0x01
    private let apStateWaitTimeout: TimeInterval = 8
    private let gatewayProbeTimeout: TimeInterval = 6
    private let gatewayProbeAttempts = 6

    private var apStateWaitTask: Task<Void, Never>?
    private var didObserveAPEnabled = false

    init(
        sessionManager: CameraSessionManager,
        eventLog: EventLogStore,
        httpClient: CameraHTTPSClient = CameraHTTPSClient()
    ) {
        self.sessionManager = sessionManager
        self.eventLog = eventLog
        self.httpClient = httpClient
        sessionManager.bleManager.addEventObserver(self)
    }

    var isReady: Bool {
        state == .ready
    }

    /// 上一次建链失败，允许用户重新点击「连接相机相册」重试。
    var isFailedState: Bool {
        if case .failed = state {
            return true
        }
        return false
    }

    // MARK: - 连接

    /// 点击「连接相机相册」时调用。
    func connect() {
        // 建链流程是单向状态机：已完成或正在进行中时必须直接返回。
        // 否则重复点击 / scenePhase 变化会让 requestCameraAP 与探测网关并发跑两遍
        // （真机日志 2026-12-08 22:29 出现过两次「已探测到相机地址」与两次鉴权）。
        guard state == .idle || isFailedState else {
            eventLog.log(
                "相册建链已在进行中（当前状态：\(state.displayName)），忽略重复连接请求。",
                level: .debug,
                category: "Wi-Fi"
            )
            return
        }
        guard sessionManager.isReady else {
            fail("相机蓝牙尚未连接完成。")
            return
        }

        lastError = nil
        requiresManualJoin = false
        sessionManager.beginInAppWiFiWorkflow(reason: "用户点击连接相机相册")
        state = .readingCredentials

        if let cached = sessionManager.wifiCredentials {
            credentials = cached
            requestCameraAP()
            return
        }

        sessionManager.refreshWiFiCredentials { [weak self] result in
            guard let self else {
                return
            }
            switch result {
            case .success(let credentials):
                self.credentials = credentials
                self.eventLog.log(
                    "已读取相机 Wi-Fi 凭证（SSID=\(credentials.ssid)）。",
                    category: "Wi-Fi"
                )
                self.requestCameraAP()
            case .failure(let error):
                self.sessionManager.endInAppWiFiWorkflow(reason: "读取 Wi-Fi 凭证失败")
                self.fail("读取相机 Wi-Fi 凭证失败：\(error.localizedDescription)")
            }
        }
    }

    /// 手动加入相机热点后，用户切回 App 时调用以继续建链。
    func resumeAfterManualJoin() {
        // 仅在「等待用户手动入网」时续跑；`.joiningHotspot` 属于自动建链进行中，
        // 若此时因 scenePhase 变化再次进入会与主流程并发（重复探测网关 + 重复鉴权）。
        guard state == .manualJoinRequired else {
            return
        }
        guard let credentials else {
            fail("尚未读取到相机 Wi-Fi 凭证。")
            return
        }
        requiresManualJoin = false
        state = .probingGateway
        Task { [weak self] in
            guard let self else {
                return
            }
            await self.probeGatewayAndAuthenticate(credentials: credentials)
        }
    }

    /// 断开相册 Wi-Fi 并恢复定位同步。
    func disconnect() {
        apStateWaitTask?.cancel()
        apStateWaitTask = nil

        let ssid = credentials?.ssid
        Task { [weak self] in
            guard let self else {
                return
            }
            if self.state == .ready {
                do {
                    try await self.httpClient.sendCommand("wifioff")
                    self.eventLog.log("已通知相机关闭 Wi-Fi（wifioff）。", category: "Wi-Fi")
                } catch {
                    self.eventLog.log(
                        "发送 wifioff 失败：\(error.localizedDescription)",
                        level: .warning,
                        category: "Wi-Fi"
                    )
                }
            }
            self.httpClient.reset()
            if let ssid {
                NEHotspotConfigurationManager.shared.removeConfiguration(forSSID: ssid)
            }
            self.gatewayHost = nil
            self.state = .idle
            self.sessionManager.endInAppWiFiWorkflow(reason: "用户断开相机 Wi-Fi")
        }
    }

    // MARK: - 内部流程

    private func requestCameraAP() {
        state = .requestingAP
        didObserveAPEnabled = false
        let actionModeProperties = sessionManager.bleManager.describeProperties(
            for: LumixBLEUUIDs.actionMode
        ) ?? "未知"
        eventLog.log(
            "写入 ACTION_MODE=0x\(String(format: "%02X", actionModeEnableWiFi)) 拉起相机 Wi-Fi AP（特征属性：\(actionModeProperties)）。",
            category: "Wi-Fi"
        )

        let dispatched = sessionManager.bleManager.writeActionMode(actionModeEnableWiFi) {
            [weak self] result in
            guard let self else {
                return
            }
            if case .failure(let error) = result {
                self.sessionManager.endInAppWiFiWorkflow(reason: "写 ACTION_MODE 失败")
                self.fail("请求相机开启 Wi-Fi 失败：\(error.localizedDescription)")
            }
        }

        guard dispatched else {
            sessionManager.endInAppWiFiWorkflow(reason: "写 ACTION_MODE 失败")
            fail("相机未提供 ACTION_MODE 特征。")
            return
        }

        apStateWaitTask?.cancel()
        apStateWaitTask = Task { @MainActor [weak self] in
            guard let self else {
                return
            }
            let startedAt = Date()
            let deadline = Date().addingTimeInterval(self.apStateWaitTimeout)
            while !Task.isCancelled, Date() < deadline {
                if self.didObserveAPEnabled || self.sessionManager.apState == self.apStateEnabled {
                    break
                }
                try? await Task.sleep(nanoseconds: 200_000_000)
            }
            guard !Task.isCancelled else {
                return
            }
            guard self.didObserveAPEnabled ||
                    self.sessionManager.apState == self.apStateEnabled else {
                self.sessionManager.endInAppWiFiWorkflow(reason: "等待 AP_STATE 超时")
                self.fail(
                    "相机未在 \(Int(self.apStateWaitTimeout)) 秒内开启 Wi-Fi（当前 AP_STATE=\(self.sessionManager.apState.map { String(format: "0x%02X", $0) } ?? "未收到")）。"
                )
                return
            }
            self.eventLog.log(
                "相机 Wi-Fi AP 已开启（等待 \(Int(Date().timeIntervalSince(startedAt) * 1000))ms）。",
                category: "Wi-Fi"
            )
            await self.joinHotspot()
        }
    }

    private func joinHotspot() async {
        guard let credentials else {
            fail("尚未读取到相机 Wi-Fi 凭证。")
            return
        }

        state = .joiningHotspot
        let configuration = NEHotspotConfiguration(
            ssid: credentials.ssid,
            passphrase: credentials.password,
            isWEP: false
        )
        configuration.joinOnce = true

        do {
            try await NEHotspotConfigurationManager.shared.apply(configuration)
            eventLog.log("已通过系统热点配置加入 \(credentials.ssid)。", category: "Wi-Fi")
        } catch {
            // 无 HotspotConfiguration 权限（免费签名 / 未签名重签）时降级为手动引导。
            requiresManualJoin = true
            state = .manualJoinRequired
            let nsError = error as NSError
            eventLog.log(
                "自动加入相机热点失败，切换为手动引导：\(error.localizedDescription)（domain=\(nsError.domain) code=\(nsError.code)）。",
                level: .warning,
                category: "Wi-Fi"
            )
            return
        }

        state = .probingGateway
        await probeGatewayAndAuthenticate(credentials: credentials)
    }

    private func probeGatewayAndAuthenticate(
        credentials: LumixWiFiCredentials
    ) async {
        guard let host = await detectGatewayHost() else {
            fail(
                "未探测到相机地址（已尝试 \(gatewayProbeAttempts) 轮 × 候选 192.168.54.1 与 en0 网关），请确认已连接相机 Wi-Fi。"
            )
            return
        }
        gatewayHost = host
        eventLog.log("已探测到相机地址 \(host)。", category: "Wi-Fi")

        guard let baseURL = URL(string: "https://\(host)/") else {
            fail("相机地址无效：\(host)")
            return
        }

        httpClient.configure(
            baseURL: baseURL,
            pinnedFingerprint: credentials.certificateFingerprint
        )
        eventLog.log(
            "已配置 HTTPS：base=\(baseURL.absoluteString)，证书指纹=\(credentials.certificateFingerprint.lumixHexString)。",
            category: "Wi-Fi"
        )

        state = .authenticating
        do {
            let deviceName = await MainActor.run {
                UIDevice.current.name
            }
            _ = try await httpClient.authenticate(
                appInfo: LumixBLEConstants.appInfoText,
                uuid: sessionManager.clientUUID.uuidString,
                friendlyName: deviceName.isEmpty ? "Lumix Geo" : deviceName
            )
            state = .ready
            sessionManager.markInAppWiFiConnected(reason: "HTTPS 鉴权成功")
            eventLog.log(
                "相机相册鉴权成功（Authorization 头格式：\(httpClient.authorizationHeaderFormat)）。",
                category: "Wi-Fi"
            )
        } catch {
            fail("相机鉴权失败：\(error.localizedDescription)")
        }
    }

    private func detectGatewayHost() async -> String? {
        let candidates = ["192.168.54.1"] + Self.en0GatewayCandidates()
        for attempt in 0..<gatewayProbeAttempts {
            for candidate in candidates {
                if await Self.canReach(host: candidate, timeout: gatewayProbeTimeout) {
                    return candidate
                }
            }
            if attempt < gatewayProbeAttempts - 1 {
                try? await Task.sleep(nanoseconds: 500_000_000)
            }
        }
        return nil
    }

    private static func canReach(host: String, timeout: TimeInterval) async -> Bool {
        guard let port = NWEndpoint.Port(rawValue: 443) else {
            return false
        }
        let connection = NWConnection(
            host: NWEndpoint.Host(host),
            port: port,
            using: .tcp
        )
        return await withCheckedContinuation { continuation in
            let queue = DispatchQueue(label: "lumixgeo.gateway.probe")
            let resumed = ManagedAtomicFlag()
            connection.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    if resumed.trySet() {
                        connection.cancel()
                        continuation.resume(returning: true)
                    }
                case .failed, .cancelled:
                    if resumed.trySet() {
                        connection.cancel()
                        continuation.resume(returning: false)
                    }
                default:
                    break
                }
            }
            connection.start(queue: queue)
            queue.asyncAfter(deadline: .now() + timeout) {
                if resumed.trySet() {
                    connection.cancel()
                    continuation.resume(returning: false)
                }
            }
        }
    }

    /// 从 `en0` 接口路由表读取网关地址候选（相机热点常见为 192.168.54.1）。
    private static func en0GatewayCandidates() -> [String] {
        var addresses: [String] = []
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else {
            return addresses
        }
        defer {
            freeifaddrs(first)
        }

        var pointer: UnsafeMutablePointer<ifaddrs>? = first
        while let current = pointer {
            let interface = current.pointee
            let name = String(cString: interface.ifa_name)
            if name == "en0",
               interface.ifa_addr.pointee.sa_family == UInt8(AF_INET) {
                var hostname = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                if getnameinfo(
                    interface.ifa_addr,
                    socklen_t(interface.ifa_addr.pointee.sa_len),
                    &hostname,
                    socklen_t(hostname.count),
                    nil,
                    0,
                    NI_NUMERICHOST
                ) == 0 {
                    let address = String(cString: hostname)
                    let parts = address.split(separator: ".")
                    if parts.count == 4 {
                        // 相机热点网段网关通常为 x.x.x.1。
                        let gateway = "\(parts[0]).\(parts[1]).\(parts[2]).1"
                        if !addresses.contains(gateway) {
                            addresses.append(gateway)
                        }
                    }
                }
            }
            pointer = interface.ifa_next
        }
        return addresses
    }

    private func fail(_ message: String) {
        lastError = message
        state = .failed(message)
        eventLog.log(message, level: .error, category: "Wi-Fi")
    }
}

extension CameraWiFiManager: LumixBLEEventObserver {
    func bleManager(_ manager: LumixBLEManager, didReceiveAPState state: UInt8) {
        if state == apStateEnabled {
            didObserveAPEnabled = true
        }
    }

    func bleManager(
        _ manager: LumixBLEManager,
        didChangeConnectionState state: LumixBLEConnectionState
    ) {
        switch state {
        case .idle, .paused, .bluetoothUnavailable, .waitingForCamera:
            if self.state != .idle {
                apStateWaitTask?.cancel()
                apStateWaitTask = nil
                httpClient.reset()
                gatewayHost = nil
                self.state = .idle
                requiresManualJoin = false
            }
        default:
            break
        }
    }
}

/// 轻量一次性标记，避免 `withCheckedContinuation` 被重复恢复。
private final class ManagedAtomicFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var isSet = false

    func trySet() -> Bool {
        lock.lock()
        defer {
            lock.unlock()
        }
        guard !isSet else {
            return false
        }
        isSet = true
        return true
    }
}
