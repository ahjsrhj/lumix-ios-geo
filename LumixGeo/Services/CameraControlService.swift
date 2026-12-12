import Combine
import CoreBluetooth
import Foundation
import UIKit

/// BLE 快门与录像遥控状态机。
@MainActor
final class CameraControlService: ObservableObject {
    let eventLog: EventLogStore
    /// 指令传输层（生产环境为 `LumixBLEManager`，测试可注入 Mock）。
    private let transport: ShutterCommandTransport

    /// 当相机处于 Wi-Fi 实时监看（`recmode`）态时，DC-S9 固件会忽略 BLE `SHUTTER_ACTION_COMMAND`；
    /// 此时由协调器注入 Wi-Fi 通道，将快门/Bulb/录像路由至 HTTPS `POST remote/camcmd`。
    var isWiFiRemoteControlActive: (() -> Bool)?
    var wiFiRemoteCommandHandler: ((LiveViewCameraCommand) async -> Bool)?

    @Published private(set) var state: ShutterRemoteState = .idle
    @Published private(set) var lastError: String?
    @Published private(set) var isShutterHeld = false
    @Published private(set) var isBulbLocked = false
    @Published private(set) var bulbLockedSince: Date?
    @Published private(set) var lastCommand: LumixShutterCommand?
    /// 录像按键当前是否处于按下保持态（`0x06` 已发出、待 `0x07` 松开）。
    @Published private(set) var isVideoHeld = false
    /// 录像按键点击后的录制状态估算（每次完整按下+松开切换一次）。
    @Published private(set) var isRecording = false

    /// 本次快门按住/Bulb 是否通过 Wi-Fi HTTPS `capture` 发起（释放时需发 `capture_cancel`）。
    private var isWiFiShutterHeld = false
    /// Wi-Fi 快门临时进入 `.pressingShutter`/`.bulbLocked` 前的 BLE 武装状态，便于释放后无损还原。
    private var stateBeforeWiFiShutter: ShutterRemoteState = .idle
    private var wiFiSingleShotInFlight = false
    private var wiFiVideoCommandInFlight = false

    /// 当前是否可通过 Wi-Fi 实时监看通道发送快门/录像指令。
    var isWiFiRemoteReady: Bool {
        isWiFiRemoteControlActive?() == true && wiFiRemoteCommandHandler != nil
    }

    /// 触控高频节流：同一指令最小发送间隔。
    private let minimumCommandInterval: TimeInterval = 0.08
    /// 仅统计「按下」类指令的上次发送时间，避免武装指令污染节流窗口。
    private var lastPressCommandDate = Date.distantPast
    private var armTimeoutWorkItem: DispatchWorkItem?
    private var pendingDisarmWorkItem: DispatchWorkItem?
    private var videoReleaseWorkItem: DispatchWorkItem?
    private let armTimeout: TimeInterval = 3
    /// Bulb 锁定退出时，先发 `[0x05]` 延时 400ms 再发 `[0x03]`。
    private let bulbReleaseDelay: TimeInterval = 0.4

    init(
        transport: ShutterCommandTransport,
        eventLog: EventLogStore
    ) {
        self.transport = transport
        self.eventLog = eventLog
    }

    /// 生产环境便捷构造：直接绑定真实 BLE 管理器。
    convenience init(bleManager: LumixBLEManager, eventLog: EventLogStore) {
        self.init(transport: bleManager, eventLog: eventLog)
        bleManager.addEventObserver(self)
    }

    var isShutterSupported: Bool {
        transport.isShutterSupported
    }

    var shutterCommandProperties: String? {
        transport.shutterCommandProperties
    }

    // MARK: - 武装 / 解除武装

    /// 进入控制页或点击「启用遥控」时调用：依次写 `[0x01]` → `[0x02]`。
    func arm() {
        guard transport.isReady else {
            fail("相机尚未连接完成，无法启用遥控。")
            return
        }
        guard isShutterSupported else {
            fail("相机未提供 SHUTTER_ACTION_COMMAND 特征。")
            return
        }
        guard state == .idle || isErrorState else {
            return
        }

        lastError = nil
        eventLog.log("开始启用遥控快门（写入 [0x01]）。", category: "控制")
        state = .armingStep1
        send(.armStep1) { [weak self] success in
            guard let self else {
                return
            }
            guard success else {
                self.fail("写入遥控武装指令失败。")
                return
            }
            self.armTimeoutWorkItem?.cancel()
            self.armTimeoutWorkItem = self.scheduleArmTimeout()
        }
    }

