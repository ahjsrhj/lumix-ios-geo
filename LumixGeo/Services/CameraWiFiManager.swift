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
    /// 相机热点 / 鉴权曾经可用，但链路已被确认中断（相机断电、热点被关、系统切走 Wi-Fi）。
    /// 与 `.idle` 区分开：界面需要明确告诉用户「相机已断开」并提供重连入口。
    case linkLost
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
        case .linkLost:
            return "相机连接已中断"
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
    @Published private(set) var isAutoReconnecting = false
    /// 相机 Wi-Fi 会话代次：每次重置 HTTPS 客户端时递增，供监看快照隔离跨会话迟到 401/错误。
    private(set) var sessionGeneration: UInt64 = 0
    /// 同步断链 / 重连前置回调：在 `httpClient.reset()` 与状态离态前同步触发，让实时监看立即关闭 UDP socket，不在死链上盲等 HTTP 停流。
    var onImmediateLinkDrop: (() -> Void)?

    /// `ACTION_MODE = 0x01`：拉起相机 Wi-Fi AP。
    private let actionModeEnableWiFi: UInt8 = 0x01
    /// `ACTION_MODE = 0x00`：退出动作模式并收回相机 AP，用于清理残留会话。
    private let actionModeRelease: UInt8 = 0x00
    private let apStateEnabled: UInt8 = 0x01
    /// `ACTION_MODE_RESULT = 0x00`：相机已接受动作模式并开始拉起 Wi-Fi。
    /// `ACTION_MODE_RESULT = 0x01`：相机拒绝动作模式（LUMIX Lab `z5/C3955p2.java` 弹
    /// `ACTION_MODE_RESULT_FAILED_DIALOG_FRAGMENT` 并中止连接）。
    ///
    /// 注意：`AP_STATE = 0x01` 才是推进到「连热点 + `/auth`」的触发信号
    /// （`CameraWifiConnectFragment.java:539-579`）；`ACTION_MODE_RESULT = 0x00` 仅表示无错。
    private let actionModeSucceeded: UInt8 = 0x00
    private let actionModeFailed: UInt8 = 0x01
    private let apStateWaitTimeout: TimeInterval = 8
    private let gatewayProbeTimeout: TimeInterval = 6
    private let gatewayProbeAttempts = 6
    /// LUMIX Lab `z5/C4024w2.java:99`：首次 `/auth` 返回业务失败（无 `AuthToken`）时等待 5 秒后重试一次。
    private let authRetryDelayNanoseconds: UInt64 = 5_000_000_000

    private var apStateWaitTask: Task<Void, Never>?
    private var didObserveAPEnabled = false
    private var didObserveActionModeSucceeded = false
    private var didObserveActionModeFailed = false
    private var linkCheckTask: Task<Void, Never>?
    private var autoReconnectTask: Task<Void, Never>?
    private var disconnectTask: Task<Void, Never>?
    private var disconnectTaskToken: UInt64 = 0
    /// 单轮异常只自动重连一次，防止无线循环。
    private var hasAttemptedAutoReconnect = false
    /// 系统网络可达性监听：对应 LUMIX Lab 的 `ConnectivityManager.NetworkCallback`。
    ///
    /// LUMIX Lab 3.1.0 反编译确认它**没有任何 HTTP 轮询看门狗**，断链完全由系统网络事件驱动：
    /// - `I5/b.java` / `z5/C3984s2.java`：`NetworkCallback.onLost` → 清 authToken、置 `WIFI_UNCONNECTED`、清相册缓存；
    /// - `z5/A2.java`：`WIFI_STATE_CHANGED`（`wifi_state == 3` 已关闭）广播；
    /// - `MainActivity.java:184` `f0()`：BLE 断开时连带拆除 Wi-Fi 会话。
    ///
    /// 因此这里用 `NWPathMonitor` 取代轮询：系统级事件零开销，也不会在批量下载期间
    /// 额外插入请求打断相机的嵌入式 HTTPS 服务。
    private var pathMonitor: NWPathMonitor?
    private let pathMonitorQueue = DispatchQueue(label: "lumixgeo.wifi.path")
    /// 最近一次已知的网络可达性，避免同一事件重复处理。
    private var isNetworkReachable = true

    init(
        sessionManager: CameraSessionManager,
        eventLog: EventLogStore,
        httpClient: CameraHTTPSClient = CameraHTTPSClient()
    ) {
        self.sessionManager = sessionManager
        self.eventLog = eventLog
        self.httpClient = httpClient
        // 让 HTTPS 层把相机原始响应写进诊断日志（`/auth` 的 400 无法从错误码表反推）。
        httpClient.eventLogHandler = { message, category in
            Task { @MainActor in
                eventLog.log(message, level: .warning, category: category)
            }
        }
        sessionManager.bleManager.addEventObserver(self)
    }

    var isReady: Bool {
        state == .ready
    }

    /// 上一次建链失败，允许用户重新点击「连接相机相册」重试。
    var isFailedState: Bool {
        switch state {
        case .failed, .linkLost:
            return true
        default:
            return false
        }
    }

    // MARK: - 连接

    /// 点击「连接相机相册」时调用。
    func connect() {
        autoReconnectTask?.cancel()
        autoReconnectTask = nil
        hasAttemptedAutoReconnect = false
        isAutoReconnecting = false
        beginConnectFlow(reason: "用户点击连接相机相册")
    }

    private func beginConnectFlow(reason: String) {
        // 建链流程是单向状态机：已完成或正在进行中时必须直接返回。
        // 否则重复点击 / scenePhase 变化会让 requestCameraAP 与探测网关并发跑两遍
        // （真机日志 2026-12-08 22:29 出现过两次「已探测到相机地址」与两次鉴权）。
        guard state == .idle || isFailedState || isAutoReconnecting, disconnectTask == nil else {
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
        apStateWaitTask?.cancel()
        apStateWaitTask = nil
        linkCheckTask?.cancel()
        linkCheckTask = nil
        stopNetworkMonitoring()
        // 重新建链前必须先同步通知监看收口并清掉上一轮的鉴权令牌与在飞请求，否则会带着失效 token 直接失败。
        onImmediateLinkDrop?()
        resetHTTPClientSession()
        if let ssid = credentials?.ssid {
            NEHotspotConfigurationManager.shared.removeConfiguration(forSSID: ssid)
        }
        gatewayHost = nil
        sessionManager.beginInAppWiFiWorkflow(reason: reason)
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
        apStateWaitTask?.cancel()
        apStateWaitTask = Task { [weak self] in
            guard let self else {
                return
            }
            await self.probeGatewayAndAuthenticate(credentials: credentials)
        }
    }

    /// 断开相册 Wi-Fi 并恢复定位同步。
    func disconnect() {
        _ = ensureDisconnectTask()
    }

    /// 防重入异步断开相册 Wi-Fi：等待 `wifioff`（若当前已就绪）与会话复位完成后再返回，
    /// 供协调器在实时监看停流后按顺序串行执行断链，避免并发重复发送 `wifioff`。
    func disconnectAndWait() async {
        let task = ensureDisconnectTask()
        await task.value
    }

    private func ensureDisconnectTask() -> Task<Void, Never> {
        if let existing = disconnectTask {
            return existing
        }

        let previousState = state
        autoReconnectTask?.cancel()
        autoReconnectTask = nil
        hasAttemptedAutoReconnect = false
        isAutoReconnecting = false
        apStateWaitTask?.cancel()
        apStateWaitTask = nil
        linkCheckTask?.cancel()
        linkCheckTask = nil
        stopNetworkMonitoring()

        let ssid = credentials?.ssid
        disconnectTaskToken &+= 1
        let token = disconnectTaskToken
        let task = Task { @MainActor [weak self] in
            guard let self else {
                return
            }
            defer {
                if self.disconnectTaskToken == token {
                    self.disconnectTask = nil
                }
            }
            if previousState == .ready {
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
            } else if Self.shouldReleaseAPOnDisconnect(from: previousState) {
                self.releaseCameraAP(reason: "用户取消连接相机 Wi-Fi")
            }
            guard !Task.isCancelled else {
                return
            }
            self.resetHTTPClientSession()
            if let ssid {
                NEHotspotConfigurationManager.shared.removeConfiguration(forSSID: ssid)
            }
            self.gatewayHost = nil
            self.lastError = nil
            self.requiresManualJoin = false
            self.state = .idle
            self.sessionManager.endInAppWiFiWorkflow(reason: "用户断开相机 Wi-Fi")
        }
        disconnectTask = task
        return task
    }

    private func resetHTTPClientSession() {
        sessionGeneration &+= 1
        httpClient.reset()
    }

    // MARK: - 内部流程

    /// 启动系统网络可达性监听（对应 LUMIX Lab 的 `NetworkCallback`）。
    ///
    /// 只在会话就绪期间开启；系统判定 Wi-Fi 不可用时立刻回落到「相机已断开」。
    private func startNetworkMonitoring() {
        guard pathMonitor == nil else {
            return
        }
        let monitor = NWPathMonitor()
        pathMonitor = monitor
        monitor.pathUpdateHandler = { [weak self] path in
            let isReachable = path.status == .satisfied
            Task { @MainActor [weak self] in
                guard let self else {
                    return
                }
                guard isReachable != self.isNetworkReachable else {
                    return
                }
                self.isNetworkReachable = isReachable
                guard !isReachable, self.state == .ready else {
                    return
                }
                self.handleCameraLinkLost(reason: "系统网络不可达")
            }
        }
        monitor.start(queue: pathMonitorQueue)
        eventLog.log(
            "已开启系统网络可达性监听（对应 LUMIX Lab 的 NetworkCallback.onLost）。",
            level: .debug,
            category: "Wi-Fi"
        )
    }

    private func stopNetworkMonitoring() {
        pathMonitor?.cancel()
        pathMonitor = nil
        isNetworkReachable = true
    }

    /// 相册层上报「与相机通信失败」时调用：探测相机是否仍在网，不可达则立刻回落到断连态。
    ///
    /// 之前的问题：相册请求失败只写入 `lastError`，Wi-Fi 状态仍停留在 `.ready`，
    /// 界面既没有回到「相机已断开」，也没有任何重连入口，用户只能杀进程重开。
    func reportCommunicationFailure(reason: String) {
        guard state == .ready else {
            return
        }
        linkCheckTask?.cancel()
        linkCheckTask = Task { @MainActor [weak self] in
            guard let self else {
                return
            }
            let status = await self.verifyCameraLink()
            guard !Task.isCancelled else {
                return
            }
            self.linkCheckTask = nil
            switch status {
            case .healthy, .busy:
                self.eventLog.log(
                    "相机通信异常（\(reason)）后复检通过，链路仍然可用，保留当前相册会话。",
                    level: .debug,
                    category: "Wi-Fi"
                )
                return
            case .lost:
                self.handleCameraLinkLost(reason: "\(reason)后复检失败")
            }
        }
    }

    /// 链路复检结论。
    enum CameraLinkStatus {
        /// 相机在网且鉴权仍然有效。
        case healthy
        /// 相机在网但暂时繁忙（请求超时 / 传输中被打断），不应判定为掉线。
        case busy
        /// 相机已确认不在网，或鉴权已失效。
        case lost
    }

    /// 复检相机链路：TCP:443 不可达即判定掉线；可达时再用轻量 `media/gallery/count` 校验鉴权。
    ///
    /// 关键点：相机嵌入式 HTTPS 服务在批量下载期间可能超时，因此「超时」只能算 busy，
    /// 否则会把正常的繁忙误判为掉线并强行打断用户正在进行的传输。
    ///
    /// 这只是**被动兜底**：常态断链由 `NWPathMonitor`（对应 LUMIX Lab 的 `NetworkCallback.onLost`）
    /// 主动上报，只有相册请求真实失败时才会走到这里做一次性确认，不做周期性轮询。
    private func verifyCameraLink() async -> CameraLinkStatus {
        let host = gatewayHost ?? "192.168.54.1"
        guard await Self.canReach(host: host, timeout: 2) else {
            return .lost
        }
        do {
            _ = try await httpClient.fetchCount()
            return .healthy
        } catch {
            if Self.isTransientBusyError(error) {
                return .busy
            }
            if CameraHTTPSClient.isLinkFailure(error) {
                return .lost
            }
            // 业务层拒绝（例如相机正在处理其他请求）不代表链路断开。
            return .busy
        }
    }

    /// 请求超时 / 连接被相机主动重置属于「相机繁忙」，不计入掉线。
    private static func isTransientBusyError(_ error: Error) -> Bool {
        guard let urlError = Self.underlyingURLError(error) else {
            return false
        }
        switch urlError.code {
        case .timedOut, .networkConnectionLost:
            return true
        default:
            return false
        }
    }

    private static func underlyingURLError(_ error: Error) -> URLError? {
        if let urlError = error as? URLError {
            return urlError
        }
        if case CameraHTTPError.transport(let underlying) = error {
            return underlying as? URLError
        }
        return nil
    }

    /// 相册列表成功加载或恢复后重置自动重连预算。
    func markAlbumSessionHealthy() {
        hasAttemptedAutoReconnect = false
        isAutoReconnecting = false
    }

    /// 相册加载失败（切卡/列表/分页/缩略图不可用）：
    /// 优先静默清理并自动尝试重连一次；若已重连过或蓝牙未就绪，则直接回退到初始连接页。
    func handleAlbumLoadFailure(reason: String) {
        attemptAutomaticReconnectOrFallback(reason: reason)
    }

    /// 相机链路已确认中断：优先自动尝试重连一次，失败后再回退到初始「连接相机相册」界面。
    private func handleCameraLinkLost(reason: String) {
        attemptAutomaticReconnectOrFallback(reason: reason)
    }

    private func attemptAutomaticReconnectOrFallback(reason: String) {
        guard state == .ready || isFailedState else {
            return
        }
        guard autoReconnectTask == nil else {
            return
        }

        if hasAttemptedAutoReconnect || !sessionManager.isReady {
            fallbackToInitialConnectScreen(reason: reason)
            return
        }

        hasAttemptedAutoReconnect = true
        isAutoReconnecting = true
        let previousState = state
        let hadToken = httpClient.authToken != nil
        let ssid = credentials?.ssid

        stopNetworkMonitoring()
        linkCheckTask?.cancel()
        linkCheckTask = nil
        apStateWaitTask?.cancel()
        apStateWaitTask = nil
        // 在离态与重连清理前先同步通知监看立即关掉 UDP socket，避免死链上触发 2s HTTP 停流等待。
        onImmediateLinkDrop?()
        gatewayHost = nil
        requiresManualJoin = false
        lastError = nil
        state = .readingCredentials

        eventLog.log(
            "相册异常（\(reason)），自动尝试重连相机 Wi-Fi。",
            level: .warning,
            category: "Wi-Fi"
        )

        autoReconnectTask = Task { @MainActor [weak self] in
            guard let self else {
                return
            }
            if previousState == .ready, hadToken {
                try? await self.httpClient.sendCommand("wifioff")
            } else if self.sessionManager.isReady {
                self.releaseCameraAP(reason: "自动重连前复位相机 Wi-Fi AP")
            }
            self.resetHTTPClientSession()
            if let ssid {
                NEHotspotConfigurationManager.shared.removeConfiguration(forSSID: ssid)
            }
            try? await Task.sleep(nanoseconds: 800_000_000)
            guard !Task.isCancelled else {
                return
            }
            self.autoReconnectTask = nil
            self.beginConnectFlow(reason: "相册加载失败自动重连")
        }
    }

    private func fallbackToInitialConnectScreen(reason: String) {
        let previousState = state
        let hadToken = httpClient.authToken != nil
        let ssid = credentials?.ssid
        autoReconnectTask?.cancel()
        autoReconnectTask = nil
        apStateWaitTask?.cancel()
        apStateWaitTask = nil
        linkCheckTask?.cancel()
        linkCheckTask = nil
        stopNetworkMonitoring()
        hasAttemptedAutoReconnect = false
        isAutoReconnecting = false

        eventLog.log(
            "自动重连未恢复（\(reason)），已回退到初始连接界面。",
            level: .error,
            category: "Wi-Fi"
        )

        // 先同步通知监看立即关掉 UDP socket，避免状态切回 `.idle` 时走慢速 HTTP 停流。
        onImmediateLinkDrop?()
        gatewayHost = nil
        requiresManualJoin = false
        lastError = reason
        state = .idle
        sessionManager.endInAppWiFiWorkflow(reason: reason)

        Task { @MainActor [weak self] in
            guard let self else {
                return
            }
            if previousState == .ready, hadToken {
                try? await self.httpClient.sendCommand("wifioff")
            } else if self.sessionManager.isReady {
                self.releaseCameraAP(reason: "回退初始连接界面复位相机 Wi-Fi AP")
            }
            self.resetHTTPClientSession()
            if let ssid {
                NEHotspotConfigurationManager.shared.removeConfiguration(forSSID: ssid)
            }
        }
    }

    private func requestCameraAP() {
        state = .requestingAP
        didObserveAPEnabled = false
        didObserveActionModeSucceeded = false
        didObserveActionModeFailed = false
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
                self.fail("请求相机开启 Wi-Fi 失败：\(error.localizedDescription)")
            }
        }

        guard dispatched else {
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
                if self.didObserveActionModeFailed ||
                    self.didObserveAPEnabled ||
                    self.sessionManager.apState == self.apStateEnabled {
                    break
                }
                try? await Task.sleep(nanoseconds: 200_000_000)
            }
            guard !Task.isCancelled else {
                return
            }
            if self.didObserveActionModeFailed {
                self.fail("相机拒绝进入 Wi-Fi 动作模式（ACTION_MODE_RESULT=0x01）。")
                return
            }
            if !self.didObserveActionModeSucceeded {
                self.eventLog.log(
                    "未收到 ACTION_MODE_RESULT=0x00，继续连接（相机可能未推送该通知）。",
                    level: .warning,
                    category: "Wi-Fi"
                )
            }
            guard self.didObserveAPEnabled ||
                    self.sessionManager.apState == self.apStateEnabled else {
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
            guard !Task.isCancelled else {
                return
            }
            fail(
                "未探测到相机地址（已尝试 \(gatewayProbeAttempts) 轮 × 候选 192.168.54.1 与 en0 网关），请确认已连接相机 Wi-Fi。"
            )
            return
        }
        guard !Task.isCancelled else {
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
        // 相机要求 32 位无连字符 UUID。LUMIX Lab 3.1.0 `C1559v.C0()` 使用
        // `UUID.randomUUID().toString().replaceAll("-", "")`（小写十六进制）。
        let authUUID = sessionManager.clientUUID.uuidString
            .replacingOccurrences(of: "-", with: "")
            .lowercased()
        do {
            try await authenticateWithLabRetry(
                uuid: authUUID,
                // 必须与 BLE 握手写入 `FRIENDLY_NAME` 特征的值完全一致：
                // 相机先在 BLE 侧登记身份，`/auth` 再回传同值做一致性校验。
                friendlyName: LumixBLEConstants.clientFriendlyName
            )
            guard !Task.isCancelled else {
                return
            }
            lastError = nil
            requiresManualJoin = false
            isAutoReconnecting = false
            linkCheckTask?.cancel()
            linkCheckTask = nil
            state = .ready
            sessionManager.markInAppWiFiConnected(reason: "HTTPS 鉴权成功")
            startNetworkMonitoring()
            eventLog.log(
                "相机相册鉴权成功（Authorization 头格式：\(httpClient.authorizationHeaderFormat)）。",
                category: "Wi-Fi"
            )
        } catch {
            if Task.isCancelled || CameraHTTPSClient.isCancellation(error) {
                return
            }
            if Self.isTransportRoutingFailure(error) {
                fail("相机鉴权失败：\(error.localizedDescription)（若已开启 VPN 或全局代理，请先关闭后重试）")
            } else {
                fail("相机鉴权失败：\(error.localizedDescription)")
            }
        }
    }

    private static func isTransportRoutingFailure(_ error: Error) -> Bool {
        if case CameraHTTPError.transport = error {
            return true
        }
        return false
    }

    /// 首次 `/auth` 被相机拒绝（例如刚拉起热点、相机内部会话尚未就绪或旧会话正在释放）时，
    /// 对齐 LUMIX Lab `z5/C4024w2.java:92-138` 等待 5 秒后重试一次。
    private func authenticateWithLabRetry(
        uuid: String,
        friendlyName: String
    ) async throws {
        do {
            _ = try await httpClient.authenticate(
                appInfo: LumixBLEConstants.appInfoText,
                uuid: uuid,
                friendlyName: friendlyName
            )
        } catch {
            guard !Task.isCancelled,
                  !CameraHTTPSClient.isCancellation(error),
                  Self.shouldRetryAuthentication(after: error) else {
                throw error
            }
            eventLog.log(
                "首次鉴权被相机拒绝（\(error.localizedDescription)），5 秒后按 LUMIX Lab 策略重试一次。",
                level: .warning,
                category: "Wi-Fi"
            )
            try await Task.sleep(nanoseconds: authRetryDelayNanoseconds)
            try Task.checkCancellation()
            _ = try await httpClient.authenticate(
                appInfo: LumixBLEConstants.appInfoText,
                uuid: uuid,
                friendlyName: friendlyName
            )
        }
    }

    private static func shouldRetryAuthentication(after error: Error) -> Bool {
        switch error {
        case CameraHTTPError.cameraRejected, CameraHTTPError.malformedResponse:
            return true
        default:
            return false
        }
    }

    private static func shouldReleaseAPOnDisconnect(from state: CameraWiFiState) -> Bool {
        switch state {
        case .requestingAP, .joiningHotspot, .manualJoinRequired, .probingGateway, .authenticating:
            return true
        default:
            return false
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
        let wasAutoReconnecting = isAutoReconnecting
        disconnectTask?.cancel()
        disconnectTask = nil
        autoReconnectTask?.cancel()
        autoReconnectTask = nil
        apStateWaitTask?.cancel()
        apStateWaitTask = nil
        stopNetworkMonitoring()
        linkCheckTask?.cancel()
        linkCheckTask = nil
        onImmediateLinkDrop?()
        resetHTTPClientSession()
        if let ssid = credentials?.ssid {
            NEHotspotConfigurationManager.shared.removeConfiguration(forSSID: ssid)
        }
        gatewayHost = nil
        requiresManualJoin = false
        isAutoReconnecting = false
        if wasAutoReconnecting {
            hasAttemptedAutoReconnect = false
            lastError = "自动重连失败：\(message)"
            state = .idle
            eventLog.log("自动重连失败，回退初始连接界面：\(message)", level: .error, category: "Wi-Fi")
        } else {
            lastError = message
            state = .failed(message)
            eventLog.log(message, level: .error, category: "Wi-Fi")
        }
        // 必须结束 App 内 Wi-Fi 工作流锁：否则后续 `AP_STATE=0x05` 等状态通知会被一直抑制。
        sessionManager.endInAppWiFiWorkflow(reason: message)
        // 相机侧仍留着 App 内 Wi-Fi 会话时，后续每次 `/auth` 都会被 `err_critical` 拒绝。
        // 鉴权本身没成功时发不了 `wifioff`（需要 token），因此改为复位相机 AP：
        // 写 `ACTION_MODE = 0x00` 让相机退出动作模式并收回热点，
        // 与 LUMIX Lab `CameraWifiConnectFragment.G()` 失败时清 authToken + 断开 Wi-Fi 等价。
        if sessionManager.isReady {
            releaseCameraAP(reason: message)
        }
    }

    /// 复位相机 Wi-Fi AP，清理相机侧残留的会话状态。
    ///
    /// 相机嵌入式 HTTPS 服务是单会话的：上一个 App 内会话没关干净时，
    /// 下一次 `/auth` 会被直接拒绝（`ResponseCode=400 err_critical`），
    /// 表现为「第一次成功、之后全部失败」或「一直失败直到相机重启」。
    private func releaseCameraAP(reason: String) {
        let dispatched = sessionManager.bleManager.writeActionMode(actionModeRelease) {
            [weak self] result in
            guard let self else {
                return
            }
            if case .failure(let error) = result {
                self.eventLog.log(
                    "复位相机 Wi-Fi AP 失败（\(error.localizedDescription)）。",
                    level: .warning,
                    category: "Wi-Fi"
                )
            }
        }
        eventLog.log(
            dispatched
                ? "已复位相机 Wi-Fi AP（ACTION_MODE=0x00），原因：\(reason)"
                : "未能复位相机 Wi-Fi AP：相机未提供 ACTION_MODE 特征。",
            level: .warning,
            category: "Wi-Fi"
        )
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
        didReceiveActionModeResult result: UInt8
    ) {
        if result == actionModeSucceeded {
            didObserveActionModeSucceeded = true
        } else if result == actionModeFailed {
            didObserveActionModeFailed = true
            if Self.shouldReleaseAPOnDisconnect(from: state) {
                fail("相机拒绝进入 Wi-Fi 动作模式（ACTION_MODE_RESULT=0x01）。")
            }
        }
    }

    func bleManager(
        _ manager: LumixBLEManager,
        didChangeConnectionState state: LumixBLEConnectionState
    ) {
        switch state {
        case .idle, .paused, .bluetoothUnavailable:
            if self.state != .idle || self.autoReconnectTask != nil || self.disconnectTask != nil {
                disconnectTask?.cancel()
                disconnectTask = nil
                autoReconnectTask?.cancel()
                autoReconnectTask = nil
                hasAttemptedAutoReconnect = false
                isAutoReconnecting = false
                apStateWaitTask?.cancel()
                apStateWaitTask = nil
                linkCheckTask?.cancel()
                linkCheckTask = nil
                stopNetworkMonitoring()
                onImmediateLinkDrop?()
                resetHTTPClientSession()
                gatewayHost = nil
                self.state = .idle
                requiresManualJoin = false
                sessionManager.endInAppWiFiWorkflow(reason: "蓝牙连接已中断")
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
