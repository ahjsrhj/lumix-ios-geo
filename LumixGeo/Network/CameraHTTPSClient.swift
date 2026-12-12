import Foundation
import os
import Security

enum CameraHTTPError: LocalizedError, @unchecked Sendable {
    case invalidBaseURL
    case notAuthenticated
    case httpStatus(Int)
    case malformedResponse
    /// 响应 JSON 结构与预期模型不符（附带原始响应摘要，便于真机定位字段差异）。
    case decodingFailed(path: String, detail: String, payload: String)
    case cameraRejected(code: Int?, messages: [String])
    case certificateMismatch
    case transport(Error)

    var errorDescription: String? {
        switch self {
        case .invalidBaseURL:
            return "相机 HTTPS 地址无效。"
        case .notAuthenticated:
            return "尚未完成相机鉴权。"
        case .httpStatus(let status):
            return "相机返回 HTTP \(status)。"
        case .malformedResponse:
            return "相机响应格式无法解析。"
        case .decodingFailed(let path, let detail, let payload):
            return "相机响应结构与预期不符（\(path)）：\(detail)；原始响应：\(payload)"
        case .cameraRejected(let code, let messages):
            let detail = messages.isEmpty ? "无附加信息" : messages.joined(separator: "；")
            if let code {
                return "相机拒绝请求（ResponseCode=\(code)）：\(detail)"
            }
            return "相机拒绝请求：\(detail)"
        case .certificateMismatch:
            return "相机证书指纹校验失败，已中止连接。"
        case .transport(let error):
            return "与相机通信失败：\(error.localizedDescription)"
        }
    }

    /// 是否属于「链路不可用」类错误（相机断电 / 热点消失 / Wi-Fi 被系统切走 / 鉴权失效）。
    ///
    /// 这类错误说明相册会话已经不可继续，相册层必须立刻回落到「相机已断开」并给出重连入口，
    /// 而不是让界面停留在「加载失败」但仍显示旧数据的假在线状态。
    var isLinkFailure: Bool {
        switch self {
        case .notAuthenticated, .invalidBaseURL, .certificateMismatch:
            return true
        case .httpStatus(let status):
            // 只认鉴权失效。相机嵌入式服务在过载 / 请求异常时会返回 5xx，
            // 此时相机仍在网且链路正常，把它算作断链会误杀整个相册会话。
            return status == 401 || status == 403
        case .transport(let error):
            return CameraHTTPSClient.isLinkFailure(error)
        case .malformedResponse, .decodingFailed, .cameraRejected:
            return false
        }
    }

    /// 是否属于「请求被主动取消」（视图销毁 / 用户取消 / 会话重置），不应记为通信故障。
    var isCancellation: Bool {
        guard case .transport(let error) = self else {
            return false
        }
        return CameraHTTPSClient.isCancellation(error)
    }
}

/// 相机 HTTPS 客户端：TLS 叶证书 SHA-256 指纹 Pinning + `'Bearer <token>'` 鉴权头。
final class CameraHTTPSClient: @unchecked Sendable {
    static let defaultBaseURLString = "https://192.168.54.1/"
    /// 分块下载阈值（16 MiB）。
    static let chunkedDownloadThreshold = 0x1000000
    /// `media/image` 分块下载单块上限（4 MiB，减少往返并避免单块过长占满相机连接）。
    private static let downloadChunkSize = 4 << 20
    /// 多块下载的块间喘息间隔（300ms，参考 LUMIX Lab 块间 `500ms` 退避策略）。
    private static let interChunkPauseNanoseconds: UInt64 = 300_000_000
    /// 流式拷贝缓冲区大小（128 KiB，对齐 LUMIX Lab `LlcService.p` 的 `0x20000` 缓冲）。
    private static let streamCopyBufferSize = 128 * 1024
    /// 单次监看请求允许的最小/最大 deadline（避免非法超时值导致 `UInt64` 溢出）。
    private static let minimumLiveViewTimeout: TimeInterval = 0.05
    private static let maximumLiveViewTimeout: TimeInterval = 300

    private struct SnapshotSessionBinding: Hashable, Sendable {
        let streamID: UUID
        let callerGeneration: UInt64
        let authToken: String
    }

    private struct State: Sendable {
        var baseURL: URL
        var pinnedFingerprint: Data?
        var authToken: String?
        /// 收到带引号的 401 后是否已学习切换为无引号 `Authorization` 头格式。
        var didRetryWithUnquotedAuthorization: Bool = false
        /// 内部会话代次：`reset()` 与 `configure(...)` 递增，用于隔离跨会话的迟到 401。
        var sessionGeneration: UInt64 = 0
        /// 本代会话通过 `makeLiveViewSnapshot` 签发的快照绑定，确保 compare-and-clear 严格命中当前会话。
        var issuedSnapshots: Set<SnapshotSessionBinding> = []
        /// 已失效快照的 `streamID`（按 FIFO 保留最近 256 条），避免 `reset()` 递增内部代次后与旧快照编号发生巧合碰撞。
        var retiredStreamIDs: Set<UUID> = []
        var retiredStreamIDOrder: [UUID] = []

        mutating func retireIssuedSnapshots() {
            for binding in issuedSnapshots {
                if retiredStreamIDs.insert(binding.streamID).inserted {
                    retiredStreamIDOrder.append(binding.streamID)
                }
            }
            issuedSnapshots.removeAll()
            let overflow = retiredStreamIDOrder.count - 256
            if overflow > 0 {
                for evicted in retiredStreamIDOrder.prefix(overflow) {
                    retiredStreamIDs.remove(evicted)
                }
                retiredStreamIDOrder.removeFirst(overflow)
            }
        }

        func matchesActiveSnapshot(_ snapshot: LiveViewSessionSnapshot) -> Bool {
            guard authToken == snapshot.authToken else {
                return false
            }
            let binding = SnapshotSessionBinding(
                streamID: snapshot.streamID,
                callerGeneration: snapshot.sessionGeneration,
                authToken: snapshot.authToken
            )
            let matchesIssuedSnapshot = issuedSnapshots.contains(binding)
            let matchesInternalGeneration =
                issuedSnapshots.isEmpty &&
                !retiredStreamIDs.contains(snapshot.streamID) &&
                sessionGeneration == snapshot.sessionGeneration
            return matchesIssuedSnapshot || matchesInternalGeneration
        }
    }

    private struct RequestContext: Sendable {
        let baseURL: URL
        let authToken: String?
        let didRetryWithUnquotedAuthorization: Bool
        let sessionGeneration: UInt64
    }

    private let stateLock: OSAllocatedUnfairLock<State>
    private let logHandlerLock = OSAllocatedUnfairLock<((String, String) -> Void)?>(uncheckedState: nil)

    private let mainSessionDelegate: PinningSessionDelegate
    private let session: URLSession
    private let liveViewSessionDelegate: PinningSessionDelegate
    private let liveViewSession: URLSession

    var baseURL: URL {
        stateLock.withLock { $0.baseURL }
    }

    var pinnedFingerprint: Data? {
        stateLock.withLock { $0.pinnedFingerprint }
    }

    var authToken: String? {
        stateLock.withLock { $0.authToken }
    }

    var sessionGeneration: UInt64 {
        stateLock.withLock { $0.sessionGeneration }
    }

    /// 当前实际使用的 `Authorization` 头格式（用于诊断日志）。
    var authorizationHeaderFormat: String {
        stateLock.withLock { $0.didRetryWithUnquotedAuthorization }
            ? "Bearer <token>（无引号）"
            : "'Bearer <token>'（带单引号）"
    }