    /// 离开控制页 / 断连前兜底释放快门状态。
    func disarmIfNeeded() {
        armTimeoutWorkItem?.cancel()
        armTimeoutWorkItem = nil
        pendingDisarmWorkItem?.cancel()
        pendingDisarmWorkItem = nil
        videoReleaseWorkItem?.cancel()
        videoReleaseWorkItem = nil
        // 遥控被解除时录像状态一并复位，避免回到页面后按钮与真实状态脱节。
        isRecording = false

        if isWiFiShutterHeld || (isBulbLocked && isWiFiRemoteReady) {
            isWiFiShutterHeld = false
            isShutterHeld = false
            isBulbLocked = false
            bulbLockedSince = nil
            if let handler = wiFiRemoteCommandHandler {
                Task { @MainActor in
                    _ = await handler(.captureCancel)
                }
            }
        }

        guard state.isArmed || state == .armingStep1 || state == .armingStep2 else {
            if state != .idle {
                eventLog.log(
                    "遥控已处于「\(state.displayName)」，无需解除武装。",
                    level: .debug,
                    category: "控制"
                )
                state = .idle
            }
            return
        }

        let hadHeldShutter = isShutterHeld || isBulbLocked
        let hadHeldVideo = isVideoHeld
        eventLog.log(
            "开始解除遥控武装\(hadHeldShutter || hadHeldVideo ? "（先释放按键，\(Int(bulbReleaseDelay * 1000))ms 后发 [0x03]）" : "（直接发 [0x03]）")。",
            category: "控制"
        )
        state = .disarming
        if hadHeldShutter || hadHeldVideo {
            isShutterHeld = false
            isBulbLocked = false
            bulbLockedSince = nil
            isVideoHeld = false
            if hadHeldShutter {
                send(.shutterRelease) { _ in }
            }
            if hadHeldVideo {
                send(.videoRelease) { _ in }
            }
            let workItem = DispatchWorkItem { [weak self] in
                self?.send(.disarm) { _ in }
                self?.state = .idle
            }
            pendingDisarmWorkItem = workItem
            DispatchQueue.main.asyncAfter(
                deadline: .now() + bulbReleaseDelay,
                execute: workItem
            )
        } else {
            send(.disarm) { [weak self] _ in
                self?.state = .idle
            }
        }
    }

    // MARK: - 快门 / Bulb / 录像

