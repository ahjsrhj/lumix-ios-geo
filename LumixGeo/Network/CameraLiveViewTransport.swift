import Foundation
import Network
import Security

/// 实时监看 UDP/DTLS 传输层向上游上报的生命周期与静默事件。
enum LiveViewTransportEvent: Equatable, Sendable {
    case connected
    case stalled
    case silenceTimeout
    case failed(LiveViewFailureReason)
}

/// 传输层启动前的参数校验与生命周期错误。
enum LiveViewTransportError: LocalizedError, Sendable {
    case invalidLocalPort(UInt16)
    case invalidRemoteEndpoint(host: String, port: UInt16)
    case missingCertificateFingerprint
    case startRetryLimitExceeded(attempts: Int)

    var errorDescription: String? {
        switch self {
        case .invalidLocalPort(let port):
            return "无效的本地 UDP 端口：\(port)。"
        case .invalidRemoteEndpoint(let host, let port):
            return "无效的相机 UDP 目标地址：\(host):\(port)。"
        case .missingCertificateFingerprint:
            return "缺少相机证书 SHA-256 指纹，无法建立 DTLS 连接。"
        case .startRetryLimitExceeded(let attempts):
            return "清理上一轮实时监看连接超时，重试 \(attempts) 次后仍未就绪。"
        }
    }
}

/// 相机实时监看媒体流传输协议（供 `CameraLiveViewService` 依赖与测试替身注入）。
protocol LiveViewTransport: AnyObject, Sendable {
    func start(
        localPort: UInt16,
        remoteHost: String,
        remotePort: UInt16,
        expectedCertificateFingerprint: Data,
        onPacket: @escaping @Sendable (Data) -> Void,
        onEvent: @escaping @Sendable (LiveViewTransportEvent) -> Void
    ) async throws

    func stop() async

    func setSilenceTimerPaused(_ paused: Bool)
}

/// 基于 `Network.framework` 的 DTLS 1.2 / UDP 实时监看传输实现。
///
/// 并发模型：全部可变状态、`NWConnection` 回调、DTLS 证书校验回调与静默计时器
/// 严格串行化在独立 `queue` 上执行，对外暴露的 `start`/`stop`/`setSilenceTimerPaused`
/// 均异步切入该队列，避免数据竞争并防止阻塞 Swift 并发协作线程池。
///
/// 静默计时语义：`Network.framework` 在 DTLS 层内部消费握手记录与控制 alert，
/// 仅向 `NWConnection.receiveMessage` 投递解密后的应用层报文（application data），
/// 因此 DTLS 握手重试与 alert 不会重置静默计时器；本传输层不解析应用层媒体载荷，
/// 凡收到非空应用层报文即刷新最后收包时间戳并重置 5s（`.stalled`）/ 15s（`.silenceTimeout`）静默窗口。
final class NWLiveViewTransport: LiveViewTransport, @unchecked Sendable {
    /// 默认连续无非空应用层报文触发 `.stalled` 的时长（秒）。
    static let defaultStalledThreshold: TimeInterval = 5.0
    /// 默认连续无非空应用层报文触发 `.silenceTimeout` 的时长（秒）。
    static let defaultSilenceTimeoutThreshold: TimeInterval = 15.0
    /// 默认 DTLS 握手超时时长（秒），防止对端无响应或瞬态 `.waiting(.tls)` 时永久滞留 `.preparing`。
    static let defaultHandshakeTimeout: TimeInterval = 10.0
    /// 默认 `stop()` 等待旧连接进入 `.cancelled` 的兜底超时时长（秒），防止底层回调缺失引发永久挂起。
    static let defaultStopTimeout: TimeInterval = 2.0
    /// `start()` 遭遇并发竞争导致清理未完成时的最大重试次数，防止无界循环。
    static let maxStartAttempts = 3

    /// 独立于 `Session` 的证书校验拒绝标记，避免 `verify_block` 捕获 `Session` 形成循环引用。
    private final class PinVerificationState: @unchecked Sendable {
        var rejected = false
    }

    /// 单次 DTLS/UDP 连接会话态；所有可变字段严格在 `NWLiveViewTransport.queue` 上串行读写。
    private final class Session: @unchecked Sendable {
        let id: UInt64
        let localPort: UInt16
        let connection: NWConnection
        let pinState: PinVerificationState
        let onPacket: @Sendable (Data) -> Void
        let onEvent: @Sendable (LiveViewTransportEvent) -> Void

