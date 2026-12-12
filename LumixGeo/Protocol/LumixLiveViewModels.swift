import Foundation

/// 控制页实时监看（Live View）特性开关（已完成 DC-S9 真机验收，默认开启）。
enum LiveViewFeature {
    static let defaultsKey = "lumix.liveView.enabled"

    static var isEnabled: Bool {
        get {
            guard UserDefaults.standard.object(forKey: defaultsKey) != nil else {
                return true
            }
            return UserDefaults.standard.bool(forKey: defaultsKey)
        }
        set {
            UserDefaults.standard.set(newValue, forKey: defaultsKey)
        }
    }
}

/// 实时监看与 Wi-Fi 遥控拍摄使用的 `POST remote/camcmd` 指令。
///
/// 对齐 LUMIX Lab 3.1.0（`e6/C1888c.f`、`f5/P2`、`f5/F2`、`Lf5/G2;->onTouch`、`f5/X2.java:33825-33877`）：
/// - 启动推流前切入 `recmode`，正常退出时发 `playmode` 恢复相册 `media/gallery/*` 可用性；
/// - 处于 Wi-Fi `recmode` / 监看期间，DC-S9 会忽略 BLE `SHUTTER_ACTION_COMMAND`，
///   快门拍照、Bulb/连拍停止与录像启停必须走 HTTPS `remote/camcmd`。
enum LiveViewCameraCommand: String, Sendable, Equatable {
    case recmode
    case playmode
    case capture
    case captureCancel = "capture_cancel"
    case videoRecStart = "video_recstart"
    case videoRecStop = "video_recstop"
    case touchAFRelease = "touchafrelease"
}

/// `POST remote/camctrl` 请求体（对齐 LUMIX Lab `e6/C1888c.g`，用于触摸对焦等控制指令）。
struct LiveViewCameraControlRequest: Encodable, Sendable, Equatable {
    let type: String
    let value: String
    let value2: String?

    enum CodingKeys: String, CodingKey {
        case type = "Type"
        case value = "Value"
        case value2 = "Value2"
    }
}

/// `Authorization` 请求头格式（会话级学习结果会拷贝进快照，避免与相册并发互相覆写）。
enum LiveViewAuthHeaderStyle: String, Sendable, Equatable {
    /// `'Bearer <token>'`（LUMIX Lab 默认格式）。
    case quoted
    /// `Bearer <token>`（401 自动切换后的无引号备选格式）。
    case unquoted

    /// 生成对应的 HTTP `Authorization` 请求头值。
    func authorizationHeaderValue(for token: String) -> String {
        switch self {
        case .quoted:
            return "'Bearer \(token)'"
        case .unquoted:
            return "Bearer \(token)"
        }
    }
}

/// 一次实时监看会话启动时冻结的鉴权与链路快照。
///
/// `streamID` 仅用于本地帧去重与旧帧丢弃（`remote/stop-stream` 为相机全局无参数停流命令）；
/// `sessionGeneration` 用于防呆，确保迟到的 401/错误不会误清新一代 Wi-Fi 会话的令牌。
struct LiveViewSessionSnapshot: Sendable, Equatable {
    let baseURL: URL
    let authToken: String
    let authHeaderStyle: LiveViewAuthHeaderStyle
    let pinnedFingerprint: Data
    let sessionGeneration: UInt64
    let streamID: UUID

    /// 媒体层 DTLS/UDP 远端主机，优先取鉴权快照的 `baseURL.host`，兜底相机默认 AP 地址。
    var remoteHost: String {
        baseURL.host ?? "192.168.54.1"
    }
}

/// 实时监看失败原因（全部属于监看域错误，不直接等同于整条相机 Wi-Fi 链路断开）。
enum LiveViewFailureReason: Equatable, Sendable {
    case certificateMismatch
    case authenticationExpired
    case cameraOccupied
    case timeout(String)
    case transportError(String)
    case cameraRejected(code: Int, message: String)
    case unknown(String)

    var displayMessage: String {
        switch self {
        case .certificateMismatch:
            return "相机证书指纹校验失败，已中止实时监看。"
        case .authenticationExpired:
            return "相机鉴权已失效，请重新连接相机 Wi-Fi。"
        case .cameraOccupied:
            return "相机正被其他设备或任务占用，无法启动实时监看。"
        case .timeout(let detail):
            return detail.isEmpty ? "实时监看通信超时，请重试。" : "实时监看超时：\(detail)"
        case .transportError(let detail):
            return detail.isEmpty ? "实时监看传输异常，请重试。" : "实时监看传输异常：\(detail)"
        case .cameraRejected(let code, let message):
            if message.isEmpty {
                return "相机拒绝实时监看请求（错误码 \(code)）。"
            }
            return "相机拒绝实时监看请求（错误码 \(code)）：\(message)"
        case .unknown(let detail):
            return detail.isEmpty ? "实时监看发生未知错误。" : "实时监看失败：\(detail)"
        }
    }
}