    /// 单点快门拍照：
    /// - Wi-Fi 实时监看活跃时串行发 HTTPS `capture` → `capture_cancel`（对齐 LUMIX Lab `Lf5/G2;->onTouch`
    ///   在 `selftimer == 0x0000` 下 `ACTION_DOWN` 发 `capture`、`ACTION_UP` 发 `capture_cancel` 的按键语义；
    ///   DC-S9 实测若只发 `capture` 不发 `capture_cancel`，相机会把快门当成一直按住而连续拍多张）；
    /// - 未开 Wi-Fi 监看时走既有 BLE `[0x04]` + 60ms 后 `[0x05]` 路径。
    func triggerSingleShot() {
        if isBulbLocked {
            unlockBulb()
            return
        }

        if isWiFiRemoteReady, let handler = wiFiRemoteCommandHandler {
            guard !wiFiSingleShotInFlight else {
                return
            }
            guard !isThrottled(.shutterPress) else {
                return
            }
            wiFiSingleShotInFlight = true
            lastError = nil
            isShutterHeld = true
            Self.hapticImpact(.medium)
            Task { @MainActor [weak self] in
                defer {
                    self?.wiFiSingleShotInFlight = false
                }
                let ok = await handler(.capture)
                if ok {
                    // 紧随 `capture` 确认后立刻发 `capture_cancel` 模拟松开快门，防止连拍档/固件持续连拍。
                    _ = await handler(.captureCancel)
                }
                guard let self else {
                    return
                }
                if !self.isWiFiShutterHeld && !self.isBulbLocked {
                    self.isShutterHeld = false
                }
                if !ok {
                    self.lastError = "Wi-Fi 触发快门失败，请确认相机处于拍摄模式。"
                }
            }
            return
        }

        guard state.isArmed else {
            arm()
            return
        }
        pressShutter()
        if isShutterHeld {
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(60))
                self?.releaseShutter()
            }
        }
    }

    func pressShutter() {
        if isWiFiRemoteReady, let handler = wiFiRemoteCommandHandler {
            guard !isShutterHeld else {
                return
            }
            guard !isThrottled(.shutterPress) else {
                return
            }
            lastError = nil
            stateBeforeWiFiShutter = state
            isWiFiShutterHeld = true
            isShutterHeld = true
            state = .pressingShutter
            Self.hapticImpact(.medium)
            Task { @MainActor [weak self] in
                let ok = await handler(.capture)
                guard let self else {
                    return
                }
                if !ok, self.isWiFiShutterHeld {
                    self.isWiFiShutterHeld = false
                    self.isShutterHeld = false
                    self.isBulbLocked = false
                    self.bulbLockedSince = nil
                    self.state = self.stateBeforeWiFiShutter
                    self.lastError = "Wi-Fi 按下快门失败。"
                }
            }
            return
        }

        guard state.isArmed else {
            arm()
            return
        }
        guard !isShutterHeld else {
            return
        }
        isShutterHeld = true
        state = .pressingShutter
        // 状态先于发送更新：真实传输层（`.withoutResponse`）会同步回调，
        // 若先发送后改状态，失败回滚会被后续赋值覆盖。
        // 被节流丢弃或传输失败时回滚，避免 UI 出现「已按下」但相机未收到指令的假象。
        let dispatched = send(.shutterPress) { [weak self] success in
            guard success else {
                self?.isShutterHeld = false
                self?.state = .armed
                self?.fail("按下快门失败。")
                return
            }
        }
        guard dispatched else {
            isShutterHeld = false
            state = .armed
            return
        }
        Self.hapticImpact(.medium)
    }

    func releaseShutter() {
        guard isShutterHeld else {
            return
        }
        if isWiFiShutterHeld {
            isWiFiShutterHeld = false
            isShutterHeld = false
            isBulbLocked = false
            bulbLockedSince = nil
            state = stateBeforeWiFiShutter
            if let handler = wiFiRemoteCommandHandler {
                Task { @MainActor in
                    _ = await handler(.captureCancel)
                }
            }
            return
        }
        isShutterHeld = false
        isBulbLocked = false
        bulbLockedSince = nil
        state = .armed
        send(.shutterRelease) { _ in }
    }

    /// 下滑进入 Bulb 锁定槽：保持 `[0x04]` 或 Wi-Fi `capture` 不释放。
    func lockBulb() {
        guard state == .pressingShutter || (state == .armed && isShutterHeld) || isWiFiShutterHeld else {
            return
        }
        guard !isBulbLocked else {
            return
        }
        isBulbLocked = true
        bulbLockedSince = Date()
        state = .bulbLocked
        eventLog.log("Bulb 长曝光已锁定。", category: "控制")
        Self.hapticImpact(.rigid)
    }

    /// 解锁 / 上滑：先发 `[0x05]` 或 Wi-Fi `capture_cancel` 再回到就绪态。
    func unlockBulb() {
        guard isBulbLocked else {
            return
        }
        if isWiFiShutterHeld {
            isWiFiShutterHeld = false
            isBulbLocked = false
            isShutterHeld = false
            bulbLockedSince = nil
            state = stateBeforeWiFiShutter
            if let handler = wiFiRemoteCommandHandler {
                Task { @MainActor in
                    _ = await handler(.captureCancel)
                }
            }
            eventLog.log("Bulb 长曝光已解锁（Wi-Fi capture_cancel）。", category: "控制")
            return
        }
        isBulbLocked = false
        isShutterHeld = false
        bulbLockedSince = nil
        state = .armed
        send(.shutterRelease) { _ in }
        eventLog.log("Bulb 长曝光已解锁。", category: "控制")
    }

    /// 按下录像键（`[0x06]`，对齐 LUMIX Lab `ShootingVideoView` 瞬时按键协议）。
    func pressVideo() {
        guard state.isArmed else {
            arm()
            return
        }
        guard !isVideoHeld else {
            return
        }
        isVideoHeld = true
        let dispatched = send(.videoPress) { [weak self] success in
            guard !success else {
                return
            }
            self?.isVideoHeld = false
            self?.fail("发送录像按下指令失败。")
        }
        guard dispatched else {
            isVideoHeld = false
            return
        }
        Self.hapticImpact(.medium)
    }

    /// 松开录像键（`[0x07]`），完成一次完整的录制启停按键周期。
    func releaseVideo() {
        guard isVideoHeld else {
            return
        }
        isVideoHeld = false
        send(.videoRelease) { [weak self] success in
            guard success else {
                self?.fail("发送录像松开指令失败。")
                return
            }
            self?.isRecording.toggle()
        }
    }

    /// 单击录像键：
    /// - Wi-Fi 实时监看活跃时走 HTTPS `remote/camcmd`（`video_recstart` / `video_recstop`）；
    /// - 否则走 BLE `[0x06]` + `[0x07]` 瞬时按键周期。
    func toggleVideo() {
        if isWiFiRemoteReady, let handler = wiFiRemoteCommandHandler {
            guard !wiFiVideoCommandInFlight else {
                return
            }
            wiFiVideoCommandInFlight = true
            let command: LiveViewCameraCommand = isRecording ? .videoRecStop : .videoRecStart
            lastError = nil
            Self.hapticImpact(.medium)
            Task { @MainActor [weak self] in
                defer {
                    self?.wiFiVideoCommandInFlight = false
                }
                let ok = await handler(command)
                guard let self else {
                    return
                }
                if ok {
                    self.isRecording = (command == .videoRecStart)
                } else {
                    self.lastError = command == .videoRecStart
                        ? "Wi-Fi 启动录像失败。"
                        : "Wi-Fi 停止录像失败。"
                }
            }
            return
        }

        guard state.isArmed else {
            arm()
            return
        }
        videoReleaseWorkItem?.cancel()
        pressVideo()
        guard isVideoHeld else {
            return
        }
        let workItem = DispatchWorkItem { [weak self] in
            self?.releaseVideo()
        }
        videoReleaseWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08, execute: workItem)
    }

    /// 当前 Bulb 已锁定秒数（UI 计时器使用）。
    var bulbElapsed: TimeInterval {
        guard let bulbLockedSince else {
            return 0
        }
        return Date().timeIntervalSince(bulbLockedSince)
    }

    // MARK: - 内部

    private var isErrorState: Bool {
        if case .error = state {
            return true
        }
        return false
    }

    private func fail(_ message: String) {
        lastError = message
        state = .error(message)
        armTimeoutWorkItem?.cancel()
        armTimeoutWorkItem = nil
        eventLog.log(message, level: .error, category: "控制")
    }

    /// 判断「按下」类指令是否落入节流窗口（并记录日志）。
    ///
    /// 节流只用于去抖高频触控，绝不能节流：
    /// 1. 武装握手 `[0x01]` -> 相机 ACK -> `[0x02]`：DC-S9 实测 ACK 约 60ms 返回，
    ///    若沿用 80ms 节流会静默吞掉 `[0x02]`，导致永远无法武装。
    /// 2. 松开 / 解除武装 `[0x05]` `[0x07]` `[0x03]`：丢包会让相机快门卡在按下态。
    private func isThrottled(_ command: LumixShutterCommand) -> Bool {
        guard command == .shutterPress || command == .videoPress else {
            return false
        }
        let elapsed = Date().timeIntervalSince(lastPressCommandDate)
        guard elapsed < minimumCommandInterval else {
            lastPressCommandDate = Date()
            return false
        }
        eventLog.log(
            "按下指令 \(command.hexText) 被节流丢弃（距上次 \(Int(elapsed * 1000))ms < \(Int(minimumCommandInterval * 1000))ms）。",
            level: .debug,
            category: "控制"
        )
        return true
    }

    private func scheduleArmTimeout() -> DispatchWorkItem {
        let workItem = DispatchWorkItem { [weak self] in
            guard let self else {
                return
            }
            guard self.state == .armingStep1 || self.state == .armingStep2 else {
                return
            }
            self.fail("相机未在限定时间内确认遥控武装。")
        }
        DispatchQueue.main.asyncAfter(
            deadline: .now() + armTimeout,
            execute: workItem
        )
        return workItem
    }

    @discardableResult
    private func send(
        _ command: LumixShutterCommand,
        completion: ((Bool) -> Void)? = nil
    ) -> Bool {
        if isThrottled(command) {
            return false
        }
        lastCommand = command

        eventLog.log(
            "写入快门指令 \(command.hexText)（\(command.displayName)）。",
            level: .debug,
            category: "控制"
        )

        let dispatched = transport.sendShutterCommand(command) { [weak self] result in
            switch result {
            case .success:
                self?.eventLog.log(
                    "快门指令 \(command.hexText) 已确认。",
                    level: .debug,
                    category: "控制"
                )
                completion?(true)
            case .failure(let error):
                self?.eventLog.log(
                    "写入快门指令 \(command.hexText) 失败：\(error.localizedDescription)",
                    level: .error,
                    category: "控制"
                )
                completion?(false)
            }
        }

        if !dispatched {
            eventLog.log(
                "快门指令 \(command.hexText) 未能提交（传输层不可用）。",
                level: .warning,
                category: "控制"
            )
            completion?(false)
        }
        return dispatched
    }

    private static func hapticImpact(_ style: UIImpactFeedbackGenerator.FeedbackStyle) {
        let generator = UIImpactFeedbackGenerator(style: style)
        generator.prepare()
        generator.impactOccurred()
    }
}