    /// 诊断日志回调（`CameraHTTPSClient` 不直接依赖 `EventLogStore`，避免循环持有）。
    var eventLogHandler: ((String, String) -> Void)? {
        get {
            logHandlerLock.withLockUnchecked { $0 }
        }
        set {
            logHandlerLock.withLockUnchecked { $0 = newValue }
        }
    }

    init(
        baseURL: URL? = nil,
        sessionConfiguration: URLSessionConfiguration? = nil,
        liveViewSessionConfiguration: URLSessionConfiguration? = nil
    ) {
        let resolvedBaseURL = baseURL ?? URL(string: Self.defaultBaseURLString)!
        let lock = OSAllocatedUnfairLock(initialState: State(baseURL: resolvedBaseURL))
        self.stateLock = lock

        let mainDelegate = PinningSessionDelegate {
            lock.withLock { $0.pinnedFingerprint }
        }
        self.mainSessionDelegate = mainDelegate
        self.session = URLSession(
            configuration: sessionConfiguration ?? Self.makeDefaultSessionConfiguration(),
            delegate: mainDelegate,
            delegateQueue: nil
        )

        // 监看通道按每次快照请求的 `PerTaskPinDelegate` 绑定非空 `snapshot.pinnedFingerprint`，
        // 会话级兜底返回 `nil`（fail-closed，绝不放行无 Pin 校验的 TLS 连接）。
        let lvDelegate = PinningSessionDelegate { nil }
        self.liveViewSessionDelegate = lvDelegate
        self.liveViewSession = URLSession(
            configuration: liveViewSessionConfiguration ?? Self.makeDefaultLiveViewSessionConfiguration(),
            delegate: lvDelegate,
            delegateQueue: nil
        )
    }

    deinit {
        session.finishTasksAndInvalidate()
        liveViewSession.finishTasksAndInvalidate()
    }