/// 实时监看低频状态机（v1 精简版）。
enum LiveViewStreamState: Equatable, Sendable {
    case idle
    case waitingWiFi
    case blockedByAlbumTransfer
    case startingStream
    case requestingPort
    case receiving
    case stalled
    case stopping
    case failed(LiveViewFailureReason)

    /// 当前状态是否仍占用相机实时监看会话（含 `stopping` 停流与切回 `playmode` 阶段）。
    ///
    /// 相册页需在 `ownsCameraSession` 变为 `false` 后才恢复 `media/gallery/*` 加载，
    /// 避免在 `recmode` 或未完成 `stop-stream + playmode` 时与相机状态冲突。
    var ownsCameraSession: Bool {
        switch self {
        case .startingStream, .requestingPort, .receiving, .stalled, .stopping:
            return true
        case .idle, .waitingWiFi, .blockedByAlbumTransfer, .failed:
            return false
        }
    }
}

/// 监看画面顺时针旋转角度（度），映射自 LUMIX Lab `K5.Q0.rotate`（`RemoteShootingActivity.Y0`）。
enum LiveViewFrameOrientation: Int, Sendable, Equatable {
    case up = 0
    case right = 90
    case down = 180
    case left = 270

    /// 按 LUMIX Lab `RemoteShootingActivity.Y0` 实证规则映射 EXIF 朝向码：
    /// `3 -> 180°`、`6 -> 90°`、`8 -> 270°`，其余（含 `nil` / `0` / `1`）保持 `0°`。
    init(lumixRotateCode: UInt8?) {
        switch lumixRotateCode {
        case 3:
            self = .down
        case 6:
            self = .right
        case 8:
            self = .left
        default:
            self = .up
        }
    }
}

/// 一帧重组完成的实时监看画面（原始 JPEG 载荷 + 时间戳 + 朝向元数据）。
struct LiveViewFrame: Sendable, Equatable {
    let streamID: UUID
    let jpegData: Data
    let pts: UInt32
    let orientation: LiveViewFrameOrientation
    let rawRotate: UInt8?
    let receivedAt: Date
}

/// 实时监看 HTTPS 响应公共 `Header`。
///
/// 严格要求 `ResponseCode == 200` 才算成功（严禁把 `0` 或缺失当作成功）；
/// 同时兼容实机 `Messages` 返回 `String`（`K5/V0.java`、`K5/A.java`、`K5/Y0.java`）
/// 以及 `[String]` 数组两种 JSON 形态，避免像历史 `/auth` 踩坑那样解码报错。
struct LiveViewResponseHeader: Decodable, Sendable, Equatable {
    let responseCode: Int
    let messages: [String]?

    enum CodingKeys: String, CodingKey {
        case responseCode = "ResponseCode"
        case messages = "Messages"
    }

    init(responseCode: Int, messages: [String]? = nil) {
        self.responseCode = responseCode
        self.messages = messages
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        // `ResponseCode` 为必选整数，缺失时直接解码失败，避免默认值误判为成功。
        responseCode = try container.decode(Int.self, forKey: .responseCode)

        if container.contains(.messages) {
            if (try? container.decodeNil(forKey: .messages)) == true {
                messages = nil
            } else if let array = try? container.decode([String].self, forKey: .messages) {
                messages = array
            } else if let single = try? container.decode(String.self, forKey: .messages) {
                messages = single.isEmpty ? [] : [single]
            } else {
                messages = nil
            }
        } else {
            messages = nil
        }
    }

    /// 严格校验 `Header.ResponseCode == 200`（对齐 `e6/C1888c.java:41,470`）。
    var isSuccess: Bool {
        responseCode == 200
    }
}

/// `POST remote/start-stream` 请求体：`{"UDPPortNumber": <1234...2048>}`。
struct LiveViewStartStreamRequest: Encodable, Sendable, Equatable {
    let udpPortNumber: Int

    enum CodingKeys: String, CodingKey {
        case udpPortNumber = "UDPPortNumber"
    }

    init(udpPortNumber: Int) {
        self.udpPortNumber = udpPortNumber
    }
}

extension LiveViewStartStreamRequest {
    init(udpPort: UInt16) {
        self.init(udpPortNumber: Int(udpPort))
    }
}

/// 监看命令响应 `Data` 中通用的 `Result` 载荷。
///
/// 对齐 `K5/U0.java:8`、`K5/X0.java:8`、`K5/R0.java:8`：
/// Java 模型中 `Result` 默认初值为 `-1` 而非 `0`，缺字段时不得视作成功。
struct LiveViewResultData: Decodable, Sendable, Equatable {
    let result: Int?

    enum CodingKeys: String, CodingKey {
        case result = "Result"
    }

    init(result: Int?) {
        self.result = result
    }

    /// 缺省时回落 `-1`，绝不默认成 `0`。
    var resultCode: Int {
        result ?? -1
    }
}

/// `POST remote/start-stream` 响应模型（对应 `K5/W0.java`）。
struct LiveViewStartStreamResponse: Decodable, Sendable, Equatable {
    let header: LiveViewResponseHeader?
    let data: LiveViewResultData?

