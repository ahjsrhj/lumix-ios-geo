import Combine
import Foundation
import os

/// 相机实时监看核心服务：管理低频监看状态机、串行控制队列（`stop-stream → recmode → start-stream → get-lvport`
/// 与正常退出 `stop-stream + playmode`）、UDP/DTLS 媒体包重组与帧直写画布，以及与相册/Wi-Fi/Bulb 快门的协作。
///
/// 架构约束：
/// 1. 严禁暴露任何 `@Published` 视频帧，高频帧在后台串行队列重组后单槽合并直写 `frameSink`，避免驱动 SwiftUI 重绘；
/// 2. 所有启停命令通过链式 `Task` 串行化，确保相机全局 `stop-stream` / `playmode` 严格先于下一次 `recmode` / `start-stream`；
/// 3. 断链路径（`handleImmediateLinkDrop()`）同步关闭 UDP 传输并释放状态，不在死链上盲等 2 秒 HTTP 停流。
@MainActor
final class CameraLiveViewService: ObservableObject {
    private static let stopStreamTimeout: TimeInterval = 2.0
    private static let playmodeTimeout: TimeInterval = 3.0
    private static let recmodeRequestTimeout: TimeInterval = 5.0
    private static let recmodePhaseDeadline: TimeInterval = 15.0
    private static let recmodeRetryInterval: TimeInterval = 0.2
    private static let startStreamTimeout: TimeInterval = 10.0
    private static let getPortRequestTimeout: TimeInterval = 5.0
    private static let getPortPhaseDeadline: TimeInterval = 15.0
    private static let getPortRetryBaseInterval: TimeInterval = 0.3
    private static let getPortRetryMaxInterval: TimeInterval = 1.5
    private static let minimumStepRemainingSeconds: TimeInterval = 0.05

    private enum ObservedSignal: Sendable {
        case wifiStateChanged(CameraWiFiState)
        case albumTransferBusyChanged(Bool)
        case bulbLockChanged(Bool)
    }

    private enum StartPipelineError: Error {
        case failed(LiveViewFailureReason, reportLinkFailure: Bool)
    }

    let wifiManager: CameraWiFiManager
    let albumService: CameraAlbumService
    let controlService: CameraControlService
    let eventLog: EventLogStore
    let frameSink: CALayerLiveViewFrameSink

    private let transport: any LiveViewTransport

    @Published private(set) var state: LiveViewStreamState = .idle
    @Published private(set) var diagnosticsSummary: String = ""

    /// 当前监看是否仍占用相机会话（含 `stopping` 停流与切回 `playmode` 阶段）。
    var ownsCameraSession: Bool {
        state.ownsCameraSession
    }

    /// 当前实时监看是否处于可走 HTTPS `remote/camcmd` 遥控拍摄的活跃态。
    ///
    /// DC-S9 真机实测在 Wi-Fi `recmode` 推流期间会忽略 BLE 快门，此时快门/录像必须切到 HTTPS 通道。
    var isActiveForRemoteCommands: Bool {
        guard activeSnapshot != nil else {
            return false
        }
        switch state {
        case .receiving, .stalled:
            return true
        default:
            return false
        }
    }

    /// 当 `ownsCameraSession` 发生翻转时同步回调，供协调器与相册页低频同步。
    var onOwnershipChanged: ((Bool) -> Void)?
    /// 当 Wi-Fi HTTPS 遥控快门可用态（`.receiving` / `.stalled` 且持快照）发生翻转时低频回调。
    var onRemoteControlAvailabilityChanged: ((Bool) -> Void)?
    private var lastReportedRemoteControlReady = false

    private var desiredRunning = false
    /// 用户主动断开 Wi-Fi 时抑制同一轮 Wi-Fi 会话内自动重启，待 Wi-Fi 离开 `.ready` 后自动解除。
    private var suppressAutoRestartForCurrentWiFiSession = false

    /// 单条串行控制队列尾部（基于链式 Task 序列化，保证同一时刻最多一个启停序列运行）。
    private var controlQueueTail: Task<Void, Never>?
    private var nextControlTokenValue: UInt64 = 0
    private var pendingStartToken: UInt64?
    private var activeStartTask: Task<Void, Never>?
    private var activeStopTask: Task<Void, Never>?
    private var activeStopToken: UInt64?
    /// 触摸对焦单飞任务：连续点击画面时取消前一次尚未发完的 `touch`，只保留最新点位。
    private var touchAFTask: Task<Bool, Never>?
    /// 正常退出阶段的 best-effort HTTP 停流/切回任务，断链时可立即取消而不阻塞 2s/3s。
    private var activeStopHTTPTask: Task<Void, Never>?
    /// 断链代次：每次 `handleImmediateLinkDrop()` 递增，防止旧启停任务在唤醒后覆写新状态。
    private var linkDropEpoch: UInt64 = 0

    private var portAllocator = LiveViewPortAllocator()
    private var activeStreamID: UUID?
    private var activeSnapshot: LiveViewSessionSnapshot?
    private var activeLocalPort: UInt16?
    private var activeRemoteHost: String?
    private var activeRemotePort: UInt16?
    private var mayHaveEnteredRecMode = false
    private var mayHaveCameraStream = false
    private var isHoldingPrefetchPause = false
    private var packetPipeline: PacketPipeline?

    private let signalContinuation: AsyncStream<ObservedSignal>.Continuation
    private var observationTask: Task<Void, Never>?
    private var cancellables: Set<AnyCancellable> = []

    init(
        wifiManager: CameraWiFiManager,
        albumService: CameraAlbumService,
        controlService: CameraControlService,
        eventLog: EventLogStore,
        transport: any LiveViewTransport = NWLiveViewTransport(),
        // 默认参数表达式在 Swift 6 编译器下按 nonisolated 求值，不能直接构造
        // `@MainActor` 的 `CALayerLiveViewFrameSink`，因此改为在 init 体内构造。
        frameSink: CALayerLiveViewFrameSink? = nil
    ) {
        self.wifiManager = wifiManager
        self.albumService = albumService
        self.controlService = controlService
        self.eventLog = eventLog
        self.transport = transport
        self.frameSink = frameSink ?? CALayerLiveViewFrameSink()

        let (signalStream, signalContinuation) = AsyncStream.makeStream(of: ObservedSignal.self)
        self.signalContinuation = signalContinuation

        // 启动时同步一次 Bulb 锁定状态，避免在已锁定时才初始化服务漏掉暂停静默计时。
        if controlService.isBulbLocked {
            transport.setSilenceTimerPaused(true)
        }

        // 所有外部状态变更经由 DispatchQueue.main 汇入单条有序 AsyncStream，
        // 避免多个独立 Task 并发乱序执行导致状态机错乱。
        wifiManager.$state
            .removeDuplicates()
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [signalContinuation] newState in
                signalContinuation.yield(.wifiStateChanged(newState))
            }
            .store(in: &cancellables)