        var isStopping = false
        var isConnected = false
        var hasTerminated = false
        var hasEmittedFailure = false

        var lastPacketUptimeNanoseconds: UInt64 = 0
        var didEmitStalled = false
        var didEmitSilenceTimeout = false

        init(
            id: UInt64,
            localPort: UInt16,
            connection: NWConnection,
            pinState: PinVerificationState,
            onPacket: @escaping @Sendable (Data) -> Void,
            onEvent: @escaping @Sendable (LiveViewTransportEvent) -> Void
        ) {
            self.id = id
            self.localPort = localPort
            self.connection = connection
            self.pinState = pinState
            self.onPacket = onPacket
            self.onEvent = onEvent
        }
    }

    private static let queueSpecificKey = DispatchSpecificKey<UUID>()
    private let queueSpecificID = UUID()

    private let queue = DispatchQueue(
        label: "com.lumixgeo.liveview.transport",
        qos: .userInitiated
    )

    private let stalledThreshold: TimeInterval
    private let silenceTimeoutThreshold: TimeInterval
    private let handshakeTimeout: TimeInterval?
    private let stopTimeout: TimeInterval

    // MARK: - 以下状态仅允许在 `queue` 上读写

    private var nextSessionID: UInt64 = 0
    private var activeSession: Session?
    /// 正在等待 `.cancelled` 释放本地 UDP 端口的旧连接集合。
    private var cancellingSessions: [UInt64: Session] = [:]
    /// 等待全部旧连接完整进入 `.cancelled` 后才返回的 `stop()` continuation 列表。
    private var stopWaiters: [CheckedContinuation<Void, Never>] = []

    /// 纯被动收包静默计时器（Bulb 长曝光期间暂停，不发任何 HTTP/UDP 探活）。
    private var silenceTimer: DispatchSourceTimer?
    private var isSilenceTimerPaused = false

    /// 握手阶段超时计时器（进入 `.ready` 后立即取消）。
    private var handshakeTimer: DispatchSourceTimer?

    /// `stop()` 等待旧连接进入 `.cancelled` 的兜底超时计时器。
    private var stopTimeoutTimer: DispatchSourceTimer?

    init(
        stalledThreshold: TimeInterval = NWLiveViewTransport.defaultStalledThreshold,
        silenceTimeoutThreshold: TimeInterval = NWLiveViewTransport.defaultSilenceTimeoutThreshold,
        handshakeTimeout: TimeInterval? = NWLiveViewTransport.defaultHandshakeTimeout,
        stopTimeout: TimeInterval = NWLiveViewTransport.defaultStopTimeout
    ) {
        self.stalledThreshold = max(0.1, stalledThreshold)
        self.silenceTimeoutThreshold = max(self.stalledThreshold, silenceTimeoutThreshold)
        if let handshakeTimeout, handshakeTimeout > 0 {
            self.handshakeTimeout = handshakeTimeout
        } else {
            self.handshakeTimeout = nil
        }
        self.stopTimeout = max(0.1, stopTimeout)
        self.queue.setSpecific(key: Self.queueSpecificKey, value: queueSpecificID)
    }

    deinit {
        // 若析构恰好发生在 `queue` 上（例如最后一个强引用由队列回调释放），直接执行避免 `queue.sync` 死锁；
        // 否则通过非逃逸 `queue.sync` 串行收敛队列态并取出全部残留 `stopWaiters`，避免 continuation 泄漏导致挂起。
        let pendingWaiters: [CheckedContinuation<Void, Never>]
        if DispatchQueue.getSpecific(key: Self.queueSpecificKey) == queueSpecificID {
            pendingWaiters = drainForDeinitOnQueue()
        } else {
            pendingWaiters = queue.sync {
                drainForDeinitOnQueue()
            }
        }

        for waiter in pendingWaiters {
            waiter.resume()
        }
    }