    private static func makeDefaultSessionConfiguration() -> URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 15
        configuration.timeoutIntervalForResource = 600
        configuration.waitsForConnectivity = false
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        return configuration
    }

    private static func makeDefaultLiveViewSessionConfiguration() -> URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 10
        configuration.timeoutIntervalForResource = 15
        configuration.waitsForConnectivity = false
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        return configuration
    }

    // MARK: - 配置

    func configure(baseURL: URL, pinnedFingerprint: Data?) {
        let endpointChanged = stateLock.withLock { state -> Bool in
            let changed = state.baseURL != baseURL || state.pinnedFingerprint != pinnedFingerprint
            state.baseURL = baseURL
            state.pinnedFingerprint = pinnedFingerprint
            state.authToken = nil
            state.didRetryWithUnquotedAuthorization = false
            state.sessionGeneration &+= 1
            state.retireIssuedSnapshots()
            return changed
        }
        if endpointChanged {
            // 仅重置 TLS 会话缓存（不取消在飞任务），确保切换相机或证书指纹后强制重新走叶证书 Pin 校验。
            session.reset {}
            liveViewSession.reset {}
        }
    }

    func reset() {
        stateLock.withLock { state in
            state.authToken = nil
            state.didRetryWithUnquotedAuthorization = false
            state.sessionGeneration &+= 1
            state.retireIssuedSnapshots()
        }
        // 仅取消主相册通道的在飞任务；不取消 `liveViewSession` 中已按快照发出的 stop/playmode 收尾请求。
        session.getAllTasks { tasks in
            tasks.forEach { $0.cancel() }
        }
    }

    // MARK: - 实时监看通道（按快照执行）

    /// 拷贝当前会话的实时鉴权与 Pin 状态，生成冻结快照供监看控制通道使用；缺少有效令牌或非空证书指纹时返回 `nil`。
    ///
    /// - Parameters:
    ///   - sessionGeneration: 调用方（如 `CameraWiFiManager`）维护的外部会话代次，与本类内部
    ///     `self.sessionGeneration`（在 `configure` / `reset` 递增）属于两套独立计数器；
    ///     本方法会将其与 `streamID`、`authToken` 一同登记进 `issuedSnapshots` 绑定表，
    ///     后续 compare-and-clear / compare-and-learn 优先按该绑定精确匹配，不要求两者数值相等。
    ///   - streamID: 本次监看流的唯一标识，用于帧去重与快照绑定。
    func makeLiveViewSnapshot(
        sessionGeneration: UInt64,
        streamID: UUID
    ) -> LiveViewSessionSnapshot? {
        stateLock.withLock { state -> LiveViewSessionSnapshot? in
            guard let authToken = state.authToken,
                  !authToken.isEmpty,
                  let pinnedFingerprint = state.pinnedFingerprint,
                  !pinnedFingerprint.isEmpty else {
                return nil
            }
            let authHeaderStyle: LiveViewAuthHeaderStyle =
                state.didRetryWithUnquotedAuthorization ? .unquoted : .quoted
            state.issuedSnapshots.insert(
                SnapshotSessionBinding(
                    streamID: streamID,
                    callerGeneration: sessionGeneration,
                    authToken: authToken
                )
            )
            return LiveViewSessionSnapshot(
                baseURL: state.baseURL,
                authToken: authToken,
                authHeaderStyle: authHeaderStyle,
                pinnedFingerprint: pinnedFingerprint,
                sessionGeneration: sessionGeneration,
                streamID: streamID
            )
        }
    }

    /// 发送实时监看模式切换命令（`POST remote/camcmd`，复用 `CameraCommandRequest`）。
    func sendLiveViewCommand(
        _ command: LiveViewCameraCommand,
        snapshot: LiveViewSessionSnapshot,
        timeout: TimeInterval = 5,
        mutatesLiveAuthState: Bool = true
    ) async throws -> LiveViewCommandResponse {
        let body = try JSONEncoder().encode(CameraCommandRequest(command: command.rawValue))
        let responseData = try await performLiveViewRequest(
            path: "remote/camcmd",
            body: body,
            snapshot: snapshot,
            timeout: timeout,
            mutatesLiveAuthState: mutatesLiveAuthState
        )
        let response: LiveViewCommandResponse
        do {
            response = try JSONDecoder().decode(LiveViewCommandResponse.self, from: responseData)
        } catch {
            throw Self.decodingError(path: "remote/camcmd", error: error, payload: responseData)
        }
        try validateLiveViewHeader(
            response.header,
            path: "remote/camcmd",
            snapshot: snapshot,
            mutatesLiveAuthState: mutatesLiveAuthState
        )
        return response
    }

    /// 发送实时监看控制指令（`POST remote/camctrl`，对齐 LUMIX Lab `e6/C1888c.g`，如触摸对焦 `touch`）。
    func sendLiveViewControl(
        type: String,
        value: String,
        value2: String? = nil,
        snapshot: LiveViewSessionSnapshot,
        timeout: TimeInterval = 5,
        mutatesLiveAuthState: Bool = true
    ) async throws -> LiveViewCommandResponse {
        let requestPayload = LiveViewCameraControlRequest(
            type: type,
            value: value,
            value2: value2
        )
        let body = try JSONEncoder().encode(requestPayload)
        let responseData = try await performLiveViewRequest(
            path: "remote/camctrl",
            body: body,
            snapshot: snapshot,
            timeout: timeout,
            mutatesLiveAuthState: mutatesLiveAuthState
        )
        let response: LiveViewCommandResponse
        do {
            response = try JSONDecoder().decode(LiveViewCommandResponse.self, from: responseData)
        } catch {
            throw Self.decodingError(path: "remote/camctrl", error: error, payload: responseData)
        }
        try validateLiveViewHeader(
            response.header,
            path: "remote/camctrl",
            snapshot: snapshot,
            mutatesLiveAuthState: mutatesLiveAuthState
        )
        return response
    }

    /// 启动相机实时监看推流（`POST remote/start-stream`）。
    ///
    /// - Important: 本方法仅校验 `Header.ResponseCode == 200`，不校验业务层 `Data.Result`；
    ///   调用方必须自行检查 `response.isSuccess` / `response.resultCode`
    ///   （例如 `0 = ok`、`3 = err_busy`、`10 = err_already_connected`、`12 = err_reject`），
    ///   不可将正常返回直接等同于推流已成功启动。
    func startLiveView(
        udpPort: UInt16,
        snapshot: LiveViewSessionSnapshot,
        timeout: TimeInterval = 10
    ) async throws -> LiveViewStartStreamResponse {
        let body = try JSONEncoder().encode(LiveViewStartStreamRequest(udpPort: udpPort))
        let responseData = try await performLiveViewRequest(
            path: "remote/start-stream",
            body: body,
            snapshot: snapshot,
            timeout: timeout,
            mutatesLiveAuthState: true
        )
        let response: LiveViewStartStreamResponse
        do {
            response = try JSONDecoder().decode(LiveViewStartStreamResponse.self, from: responseData)
        } catch {
            throw Self.decodingError(path: "remote/start-stream", error: error, payload: responseData)
        }
        try validateLiveViewHeader(
            response.header,
            path: "remote/start-stream",
            snapshot: snapshot,
            mutatesLiveAuthState: true
        )
        return response
    }

    /// 查询相机实时监看 UDP 端口（`POST remote/get-lvport`，0 字节空 body）。
    func fetchLiveViewPort(
        snapshot: LiveViewSessionSnapshot,
        timeout: TimeInterval = 5
    ) async throws -> UInt16 {
        let responseData = try await performLiveViewRequest(
            path: "remote/get-lvport",
            body: Data(),
            snapshot: snapshot,
            timeout: timeout,
            mutatesLiveAuthState: true
        )
        let response: LiveViewPortResponse
        do {
            response = try JSONDecoder().decode(LiveViewPortResponse.self, from: responseData)
        } catch {
            throw Self.decodingError(path: "remote/get-lvport", error: error, payload: responseData)
        }
        try validateLiveViewHeader(
            response.header,
            path: "remote/get-lvport",
            snapshot: snapshot,
            mutatesLiveAuthState: true
        )
        guard let port = response.validPort else {
            throw CameraHTTPError.malformedResponse
        }
        return port
    }

    /// 停止相机实时监看推流（`POST remote/stop-stream`，0 字节空 body，固定不修改实时鉴权状态）。
    ///
    /// 本方法仅校验 `Header.ResponseCode == 200`；若需区分业务结果码，由调用方检查 `response.isSuccess` / `response.resultCode`。
    /// 收到 HTTP 401 或 `Header.ResponseCode == 401` 时不会清空当前会话令牌，但会写入一条诊断日志便于排查。
    func stopLiveView(
        snapshot: LiveViewSessionSnapshot,
        timeout: TimeInterval = 2
    ) async throws -> LiveViewStopStreamResponse {
        let responseData = try await performLiveViewRequest(
            path: "remote/stop-stream",
            body: Data(),
            snapshot: snapshot,
            timeout: timeout,
            mutatesLiveAuthState: false
        )
        let response: LiveViewStopStreamResponse
        do {
            response = try JSONDecoder().decode(LiveViewStopStreamResponse.self, from: responseData)
        } catch {
            throw Self.decodingError(path: "remote/stop-stream", error: error, payload: responseData)
        }
        try validateLiveViewHeader(
            response.header,
            path: "remote/stop-stream",
            snapshot: snapshot,
            mutatesLiveAuthState: false
        )
        return response
    }

    /// 判断任意错误是否属于「相机链路不可用」（用于相册层统一触发断链回落）。
    static func isLinkFailure(_ error: Error) -> Bool {
        // 用户 / 视图主动取消不算断链，否则返回列表或关闭预览都会被误判成相机掉线。
        if isCancellation(error) {
            return false
        }
        if let cameraError = error as? CameraHTTPError {
            return cameraError.isLinkFailure
        }
        if let urlError = error as? URLError {
            switch urlError.code {
            case .cannotFindHost,
                 .cannotConnectToHost,
                 .notConnectedToInternet,
                 .dataNotAllowed,
                 .internationalRoamingOff,
                 .secureConnectionFailed,
                 .serverCertificateUntrusted,
                 .serverCertificateHasBadDate,
                 .serverCertificateHasUnknownRoot,
                 .serverCertificateNotYetValid,
                 .clientCertificateRejected,
                 .clientCertificateRequired,
                 .appTransportSecurityRequiresSecureConnection,
                 .cannotParseResponse,
                 .badServerResponse:
                return true
            default:
                // `.timedOut` / `.networkConnectionLost` 不算断链：
                // 相机嵌入式 HTTPS 服务过载时会卡到超时，此时链路与鉴权均正常。
                // 真机日志（2026-12-09 22:39）证明把超时当断链会误杀整段相册会话，
                // 缩略图请求超时后应只归为 busy，由调用方按需重试。
                return false
            }
        }
        if error is CancellationError {
            return false
        }
        // 其余 Foundation 传输错误（NSURLErrorDomain 包装等）一律按断链处理，避免假在线。
        let nsError = error as NSError
        return nsError.domain == NSURLErrorDomain
    }

    /// 判断任意错误是否属于「主动取消」。
    ///
    /// `URLSession` 在任务被取消时抛的是 `URLError(.cancelled)`，会被包装成 `.transport`；
    /// 相册层若只判断 `CancellationError`，就会把「返回列表 / 关闭预览」误记为「与相机通信失败」。
    static func isCancellation(_ error: Error) -> Bool {
        if error is CancellationError {
            return true
        }
        if let cameraError = error as? CameraHTTPError {
            return cameraError.isCancellation
        }
        if let urlError = error as? URLError, urlError.code == .cancelled {
            return true
        }
        let nsError = error as NSError
        return nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled
    }

    // MARK: - 鉴权

    func authenticate(
        appInfo: String,
        uuid: String,
        friendlyName: String
    ) async throws -> String {
        let startGeneration = sessionGeneration
        let request = CameraAuthRequest(
            appInfo: appInfo,
            uuid: uuid,
            friendlyName: friendlyName
        )
        let body = try JSONEncoder().encode(request)
        let (responseData, context) = try await performRequestWithContext(
            path: "auth",
            body: body,
            requiresAuth: false
        )
        let response: CameraAuthResponse
        do {
            response = try JSONDecoder().decode(CameraAuthResponse.self, from: responseData)
        } catch {
            throw Self.decodingError(path: "auth", error: error, payload: responseData)
        }
        // `err_critical` 的拒绝原因无法从错误码表推出（Lab 的码表只有 0–28），
        // 因此失败时保留相机返回的原始 `Header`，交给调用方写进诊断日志。
        do {
            try validate(header: response.header, context: context)
        } catch {
            throw CameraHTTPError.cameraRejected(
                code: response.header?.responseCode,
                messages: [
                    response.header?.messages
                        ?? "无 Messages",
                    "AppInfo=\(appInfo)",
                    "Uuid=\(uuid)（\(uuid.count) 位）",
                    "FriendlyName=\(friendlyName)",
                    "AuthToken=\(response.data?.authToken?.isEmpty == false ? "非空" : "空")",
                    // 相机返回的原始 body：400 不在 Lab 错误码表（0–28）内，
                    // 只看解析后的字段无法判断相机到底在拒绝什么。
                    "原始响应=\(Self.summarize(responseData))"
                ]
            )
        }
        guard let token = response.data?.authToken, !token.isEmpty else {
            throw CameraHTTPError.malformedResponse
        }
        stateLock.withLock { state in
            guard state.sessionGeneration == startGeneration else {
                return
            }
            state.authToken = token
            state.retireIssuedSnapshots()
        }
        return token
    }

    // MARK: - 相册接口

    /// 切换当前卡槽。
    ///
    /// LUMIX Lab 3.1.0 实测（`CameraGalleryActivity.C0` + `L5.g`）：该端点是**切卡**接口，
    /// body 必须携带 `CurrentSd`，空 body 会被相机以 `ResponseCode=400 err_param` 拒绝；
    /// 成功判定为 `ResponseCode == 200 && Data.Result == 0`。
    func setCurrentSD(_ slot: String) async throws {
        let (response, context): (CameraCurrentSDResponse, RequestContext) = try await postWithContext(
            path: "media/gallery/current-sd",
            body: CameraCurrentSDRequest(currentSD: slot)
        )
        try validate(header: response.header, context: context)
        guard response.data?.result == 0 else {
            throw CameraHTTPError.cameraRejected(
                code: response.header?.responseCode,
                messages: ["相机未确认切换到 \(slot)（Result=\(response.data?.result.map(String.init) ?? "缺失")）"]
            )
        }
    }

    func fetchCount(
        rating: String? = nil,
        date: String? = nil
    ) async throws -> Int {
        let (response, context): (CameraCountResponse, RequestContext) = try await postWithContext(
            path: "media/gallery/count",
            body: CameraGalleryCountRequest(rating: rating, date: date)
        )
        try validate(header: response.header, context: context)
        guard let count = response.data?.count else {
            throw CameraHTTPError.malformedResponse
        }
        return count
    }

    func fetchGalleryInfo(
        startIndex: Int,
        limit: Int,
        rating: String? = nil,
        date: String? = nil
    ) async throws -> [CameraGalleryItem] {
        let (response, context): (CameraGalleryResponse, RequestContext) = try await postWithContext(
            path: "media/gallery/info",
            body: CameraGalleryInfoRequest(
                startIndex: startIndex,
                limit: limit,
                rating: rating,
                date: date
            )
        )
        try validate(header: response.header, context: context)
        return response.data?.dataList ?? []
    }

    func fetchBurstInfo(
        imageID: String,
        parentMediaType: Int? = nil,
        startIndex: Int,
        limit: Int
    ) async throws -> [CameraGalleryItem] {
        let (response, context): (CameraBurstInfoResponse, RequestContext) = try await postWithContext(
            path: "media/burst/info",
            body: CameraBurstInfoRequest(
                imageID: imageID,
                startIndex: startIndex,
                limit: limit
            )
        )
        try validate(header: response.header, context: context)
        return response.resolvedItems(
            parentImageID: imageID,
            parentMediaType: parentMediaType
        )
    }

    func fetchThumbnail(
        imageID: String,
        category: Int,
        burstID: String? = nil
    ) async throws -> Data {
        let body = try JSONEncoder().encode(
            CameraThumbnailRequest(
                imageID: imageID,
                thumbnailCategory: category,
                burstID: burstID
            )
        )
        // 对齐 LUMIX Lab (`InterfaceC2329a.java:164`)：缩略图请求 Content-Type 为 application/json。
        return try await postBinary(
            path: "media/gallery/thumbnail",
            body: body,
            contentType: "application/json"
        )
    }

    /// 发送 `wifioff` 等相机指令。
    func sendCommand(_ command: String) async throws {
        let (response, context): (CameraEmptyResponse, RequestContext) = try await postWithContext(
            path: "remote/camcmd",
            body: CameraCommandRequest(command: command)
        )
        try validate(header: response.header, context: context)
    }

    // MARK: - 原图 / 视频下载

    /// 下载单张原图或视频到内存（建议仅用于小文件）。
    func downloadImage(_ request: CameraDownloadRequest) async throws -> Data {
        let body = try JSONEncoder().encode(
            CameraImageRequest(
                imageID: request.imageID,
                type: request.type.rawValue,
                imageSize: request.imageSize.rawValue,
                burstID: request.burstID
            )
        )
        return try await postBinary(
            path: "media/image",
            body: body,
            contentType: "application/octet-stream"
        )
    }

    /// 仅读取原图文件头字节（默认 128 KiB），用于在不下载整包原图的前提下快速提取 EXIF / GPS 元数据。
    func fetchImageHeader(
        _ request: CameraDownloadRequest,
        maxBytes: Int = 131_072
    ) async throws -> Data {
        let body = try JSONEncoder().encode(
            CameraImageRequest(
                imageID: request.imageID,
                type: request.type.rawValue,
                imageSize: request.imageSize.rawValue,
                burstID: request.burstID
            )
        )
        let endByte = max(0, maxBytes - 1)
        return try await postBinary(
            path: "media/image",
            body: body,
            range: 0...endByte,
            contentType: "application/octet-stream"
        )
    }

    /// 流式 / Range 分块下载到临时文件，返回实际写入字节数（避免整包滞留内存）。
    ///
    /// - Parameters:
    ///   - request: 下载请求。
    ///   - destination: 临时文件路径（已存在则覆盖）。
    ///   - expectedSize: 预期总字节数（未知或压缩图时传 `nil`，直接流式单请求落盘且不带 `Range`）。
    ///   - onProgress: 进度回调（0...1）。
    func downloadImageToFile(
        _ request: CameraDownloadRequest,
        destination: URL,
        expectedSize: Int?,
        onProgress: @escaping @Sendable (Double) -> Void
    ) async throws -> Int {
        let body = try JSONEncoder().encode(
            CameraImageRequest(
                imageID: request.imageID,
                type: request.type.rawValue,
                imageSize: request.imageSize.rawValue,
                burstID: request.burstID
            )
        )
        let fileManager = FileManager.default
        if fileManager.fileExists(atPath: destination.path) {
            try fileManager.removeItem(at: destination)
        }

        // 对齐 LUMIX Lab (`InterfaceC2329a.java:193`)：`media/image` Content-Type 为 application/octet-stream。
        guard let expectedSize,
              expectedSize >= Self.chunkedDownloadThreshold else {
            let (tempURL, _) = try await performDownloadRequest(
                path: "media/image",
                body: body,
                requiresAuth: true,
                contentType: "application/octet-stream",
                accept: "binary/octet-stream"
            )
            do {
                try fileManager.moveItem(at: tempURL, to: destination)
            } catch {
                try? fileManager.removeItem(at: tempURL)
                throw error
            }
            let attributes = try? fileManager.attributesOfItem(atPath: destination.path)
            let size = (attributes?[.size] as? NSNumber)?.intValue ?? 0
            onProgress(1)
            return size
        }

        let chunkSize = Self.downloadChunkSize
        fileManager.createFile(atPath: destination.path, contents: nil)
        let handle = try FileHandle(forWritingTo: destination)
        defer {
            try? handle.close()
        }

        var written = 0
        while written < expectedSize {
            try Task.checkCancellation()
            let end = min(written + chunkSize - 1, expectedSize - 1)
            let tempURL: URL
            do {
                (tempURL, _) = try await performDownloadRequest(
                    path: "media/image",
                    body: body,
                    requiresAuth: true,
                    range: written...end,
                    contentType: "application/octet-stream",
                    accept: "binary/octet-stream"
                )
            } catch CameraHTTPError.httpStatus(416) where written > 0 {
                // 实际文件小于预期（例如复合格式拆出 JPEG），已读完时把 416 视为 EOF。
                break
            }
            defer {
                try? fileManager.removeItem(at: tempURL)
            }

            let chunkBytes = try Self.appendFile(from: tempURL, to: handle)
            guard chunkBytes > 0 else {
                break
            }
            written += chunkBytes
            onProgress(min(1, Double(written) / Double(expectedSize)))
            if chunkBytes < chunkSize {
                break
            }
            if written < expectedSize {
                try await Task.sleep(nanoseconds: Self.interChunkPauseNanoseconds)
            }
        }
        onProgress(1)
        return written
    }

    // MARK: - 请求封装

    private func postWithContext<T: Decodable, B: Encodable>(
        path: String,
        body: B,
        requiresAuth: Bool = true
    ) async throws -> (T, RequestContext) {
        let data = try JSONEncoder().encode(body)
        let (responseData, context) = try await performRequestWithContext(
            path: path,
            body: data,
            requiresAuth: requiresAuth
        )
        do {
            return (try JSONDecoder().decode(T.self, from: responseData), context)
        } catch {
            throw Self.decodingError(path: path, error: error, payload: responseData)
        }
    }

    /// 预留给未来无请求体 JSON POST 端点：对齐 LUMIX Lab `RequestBody.create(null, new byte[0])`，默认发送 0 字节空 body。
    private func postEmpty<T: Decodable>(
        path: String,
        body: Data = Data()
    ) async throws -> T {
        let (responseData, _) = try await performRequestWithContext(
            path: path,
            body: body,
            requiresAuth: true
        )
        do {
            return try JSONDecoder().decode(T.self, from: responseData)
        } catch {
            throw Self.decodingError(path: path, error: error, payload: responseData)
        }
    }

    /// 解码失败时保留路径、底层原因与响应摘要（截断），避免只报「格式无法解析」无从排查。
    private static func decodingError(
        path: String,
        error: Error,
        payload: Data
    ) -> CameraHTTPError {
        return .decodingFailed(
            path: path,
            detail: error.localizedDescription,
            payload: summarize(payload)
        )
    }

    /// 把相机原始响应压成可写进诊断日志的一行摘要（截断到 400 字符）。
    static func summarize(_ payload: Data) -> String {
        let text = String(data: payload, encoding: .utf8) ?? "<\(payload.count) 字节非 UTF-8>"
        return text.count > 400 ? String(text.prefix(400)) + "…（已截断）" : text
    }

    private func postBinary(
        path: String,
        body: Data,
        range: ClosedRange<Int>? = nil,
        contentType: String = "application/octet-stream"
    ) async throws -> Data {
        try await performRequest(
            path: path,
            body: body,
            requiresAuth: true,
            range: range,
            contentType: contentType,
            accept: "binary/octet-stream"
        )
    }

    private func currentRequestContext() -> RequestContext {
        stateLock.withLock { state in
            RequestContext(
                baseURL: state.baseURL,
                authToken: state.authToken,
                didRetryWithUnquotedAuthorization: state.didRetryWithUnquotedAuthorization,
                sessionGeneration: state.sessionGeneration
            )
        }
    }

    private func makeMainTaskDelegate() -> PerTaskPinDelegate {
        let lock = stateLock
        return PerTaskPinDelegate(sessionDelegate: mainSessionDelegate) {
            lock.withLock { $0.pinnedFingerprint }
        }
    }

    private func emitEventLog(_ message: String, category: String) {
        let handler = logHandlerLock.withLockUnchecked { $0 }
        handler?(message, category)
    }

    private func markUnquotedAuthorizationIfMatches(context: RequestContext) -> Bool {
        stateLock.withLock { state in
            guard state.sessionGeneration == context.sessionGeneration,
                  state.authToken == context.authToken,
                  !state.didRetryWithUnquotedAuthorization else {
                return false
            }
            state.didRetryWithUnquotedAuthorization = true
            return true
        }
    }

    private func markUnquotedAuthorizationIfMatches(for snapshot: LiveViewSessionSnapshot) -> Bool {
        stateLock.withLock { state in
            guard state.matchesActiveSnapshot(snapshot) else {
                return false
            }
            state.didRetryWithUnquotedAuthorization = true
            return true
        }
    }

    private func compareAndClearAuthToken(
        expectedToken: String?,
        expectedGeneration: UInt64
    ) {
        guard let expectedToken else {
            return
        }
        stateLock.withLock { state in
            guard state.sessionGeneration == expectedGeneration,
                  state.authToken == expectedToken else {
                return
            }
            state.authToken = nil
            state.retireIssuedSnapshots()
        }
    }

    private func compareAndClearAuthToken(for snapshot: LiveViewSessionSnapshot) {
        stateLock.withLock { state in
            guard state.matchesActiveSnapshot(snapshot) else {
                return
            }
            state.authToken = nil
            state.retireIssuedSnapshots()
        }
    }

    private func buildURLRequest(
        path: String,
        body: Data,
        requiresAuth: Bool,
        range: ClosedRange<Int>?,
        contentType: String,
        accept: String,
        context: RequestContext
    ) throws -> URLRequest {
        guard let url = URL(string: path, relativeTo: context.baseURL)?.absoluteURL else {
            throw CameraHTTPError.invalidBaseURL
        }

        if requiresAuth, context.authToken == nil {
            throw CameraHTTPError.notAuthenticated
        }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.httpBody = body
        request.setValue(contentType, forHTTPHeaderField: "Content-Type")
        request.setValue(accept, forHTTPHeaderField: "Accept")
        if let range {
            request.setValue(
                "bytes=\(range.lowerBound)-\(range.upperBound)",
                forHTTPHeaderField: "Range"
            )
        }
        if requiresAuth, let authToken = context.authToken {
            // LUMIX Lab 3.1.0 (`v.smali:1240-1252`) 实测：Authorization 值带英文单引号包裹。
            let style: LiveViewAuthHeaderStyle =
                context.didRetryWithUnquotedAuthorization ? .unquoted : .quoted
            request.setValue(
                style.authorizationHeaderValue(for: authToken),
                forHTTPHeaderField: "Authorization"
            )
        }
        return request
    }

    private func buildLiveViewURLRequest(
        path: String,
        body: Data,
        snapshot: LiveViewSessionSnapshot,
        timeout: TimeInterval
    ) throws -> URLRequest {
        guard let url = URL(string: path, relativeTo: snapshot.baseURL)?.absoluteURL else {
            throw CameraHTTPError.invalidBaseURL
        }

        let effectiveTimeout = min(
            max(Self.minimumLiveViewTimeout, timeout),
            Self.maximumLiveViewTimeout
        )

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.httpBody = body
        request.timeoutInterval = effectiveTimeout
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue(
            snapshot.authHeaderStyle.authorizationHeaderValue(for: snapshot.authToken),
            forHTTPHeaderField: "Authorization"
        )
        return request
    }

    private func performRequest(
        path: String,
        body: Data,
        requiresAuth: Bool,
        range: ClosedRange<Int>? = nil,
        contentType: String = "application/json",
        accept: String = "application/json"
    ) async throws -> Data {
        let (data, _) = try await performRequestWithContext(
            path: path,
            body: body,
            requiresAuth: requiresAuth,
            range: range,
            contentType: contentType,
            accept: accept
        )
        return data
    }

    private func performRequestWithContext(
        path: String,
        body: Data,
        requiresAuth: Bool,
        range: ClosedRange<Int>? = nil,
        contentType: String = "application/json",
        accept: String = "application/json"
    ) async throws -> (Data, RequestContext) {
        let context = currentRequestContext()
        let request = try buildURLRequest(
            path: path,
            body: body,
            requiresAuth: requiresAuth,
            range: range,
            contentType: contentType,
            accept: accept,
            context: context
        )

        let taskDelegate = makeMainTaskDelegate()
        defer { taskDelegate.cleanup() }

        do {
            let (data, response) = try await session.data(for: request, delegate: taskDelegate)
            guard let http = response as? HTTPURLResponse else {
                throw CameraHTTPError.malformedResponse
            }

            if http.statusCode == 401,
               requiresAuth,
               !context.didRetryWithUnquotedAuthorization,
               markUnquotedAuthorizationIfMatches(context: context) {
                // 个别固件可能不接受带引号的 Authorization，重试一次无引号格式。
                return try await performRequestWithContext(
                    path: path,
                    body: body,
                    requiresAuth: requiresAuth,
                    range: range,
                    contentType: contentType,
                    accept: accept
                )
            }

            // 对齐 LUMIX Lab：任何响应返回 401 时通过 compare-and-clear 清空已失效令牌，
            // 避免旧请求误伤重连后的新会话（`L5/g.java`、`h6/h.java:b()`）。
            if requiresAuth, http.statusCode == 401 {
                compareAndClearAuthToken(
                    expectedToken: context.authToken,
                    expectedGeneration: context.sessionGeneration
                )
            }

            guard (200...299).contains(http.statusCode) else {
                // 带上原始 body：相机把业务错误放在 body 里，只报状态码会丢掉 `Messages`。
                emitEventLog(
                    "相机返回 HTTP \(http.statusCode)（\(path)）：\(Self.summarize(data))",
                    category: "Wi-Fi"
                )
                throw CameraHTTPError.httpStatus(http.statusCode)
            }
            return (data, context)
        } catch let error as CameraHTTPError {
            throw error
        } catch {
            if taskDelegate.consumePinRejected() {
                throw CameraHTTPError.certificateMismatch
            }
            throw CameraHTTPError.transport(error)
        }
    }

    private func performLiveViewRequest(
        path: String,
        body: Data,
        snapshot: LiveViewSessionSnapshot,
        timeout: TimeInterval,
        mutatesLiveAuthState: Bool
    ) async throws -> Data {
        let request = try buildLiveViewURLRequest(
            path: path,
            body: body,
            snapshot: snapshot,
            timeout: timeout
        )

        let taskDelegate = PerTaskPinDelegate(
            sessionDelegate: liveViewSessionDelegate,
            pinnedFingerprint: snapshot.pinnedFingerprint
        )
        defer { taskDelegate.cleanup() }

        do {
            let (data, response) = try await performDataWithDeadline(
                session: liveViewSession,
                request: request,
                taskDelegate: taskDelegate,
                timeout: request.timeoutInterval
            )
            guard let http = response as? HTTPURLResponse else {
                throw CameraHTTPError.malformedResponse
            }

            if http.statusCode == 401 {
                if mutatesLiveAuthState,
                   snapshot.authHeaderStyle == .quoted,
                   markUnquotedAuthorizationIfMatches(for: snapshot) {
                    // 个别固件可能不接受带引号的 Authorization：按 compare-and-learn 切无引号格式重试一次，
                    // 并同步更新会话级 didRetryWithUnquotedAuthorization 供后续快照复用。
                    let unquotedSnapshot = LiveViewSessionSnapshot(
                        baseURL: snapshot.baseURL,
                        authToken: snapshot.authToken,
                        authHeaderStyle: .unquoted,
                        pinnedFingerprint: snapshot.pinnedFingerprint,
                        sessionGeneration: snapshot.sessionGeneration,
                        streamID: snapshot.streamID
                    )
                    return try await performLiveViewRequest(
                        path: path,
                        body: body,
                        snapshot: unquotedSnapshot,
                        timeout: timeout,
                        mutatesLiveAuthState: mutatesLiveAuthState
                    )
                }

                if mutatesLiveAuthState {
                    compareAndClearAuthToken(for: snapshot)
                    emitEventLog(
                        "相机返回 HTTP 401（\(path)）：\(Self.summarize(data))",
                        category: "Wi-Fi"
                    )
                } else {
                    emitEventLog(
                        "监看收尾请求返回 HTTP 401（\(path)，stream=\(snapshot.streamID.uuidString)），按只读快照约束保留当前实时鉴权状态：\(Self.summarize(data))",
                        category: "Wi-Fi"
                    )
                }
                throw CameraHTTPError.httpStatus(401)
            }

            guard (200...299).contains(http.statusCode) else {
                emitEventLog(
                    "相机返回 HTTP \(http.statusCode)（\(path)）：\(Self.summarize(data))",
                    category: "Wi-Fi"
                )
                throw CameraHTTPError.httpStatus(http.statusCode)
            }
            return data
        } catch let error as CameraHTTPError {
            throw error
        } catch {
            if taskDelegate.consumePinRejected() {
                throw CameraHTTPError.certificateMismatch
            }
            throw CameraHTTPError.transport(error)
        }
    }

    /// 结合 `URLRequest.timeoutInterval` 与结构化并发 `Task` deadline 严格约束单次监看请求耗时。
    private func performDataWithDeadline(
        session: URLSession,
        request: URLRequest,
        taskDelegate: PerTaskPinDelegate,
        timeout: TimeInterval
    ) async throws -> (Data, URLResponse) {
        let effectiveTimeout = min(
            max(Self.minimumLiveViewTimeout, timeout),
            Self.maximumLiveViewTimeout
        )
        let deadlineNanoseconds = UInt64(effectiveTimeout * 1_000_000_000)

        return try await withThrowingTaskGroup(of: (Data, URLResponse).self) { group in
            group.addTask {
                do {
                    return try await session.data(for: request, delegate: taskDelegate)
                } catch {
                    if taskDelegate.consumePinRejected() {
                        throw CameraHTTPError.certificateMismatch
                    }
                    throw error
                }
            }
            group.addTask {
                try await Task.sleep(nanoseconds: deadlineNanoseconds)
                throw URLError(.timedOut)
            }

            do {
                guard let result = try await group.next() else {
                    throw CancellationError()
                }
                group.cancelAll()
                return result
            } catch {
                group.cancelAll()
                throw error
            }
        }
    }

    private func performDownloadRequest(
        path: String,
        body: Data,
        requiresAuth: Bool,
        range: ClosedRange<Int>? = nil,
        contentType: String = "application/octet-stream",
        accept: String = "binary/octet-stream"
    ) async throws -> (URL, HTTPURLResponse) {
        let context = currentRequestContext()
        let request = try buildURLRequest(
            path: path,
            body: body,
            requiresAuth: requiresAuth,
            range: range,
            contentType: contentType,
            accept: accept,
            context: context
        )

        let taskDelegate = makeMainTaskDelegate()
        defer { taskDelegate.cleanup() }

        do {
            let (tempURL, response) = try await session.download(for: request, delegate: taskDelegate)
            guard let http = response as? HTTPURLResponse else {
                try? FileManager.default.removeItem(at: tempURL)
                throw CameraHTTPError.malformedResponse
            }

            if http.statusCode == 401,
               requiresAuth,
               !context.didRetryWithUnquotedAuthorization,
               markUnquotedAuthorizationIfMatches(context: context) {
                try? FileManager.default.removeItem(at: tempURL)
                return try await performDownloadRequest(
                    path: path,
                    body: body,
                    requiresAuth: requiresAuth,
                    range: range,
                    contentType: contentType,
                    accept: accept
                )
            }

            if requiresAuth, http.statusCode == 401 {
                compareAndClearAuthToken(
                    expectedToken: context.authToken,
                    expectedGeneration: context.sessionGeneration
                )
            }

            guard (200...299).contains(http.statusCode) else {
                let previewData = Self.readPrefix(from: tempURL, maxBytes: 512)
                try? FileManager.default.removeItem(at: tempURL)
                emitEventLog(
                    "相机返回 HTTP \(http.statusCode)（\(path)）：\(Self.summarize(previewData))",
                    category: "Wi-Fi"
                )
                throw CameraHTTPError.httpStatus(http.statusCode)
            }
            return (tempURL, http)
        } catch let error as CameraHTTPError {
            throw error
        } catch {
            if taskDelegate.consumePinRejected() {
                throw CameraHTTPError.certificateMismatch
            }
            throw CameraHTTPError.transport(error)
        }
    }

    private static func readPrefix(from url: URL, maxBytes: Int) -> Data {
        guard let handle = try? FileHandle(forReadingFrom: url) else {
            return Data()
        }
        defer {
            try? handle.close()
        }
        return (try? handle.read(upToCount: maxBytes)) ?? Data()
    }

    private static func appendFile(from sourceURL: URL, to destinationHandle: FileHandle) throws -> Int {
        let readHandle = try FileHandle(forReadingFrom: sourceURL)
        defer {
            try? readHandle.close()
        }
        var copied = 0
        while true {
            try Task.checkCancellation()
            let chunk = try readHandle.read(upToCount: streamCopyBufferSize) ?? Data()
            if chunk.isEmpty {
                break
            }
            try destinationHandle.write(contentsOf: chunk)
            copied += chunk.count
        }
        return copied
    }

    private func validate(
        header: CameraResponseHeader?,
        context: RequestContext? = nil
    ) throws {
        guard let header else {
            return
        }
        if let code = header.responseCode, code != 0, code != 200 {
            // 对齐 LUMIX Lab：body 内 ResponseCode=401 时仅在持有 RequestContext 时执行
            // compare-and-clear；context == nil 时绝不无条件清令牌，避免误伤并发新会话。
            if code == 401 {
                if let context {
                    compareAndClearAuthToken(
                        expectedToken: context.authToken,
                        expectedGeneration: context.sessionGeneration
                    )
                } else {
                    assertionFailure("validate(header:context:) 收到 401 但缺少 RequestContext，已跳过清令牌以防误伤新会话")
                }
            }
            throw CameraHTTPError.cameraRejected(
                code: code,
                messages: header.messages.map { [$0] } ?? []
            )
        }
    }

    /// 监看通道严格响应校验：严禁复用宽松 `validate(header:)`，必须满足 `Header != nil && Header.ResponseCode == 200`。
    private func validateLiveViewHeader(
        _ header: LiveViewResponseHeader?,
        path: String,
        snapshot: LiveViewSessionSnapshot,
        mutatesLiveAuthState: Bool
    ) throws {
        guard let header else {
            throw CameraHTTPError.malformedResponse
        }
        guard header.responseCode == 200 else {
            if header.responseCode == 401 {
                if mutatesLiveAuthState {
                    compareAndClearAuthToken(for: snapshot)
                } else {
                    let detail = (header.messages ?? []).joined(separator: "；")
                    emitEventLog(
                        "监看收尾响应 Header.ResponseCode=401（\(path)，stream=\(snapshot.streamID.uuidString)），按只读快照约束保留当前实时鉴权状态：\(detail.isEmpty ? "无附加信息" : detail)",
                        category: "Wi-Fi"
                    )
                }
            }
            throw CameraHTTPError.cameraRejected(
                code: header.responseCode,
                messages: header.messages ?? []
            )
        }
    }
}

