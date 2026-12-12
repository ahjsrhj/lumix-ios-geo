import Foundation

/// 控制 / 会话层共享的纯数据模型（不依赖 CoreBluetooth / SwiftUI，便于单元测试覆盖）。

struct LumixLensIdentity: Equatable {
    var name: String?
    var firmwareVersion: String?
    var serialNumber: String?
}

/// `SD_CARD_SLOTS_INFO`（如 `"SD1,1,SD2,0"`）解析结果。
struct LumixSDCardSlot: Equatable, Identifiable {
    let name: String
    let isInserted: Bool

    var id: String { name }
}

enum LumixWiFiFrequencyBand: UInt8, Equatable, CaseIterable, Identifiable {
    case band24GHz = 0x01
    case band5GHz = 0x02

    var id: UInt8 { rawValue }

    var displayName: String {
        switch self {
        case .band24GHz:
            return "2.4GHz"
        case .band5GHz:
            return "5GHz"
        }
    }
}

/// 相机 Wi-Fi 热点凭证与 HTTPS 自签证书指纹（相册能力入网所需）。
struct LumixWiFiCredentials: Equatable {
    let ssid: String
    let password: String
    /// 相机自签证书 SHA-256 摘要（32 字节）。
    let certificateFingerprint: Data
}

/// 快门遥控单字节指令（`SHUTTER_ACTION_COMMAND`，对齐 LUMIX Lab `ShutterRemoteControlFragment`）。
enum LumixShutterCommand: UInt8, Equatable, CaseIterable {
    /// 武装第 1 步。
    case armStep1 = 0x01
    /// 武装第 2 步。
    case armStep2 = 0x02
    /// 解除武装。
    case disarm = 0x03
    /// 按下快门。
    case shutterPress = 0x04
    /// 松开快门。
    case shutterRelease = 0x05
    /// 录像键按下。
    case videoPress = 0x06
    /// 录像键松开。
    case videoRelease = 0x07

    /// 便于日志阅读的十六进制文本（如 `0x04`）。
    var hexText: String {
        String(format: "0x%02X", rawValue)
    }

    /// 中文指令名，用于诊断日志。
    var displayName: String {
        switch self {
        case .armStep1:
            return "武装第 1 步"
        case .armStep2:
            return "武装第 2 步"
        case .disarm:
            return "解除武装"
        case .shutterPress:
            return "按下快门"
        case .shutterRelease:
            return "松开快门"
        case .videoPress:
            return "录像键按下"
        case .videoRelease:
            return "录像键松开"
        }
    }
}

enum ShutterRemoteState: Equatable {
    case idle
    case armingStep1
    case armingStep2
    case armed
    case pressingShutter
    case bulbLocked
    case error(String)
    case disarming

    var isArmed: Bool {
        switch self {
        case .armed, .pressingShutter, .bulbLocked:
            return true
        default:
            return false
        }
    }

    var displayName: String {
        switch self {
        case .idle:
            return "遥控未启用"
        case .armingStep1:
            return "正在启用遥控（1/2）"
        case .armingStep2:
            return "正在启用遥控（2/2）"
        case .armed:
            return "遥控已就绪"
        case .pressingShutter:
            return "快门已按下"
        case .bulbLocked:
            return "Bulb 已锁定"
        case .error(let message):
            return message
        case .disarming:
            return "正在释放遥控"
        }
    }
}

/// App 内相册 Wi-Fi 工作流状态。
///
/// 相机推送 `AP_STATE = 0x01` 时，只有处于 `.idle` 才说明是用户在机身侧把 Wi-Fi 让给其他工具，
/// 此时才允许 `GeoSyncCoordinator` 执行 15 分钟自动让出；App 内部主动建链期间必须抑制该逻辑，
/// 否则会导致「自己连接相册」与「自动让出蓝牙」自相残杀。
enum WiFiWorkflowState: Equatable {
    case idle
    case connectingInApp
    case connectedInApp

    var isInAppWorkflow: Bool {
        self != .idle
    }

    /// App 内相册建链期间必须抑制「检测到相机开启 Wi-Fi 自动让出蓝牙」。
    var suppressesAutoYield: Bool {
        isInAppWorkflow
    }

    var displayName: String {
        switch self {
        case .idle:
            return "未使用相册 Wi-Fi"
        case .connectingInApp:
            return "正在连接相机 Wi-Fi"
        case .connectedInApp:
            return "相机 Wi-Fi 已就绪"
        }
    }

    /// 收到 `AP_STATE` 时是否应执行 15 分钟自动让出。
    ///
    /// - `AP_STATE = 0x01` 表示相机已开启 Wi-Fi；若此时是本 App 主动建链（`connectingInApp` /
    ///   `connectedInApp`），LUMIX Lab 实测 BLE 保持连接不主动断开，因此必须抑制让出。
    /// - `isInAppSessionAlive` 兜住 BLE 抖动：短暂断连会把 `wifiWorkflow` 重置为 `.idle`，
    ///   但 App 内 Wi-Fi 会话实际仍存活。此时若按 `.idle` 放行，会在 BLE 恢复后误触发
    ///   15 分钟让出并拆毁正在使用的 Wi-Fi，因此只要会话存活也必须抑制。
    static func shouldAutoYield(
        wifiWorkflow: WiFiWorkflowState,
        apState: UInt8,
        autoYieldEnabled: Bool,
        syncEnabled: Bool,
        isAlreadyYielding: Bool,
        isInAppSessionAlive: Bool = false
    ) -> Bool {
        guard !wifiWorkflow.suppressesAutoYield, !isInAppSessionAlive else {
            return false
        }
        return apState == 0x01 && autoYieldEnabled && syncEnabled && !isAlreadyYielding
    }
}

enum LumixControlParser {
    /// 解析 `SD_CARD_SLOTS_INFO`，如 `"SD1,1,SD2,0"`。
    static func parseSDCardSlots(_ raw: String) -> [LumixSDCardSlot] {
        let tokens = raw
            .split(separator: ",", omittingEmptySubsequences: true)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard tokens.count.isMultiple(of: 2) else {
            return []
        }

        var slots: [LumixSDCardSlot] = []
        for index in stride(from: 0, to: tokens.count, by: 2) {
            let flag = tokens[index + 1]
            slots.append(
                LumixSDCardSlot(
                    name: tokens[index],
                    isInserted: flag == "1" || flag.lowercased() == "true"
                )
            )
        }
        return slots
    }
}

/// 快门指令传输抽象：生产环境走 `LumixBLEManager`，测试环境注入 Mock。
@MainActor
protocol ShutterCommandTransport: AnyObject {
    var isReady: Bool { get }
    var isShutterSupported: Bool { get }
    var shutterCommandProperties: String? { get }

    @discardableResult
    func sendShutterCommand(
        _ command: LumixShutterCommand,
        completion: @escaping (Result<Void, Error>) -> Void
    ) -> Bool
}