    private func drainForDeinitOnQueue() -> [CheckedContinuation<Void, Never>] {
        cancelAllTimersOnQueue()
        cancelStopTimeoutTimerOnQueue()
        if let active = activeSession {
            activeSession = nil
            active.isStopping = true
            active.hasTerminated = true
            active.connection.stateUpdateHandler = nil
            active.connection.cancel()
        }
        for session in cancellingSessions.values {
            session.isStopping = true
            session.hasTerminated = true
            session.connection.stateUpdateHandler = nil
            session.connection.cancel()
        }
        cancellingSessions.removeAll()
        let waiters = stopWaiters
        stopWaiters.removeAll()
        return waiters
    }

    // MARK: - LiveViewTransport

    func start(
        localPort: UInt16,
        remoteHost: String,
        remotePort: UInt16,
        expectedCertificateFingerprint: Data,
        onPacket: @escaping @Sendable (Data) -> Void,
        onEvent: @escaping @Sendable (LiveViewTransportEvent) -> Void
    ) async throws {
        let trimmedHost = remoteHost.trimmingCharacters(in: .whitespacesAndNewlines)
        guard localPort > 0, let localNWPort = NWEndpoint.Port(rawValue: localPort) else {
            throw LiveViewTransportError.invalidLocalPort(localPort)
        }
        guard !trimmedHost.isEmpty, remotePort > 0, let remoteNWPort = NWEndpoint.Port(rawValue: remotePort) else {
            throw LiveViewTransportError.invalidRemoteEndpoint(host: remoteHost, port: remotePort)
        }
        guard !expectedCertificateFingerprint.isEmpty else {
            throw LiveViewTransportError.missingCertificateFingerprint
        }

        // 启动新连接前必须等待上一轮 NWConnection 完整进入 `.cancelled`，
        // 避免系统内核尚未释放旧本地 UDP 端口就触发 EADDRINUSE；
        // 限制最大重试次数，防止并发竞争或底层异常导致无界循环。
        for _ in 0..<Self.maxStartAttempts {
            await stop()
            try Task.checkCancellation()

            let installed: Bool = await withCheckedContinuation { continuation in
                queue.async {
                    if self.activeSession != nil || !self.cancellingSessions.isEmpty {
                        continuation.resume(returning: false)
                        return
                    }
                    self.startNewSessionOnQueue(
                        localPort: localPort,
                        localNWPort: localNWPort,
                        remoteHost: trimmedHost,
                        remoteNWPort: remoteNWPort,
                        expectedCertificateFingerprint: expectedCertificateFingerprint,
                        onPacket: onPacket,
                        onEvent: onEvent
                    )
                    continuation.resume(returning: true)
                }
            }
            if installed {
                return
            }
        }

        throw LiveViewTransportError.startRetryLimitExceeded(attempts: Self.maxStartAttempts)
    }