        albumService.$isCameraTransferBusy
            .removeDuplicates()
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [signalContinuation] isBusy in
                signalContinuation.yield(.albumTransferBusyChanged(isBusy))
            }
            .store(in: &cancellables)

        controlService.$isBulbLocked
            .removeDuplicates()
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [signalContinuation] isBulbLocked in
                signalContinuation.yield(.bulbLockChanged(isBulbLocked))
            }
            .store(in: &cancellables)

        self.observationTask = Task { @MainActor [weak self] in
            for await signal in signalStream {
                guard let self else {
                    break
                }
                self.handleObservedSignal(signal)
            }
        }
    }

    deinit {
        signalContinuation.finish()
        observationTask?.cancel()
        activeStartTask?.cancel()
        activeStopTask?.cancel()
        activeStopHTTPTask?.cancel()
        touchAFTask?.cancel()
    }

    // MARK: - 公开控制入口

    /// 设置上层期望监看是否运行（由 `MainTabView` 单点派生）。
    ///
    /// 严格幂等且绝不自动离开 `.failed`；从 `.failed` 恢复只能由用户显式调用 `retry()`。
    func setDesiredRunning(_ desired: Bool) {
        if desiredRunning == desired {
            if !desired {
                switch state {
                case .waitingWiFi, .blockedByAlbumTransfer, .failed:
                    transitionState(to: .idle, summary: "")
                default:
                    break
                }
            }
            return
        }

        desiredRunning = desired
        suppressAutoRestartForCurrentWiFiSession = false

        if desired {
            // 防御性保护：即便此前状态停留在 `.failed`，`setDesiredRunning(true)` 绝不自动离开 `.failed`。
            guard !isFailedState else {
                eventLog.log(
                    "实时监看当前处于失败态，忽略自动启动信号（需用户手动重试）。",
                    level: .debug,
                    category: "监看"
                )
                return
            }
            evaluateDesiredState()
        } else {
            handleDesiredStopped()
        }
    }

    /// 用户手动重试：唯一允许离开 `.failed` 的入口（下次启动自动推进到下一个本地 UDP 端口）。
    func retry() {
        suppressAutoRestartForCurrentWiFiSession = false

        switch state {
        case .failed:
            guard desiredRunning else {
                transitionState(to: .idle, summary: "")
                return
            }
            guard isWiFiReady else {
                transitionState(to: .waitingWiFi, summary: "等待相机 Wi-Fi 就绪")
                return
            }
            guard !albumService.isCameraTransferBusy else {
                transitionState(
                    to: .blockedByAlbumTransfer,
                    summary: "相册传输进行中，待完成后自动启动监看"
                )
                return
            }
            _ = portAllocator.nextPort()
            eventLog.log("用户手动重试实时监看（已推进备用端口）。", category: "监看")
            enqueueStart()

        case .stalled:
            guard desiredRunning, isWiFiReady, !albumService.isCameraTransferBusy else {
                evaluateDesiredState()
                return
            }
            eventLog.log("用户在画面暂停态触发手动重连实时监看。", category: "监看")
            _ = requestGracefulStop(
                failureReason: nil,
                forceIdleWhenDone: false,
                reasonDescription: "画面暂停后手动重启监看"
            )

        case .idle, .waitingWiFi, .blockedByAlbumTransfer:
            if desiredRunning {
                evaluateDesiredState()
            }

        case .startingStream, .requestingPort, .receiving, .stopping:
            break
        }
    }

    /// 用户主动断开相机 Wi-Fi 前的有序停流：等待 `transport.stop()`、`stop-stream`、`playmode` 与预取恢复完成后返回。
    func stopForUserDisconnect() async {
        suppressAutoRestartForCurrentWiFiSession = true

        switch state {
        case .startingStream, .requestingPort, .receiving, .stalled:
            let stopTask = requestGracefulStop(
                failureReason: nil,
                forceIdleWhenDone: true,
                reasonDescription: "用户主动断开相机 Wi-Fi"
            )
            await stopTask.value

        case .stopping:
            await waitUntilStoppedIfNeeded()
            if state != .idle && !ownsCameraSession {
                transitionState(to: .idle, summary: "")
            }

        case .idle, .waitingWiFi, .blockedByAlbumTransfer, .failed:
            pendingStartToken = nil
            activeStartTask?.cancel()
            activeStartTask = nil
            invalidateActiveStreamSession()
            frameSink.reset(for: UUID())
            await transport.stop()
            endPrefetchPauseIfHeld()
            await waitUntilStoppedIfNeeded()
            transitionState(to: .idle, summary: "")
        }
    }

    /// 等待正在进行中的停流序列彻底完成（含 `stop-stream` 与 `playmode`），供相册首屏加载前防竞态使用。
    func waitUntilStoppedIfNeeded() async {
        while let task = currentStopWaitTask() {
            await task.value
        }
    }

    /// 监看活跃期间通过当前鉴权快照发送 HTTPS `POST remote/camcmd`（拍照、停止连拍/Bulb、录像启停）。
    ///
    /// 该路径不进入启停串行队列，保证快门响应及时；失败仅记诊断日志，绝不误判为整条 Wi-Fi 断链。
    func sendRemoteCommand(_ command: LiveViewCameraCommand) async -> Bool {
        guard isActiveForRemoteCommands, let snapshot = activeSnapshot else {
            eventLog.log(
                "Wi-Fi 遥控指令 \(command.rawValue) 未发送：当前监看未处于活跃态。",
                level: .warning,
                category: "控制"
            )
            return false
        }

        eventLog.log(
            "通过 Wi-Fi 发送遥控指令 remote/camcmd：\(command.rawValue)。",
            level: .debug,
            category: "控制"
        )

        do {
            let response = try await wifiManager.httpClient.sendLiveViewCommand(
                command,
                snapshot: snapshot,
                timeout: 5,
                mutatesLiveAuthState: true
            )
            guard response.isSuccess else {
                eventLog.log(
                    "Wi-Fi 遥控指令 \(command.rawValue) 被相机拒绝（Result=\(response.data?.result ?? -1)）。",
                    level: .warning,
                    category: "控制"
                )
                return false
            }
            eventLog.log(
                "Wi-Fi 遥控指令 \(command.rawValue) 已确认。",
                level: .debug,
                category: "控制"
            )
            return true
        } catch {
            if !CameraHTTPSClient.isCancellation(error) {
                eventLog.log(
                    "Wi-Fi 遥控指令 \(command.rawValue) 失败：\(error.localizedDescription)",
                    level: .warning,
                    category: "控制"
                )
            }
            return false
        }
    }

    /// 触发监看画面触摸对焦（仅对焦不拍照）。
    ///
    /// 对齐 LUMIX Lab `RemoteShootingActivity.a0` / `f5/Y2.java:38-45` / `f5/Z2.java:73`：
    /// 坐标归一化为 `0...1000`，向 `POST remote/camctrl` 先发 `Type="touch", Value="<x>/<y>", Value2="on"`，
    /// 间隔 50ms 后再发 `Value2="off"`。
    func triggerTouchAF(normalizedX: Double, normalizedY: Double) async -> Bool {
        guard isActiveForRemoteCommands, let snapshot = activeSnapshot else {
            return false
        }

        let x = min(max(Int((normalizedX * 1000.0).rounded()), 0), 1000)
        let y = min(max(Int((normalizedY * 1000.0).rounded()), 0), 1000)
        let coordinate = "\(x)/\(y)"

        touchAFTask?.cancel()
        let task = Task<Bool, Never> { @MainActor [weak self] in
            guard let self else {
                return false
            }
            self.eventLog.log(
                "触发触摸对焦 remote/camctrl touch：\(coordinate)。",
                level: .debug,
                category: "控制"
            )
            do {
                let onResponse = try await self.wifiManager.httpClient.sendLiveViewControl(
                    type: "touch",
                    value: coordinate,
                    value2: "on",
                    snapshot: snapshot,
                    timeout: 5,
                    mutatesLiveAuthState: true
                )
                guard !Task.isCancelled else {
                    return false
                }
                try? await Task.sleep(for: .milliseconds(50))
                guard !Task.isCancelled else {
                    return false
                }
                let offResponse = try await self.wifiManager.httpClient.sendLiveViewControl(
                    type: "touch",
                    value: coordinate,
                    value2: "off",
                    snapshot: snapshot,
                    timeout: 5,
                    mutatesLiveAuthState: true
                )
                let ok = onResponse.isSuccess && offResponse.isSuccess
                if !ok {
                    self.eventLog.log(
                        "触摸对焦 \(coordinate) 被相机拒绝（on=\(onResponse.data?.result ?? -1), off=\(offResponse.data?.result ?? -1)）。",
                        level: .warning,
                        category: "控制"
                    )
                }
                return ok
            } catch {
                if !CameraHTTPSClient.isCancellation(error) {
                    self.eventLog.log(
                        "触摸对焦 \(coordinate) 失败：\(error.localizedDescription)",
                        level: .warning,
                        category: "控制"
                    )
                }
                return false
            }
        }
        touchAFTask = task
        return await task.value
    }

    /// 清除当前触摸对焦框（`POST remote/camcmd {"Command":"touchafrelease"}`，对齐 `f5/X2.java:146`）。
    func releaseTouchAF() async -> Bool {
        touchAFTask?.cancel()
        return await sendRemoteCommand(.touchAFRelease)
    }

    /// 断链 / 重连同步收口：立即取消启动任务、关闭 UDP 传输、清空画布、释放相册预取暂停并更新状态，
    /// 严禁在已死链路上发 HTTP `stop-stream` / `playmode` 或阻塞 2 秒。
    func handleImmediateLinkDrop() {
        let hadActiveWork = ownsCameraSession
            || activeStartTask != nil
            || activeStopTask != nil
            || activeStopHTTPTask != nil
            || activeStreamID != nil
            || isHoldingPrefetchPause

        let targetState: LiveViewStreamState = desiredRunning ? .waitingWiFi : .idle
        let summary = desiredRunning ? "相机 Wi-Fi 已中断，等待重连" : ""

        // 幂等保护：onImmediateLinkDrop 与 wifiManager.$state 离态兜底可能在同一轮断链中先后触发；
        // 若已无任何在飞任务/流/暂停占用，只同步状态，避免重复递增 epoch 与叠加 transport.stop()。
        guard hadActiveWork else {
            suppressAutoRestartForCurrentWiFiSession = false
            transitionState(to: targetState, summary: summary)
            return
        }

        linkDropEpoch &+= 1
        suppressAutoRestartForCurrentWiFiSession = false
        pendingStartToken = nil

        activeStartTask?.cancel()
        activeStartTask = nil
        activeStopHTTPTask?.cancel()
        activeStopHTTPTask = nil
        activeStopTask?.cancel()
        activeStopTask = nil
        activeStopToken = nil

        invalidateActiveStreamSession()
        frameSink.reset(for: UUID())
        endPrefetchPauseIfHeld()

        // 立刻触发底层 NWConnection.cancel()（不排队等待旧控制任务），
        // 同时将完成等待串入控制队列，保证下一次重连启动前旧本地端口已 `.cancelled`。
        let immediateTransportStop = Task { [transport] in
            await transport.stop()
        }
        enqueueControl {
            await immediateTransportStop.value
        }

        transitionState(to: targetState, summary: summary)
        eventLog.log(
            "相机 Wi-Fi 链路已中断，实时监看已同步关闭 UDP 传输并复位。",
            level: .warning,
            category: "监看"
        )
    }

    // MARK: - 外部状态信号处理（单条有序 AsyncStream）

    private func handleObservedSignal(_ signal: ObservedSignal) {
        switch signal {
        case .wifiStateChanged(let wifiState):
            handleWiFiStateChanged(wifiState)

        case .albumTransferBusyChanged(let isBusy):
            handleAlbumTransferBusyChanged(isBusy)

        case .bulbLockChanged(let isBulbLocked):
            transport.setSilenceTimerPaused(isBulbLocked)
            eventLog.log(
                isBulbLocked
                    ? "Bulb 长曝光已锁定，暂停实时监看静默超时计时。"
                    : "Bulb 长曝光已解锁，恢复实时监看静默超时计时。",
                level: .debug,
                category: "监看"
            )
        }
    }

    private func handleWiFiStateChanged(_ wifiState: CameraWiFiState) {
        if wifiState != .ready {
            suppressAutoRestartForCurrentWiFiSession = false
            // 若未经 `onImmediateLinkDrop` 回调而 Wi-Fi 已离开 `.ready`，同样立即走无 HTTP 本地收口。
            if ownsCameraSession || activeStartTask != nil || activeStopHTTPTask != nil || isHoldingPrefetchPause {
                handleImmediateLinkDrop()
            } else {
                let targetState: LiveViewStreamState = desiredRunning ? .waitingWiFi : .idle
                let summary = desiredRunning ? "等待相机 Wi-Fi 就绪" : ""
                transitionState(to: targetState, summary: summary)
            }
            return
        }

        // Wi-Fi 进入 `.ready`：若当前允许运行且未处于 `.failed`，按状态机推进。
        guard !isFailedState else {
            return
        }
        evaluateDesiredState()
    }

    private func handleAlbumTransferBusyChanged(_ isBusy: Bool) {
        if isBusy {
            switch state {
            case .startingStream, .requestingPort, .receiving, .stalled:
                eventLog.log("相册正在传输或加载，实时监看单向退让。", category: "监看")
                _ = requestGracefulStop(
                    failureReason: nil,
                    forceIdleWhenDone: false,
                    reasonDescription: "相册传输占用相机，监看退让"
                )
            case .idle, .waitingWiFi:
                if desiredRunning && isWiFiReady && !suppressAutoRestartForCurrentWiFiSession {
                    transitionState(
                        to: .blockedByAlbumTransfer,
                        summary: "相册传输进行中，监看已让路"
                    )
                }
            case .blockedByAlbumTransfer, .stopping, .failed:
                break
            }
        } else {
            // 相册传输结束后，仅在 `.blockedByAlbumTransfer` 自动恢复；绝不自动离开 `.failed`。
            if state == .blockedByAlbumTransfer {
                evaluateDesiredState()
            }
        }
    }

    // MARK: - 状态评估与串行队列调度

    private var isWiFiReady: Bool {
        wifiManager.state == .ready
    }

    private var isFailedState: Bool {
        if case .failed = state {
            return true
        }
        return false
    }

    private func nextControlToken() -> UInt64 {
        nextControlTokenValue &+= 1
        return nextControlTokenValue
    }

    private func currentStopWaitTask() -> Task<Void, Never>? {
        // 仅等待真正的 stop 序列任务，绝不回落到可能已串联后续 start 的 controlQueueTail。
        activeStopTask
    }

    @discardableResult
    private func enqueueControl(
        _ operation: @escaping @MainActor () async -> Void
    ) -> Task<Void, Never> {
        let previous = controlQueueTail
        let next = Task { @MainActor in
            await previous?.value
            await operation()
        }
        controlQueueTail = next
        return next
    }

    private func evaluateDesiredState() {
        guard desiredRunning else {
            handleDesiredStopped()
            return
        }
        guard !suppressAutoRestartForCurrentWiFiSession else {
            return
        }
        guard !isFailedState else {
            return
        }
        guard state != .stopping else {
            // 正在执行上一次停流：待当前 stop 完成后会根据最新 `desiredRunning` 自动切回 `.startingStream`。
            return
        }
        guard isWiFiReady else {
            transitionState(to: .waitingWiFi, summary: "等待相机 Wi-Fi 就绪")
            return
        }
        guard !albumService.isCameraTransferBusy else {
            transitionState(to: .blockedByAlbumTransfer, summary: "相册传输进行中，监看已让路")
            return
        }

        switch state {
        case .startingStream, .requestingPort, .receiving, .stalled:
            return
        case .idle, .waitingWiFi, .blockedByAlbumTransfer:
            enqueueStart()
        case .stopping, .failed:
            return
        }
    }

    private func handleDesiredStopped() {
        switch state {
        case .idle:
            break
        case .waitingWiFi, .blockedByAlbumTransfer, .failed:
            transitionState(to: .idle, summary: "")
        case .stopping:
            // 已有停流在进行中，完成后会根据 `!desiredRunning` 落入 `.idle`。
            break
        case .startingStream, .requestingPort, .receiving, .stalled:
            _ = requestGracefulStop(
                failureReason: nil,
                forceIdleWhenDone: false,
                reasonDescription: "监看不再需要运行"
            )
        }
    }

    private func enqueueStart() {
        let startToken = nextControlToken()
        let capturedEpoch = linkDropEpoch
        pendingStartToken = startToken
        transitionState(to: .startingStream, summary: "正在启动实时监看…")

        enqueueControl { [weak self] in
            guard let self else {
                return
            }
            guard self.linkDropEpoch == capturedEpoch,
                  self.pendingStartToken == startToken,
                  self.desiredRunning,
                  self.isWiFiReady,
                  !self.albumService.isCameraTransferBusy,
                  !self.suppressAutoRestartForCurrentWiFiSession else {
                return
            }

            let startTask = Task { @MainActor [weak self] in
                guard let self else {
                    return
                }
                await self.runStartPipeline(startToken: startToken, capturedEpoch: capturedEpoch)
            }
            self.activeStartTask = startTask
            await startTask.value
            if self.pendingStartToken == startToken {
                self.activeStartTask = nil
            }
        }
    }

    @discardableResult
    private func requestGracefulStop(
        failureReason: LiveViewFailureReason?,
        forceIdleWhenDone: Bool,
        reasonDescription: String
    ) -> Task<Void, Never> {
        let capturedEpoch = linkDropEpoch
        let stopToken = nextControlToken()

        // 先令待运行/在飞的启动任务失效，避免新旧控制命令交错。
        pendingStartToken = nil
        activeStartTask?.cancel()

        // 立刻封锁当前流并停止接收新帧，防止停流期间的迟到包或传输事件再次触发状态变更。
        let teardownContext = captureAndClearActiveStreamSession()
        frameSink.reset(for: UUID())

        transitionState(to: .stopping, summary: "正在停止实时监看…")

        let stopTask = enqueueControl { [weak self] in
            guard let self else {
                return
            }
            defer {
                if self.activeStopToken == stopToken {
                    self.activeStopTask = nil
                    self.activeStopToken = nil
                }
            }
            guard self.linkDropEpoch == capturedEpoch else {
                return
            }
            await self.performGracefulTeardownOnControlQueue(
                context: teardownContext,
                failureReason: failureReason,
                forceIdleWhenDone: forceIdleWhenDone,
                reasonDescription: reasonDescription,
                capturedEpoch: capturedEpoch
            )
        }

        activeStopToken = stopToken
        activeStopTask = stopTask
        return stopTask
    }

    // MARK: - 启动流水线（串行队列内执行）

    private struct TeardownContext {
        let snapshot: LiveViewSessionSnapshot?
        let mayHaveEnteredRecMode: Bool
        let mayHaveCameraStream: Bool
    }

    private func runStartPipeline(startToken: UInt64, capturedEpoch: UInt64) async {
        let streamID = UUID()
        activeStreamID = streamID
        activeSnapshot = nil
        activeLocalPort = nil
        activeRemoteHost = nil
        activeRemotePort = nil
        mayHaveEnteredRecMode = false
        mayHaveCameraStream = false

        // 1. 先暂停相册后台缩略图预取，防止与监看控制命令争抢相机单会话 HTTPS。
        beginPrefetchPauseIfNeeded()

        do {
            try Task.checkCancellation()

            // 2. 捕获冻结的鉴权与 Pin 指纹快照。
            let sessionGeneration = wifiManager.sessionGeneration
            guard let snapshot = wifiManager.httpClient.makeLiveViewSnapshot(
                sessionGeneration: sessionGeneration,
                streamID: streamID
            ) else {
                if !isWiFiReady {
                    throw CancellationError()
                }
                let reason: LiveViewFailureReason = wifiManager.httpClient.authToken == nil
                    ? .authenticationExpired
                    : .certificateMismatch
                throw StartPipelineError.failed(reason, reportLinkFailure: false)
            }
            activeSnapshot = snapshot

            eventLog.log(
                "开始启动相机实时监看（generation=\(sessionGeneration)）。",
                category: "监看"
            )

            // 3. 启动前 best-effort 清理相机侧残留推流（2s），不向 Wi-Fi 层上报断链。
            await bestEffortPreStartStopStream(snapshot: snapshot)
            try Task.checkCancellation()

            // 4. 切入拍摄模式（`camcmd recmode`，200ms 重试，15s 总 deadline）。
            diagnosticsSummary = "正在切换相机至拍摄模式…"
            try await enterRecModeWithRetry(snapshot: snapshot)
            try Task.checkCancellation()

            // 5. 分配本地 UDP 端口（1234...2048，首次返回 1235）并发起 `start-stream`（10s）。
            let localPort = portAllocator.nextPort()
            activeLocalPort = localPort
            diagnosticsSummary = "正在请求相机开启监看推流（本地端口 \(localPort)）…"
            try await sendStartStream(localPort: localPort, snapshot: snapshot)
            try Task.checkCancellation()

            // 6. 进入 `requestingPort` 并退避拉取 `get-lvport`（5s/次，300ms 退避，15s 阶段总 deadline）。
            transitionState(
                to: .requestingPort,
                summary: "推流已开启（:\(localPort)），正在获取相机 UDP 端口…"
            )
            let lvPort = try await fetchLiveViewPortWithRetry(snapshot: snapshot)
            try Task.checkCancellation()

            // 7. 启动 DTLS 1.2 / UDP 传输，帧重组后直写 `frameSink`。
            let remoteHost = snapshot.baseURL.host ?? "192.168.54.1"
            activeRemoteHost = remoteHost
            activeRemotePort = lvPort
            diagnosticsSummary = "正在建立 DTLS 连接（:\(localPort) → \(remoteHost):\(lvPort)）…"

            frameSink.reset(for: streamID)
            let pipeline = PacketPipeline(streamID: streamID)
            packetPipeline = pipeline
            transport.setSilenceTimerPaused(controlService.isBulbLocked)

            do {
                try await transport.start(
                    localPort: localPort,
                    remoteHost: remoteHost,
                    remotePort: lvPort,
                    expectedCertificateFingerprint: snapshot.pinnedFingerprint,
                    onPacket: { [weak self, weak pipeline] datagram in
                        guard let pipeline else {
                            return
                        }
                        pipeline.ingest(datagram) {
                            DispatchQueue.main.async {
                                MainActor.assumeIsolated {
                                    guard let self,
                                          let delivery = pipeline.drainMainDelivery() else {
                                        return
                                    }
                                    self.handlePipelineDelivery(delivery)
                                }
                            }
                        }
                    },
                    onEvent: { [weak self] event in
                        DispatchQueue.main.async {
                            MainActor.assumeIsolated {
                                self?.handleTransportEvent(event, for: streamID)
                            }
                        }
                    }
                )
            } catch {
                if Task.isCancelled || CameraHTTPSClient.isCancellation(error) {
                    throw CancellationError()
                }
                // 所有 UDP/DTLS 错误严禁调用 `wifiManager.reportCommunicationFailure`。
                throw StartPipelineError.failed(
                    .transportError(error.localizedDescription),
                    reportLinkFailure: false
                )
            }

            // 再次确认在 `transport.start` 期间未被取消或断链，防止泄露活跃 socket。
            guard !Task.isCancelled,
                  linkDropEpoch == capturedEpoch,
                  pendingStartToken == startToken,
                  activeStreamID == streamID else {
                await transport.stop()
                return
            }

            transport.setSilenceTimerPaused(controlService.isBulbLocked)
            eventLog.log(
                "实时监看控制握手完成，等待 DTLS 就绪（本地 :\(localPort) → \(remoteHost):\(lvPort)）。",
                category: "监看"
            )
        } catch is CancellationError {
            // 取消路径由触发取消的 `requestGracefulStop` 或 `handleImmediateLinkDrop` 统一接管收尾。
            return
        } catch let StartPipelineError.failed(reason, shouldReportLinkFailure) {
            guard !Task.isCancelled,
                  linkDropEpoch == capturedEpoch,
                  pendingStartToken == startToken else {
                return
            }
            pendingStartToken = nil
            eventLog.log(
                "启动实时监看失败：\(reason.displayMessage)",
                level: .error,
                category: "监看"
            )

            let teardownContext = captureAndClearActiveStreamSession()
            frameSink.reset(for: UUID())
            transitionState(to: .stopping, summary: "启动失败，正在清理监看会话…")

            await performGracefulTeardownOnControlQueue(
                context: teardownContext,
                failureReason: reason,
                forceIdleWhenDone: false,
                reasonDescription: reason.displayMessage,
                capturedEpoch: capturedEpoch
            )

            // 仅 start 阶段真实底层通信故障上报 Wi-Fi 复检，且放在收尾后避免并发竞争。
            if shouldReportLinkFailure, linkDropEpoch == capturedEpoch, isWiFiReady {
                wifiManager.reportCommunicationFailure(reason: "实时监看启动通信失败")
            }
        } catch {
            guard !Task.isCancelled,
                  linkDropEpoch == capturedEpoch,
                  pendingStartToken == startToken else {
                return
            }
            pendingStartToken = nil
            let reason = LiveViewFailureReason.unknown(error.localizedDescription)
            eventLog.log(
                "启动实时监看异常：\(reason.displayMessage)",
                level: .error,
                category: "监看"
            )

            let teardownContext = captureAndClearActiveStreamSession()
            frameSink.reset(for: UUID())
            transitionState(to: .stopping, summary: "启动异常，正在清理监看会话…")

            await performGracefulTeardownOnControlQueue(
                context: teardownContext,
                failureReason: reason,
                forceIdleWhenDone: false,
                reasonDescription: reason.displayMessage,
                capturedEpoch: capturedEpoch
            )
        }
    }

    private func bestEffortPreStartStopStream(snapshot: LiveViewSessionSnapshot) async {
        do {
            _ = try await wifiManager.httpClient.stopLiveView(
                snapshot: snapshot,
                timeout: Self.stopStreamTimeout
            )
        } catch {
            if Task.isCancelled || CameraHTTPSClient.isCancellation(error) {
                return
            }
            // 启动前 stop-stream 属 best-effort，严禁因此上报 Wi-Fi 通信故障。
            eventLog.log(
                "启动前清理残留推流（stop-stream）返回异常，继续执行 recmode：\(error.localizedDescription)",
                level: .debug,
                category: "监看"
            )
        }
    }

    private func enterRecModeWithRetry(snapshot: LiveViewSessionSnapshot) async throws {
        let deadline = Self.nowNanoseconds() &+ Self.nanoseconds(for: Self.recmodePhaseDeadline)
        var lastErrorDescription: String?

        while true {
            try Task.checkCancellation()
            let remaining = Self.remainingSeconds(until: deadline)
            guard remaining >= Self.minimumStepRemainingSeconds else {
                break
            }

            mayHaveEnteredRecMode = true
            let requestTimeout = min(Self.recmodeRequestTimeout, remaining)
            do {
                let response = try await wifiManager.httpClient.sendLiveViewCommand(
                    .recmode,
                    snapshot: snapshot,
                    timeout: requestTimeout,
                    mutatesLiveAuthState: true
                )
                try Task.checkCancellation()
                if response.isSuccess {
                    return
                }
                let message = response.header?.messages?.joined(separator: "；") ?? ""
                lastErrorDescription = message.isEmpty
                    ? "Result=\(response.resultCode)"
                    : "Result=\(response.resultCode)（\(message)）"
            } catch {
                if Task.isCancelled || CameraHTTPSClient.isCancellation(error) {
                    throw CancellationError()
                }
                if Self.isCertificateMismatch(error) {
                    throw StartPipelineError.failed(.certificateMismatch, reportLinkFailure: false)
                }
                if Self.isAuthenticationExpired(error) {
                    throw StartPipelineError.failed(.authenticationExpired, reportLinkFailure: false)
                }
                if Self.shouldReportStartLinkFailure(error) {
                    throw StartPipelineError.failed(
                        Self.mapStartHTTPError(error, stage: "切换拍摄模式（recmode）"),
                        reportLinkFailure: true
                    )
                }
                lastErrorDescription = error.localizedDescription
            }

            let afterRemaining = Self.remainingSeconds(until: deadline)
            guard afterRemaining >= Self.minimumStepRemainingSeconds else {
                break
            }
            let sleepDuration = min(Self.recmodeRetryInterval, afterRemaining)
            try await Task.sleep(nanoseconds: Self.nanoseconds(for: sleepDuration))
        }

        let detail = lastErrorDescription.map { "切换拍摄模式（recmode）超时：\($0)" }
            ?? "切换拍摄模式（recmode）超时。"
        throw StartPipelineError.failed(.timeout(detail), reportLinkFailure: false)
    }

    private func sendStartStream(
        localPort: UInt16,
        snapshot: LiveViewSessionSnapshot
    ) async throws {
        mayHaveCameraStream = true
        let response: LiveViewStartStreamResponse
        do {
            response = try await wifiManager.httpClient.startLiveView(
                udpPort: localPort,
                snapshot: snapshot,
                timeout: Self.startStreamTimeout
            )
        } catch {
            if Task.isCancelled || CameraHTTPSClient.isCancellation(error) {
                throw CancellationError()
            }
            throw StartPipelineError.failed(
                Self.mapStartHTTPError(error, stage: "启动实时监看推流（start-stream）"),
                reportLinkFailure: Self.shouldReportStartLinkFailure(error)
            )
        }

        try Task.checkCancellation()
        guard response.isSuccess else {
            mayHaveCameraStream = false
            let code = response.resultCode
            if code == 10 {
                throw StartPipelineError.failed(.cameraOccupied, reportLinkFailure: false)
            }
            let message = response.header?.messages?.joined(separator: "；") ?? ""
            throw StartPipelineError.failed(
                .cameraRejected(code: code, message: message),
                reportLinkFailure: false
            )
        }
    }

    private func fetchLiveViewPortWithRetry(
        snapshot: LiveViewSessionSnapshot
    ) async throws -> UInt16 {
        let deadline = Self.nowNanoseconds() &+ Self.nanoseconds(for: Self.getPortPhaseDeadline)
        var attempt = 0
        var lastErrorDescription: String?

        while true {
            try Task.checkCancellation()
            let remaining = Self.remainingSeconds(until: deadline)
            guard remaining >= Self.minimumStepRemainingSeconds else {
                break
            }

            let requestTimeout = min(Self.getPortRequestTimeout, remaining)
            do {
                let port = try await wifiManager.httpClient.fetchLiveViewPort(
                    snapshot: snapshot,
                    timeout: requestTimeout
                )
                try Task.checkCancellation()
                return port
            } catch {
                if Task.isCancelled || CameraHTTPSClient.isCancellation(error) {
                    throw CancellationError()
                }
                if Self.isCertificateMismatch(error) {
                    throw StartPipelineError.failed(.certificateMismatch, reportLinkFailure: false)
                }
                if Self.isAuthenticationExpired(error) {
                    throw StartPipelineError.failed(.authenticationExpired, reportLinkFailure: false)
                }
                if Self.shouldReportStartLinkFailure(error) {
                    throw StartPipelineError.failed(
                        Self.mapStartHTTPError(error, stage: "获取监看端口（get-lvport）"),
                        reportLinkFailure: true
                    )
                }
                lastErrorDescription = error.localizedDescription
            }

            attempt += 1
            let afterRemaining = Self.remainingSeconds(until: deadline)
            guard afterRemaining >= Self.minimumStepRemainingSeconds else {
                break
            }
            let backoff = min(
                Self.getPortRetryBaseInterval * Double(attempt),
                Self.getPortRetryMaxInterval
            )
            let sleepDuration = min(backoff, afterRemaining)
            try await Task.sleep(nanoseconds: Self.nanoseconds(for: sleepDuration))
        }

        let detail = lastErrorDescription.map { "获取监看端口（get-lvport）超时：\($0)" }
            ?? "获取监看端口（get-lvport）超时。"
        throw StartPipelineError.failed(.timeout(detail), reportLinkFailure: false)
    }

    // MARK: - 正常退出流水线（串行队列内执行）

    private func performGracefulTeardownOnControlQueue(
        context: TeardownContext,
        failureReason: LiveViewFailureReason?,
        forceIdleWhenDone: Bool,
        reasonDescription: String,
        capturedEpoch: UInt64
    ) async {
        var shouldKeepPrefetchPausedForImmediateRestart = false
        defer {
            // 无论停流是否成功或中途断链，只要不是无缝切回启动，退出停流阶段时必须释放相册预取暂停。
            if !shouldKeepPrefetchPausedForImmediateRestart {
                endPrefetchPauseIfHeld()
            }
        }

        // 1. 立即关闭 UDP/DTLS 传输并清空画布（不等待远端 HTTP）。
        frameSink.reset(for: UUID())
        await transport.stop()

        guard linkDropEpoch == capturedEpoch else {
            return
        }

        // 2. 链路仍在且非证书/鉴权致命错误时，best-effort 发送 stop-stream(2s) 与 playmode(3s, mutatesLiveAuthState: false)。
        let shouldSkipHTTPTeardown = failureReason == .certificateMismatch
            || failureReason == .authenticationExpired
        if let snapshot = context.snapshot, isWiFiReady, !shouldSkipHTTPTeardown {
            let shouldSendStopStream = context.mayHaveCameraStream || failureReason == nil
            let shouldSendPlayMode = context.mayHaveEnteredRecMode
                || context.mayHaveCameraStream
                || failureReason == nil

            if shouldSendStopStream || shouldSendPlayMode {
                let httpTask = Task { @MainActor [weak self] in
                    guard let self else {
                        return
                    }
                    if shouldSendStopStream, !Task.isCancelled {
                        do {
                            _ = try await self.wifiManager.httpClient.stopLiveView(
                                snapshot: snapshot,
                                timeout: Self.stopStreamTimeout
                            )
                        } catch {
                            if !Task.isCancelled && !CameraHTTPSClient.isCancellation(error) {
                                self.eventLog.log(
                                    "退出监看发送 stop-stream 未成功（忽略）：\(error.localizedDescription)",
                                    level: .debug,
                                    category: "监看"
                                )
                            }
                        }
                    }

                    if shouldSendPlayMode, !Task.isCancelled {
                        do {
                            _ = try await self.wifiManager.httpClient.sendLiveViewCommand(
                                .playmode,
                                snapshot: snapshot,
                                timeout: Self.playmodeTimeout,
                                mutatesLiveAuthState: false
                            )
                        } catch {
                            if !Task.isCancelled && !CameraHTTPSClient.isCancellation(error) {
                                self.eventLog.log(
                                    "退出监看切回 playmode 未成功（忽略）：\(error.localizedDescription)",
                                    level: .debug,
                                    category: "监看"
                                )
                            }
                        }
                    }
                }
                activeStopHTTPTask = httpTask
                await httpTask.value
                activeStopHTTPTask = nil
            }
        }

        guard linkDropEpoch == capturedEpoch else {
            return
        }

        eventLog.log("实时监看已停止（原因：\(reasonDescription)）。", level: .debug, category: "监看")

        // 3. 按状态机落位：正常退出后若上层已快速切回且条件全满足，保持预取暂停并直接重新入队启动；
        // 其余退出分支先解除相册预取暂停，再释放 `ownsCameraSession`。
        if forceIdleWhenDone || !desiredRunning {
            endPrefetchPauseIfHeld()
            transitionState(to: .idle, summary: "")
            return
        }
        if !isWiFiReady {
            endPrefetchPauseIfHeld()
            transitionState(to: .waitingWiFi, summary: "等待相机 Wi-Fi 就绪")
            return
        }
        if let failureReason {
            endPrefetchPauseIfHeld()
            transitionState(to: .failed(failureReason), summary: failureReason.displayMessage)
            return
        }
        if albumService.isCameraTransferBusy {
            endPrefetchPauseIfHeld()
            transitionState(to: .blockedByAlbumTransfer, summary: "相册传输进行中，监看已让路")
            return
        }
        if suppressAutoRestartForCurrentWiFiSession {
            endPrefetchPauseIfHeld()
            transitionState(to: .idle, summary: "")
            return
        }

        shouldKeepPrefetchPausedForImmediateRestart = true
        enqueueStart()
    }

    // MARK: - 媒体包投递与传输事件回调（MainActor）

    private func handlePipelineDelivery(_ delivery: PacketPipeline.Delivery) {
        guard activeStreamID == delivery.streamID else {
            return
        }

        if delivery.recoveredFromStall || state == .stalled || state == .requestingPort {
            let summary = makeReceivingSummary()
            if state == .stalled {
                eventLog.log("实时监看已恢复收到有效数据包。", level: .debug, category: "监看")
            }
            transitionState(to: .receiving, summary: summary)
        } else if delivery.isFirstFrame {
            let summary = makeReceivingSummary()
            if diagnosticsSummary != summary {
                diagnosticsSummary = summary
            }
            eventLog.log("已收到实时监看首帧画面。", level: .debug, category: "监看")
        }

        if let frame = delivery.frame {
            frameSink.enqueue(frame)
        }
    }

    private func handleTransportEvent(_ event: LiveViewTransportEvent, for streamID: UUID) {
        guard activeStreamID == streamID else {
            return
        }

        switch event {
        case .connected:
            guard state == .requestingPort || state == .stalled else {
                return
            }
            transitionState(to: .receiving, summary: makeReceivingSummary())
            eventLog.log(
                "实时监看 DTLS 通道已连接（\(makeEndpointSummary())）。",
                category: "监看"
            )

        case .stalled:
            guard state == .receiving else {
                return
            }
            packetPipeline?.markStalled()
            transitionState(to: .stalled, summary: "画面暂时无新帧（已静默 5 秒）")
            eventLog.log(
                "实时监看连续 5 秒未收到新数据包，保留末帧并提示画面暂停。",
                level: .warning,
                category: "监看"
            )

        case .silenceTimeout:
            guard state == .receiving || state == .stalled else {
                return
            }
            // 静默超时属监看域事件，严禁调用 `wifiManager.reportCommunicationFailure`。
            let reason = LiveViewFailureReason.timeout("连续 15 秒未收到相机监看画面。")
            eventLog.log(
                "实时监看连续 15 秒无新数据包，中止监看等待手动重试。",
                level: .warning,
                category: "监看"
            )
            _ = requestGracefulStop(
                failureReason: reason,
                forceIdleWhenDone: false,
                reasonDescription: reason.displayMessage
            )

        case .failed(let reason):
            guard state == .requestingPort || state == .receiving || state == .stalled else {
                return
            }
            // 所有 UDP/DTLS 错误严禁调用 `wifiManager.reportCommunicationFailure`。
            eventLog.log(
                "实时监看传输失败：\(reason.displayMessage)",
                level: .error,
                category: "监看"
            )
            _ = requestGracefulStop(
                failureReason: reason,
                forceIdleWhenDone: false,
                reasonDescription: reason.displayMessage
            )
        }
    }

    // MARK: - 会话状态与辅助方法

    private func transitionState(
        to newState: LiveViewStreamState,
        summary: String? = nil
    ) {
        let previousOwns = state.ownsCameraSession
        if state != newState {
            state = newState
        }
        if let summary, diagnosticsSummary != summary {
            diagnosticsSummary = summary
        }
        let newOwns = newState.ownsCameraSession
        if previousOwns != newOwns {
            onOwnershipChanged?(newOwns)
        }
        let remoteReady = isActiveForRemoteCommands
        if lastReportedRemoteControlReady != remoteReady {
            lastReportedRemoteControlReady = remoteReady
            onRemoteControlAvailabilityChanged?(remoteReady)
        }
    }

    private func beginPrefetchPauseIfNeeded() {
        guard !isHoldingPrefetchPause else {
            return
        }
        isHoldingPrefetchPause = true
        albumService.beginPrefetchPause(.liveView)
    }

    private func endPrefetchPauseIfHeld() {
        guard isHoldingPrefetchPause else {
            return
        }
        isHoldingPrefetchPause = false
        albumService.endPrefetchPause(.liveView)
    }

    private func captureAndClearActiveStreamSession() -> TeardownContext {
        let context = TeardownContext(
            snapshot: activeSnapshot,
            mayHaveEnteredRecMode: mayHaveEnteredRecMode,
            mayHaveCameraStream: mayHaveCameraStream
        )
        invalidateActiveStreamSession()
        return context
    }

    private func invalidateActiveStreamSession() {
        activeStreamID = nil
        activeSnapshot = nil
        activeLocalPort = nil
        activeRemoteHost = nil
        activeRemotePort = nil
        mayHaveEnteredRecMode = false
        mayHaveCameraStream = false
        packetPipeline?.invalidate()
        packetPipeline = nil
    }

    private func makeEndpointSummary() -> String {
        let local = activeLocalPort.map { ":\($0)" } ?? "未分配"
        let host = activeRemoteHost ?? "192.168.54.1"
        let remote = activeRemotePort.map { "\(host):\($0)" } ?? host
        return "本地 \(local) → \(remote)"
    }

    private func makeReceivingSummary() -> String {
        "正在接收实时画面（\(makeEndpointSummary())）"
    }

    // MARK: - 错误分类与时间计算

    private static func nowNanoseconds() -> UInt64 {
        DispatchTime.now().uptimeNanoseconds
    }

    private static func nanoseconds(for seconds: TimeInterval) -> UInt64 {
        UInt64(max(0, seconds) * 1_000_000_000.0)
    }

    private static func remainingSeconds(until deadlineNanoseconds: UInt64) -> TimeInterval {
        let now = nowNanoseconds()
        guard deadlineNanoseconds > now else {
            return 0
        }
        return TimeInterval(deadlineNanoseconds - now) / 1_000_000_000.0
    }

    private static func isCertificateMismatch(_ error: Error) -> Bool {
        if case CameraHTTPError.certificateMismatch = error {
            return true
        }
        return false
    }

    private static func isAuthenticationExpired(_ error: Error) -> Bool {
        if let httpError = error as? CameraHTTPError {
            switch httpError {
            case .notAuthenticated:
                return true
            case .httpStatus(401):
                return true
            case .cameraRejected(let code, _):
                return code == 401
            default:
                return false
            }
        }
        return false
    }

    private static func isTimeoutError(_ error: Error) -> Bool {
        if let urlError = error as? URLError, urlError.code == .timedOut {
            return true
        }
        if case CameraHTTPError.transport(let underlying) = error {
            if let urlError = underlying as? URLError, urlError.code == .timedOut {
                return true
            }
            let nsError = underlying as NSError
            return nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorTimedOut
        }
        let nsError = error as NSError
        return nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorTimedOut
    }

    /// 仅 start 阶段真实通信故障（非 `.certificateMismatch`、非 401、非超时、非取消）按 `CameraHTTPSClient.isLinkFailure` 判断。
    private static func shouldReportStartLinkFailure(_ error: Error) -> Bool {
        if CameraHTTPSClient.isCancellation(error)
            || isCertificateMismatch(error)
            || isAuthenticationExpired(error)
            || isTimeoutError(error) {
            return false
        }
        if let httpError = error as? CameraHTTPError {
            switch httpError {
            case .certificateMismatch, .notAuthenticated:
                return false
            case .httpStatus(let status):
                if status == 401 {
                    return false
                }
                return CameraHTTPSClient.isLinkFailure(httpError)
            case .transport(let underlying):
                if isTimeoutError(underlying) {
                    return false
                }
                return CameraHTTPSClient.isLinkFailure(underlying)
            case .invalidBaseURL:
                return CameraHTTPSClient.isLinkFailure(httpError)
            case .malformedResponse, .decodingFailed, .cameraRejected:
                return false
            }
        }
        return CameraHTTPSClient.isLinkFailure(error)
    }

    private static func mapStartHTTPError(_ error: Error, stage: String) -> LiveViewFailureReason {
        if isCertificateMismatch(error) {
            return .certificateMismatch
        }
        if isAuthenticationExpired(error) {
            return .authenticationExpired
        }
        if isTimeoutError(error) {
            return .timeout("\(stage)超时。")
        }
        if let httpError = error as? CameraHTTPError {
            switch httpError {
            case .certificateMismatch:
                return .certificateMismatch
            case .notAuthenticated:
                return .authenticationExpired
            case .httpStatus(let code):
                if code == 401 {
                    return .authenticationExpired
                }
                return .cameraRejected(code: code, message: "HTTP \(code)")
            case .cameraRejected(let code, let messages):
                let resolvedCode = code ?? -1
                if resolvedCode == 401 {
                    return .authenticationExpired
                }
                return .cameraRejected(
                    code: resolvedCode,
                    message: messages.joined(separator: "；")
                )
            case .invalidBaseURL:
                return .transportError("相机 HTTPS 地址无效。")
            case .malformedResponse:
                return .unknown("\(stage)返回格式无效。")
            case .decodingFailed(_, let detail, _):
                return .unknown("\(stage)响应解析失败：\(detail)")
            case .transport(let underlying):
                if isTimeoutError(underlying) {
                    return .timeout("\(stage)超时。")
                }
                return .transportError("\(stage)通信失败：\(underlying.localizedDescription)")
            }
        }
        return .unknown("\(stage)失败：\(error.localizedDescription)")
    }
}