    enum CodingKeys: String, CodingKey {
        case header = "Header"
        case data = "Data"
    }

    init(header: LiveViewResponseHeader?, data: LiveViewResultData?) {
        self.header = header
        self.data = data
    }

    /// 业务结果码；`Data` 或 `Data.Result` 缺失时默认返回 `-1`。
    var resultCode: Int {
        data?.result ?? -1
    }

    /// 严格校验 `Header.ResponseCode == 200 && Data.Result == 0`。
    var isSuccess: Bool {
        header?.responseCode == 200 && resultCode == 0
    }
}

/// `POST remote/stop-stream` 响应模型（对应 `K5/Z0.java`）。
struct LiveViewStopStreamResponse: Decodable, Sendable, Equatable {
    let header: LiveViewResponseHeader?
    let data: LiveViewResultData?

    enum CodingKeys: String, CodingKey {
        case header = "Header"
        case data = "Data"
    }

    init(header: LiveViewResponseHeader?, data: LiveViewResultData?) {
        self.header = header
        self.data = data
    }

    /// 业务结果码；`Data` 或 `Data.Result` 缺失时默认返回 `-1`。
    var resultCode: Int {
        data?.result ?? -1
    }

    /// 严格校验 `Header.ResponseCode == 200 && Data.Result == 0`。
    var isSuccess: Bool {
        header?.responseCode == 200 && resultCode == 0
    }
}

/// `POST remote/get-lvport` 响应 `Data` 载荷（对应 `K5/C0664z.java`）。
///
/// `LvPort` 无默认值（`nil` 表示缺失），严禁在解码层替相机补默认值。
struct LiveViewPortData: Decodable, Sendable, Equatable {
    let lvPort: Int?
    let result: Int?

    enum CodingKeys: String, CodingKey {
        case lvPort = "LvPort"
        case result = "Result"
    }

    init(lvPort: Int?, result: Int? = nil) {
        self.lvPort = lvPort
        self.result = result
    }
}

/// `POST remote/get-lvport` 响应模型（对应 `K5/B.java`）。
struct LiveViewPortResponse: Decodable, Sendable, Equatable {
    let header: LiveViewResponseHeader?
    let data: LiveViewPortData?

    enum CodingKeys: String, CodingKey {
        case header = "Header"
        case data = "Data"
    }

    init(header: LiveViewResponseHeader?, data: LiveViewPortData?) {
        self.header = header
        self.data = data
    }

    /// 校验 `Header.ResponseCode == 200` 且 `0 < LvPort < 65535`（严格不含 `0` 与 `65535`）；
    /// 若响应显式携带非零 `Data.Result` 同样视为无效。
    var validPort: UInt16? {
        guard header?.responseCode == 200,
              let port = data?.lvPort,
              port > 0,
              port < Int(UInt16.max) else {
            return nil
        }
        if let result = data?.result, result != 0 {
            return nil
        }
        return UInt16(port)
    }
}

/// `POST remote/camcmd` 响应模型（对应 `K5/C0619c.java`）。
struct LiveViewCommandResponse: Decodable, Sendable, Equatable {
    let header: LiveViewResponseHeader?
    let data: LiveViewResultData?

    enum CodingKeys: String, CodingKey {
        case header = "Header"
        case data = "Data"
    }

    init(header: LiveViewResponseHeader?, data: LiveViewResultData? = nil) {
        self.header = header
        self.data = data
    }

    /// 严格要求 `Header.ResponseCode == 200`；若响应携带 `Data.Result`，还必须为 `0`。
    var isSuccess: Bool {
        guard header?.responseCode == 200 else {
            return false
        }
        if let result = data?.result {
            return result == 0
        }
        return true
    }

    /// 业务结果码；缺省返回 `-1`。
    var resultCode: Int {
        data?.result ?? -1
    }
}

/// 本地 UDP 监听端口分配器（严格对齐 LUMIX Lab `C1559v.f18183d` 与 `f5/RunnableC2057r1.java:431-445`）。
///
/// 初值 `1234`：每次调用先递增（`< 2048` 时 `+ 1`，达到 `2048` 时回绕为 `1234`）再立即返回，
/// 因此首次返回 `1235`，回绕后立即返回 `1234`，完整覆盖 `1234...2048` 共 815 个端口。
struct LiveViewPortAllocator: Sendable, Equatable {
    static let minPort: UInt16 = 1234
    static let maxPort: UInt16 = 2048

    private(set) var currentPort: UInt16

    init(initialPort: UInt16 = LiveViewPortAllocator.minPort) {
        if (Self.minPort...Self.maxPort).contains(initialPort) {
            self.currentPort = initialPort
        } else {
            self.currentPort = Self.minPort
        }
    }

    mutating func nextPort() -> UInt16 {
        if currentPort < Self.maxPort {
            currentPort += 1
        } else {
            currentPort = Self.minPort
        }
        return currentPort
    }
}