/// 相机 HTTPS 证书 Pinning 代理：同时实现会话级与任务级 `didReceive challenge`，
/// 确保 `NSURLAuthenticationMethodServerTrust` 无论以会话级还是任务级回调投递，
/// 均严格执行叶证书 SHA-256 指纹校验（fail-closed）；并在 Pin 拒绝时同时维护任务级与会话级标志，
/// 让请求错误包装层将 `-999` / TLS 拒绝稳定映射为 `CameraHTTPError.certificateMismatch`。
private final class PinningSessionDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private struct PinState: Sendable {
        var rejectedTasks: Set<Int> = []
        /// 最近一次会话级 challenge 是否因 Pin 校验失败被拒绝（成功握手时清除）。
        var sessionPinRejected: Bool = false
        /// 会话级 Pin 拒绝单调代次：让并发在飞请求都能感知本次请求期间的会话级拒绝，
        /// 同时防止历史拒绝污染后续新请求的主动取消（`-999`）判定。
        var sessionPinRejectionEpoch: UInt64 = 0
        /// 当前在飞监看任务通过 `PerTaskPinDelegate` 登记的快照指纹，供监看通道会话级 challenge 兜底校验。
        var activeTaskFingerprints: [UUID: Data] = [:]
    }

    private let fingerprintProvider: @Sendable () -> Data?
    private let pinState = OSAllocatedUnfairLock<PinState>(initialState: PinState())

    init(fingerprintProvider: @escaping @Sendable () -> Data?) {
        self.fingerprintProvider = fingerprintProvider
        super.init()
    }

    var isSessionPinRejected: Bool {
        pinState.withLock { $0.sessionPinRejected }
    }

    func currentSessionPinRejectionEpoch() -> UInt64 {
        pinState.withLock { $0.sessionPinRejectionEpoch }
    }

    func registerTaskFingerprint(_ fingerprint: Data, token: UUID) {
        pinState.withLock { $0.activeTaskFingerprints[token] = fingerprint }
    }

    func unregisterTaskFingerprint(token: UUID) {
        pinState.withLock { _ = $0.activeTaskFingerprints.removeValue(forKey: token) }
    }

    func markPinRejected(taskIdentifier: Int) {
        pinState.withLock { _ = $0.rejectedTasks.insert(taskIdentifier) }
    }

    func markSessionPinRejected() {
        pinState.withLock { state in
            state.sessionPinRejected = true
            state.sessionPinRejectionEpoch &+= 1
        }
    }

    func markSessionPinAccepted() {
        pinState.withLock { $0.sessionPinRejected = false }
    }

    func consumePinRejected(taskIdentifier: Int) -> Bool {
        pinState.withLock { $0.rejectedTasks.remove(taskIdentifier) != nil }
    }

    func clearPinRejected(taskIdentifier: Int) {
        pinState.withLock { _ = $0.rejectedTasks.remove(taskIdentifier) }
    }

    private func resolveExpectedFingerprint() -> Data? {
        if let configured = fingerprintProvider() {
            return configured
        }
        // 监看通道会话级兜底：仅当全部在飞监看任务指向同一个非空快照指纹时放行校验，
        // 无任务或存在多指纹冲突时一律返回 nil（fail-closed）。
        return pinState.withLock { state in
            let unique = Set(state.activeTaskFingerprints.values)
            guard unique.count == 1, let only = unique.first, !only.isEmpty else {
                return nil
            }
            return only
        }
    }

    func urlSession(
        _ session: URLSession,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping @Sendable (
            URLSession.AuthChallengeDisposition,
            URLCredential?
        ) -> Void
    ) {
        Self.handleServerTrustChallenge(
            challenge,
            expectedFingerprint: resolveExpectedFingerprint(),
            onPinAccepted: { [weak self] in
                self?.markSessionPinAccepted()
            },
            onPinRejected: { [weak self] in
                self?.markSessionPinRejected()
            },
            completionHandler: completionHandler
        )
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping @Sendable (
            URLSession.AuthChallengeDisposition,
            URLCredential?
        ) -> Void
    ) {
        Self.handleServerTrustChallenge(
            challenge,
            expectedFingerprint: resolveExpectedFingerprint(),
            onPinAccepted: { [weak self] in
                self?.markSessionPinAccepted()
            },
            onPinRejected: { [weak self] in
                self?.markPinRejected(taskIdentifier: task.taskIdentifier)
            },
            completionHandler: completionHandler
        )
    }

    static func handleServerTrustChallenge(
        _ challenge: URLAuthenticationChallenge,
        expectedFingerprint: Data?,
        onPinAccepted: () -> Void = {},
        onPinRejected: () -> Void,
        completionHandler: @escaping @Sendable (
            URLSession.AuthChallengeDisposition,
            URLCredential?
        ) -> Void
    ) {
        guard challenge.protectionSpace.authenticationMethod ==
                NSURLAuthenticationMethodServerTrust,
              let trust = challenge.protectionSpace.serverTrust else {
            completionHandler(.performDefaultHandling, nil)
            return
        }

        // 相机使用自签证书：仅在叶证书 SHA-256 与预期指纹一致且指纹非空时放行。
        guard let expectedFingerprint,
              !expectedFingerprint.isEmpty,
              let leaf = leafCertificateData(trust: trust),
              LumixLiveViewPinVerifier.matches(
                  leafCertificateDER: leaf,
                  expectedFingerprint: expectedFingerprint
              ) else {
            onPinRejected()
            completionHandler(.cancelAuthenticationChallenge, nil)
            return
        }

        onPinAccepted()
        completionHandler(.useCredential, URLCredential(trust: trust))
    }

    private static func leafCertificateData(trust: SecTrust) -> Data? {
        // 最低部署目标为 iOS 26.0，直接使用 `SecTrustCopyCertificateChain`。
        guard let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate],
              let leaf = chain.first else {
            return nil
        }
        return SecCertificateCopyData(leaf) as Data
    }
}