/// 后台分片重组与主线程单槽投递管线。
///
/// 媒体包分片拼接在 `NWLiveViewTransport` 串行后台队列内完成，仅在凑齐完整 JPEG 帧或需恢复 `.stalled`
/// 时经单槽合并异步切回主线程，避免不完整分片与高频帧给主线程或 SwiftUI 造成额外负载。
private final class PacketPipeline: @unchecked Sendable {
    struct Delivery: Sendable {
        let streamID: UUID
        let frame: LiveViewFrame?
        let recoveredFromStall: Bool
        let isFirstFrame: Bool
    }

    private struct State: Sendable {
        var isInvalidated = false
        var reassembler: LumixLiveViewReassembler
        var pendingFrame: LiveViewFrame?
        var pendingStallRecovery = false
        var needsStallRecoveryNotification = false
        var isMainDeliveryScheduled = false
        var hasNotifiedFirstFrame = false
    }

    let streamID: UUID
    private let lock: OSAllocatedUnfairLock<State>

    init(streamID: UUID) {
        self.streamID = streamID
        self.lock = OSAllocatedUnfairLock(
            initialState: State(reassembler: LumixLiveViewReassembler(streamID: streamID))
        )
    }

    func markStalled() {
        lock.withLock { state in
            guard !state.isInvalidated else {
                return
            }
            state.needsStallRecoveryNotification = true
        }
    }