    func stop() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            queue.async {
                self.cancelAllTimersOnQueue()

                if let active = self.activeSession {
                    self.activeSession = nil
                    active.isStopping = true
                    if !active.hasTerminated {
                        self.cancellingSessions[active.id] = active
                        active.connection.cancel()
                    }
                }

                if self.cancellingSessions.isEmpty {
                    self.cancelStopTimeoutTimerOnQueue()
                    continuation.resume()
                    return
                }

                self.stopWaiters.append(continuation)
                self.scheduleStopTimeoutTimerIfNeededOnQueue()
            }
        }
    }

    func setSilenceTimerPaused(_ paused: Bool) {
        queue.async {
            guard self.isSilenceTimerPaused != paused else { return }
            self.isSilenceTimerPaused = paused

            guard let session = self.activeSession,
                  session.isConnected,
                  !session.isStopping,
                  !session.hasTerminated else {
                if paused {
                    self.cancelSilenceTimerOnQueue()
                }
                return
            }

            if paused {
                // Bulb 长曝光期间暂停静默计时，避免把合法黑屏/长曝光误判为停帧。
                self.cancelSilenceTimerOnQueue()
            } else {
                // 解锁后从当前时间重新起算 5s / 15s 静默窗口。
                session.lastPacketUptimeNanoseconds = DispatchTime.now().uptimeNanoseconds
                session.didEmitStalled = false
                session.didEmitSilenceTimeout = false
                self.scheduleSilenceTimerOnQueue(for: session, after: self.stalledThreshold)
            }
        }
    }

    // MARK: - 会话创建与状态回调（queue 内执行）

    private func startNewSessionOnQueue(
        localPort: UInt16,
        localNWPort: NWEndpoint.Port,
        remoteHost: String,
        remoteNWPort: NWEndpoint.Port,
        expectedCertificateFingerprint: Data,
        onPacket: @escaping @Sendable (Data) -> Void,
        onEvent: @escaping @Sendable (LiveViewTransportEvent) -> Void
    ) {
        nextSessionID &+= 1
        let sessionID = nextSessionID

        let udpOptions = NWProtocolUDP.Options()
        let dtlsOptions = NWProtocolTLS.Options()
        let secOptions = dtlsOptions.securityProtocolOptions
        sec_protocol_options_set_min_tls_protocol_version(secOptions, .DTLSv12)
        sec_protocol_options_set_max_tls_protocol_version(secOptions, .DTLSv12)

        // verify_block 运行在同一个串行 queue 上，仅捕获轻量 pinState 避免循环引用。
        let pinState = PinVerificationState()

        sec_protocol_options_set_verify_block(
            secOptions,
            { _, secTrust, completion in
                let trust = sec_trust_copy_ref(secTrust).takeRetainedValue()
                guard let leafDER = Self.leafCertificateDER(from: trust) else {
                    pinState.rejected = true
                    completion(false)
                    return
                }

                let matched = LumixLiveViewPinVerifier.matches(
                    leafCertificateDER: leafDER,
                    expectedFingerprint: expectedCertificateFingerprint
                )
                if !matched {
                    pinState.rejected = true
                }
                completion(matched)
            },
            queue
        )

        let parameters = NWParameters(dtls: dtlsOptions, udp: udpOptions)
        // 严格绑定相机 `start-stream` 协商的本地 UDP 端口，严禁开启端口复用以防幽灵流混包。
        parameters.requiredLocalEndpoint = .hostPort(
            host: .ipv4(.any),
            port: localNWPort
        )
        parameters.allowLocalEndpointReuse = false

        let remoteNWHost: NWEndpoint.Host
        if let ipv4 = IPv4Address(remoteHost) {
            remoteNWHost = .ipv4(ipv4)
        } else {
            remoteNWHost = NWEndpoint.Host(remoteHost)
        }

        let connection = NWConnection(
            host: remoteNWHost,
            port: remoteNWPort,
            using: parameters
        )

        let session = Session(
            id: sessionID,
            localPort: localPort,
            connection: connection,
            pinState: pinState,
            onPacket: onPacket,
            onEvent: onEvent
        )
        activeSession = session

        connection.stateUpdateHandler = { [weak self] newState in
            self?.handleStateUpdateOnQueue(newState, for: session)
        }

        if let handshakeTimeout {
            scheduleHandshakeTimerOnQueue(for: session, after: handshakeTimeout)
        }

        connection.start(queue: queue)
    }

    private func handleStateUpdateOnQueue(_ state: NWConnection.State, for session: Session) {
        switch state {
        case .setup, .preparing:
            break

        case .ready:
            guard activeSession?.id == session.id, !session.isStopping, !session.hasTerminated else {
                return
            }
            cancelHandshakeTimerOnQueue()
            session.isConnected = true
            session.lastPacketUptimeNanoseconds = DispatchTime.now().uptimeNanoseconds
            session.didEmitStalled = false
            session.didEmitSilenceTimeout = false

            if !isSilenceTimerPaused {
                scheduleSilenceTimerOnQueue(for: session, after: stalledThreshold)
            }

            session.onEvent(.connected)
            scheduleNextReceiveOnQueue(for: session)

        case .waiting(let error):
            guard activeSession?.id == session.id, !session.isStopping, !session.hasTerminated else {
                return
            }
            // Network.framework 在本地端口冲突（EADDRINUSE）、证书/Pin 拒绝或 ICMP 不可达时
            // 常先进 `.waiting(NWError)` 而非 `.failed`：此处仅对明确不可恢复的硬错误立刻中止，
            // 其余 DTLS 握手重试等瞬态 `.waiting(.tls)` 留给 `handshakeTimer`（10s）兜底。
            if session.pinState.rejected {
                failSessionOnQueue(session, reason: .certificateMismatch)
            } else if Self.isHardWaitingError(error) {
                failSessionOnQueue(session, reason: Self.mapFailureReason(error, session: session))
            }

        case .failed(let error):
            guard activeSession?.id == session.id, !session.isStopping, !session.hasTerminated else {
                return
            }
            failSessionOnQueue(session, reason: Self.mapFailureReason(error, session: session))

        case .cancelled:
            let shouldEmitDelayedPinMismatch =
                session.pinState.rejected && !session.isStopping && !session.hasEmittedFailure
            if shouldEmitDelayedPinMismatch {
                session.hasEmittedFailure = true
            }

            session.hasTerminated = true
            session.connection.stateUpdateHandler = nil

            if activeSession?.id == session.id {
                activeSession = nil
                cancelAllTimersOnQueue()
            }
            cancellingSessions.removeValue(forKey: session.id)

            if shouldEmitDelayedPinMismatch {
                session.onEvent(.failed(.certificateMismatch))
            }

            if cancellingSessions.isEmpty {
                cancelStopTimeoutTimerOnQueue()
                resumeAllStopWaitersOnQueue()
            }

        @unknown default:
            break
        }
    }

    private func failSessionOnQueue(_ session: Session, reason: LiveViewFailureReason) {
        guard !session.isStopping, !session.hasEmittedFailure else { return }
        session.hasEmittedFailure = true

        if activeSession?.id == session.id {
            activeSession = nil
            cancelAllTimersOnQueue()
        }

        if !session.hasTerminated {
            cancellingSessions[session.id] = session
            // 显式调用 cancel() 确保连接最终过渡到 `.cancelled` 并释放本地 UDP 端口。
            session.connection.cancel()
        }

        session.onEvent(.failed(reason))
    }

    // MARK: - UDP/DTLS 循环收包（queue 内执行）

    private func scheduleNextReceiveOnQueue(for session: Session) {
        guard activeSession?.id == session.id,
              !session.isStopping,
              !session.hasTerminated,
              !session.hasEmittedFailure else {
            return
        }

        session.connection.receiveMessage { [weak self] content, context, _, error in
            guard let self else { return }
            self.handleReceiveMessageOnQueue(
                session: session,
                content: content,
                context: context,
                error: error
            )
        }
    }

    private func handleReceiveMessageOnQueue(
        session: Session,
        content: Data?,
        context: NWConnection.ContentContext?,
        error: NWError?
    ) {
        guard activeSession?.id == session.id,
              !session.isStopping,
              !session.hasTerminated,
              !session.hasEmittedFailure else {
            return
        }

        // `Network.framework` 仅向 `receiveMessage` 投递解密后的应用层报文（DTLS 握手记录与 alert
        // 在协议栈内部处理，不会到达此处）；收到非空应用报文即重置 5s / 15s 静默窗口。
        if let data = content, !data.isEmpty {
            recordApplicationPacketOnQueue(for: session)
            session.onPacket(data)
        }

        if let error {
            if case .posix(.ECANCELED) = error {
                return
            }
            failSessionOnQueue(session, reason: Self.mapFailureReason(error, session: session))
            return
        }

        // 对端主动发送 DTLS close_notify 时 `context.isFinal == true`，避免空转死循环。
        if context?.isFinal == true && (content == nil || content?.isEmpty == true) {
            failSessionOnQueue(
                session,
                reason: .transportError("相机已关闭实时监看 DTLS 会话。")
            )
            return
        }

        scheduleNextReceiveOnQueue(for: session)
    }

    // MARK: - 被动收包静默计时器与握手超时（queue 内执行）

    /// 记录一条解密后的非空应用层报文并刷新 5s / 15s 静默窗口。
    ///
    /// `Network.framework` 不会向 `receiveMessage` 投递 DTLS 握手记录或控制 alert，
    /// 因此仅应用层非空载荷会触发本方法。
    private func recordApplicationPacketOnQueue(for session: Session) {
        session.lastPacketUptimeNanoseconds = DispatchTime.now().uptimeNanoseconds

        // 正常持续收包时仅记录时间戳，不逐包重设内核 timer；
        // 仅在从 `.stalled` 恢复时把下一次唤醒拉回 `stalledThreshold`（5s）。
        if session.didEmitStalled || session.didEmitSilenceTimeout {
            session.didEmitStalled = false
            session.didEmitSilenceTimeout = false
            if !isSilenceTimerPaused {
                scheduleSilenceTimerOnQueue(for: session, after: stalledThreshold)
            }
        }
    }

    private func scheduleSilenceTimerOnQueue(for session: Session, after delay: TimeInterval) {
        cancelSilenceTimerOnQueue()
        guard activeSession?.id == session.id,
              session.isConnected,
              !session.isStopping,
              !session.hasTerminated,
              !isSilenceTimerPaused else {
            return
        }

        let safeDelay = max(0.05, delay)
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(
            deadline: .now() + safeDelay,
            repeating: .never,
            leeway: .milliseconds(50)
        )
        timer.setEventHandler { [weak self] in
            self?.handleSilenceTimerFiredOnQueue(for: session)
        }
        silenceTimer = timer
        timer.resume()
    }

    private func handleSilenceTimerFiredOnQueue(for session: Session) {
        guard activeSession?.id == session.id,
              session.isConnected,
              !session.isStopping,
              !session.hasTerminated,
              !isSilenceTimerPaused else {
            cancelSilenceTimerOnQueue()
            return
        }

        let now = DispatchTime.now().uptimeNanoseconds
        let elapsedNanoseconds = now >= session.lastPacketUptimeNanoseconds
            ? now - session.lastPacketUptimeNanoseconds
            : 0
        let elapsedSeconds = TimeInterval(elapsedNanoseconds) / 1_000_000_000.0

        // 距离最后一个有效包尚不足 5s，按剩余时间精确重排下一次唤醒。
        if elapsedSeconds < stalledThreshold {
            scheduleSilenceTimerOnQueue(for: session, after: stalledThreshold - elapsedSeconds)
            return
        }

        if !session.didEmitStalled {
            session.didEmitStalled = true
            session.onEvent(.stalled)
        }

        // 已达 15s 连续静默上限，触发 `.silenceTimeout` 并停止本轮静默计时。
        if elapsedSeconds >= silenceTimeoutThreshold {
            if !session.didEmitSilenceTimeout {
                session.didEmitSilenceTimeout = true
                cancelSilenceTimerOnQueue()
                session.onEvent(.silenceTimeout)
            }
            return
        }

        scheduleSilenceTimerOnQueue(for: session, after: silenceTimeoutThreshold - elapsedSeconds)
    }

    private func scheduleHandshakeTimerOnQueue(for session: Session, after timeout: TimeInterval) {
        cancelHandshakeTimerOnQueue()
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(
            deadline: .now() + timeout,
            repeating: .never,
            leeway: .milliseconds(100)
        )
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            guard self.activeSession?.id == session.id,
                  !session.isConnected,
                  !session.isStopping,
                  !session.hasTerminated else {
                return
            }
            if session.pinState.rejected {
                self.failSessionOnQueue(session, reason: .certificateMismatch)
            } else {
                self.failSessionOnQueue(
                    session,
                    reason: .timeout("DTLS 握手超时，未收到相机实时监看响应。")
                )
            }
        }
        handshakeTimer = timer
        timer.resume()
    }

    private func cancelSilenceTimerOnQueue() {
        silenceTimer?.setEventHandler(handler: nil)
        silenceTimer?.cancel()
        silenceTimer = nil
    }

    private func cancelHandshakeTimerOnQueue() {
        handshakeTimer?.setEventHandler(handler: nil)
        handshakeTimer?.cancel()
        handshakeTimer = nil
    }

    private func cancelAllTimersOnQueue() {
        cancelSilenceTimerOnQueue()
        cancelHandshakeTimerOnQueue()
    }

    private func scheduleStopTimeoutTimerIfNeededOnQueue() {
        guard stopTimeoutTimer == nil else { return }
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(
            deadline: .now() + stopTimeout,
            repeating: .never,
            leeway: .milliseconds(50)
        )
        timer.setEventHandler { [weak self] in
            self?.handleStopTimeoutFiredOnQueue()
        }
        stopTimeoutTimer = timer
        timer.resume()
    }

    private func handleStopTimeoutFiredOnQueue() {
        cancelStopTimeoutTimerOnQueue()
        // `.cancelled` 超时未达时兜底强制清空残留会话并唤醒全部 `stop()` 等待方，避免永久 hang。
        for session in cancellingSessions.values {
            session.isStopping = true
            session.hasTerminated = true
            session.connection.stateUpdateHandler = nil
            session.connection.cancel()
        }
        cancellingSessions.removeAll()
        resumeAllStopWaitersOnQueue()
    }

    private func cancelStopTimeoutTimerOnQueue() {
        stopTimeoutTimer?.setEventHandler(handler: nil)
        stopTimeoutTimer?.cancel()
        stopTimeoutTimer = nil
    }

    private func resumeAllStopWaitersOnQueue() {
        guard !stopWaiters.isEmpty else { return }
        let waiters = stopWaiters
        stopWaiters.removeAll()
        for waiter in waiters {
            waiter.resume()
        }
    }

    // MARK: - 证书提取与错误归类

    private static func leafCertificateDER(from trust: SecTrust) -> Data? {
        guard let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate],
              let leaf = chain.first else {
            return nil
        }
        return SecCertificateCopyData(leaf) as Data
    }

    private static func isHardWaitingError(_ error: NWError) -> Bool {
        switch error {
        case .dns:
            return true
        case .tls(let status):
            return Self.isIrrecoverableTLSCertificateError(status)
        case .posix(let code):
            switch code {
            case .EADDRINUSE,
                 .EADDRNOTAVAIL,
                 .ECONNREFUSED,
                 .EHOSTUNREACH,
                 .ENETUNREACH,
                 .EHOSTDOWN,
                 .ENETDOWN,
                 .ECONNRESET,
                 .ETIMEDOUT,
                 .EACCES,
                 .EPERM,
                 .EINVAL,
                 .EMSGSIZE,
                 .EAFNOSUPPORT,
                 .EPIPE,
                 .EPROTONOSUPPORT:
                return true
            default:
                return false
            }
        @unknown default:
            return false
        }
    }

    /// 仅对明确不可恢复的证书/信任拒绝 TLS 状态码在 `.waiting` 阶段立即判死；
    /// 其余 DTLS 握手重试等瞬态 `.waiting(.tls)` 留待 `handshakeTimer`（默认 10s）兜底。
    private static func isIrrecoverableTLSCertificateError(_ status: OSStatus) -> Bool {
        switch status {
        case errSSLBadCert,
             errSSLXCertChainInvalid,
             errSSLUnknownRootCert,
             errSSLNoRootCert,
             errSSLCertExpired,
             errSSLCertNotYetValid,
             errSSLHostNameMismatch,
             errSSLPeerBadCert,
             errSSLPeerUnsupportedCert,
             errSSLPeerCertRevoked,
             errSSLPeerCertExpired,
             errSSLPeerCertUnknown,
             errSSLPeerUnknownCA:
            return true
        default:
            return false
        }
    }

    private static func mapFailureReason(_ error: NWError, session: Session) -> LiveViewFailureReason {
        if session.pinState.rejected {
            return .certificateMismatch
        }

        switch error {
        case .posix(let code):
            switch code {
            case .EADDRINUSE:
                return .transportError("本地 UDP 端口 \(session.localPort) 已被占用（EADDRINUSE）。")
            case .EADDRNOTAVAIL:
                return .transportError("本地 UDP 端点不可用（EADDRNOTAVAIL）。")
            case .ECONNREFUSED:
                return .transportError("相机拒绝 UDP/DTLS 连接（ICMP 端口不可达 / ECONNREFUSED）。")
            case .EHOSTUNREACH, .ENETUNREACH, .EHOSTDOWN, .ENETDOWN:
                return .transportError("相机网络不可达（ICMP / POSIX \(code.rawValue)）。")
            case .ETIMEDOUT:
                return .timeout("UDP/DTLS 传输超时（ETIMEDOUT）。")
            case .ECONNRESET:
                return .transportError("相机重置了 DTLS/UDP 连接（ECONNRESET）。")
            default:
                return .transportError("UDP 传输错误（POSIX \(code.rawValue)：\(error.localizedDescription)）。")
            }
        case .tls(let status):
            return .transportError("DTLS 握手或加密通道失败（OSStatus \(status)）。")
        case .dns(let dnsStatus):
            return .transportError("相机地址解析失败（DNS \(dnsStatus)）。")
        @unknown default:
            return .transportError("UDP/DTLS 传输异常：\(error.localizedDescription)")
        }
    }
}