/// 单次请求的轻量 `URLSessionTaskDelegate`：
/// - 在 `session.data(for:delegate:)` / `session.download(for:delegate:)` 中随单次请求绑定；
/// - 同时实现会话级与任务级 `didReceive challenge`，监看快照请求直接锁定非可选 `snapshot.pinnedFingerprint`，
///   主通道实时读取 `pinnedFingerprint`；
/// - 拒绝 challenge 时同步写入本请求标记与 `sessionDelegate`（任务级或会话级），
///   让请求包装层把 `URLError(.cancelled)`（`-999`）或 TLS 拒绝显式剥离为 `CameraHTTPError.certificateMismatch`。
private final class PerTaskPinDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private struct RejectionState: Sendable {
        var taskIdentifier: Int?
        var pinRejected: Bool = false
        var initialSessionRejectionEpoch: UInt64
        var registeredFingerprintToken: UUID?
    }

    private let expectedFingerprintProvider: @Sendable () -> Data?
    private weak var sessionDelegate: PinningSessionDelegate?
    private let state: OSAllocatedUnfairLock<RejectionState>

    init(
        sessionDelegate: PinningSessionDelegate,
        expectedFingerprintProvider: @escaping @Sendable () -> Data?
    ) {
        self.sessionDelegate = sessionDelegate
        self.expectedFingerprintProvider = expectedFingerprintProvider
        self.state = OSAllocatedUnfairLock(
            initialState: RejectionState(
                initialSessionRejectionEpoch: sessionDelegate.currentSessionPinRejectionEpoch()
            )
        )
        super.init()
    }

    convenience init(
        sessionDelegate: PinningSessionDelegate,
        pinnedFingerprint: Data
    ) {
        self.init(sessionDelegate: sessionDelegate) { pinnedFingerprint }
        let token = UUID()
        sessionDelegate.registerTaskFingerprint(pinnedFingerprint, token: token)
        state.withLock { $0.registeredFingerprintToken = token }
    }

    deinit {
        cleanup()
    }

    func urlSession(
        _ session: URLSession,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping @Sendable (
            URLSession.AuthChallengeDisposition,
            URLCredential?
        ) -> Void
    ) {
        PinningSessionDelegate.handleServerTrustChallenge(
            challenge,
            expectedFingerprint: expectedFingerprintProvider(),
            onPinAccepted: { [weak self] in
                self?.sessionDelegate?.markSessionPinAccepted()
            },
            onPinRejected: { [weak self] in
                guard let self else { return }
                self.state.withLock { $0.pinRejected = true }
                self.sessionDelegate?.markSessionPinRejected()
            },
            completionHandler: completionHandler
        )
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping @Sendable (
            URLSession.AuthChallengeDisposition,
            URLCredential?
        ) -> Void
    ) {
        state.withLock { $0.taskIdentifier = task.taskIdentifier }
        PinningSessionDelegate.handleServerTrustChallenge(
            challenge,
            expectedFingerprint: expectedFingerprintProvider(),
            onPinAccepted: { [weak self] in
                self?.sessionDelegate?.markSessionPinAccepted()
            },
            onPinRejected: { [weak self] in
                guard let self else { return }
                self.state.withLock {
                    $0.taskIdentifier = task.taskIdentifier
                    $0.pinRejected = true
                }
                self.sessionDelegate?.markPinRejected(taskIdentifier: task.taskIdentifier)
            },
            completionHandler: completionHandler
        )
    }

    func consumePinRejected() -> Bool {
        let currentEpoch = sessionDelegate?.currentSessionPinRejectionEpoch()
        let snapshot = state.withLock { current -> RejectionState in
            let copy = current
            current.pinRejected = false
            if let currentEpoch {
                current.initialSessionRejectionEpoch = currentEpoch
            }
            return copy
        }
        let taskRejected = snapshot.taskIdentifier.flatMap {
            sessionDelegate?.consumePinRejected(taskIdentifier: $0)
        } ?? false
        let sessionRejected = currentEpoch.map { $0 != snapshot.initialSessionRejectionEpoch } ?? false
        return snapshot.pinRejected || taskRejected || sessionRejected
    }

    func cleanup() {
        let (taskID, token) = state.withLock { current -> (Int?, UUID?) in
            let taskID = current.taskIdentifier
            let token = current.registeredFingerprintToken
            current.registeredFingerprintToken = nil
            return (taskID, token)
        }
        if let taskID {
            sessionDelegate?.clearPinRejected(taskIdentifier: taskID)
        }
        if let token {
            sessionDelegate?.unregisterTaskFingerprint(token: token)
        }
    }
}