    func invalidate() {
        lock.withLock { state in
            state.isInvalidated = true
            state.pendingFrame = nil
            state.pendingStallRecovery = false
            state.needsStallRecoveryNotification = false
        }
    }

    func ingest(
        _ datagram: Data,
        scheduleMainDrain: @escaping @Sendable () -> Void
    ) {
        let shouldSchedule = lock.withLock { state -> Bool in
            guard !state.isInvalidated else {
                return false
            }

            let frame = state.reassembler.ingest(datagram)
            let hasValidPacketActivity = frame != nil
                || state.reassembler.isAssemblingFrame
                || LumixLiveViewPacketHeader.parse(datagram) != nil

            var hasSignal = false
            if hasValidPacketActivity && state.needsStallRecoveryNotification {
                state.needsStallRecoveryNotification = false
                state.pendingStallRecovery = true
                hasSignal = true
            }

            if let frame {
                state.pendingFrame = frame
                hasSignal = true
            }

            guard hasSignal, !state.isMainDeliveryScheduled else {
                return false
            }
            state.isMainDeliveryScheduled = true
            return true
        }

        if shouldSchedule {
            scheduleMainDrain()
        }
    }

    func drainMainDelivery() -> Delivery? {
        lock.withLock { state in
            state.isMainDeliveryScheduled = false
            guard !state.isInvalidated else {
                state.pendingFrame = nil
                state.pendingStallRecovery = false
                return nil
            }

            let frame = state.pendingFrame
            state.pendingFrame = nil
            let recovered = state.pendingStallRecovery
            state.pendingStallRecovery = false

            guard frame != nil || recovered else {
                return nil
            }

            let isFirstFrame: Bool
            if frame != nil, !state.hasNotifiedFirstFrame {
                state.hasNotifiedFirstFrame = true
                isFirstFrame = true
            } else {
                isFirstFrame = false
            }

            return Delivery(
                streamID: streamID,
                frame: frame,
                recoveredFromStall: recovered,
                isFirstFrame: isFirstFrame
            )
        }
    }
}