extension CameraControlService: LumixBLEEventObserver {
    func bleManager(
        _ manager: LumixBLEManager,
        didChangeConnectionState state: LumixBLEConnectionState
    ) {
        handleConnectionStateChange(state)
    }

    func bleManager(
        _ manager: LumixBLEManager,
        didReceiveShutterActionResult result: UInt8
    ) {
        handleShutterActionResult(result)
    }

    func bleManager(
        _ manager: LumixBLEManager,
        didReceiveSDCardRemovedNotification data: Data
    ) {
        eventLog.log(
            "相机推送 SD 卡移除通知：\(data.lumixHexString)",
            level: .warning,
            category: "控制"
        )
    }

    func bleManager(
        _ manager: LumixBLEManager,
        didReceiveCameraOperateNotification data: Data
    ) {
        eventLog.log(
            "相机操作通知：\(data.lumixHexString)",
            level: .debug,
            category: "控制"
        )
    }
}

extension CameraControlService {
    /// 断连兜底：清空快门保持态，避免相机侧卡死快门。
    func handleConnectionStateChange(_ connectionState: LumixBLEConnectionState) {
        switch connectionState {
        case .idle, .paused, .bluetoothUnavailable, .waitingForCamera, .connecting:
            let hadHeldState = isShutterHeld || isBulbLocked
            armTimeoutWorkItem?.cancel()
            armTimeoutWorkItem = nil
            pendingDisarmWorkItem?.cancel()
            pendingDisarmWorkItem = nil
            videoReleaseWorkItem?.cancel()
            videoReleaseWorkItem = nil
            isShutterHeld = false
            isBulbLocked = false
            bulbLockedSince = nil
            isVideoHeld = false
            isRecording = false
            if state != .idle {
                eventLog.log(
                    "蓝牙连接变化（\(connectionState.displayName)），遥控状态由「\(state.displayName)」复位为未启用\(hadHeldState ? "，已强制释放快门保持态" : "")。",
                    level: .warning,
                    category: "控制"
                )
                state = .idle
            }
        default:
            break
        }
    }

    /// 处理 `SHUTTER_ACTION_RESULT`（`0x00` 表示成功）。
    func handleShutterActionResult(_ result: UInt8) {
        guard state == .armingStep1 || state == .armingStep2 else {
            eventLog.log(
                "忽略 SHUTTER_ACTION_RESULT=0x\(String(format: "%02X", result))（当前状态：\(state.displayName)）。",
                level: .debug,
                category: "控制"
            )
            return
        }

        guard result == 0x00 else {
            fail("相机拒绝遥控武装（结果 0x\(String(format: "%02X", result))）。")
            return
        }

        if state == .armingStep1 {
            eventLog.log("武装第 1 步确认，进入第 2 步。", category: "控制")
            state = .armingStep2
            send(.armStep2) { [weak self] success in
                guard success else {
                    self?.fail("写入遥控武装第 2 步失败。")
                    return
                }
                self?.armTimeoutWorkItem?.cancel()
                self?.armTimeoutWorkItem = self?.scheduleArmTimeout()
            }
        } else {
            armTimeoutWorkItem?.cancel()
            armTimeoutWorkItem = nil
            state = .armed
            lastError = nil
            eventLog.log("武装第 2 步确认，遥控快门已就绪。", category: "控制")
        }
    }
}
